import UIKit
import XCTest

/// 極限測試：完整鍵盤（正式字典）連續快速打字、狂切面板、反覆收起打開，量每個按鍵卡多久、記憶體有沒有一直漲。
/// 模擬器不會像手機一樣因為記憶體超過上限被關掉，所以這裡抓的是「一直增加」和「當掉」。
@MainActor
final class KeyboardStressTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { (v as? T).map { [$0] } ?? [] + v.subviews.flatMap { all(type, in: $0) } }
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// 打包好的鍵盤（字典、滑行字表、表情搜尋都在裡面）
    private func resources() -> URL? {
        let roots = [Bundle.main.bundleURL, Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StarKeyboard.app"),
                     Bundle(for: Self.self).bundleURL.deletingLastPathComponent()]
        return roots.flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex"), $0.appendingPathComponent("StarKeyboardExtension.appex")] }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("zhuyin.sqlite").path) }
    }

    /// 主執行緒真正在算的時間（毫秒）。比實際經過的時間少很多，就表示是在等別人（系統、鎖、別的執行緒）
    private func cpu() -> Double {
        var t = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
        return Double(t.tv_sec) * 1000 + Double(t.tv_nsec) / 1_000_000
    }
    private struct Slow { let ms: Double; let text: String }
    private struct Screen {
        weak var vc: KeyboardViewController?
        var address: String? { autoreleasepool { vc.map { String(UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()), radix: 16) } } }
    }

    private func percentiles(_ times: [Double]) -> String {
        let s = times.sorted()
        func p(_ q: Double) -> Double { s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * q))] }
        return String(format: "p50=%.1f p95=%.1f p99=%.1f max=%.1fms", p(0.5), p(0.95), p(0.99), s.last ?? 0)
    }

    func testTypingPanelsAndReopeningForALongTime() throws {
        KeyboardViewController.allowsRestart = false
        KeyboardViewController.testResources = try XCTUnwrap(resources(), "要用正式字典測才準")
        defer { KeyboardViewController.allowsRestart = true; KeyboardViewController.testResources = nil }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let vc = KeyboardViewController()
        func show() {
            autoreleasepool {
                vc.loadViewIfNeeded()
                vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
                vc.beginAppearanceTransition(true, animated: false)
                window.addSubview(vc.view)
                vc.endAppearanceTransition()
                vc.view.layoutIfNeeded()
            }
        }
        func hide() {
            autoreleasepool {
                vc.beginAppearanceTransition(false, animated: false)
                vc.view.removeFromSuperview()
                vc.endAppearanceTransition()
            }
        }
        show()
        for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }   // 等字典載好
        XCTAssertTrue(vc.dictionaryReady, "正式字典沒有載入")
        XCTAssertGreaterThan(CrashTrail.footprintMB(), 1, "量不到記憶體，這次不能算數")
        func press(_ action: KeyAction) { autoreleasepool { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: action)) } }
        let words = ["ㄋㄧˇㄏㄠˇ", "ㄨㄛㄇㄣㄑㄩㄔㄈㄢ", "ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧㄏㄣㄏㄠ", "ㄗㄞˋㄌㄨˋㄕㄤˋ", "ㄅㄨㄧㄠㄊㄞㄨㄢㄕㄨㄟ", "ㄒㄧㄝˋㄒㄧㄝˋㄋㄧˇ", "ㄉㄢˋㄍㄠ", "ㄇㄍㄒ", "ㄎㄜˇㄧˇㄇㄚ˙"]

        // 一、連續打字。每個鍵之間只讓出一點點時間，比真人快很多。
        // 輪流用「沒接上真正輸入框的畫面」和「接上假輸入框的畫面」，同一組按鍵、都從空的暫存開始：
        // 只有前者卡，就是測試環境造成的；兩個都卡，就是鍵盤自己的問題。最後再跑一次前者，排除先後順序的影響
        let start = CrashTrail.footprintMB()
        var peak = start, curve: [Double] = [start]
        var keys = 0, rounds = 0, withCandidates = 0
        WaitTrace.on = true
        defer { WaitTrace.on = false }
        func typing(_ vc: KeyboardViewController, _ label: String, seconds: Double) {
            var seed: UInt64 = 20270102
            func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            func press(_ action: KeyAction) { autoreleasepool { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: action)) } }
            var times: [Double] = [], waits: [Double] = [], slow: [Slow] = [], byAction: [String: [Double]] = [:]
            vc.forgetQueries()
            let began = now(), firstKey = keys
            func timed(_ what: String, _ f: () -> Void) {
                _ = WaitTrace.takeParts()
                let length = vc.typedReadings.count, t = now(), c = cpu(), w = WaitTrace.totals
                autoreleasepool { f() }   // 真的鍵盤每按一下就會清一次
                let ms = (now() - t) * 1000, d = WaitTrace.totals - w
                let parts = WaitTrace.takeParts().prefix(5).map { String(format: "%@ %.0f", $0.name, $0.ms) }.joined(separator: "、")
                times.append(ms)
                byAction[what, default: []].append(ms)
                slow.append(Slow(ms: ms, text: String(format: "%.0fms＝自己算 %.0f、等佇列 %.0f、佇列裡算 %.0f、等鎖 %.0f，查字典 %d 次；", ms, cpu() - c, d.queueWait, d.queueWork, d.lockWait, d.queries)
                    + "\(what) \(length)音節 第\(keys - firstKey)鍵 第\(Int(t - began))秒；這一下：\(parts)"))
                if slow.count > 200 { slow = Array(slow.sorted { $0.ms > $1.ms }.prefix(6)) }
            }
            while now() - began < seconds {
                for c in words[next(words.count)] {
                    timed("打字") { press(.zhuyin(c)) }
                    keys += 1
                    pump(0.002)
                }
                // 候選字在背景算：最多等 2 秒，照最後打的注音查好了才算
                rounds += 1
                let asked = now()
                while !vc.candidatesAreCurrent, now() - asked < 2 { pump(0.01) }
                if vc.candidatesAreCurrent { withCandidates += 1 }
                waits.append((now() - asked) * 1000)
                switch next(8) {
                case 0, 1, 2: timed("選字") { all(TopBarView.self, in: vc.view).first?.pressCandidate(0) }
                case 3: timed("換行送出") { press(.returnKey) }
                case 4: for _ in 0..<6 { timed("刪除") { press(.backspace) }; keys += 1 }
                case 5: timed("空白") { press(.space) }
                case 6: timed("標點") { press(.text("，")) }
                default: break   // 接著打，組字區越來越長
                }
                keys += 1
                if keys / 500 >= curve.count { curve.append(CrashTrail.footprintMB()) }
                peak = max(peak, CrashTrail.footprintMB())
            }
            func over(_ ms: Double) -> Int { times.filter { $0 > ms }.count }
            print("STRESS typing \(label) keys=\(keys - firstKey) seconds=\(Int(now() - began)) main " + percentiles(times) + " 超過100/500/1000ms=\(over(100))/\(over(500))/\(over(1000))")
            print("STRESS typing \(label) candidate_wait " + percentiles(waits))
            for (what, list) in byAction.sorted(by: { $0.key < $1.key }) { print("STRESS action \(label) \(what) n=\(list.count) " + percentiles(list)) }
            for (n, x) in slow.sorted(by: { $0.ms > $1.ms }).prefix(6).enumerated() { print("STRESS slowest \(label) \(n + 1)：" + x.text) }
            press(.returnKey)
        }
        typing(vc, "A沒接輸入框", seconds: 60)
        let hosted = HostedKeyboard()
        autoreleasepool {
            hosted.loadViewIfNeeded()
            hosted.view.frame = CGRect(x: 0, y: 100, width: 390, height: 320)
            hosted.beginAppearanceTransition(true, animated: false)
            window.addSubview(hosted.view)
            hosted.endAppearanceTransition()
            hosted.view.layoutIfNeeded()
        }
        for _ in 0..<60 where !hosted.dictionaryReady { pump(0.5) }
        typing(hosted, "B假輸入框", seconds: 60)
        XCTAssertFalse(hosted.host.text.isEmpty, "真的有字送進輸入框")
        autoreleasepool {
            hosted.beginAppearanceTransition(false, animated: false)
            hosted.view.removeFromSuperview()
            hosted.endAppearanceTransition()
        }
        typing(vc, "A再一次", seconds: 30)
        WaitTrace.on = false
        pump(1)
        let typed = CrashTrail.footprintMB()
        print("STRESS typing memory start=\(Int(start)) peak=\(Int(peak)) end=\(Int(typed)) curve=\(curve.map { Int($0) }) " + CrashTrail.breakdown())
        print("STRESS typing rounds=\(rounds) with_candidates=\(withCandidates) total_keys=\(keys)")
        XCTAssertGreaterThan(keys, 2000)   // 三段加起來也是 150 秒
        XCTAssertGreaterThan(Double(withCandidates), Double(rounds) * 0.9, "按鍵沒有真的打出候選字")

        // 二、狂切面板（表情、貼圖、顏文字、符號、剪貼簿、設定…）
        let panels: [ToolbarItem] = [.emoji, .kaomoji, .symbols, .stickers, .clipboard, .settings]
        var panelTimes: [Double] = [], panelCurve: [Double] = [], opened = 0
        HostTools.ask("heap", "typing-before-panels")
        for round in 0..<12 {
            for item in panels {
                let t = now()
                // 排版也要包進來：真的鍵盤每按一下就會清一次，不包的話用過的格子會留到整個測試結束
                autoreleasepool {
                    all(TopBarView.self, in: vc.view).first?.onToolbar?(item)
                    vc.view.layoutIfNeeded()
                }
                panelTimes.append((now() - t) * 1000)
                if vc.panelIsOpen { opened += 1 }
                pump(0.05)
                peak = max(peak, CrashTrail.footprintMB())
                autoreleasepool { all(TopBarView.self, in: vc.view).first?.onToolbar?(item) }   // 再按一次關掉
                pump(0.02)
            }
            if round % 2 == 1 { panelCurve.append(CrashTrail.footprintMB()) }
        }
        print("STRESS panels opens=\(panelTimes.count) " + percentiles(panelTimes) + " curve=\(panelCurve.map { Int($0) }) " + CrashTrail.breakdown())

        HostTools.ask("heap", "typing-after-panels")
        XCTAssertEqual(opened, panelTimes.count, "每一次都要真的打開面板")

        // 三、反覆收起、打開，中間也打幾個字
        var openTimes: [Double] = [], openCurve: [Double] = []
        for i in 0..<60 {
            hide()
            pump(0.02)
            let t = now()
            show()
            openTimes.append((now() - t) * 1000)
            for c in "ㄋㄧˇㄏㄠˇ" { press(.zhuyin(c)) }
            pump(0.03)
            peak = max(peak, CrashTrail.footprintMB())
            if i % 10 == 9 { openCurve.append(CrashTrail.footprintMB()) }
        }
        print("STRESS reopen times=60 " + percentiles(openTimes) + " curve=\(openCurve.map { Int($0) }) peak=\(Int(peak)) " + CrashTrail.breakdown())
        hide()
        pump(1)
        print("STRESS end footprint=\(Int(CrashTrail.footprintMB())) " + CrashTrail.breakdown())
        // 前面暖機後就該穩住；一直漲就是有東西沒放掉
        if curve.count > 4 { XCTAssertLessThan(curve.last! - curve[2], 25, "打字時記憶體一直漲") }
        XCTAssertLessThan(panelCurve.last! - panelCurve[1], 25, "開關面板時記憶體一直漲")
        XCTAssertLessThan(openCurve.last! - openCurve[1], 20, "收起打開時記憶體一直漲")
    }

    /// 有「貼上」鍵、拼音的簡繁鍵、收合鍵同時出現時，最窄的手機也要放得下、按得到，候選字滑得動
    func testPasteKeyFitsNarrowPhones() throws {
        for width in [320.0, 375.0, 430.0] {
            let bar = TopBarView(style: KeyboardSettings.shared.style())
            bar.frame = CGRect(x: 0, y: 0, width: width, height: 44)
            bar.scriptTitle = "繁"
            bar.pasteKey = .always
            bar.show(.candidates(composition: "ni hao", items: (0..<30).map { "候選\($0)" }, trailing: .expand))
            let buttons = bar.subviews.filter { $0 is UIButton && !$0.isHidden }
            XCTAssertEqual(buttons.count, 3)
            for a in buttons {
                XCTAssertTrue(bar.bounds.contains(a.frame))
                XCTAssertTrue(bar.hitTest(CGPoint(x: a.frame.midX, y: a.frame.midY), with: nil) === a, "\(width) 按得到")
                for b in buttons where a !== b { XCTAssertFalse(a.frame.intersects(b.frame)) }
            }
            let scroll = try XCTUnwrap(bar.subviews.compactMap { $0 as? UIScrollView }.first { $0.frame.height > 20 })
            XCTAssertGreaterThan(scroll.frame.width, 150, "候選字至少看得到三個")
            XCTAssertGreaterThan(scroll.contentSize.width, scroll.frame.width, "滑得動")
        }
    }

    /// 每 2 毫秒看一次記憶體：短短一下的高峰也要抓到
    private final class Peak {
        private let lock = NSLock()
        private var top = 0.0, running = true
        init() {
            Thread.detachNewThread { [self] in
                while true {
                    lock.lock()
                    let go = running
                    top = max(top, CrashTrail.footprintMB())
                    lock.unlock()
                    if !go { return }
                    usleep(2000)
                }
            }
        }
        func stop() -> Double { lock.lock(); defer { lock.unlock() }; running = false; return top }
    }

    /// 當掉紀錄：同時留著 6 個畫面、158MB。8 個畫面並存＋大照片，快速打開又收起來，
    /// 分開量「字表塞回收起來的畫面」和「沒人要的照片還是被解開」，以前的作法和現在的作法各一次
    func testManyScreensWithBigPhotoOpenedAndClosedQuickly() throws {
        KeyboardViewController.allowsRestart = false
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        let settings = KeyboardSettings.shared
        let files = (0..<3).map { "bg-stress-\($0).jpg" }
        defer {
            KeyboardViewController.allowsRestart = true
            KeyboardViewController.testResources = nil
            for f in files { if let i = settings.photos.firstIndex(where: { $0.file == f }) { settings.removePhoto(at: i) } }
        }
        // 手機拍的那種大照片
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for (n, f) in files.enumerated() {
            try autoreleasepool {
                let data = UIGraphicsImageRenderer(size: CGSize(width: 3024, height: 4032), format: format).jpegData(withCompressionQuality: 0.8) { c in
                    for i in 0..<252 { UIColor(hue: CGFloat((i * 7 + n * 40) % 252) / 252, saturation: 0.6, brightness: 0.9, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: i * 16, width: 3024, height: 16)) }
                }
                try data.write(to: staging.appendingPathComponent(f))
            }
        }
        _ = try settings.restorePhotos(files.map { KeyboardSettings.BgPhoto(file: $0) }, index: 0, from: staging)
        XCTAssertTrue(settings.hasBackground)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        func appear(_ vc: KeyboardViewController, _ showing: Bool) {
            autoreleasepool {
                if showing { vc.loadViewIfNeeded(); vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320) }
                vc.beginAppearanceTransition(showing, animated: false)
                if showing { window.addSubview(vc.view) } else { vc.view.removeFromSuperview() }
                vc.endAppearanceTransition()
                if showing { vc.view.layoutIfNeeded() }
            }
        }
        // 先讓共用的字典載好，不算進去
        try autoreleasepool {
            let vc = KeyboardViewController()
            appear(vc, true)
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            XCTAssertTrue(vc.dictionaryReady)
            appear(vc, false)
        }
        pump(2)
        for round in 1...2 {
            KeyboardViewController.photoDecodes = (0, 0)
            let before = CrashTrail.footprintMB(), alive = KeyboardViewController.alive
            XCTAssertGreaterThan(before, 1)
            let peak = Peak()
            var screens: [KeyboardViewController] = []
            var seen: [Screen] = []
            for _ in 0..<8 {
                autoreleasepool {
                    let vc = KeyboardViewController()
                    screens.append(vc)
                    seen.append(Screen(vc: vc))
                    appear(vc, true)
                }
                pump(0.01)
                appear(screens[screens.count - 1], false)
            }
            for i in 0..<40 {   // 在這 8 個畫面之間很快地開開關關
                appear(screens[i % 8], true)
                pump(0.01)
                appear(screens[i % 8], false)
            }
            pump(4)
            let top = peak.stop(), after = CrashTrail.footprintMB()
            let (glide, photo) = autoreleasepool { (screens.filter { $0.holding.glide }.count, screens.filter { $0.holding.photo }.count) }
            print(String(format: "STRESS screens %d before=%.1f peak=%.1f after=%.1f holding_glide=%d holding_photo=%d photo_decodes=%d stale=%d ", round,
                         before, top, after, glide, photo, KeyboardViewController.photoDecodes.all, KeyboardViewController.photoDecodes.stale) + CrashTrail.breakdown())
            XCTAssertEqual(glide, 0, "收起來的畫面不能還拿著滑行字表")
            XCTAssertEqual(photo, 0, "收起來的畫面不能還拿著照片")
            autoreleasepool { screens.removeAll() }
            pump(2)
            XCTAssertEqual(KeyboardViewController.alive, alive, "沒有人用的畫面還活著")
            // 沒過的話再等最多 10 秒，看是晚放還是真的漏（只是記下來，標準還是上面的 2 秒）
            let released = now()
            while KeyboardViewController.alive > alive, now() - released < 10 { pump(0.1) }
            // 真的有漏：請外面的工具查是誰還抓著它
            for (i, s) in seen.enumerated() {
                if let address = s.address { HostTools.ask("leaks", "screen-\(round)-\(i)", address) }
            }
            print(String(format: "STRESS screens %d released=%.1f alive=%d waited=%.1fs", round, CrashTrail.footprintMB(), KeyboardViewController.alive - alive, now() - released))
        }
    }
}
