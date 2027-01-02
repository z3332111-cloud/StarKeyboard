import UIKit
import XCTest

/// 極限測試：完整鍵盤（正式字典）連續快速打字、狂切面板、反覆收起打開，量每個按鍵卡多久、記憶體有沒有一直漲。
/// 模擬器不會像手機一樣因為記憶體超過上限被關掉，所以這裡抓的是「一直增加」和「當掉」。
@MainActor
final class KeyboardStressTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { (v as? T).map { [$0] } ?? [] + v.subviews.flatMap { all(type, in: $0) } }
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func dictionary() -> String? {
        let roots = [Bundle.main.bundleURL, Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StarKeyboard.app"),
                     Bundle(for: Self.self).bundleURL.deletingLastPathComponent()]
        return roots.flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex/zhuyin.sqlite"), $0.appendingPathComponent("StarKeyboardExtension.appex/zhuyin.sqlite")] }
            .first { FileManager.default.fileExists(atPath: $0.path) }?.path
    }

    private func percentiles(_ times: [Double]) -> String {
        let s = times.sorted()
        func p(_ q: Double) -> Double { s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * q))] }
        return String(format: "p50=%.1f p95=%.1f p99=%.1f max=%.1fms", p(0.5), p(0.95), p(0.99), s.last ?? 0)
    }

    func testTypingPanelsAndReopeningForALongTime() throws {
        KeyboardViewController.allowsRestart = false
        KeyboardViewController.testDictionary = dictionary()
        defer { KeyboardViewController.allowsRestart = true }
        XCTAssertNotNil(KeyboardViewController.testDictionary, "要用正式字典測才準")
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
        pump(4)   // 等字典載好
        var seed: UInt64 = 20270102
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        func press(_ action: KeyAction) { autoreleasepool { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: action)) } }
        let words = ["ㄋㄧˇㄏㄠˇ", "ㄨㄛㄇㄣㄑㄩㄔㄈㄢ", "ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧㄏㄣㄏㄠ", "ㄗㄞˋㄌㄨˋㄕㄤˋ", "ㄅㄨㄧㄠㄊㄞㄨㄢㄕㄨㄟ", "ㄒㄧㄝˋㄒㄧㄝˋㄋㄧˇ", "ㄉㄢˋㄍㄠ", "ㄇㄍㄒ", "ㄎㄜˇㄧˇㄇㄚ˙"]

        // 一、連續打字。每個鍵之間只讓出一點點時間，比真人快很多
        let start = CrashTrail.footprintMB()
        var peak = start, curve: [Double] = [start], times: [Double] = []
        var keys = 0, shown = 0
        let began = now()
        while keys < 20000, now() - began < 150 {
            for c in words[next(words.count)] {
                let t = now()
                press(.zhuyin(c))
                times.append((now() - t) * 1000)
                keys += 1
                pump(0.002)
            }
            let t = now()
            switch next(8) {
            case 0, 1, 2:
                let bar = all(TopBarView.self, in: vc.view).first
                pump(0.02)
                shown += 1
                bar?.onCandidate?(0)
            case 3: press(.returnKey)
            case 4: for _ in 0..<6 { press(.backspace); keys += 1 }
            case 5: press(.space)
            case 6: press(.text("，"))
            default: break   // 接著打，組字區越來越長
            }
            times.append((now() - t) * 1000)
            keys += 1
            if keys / 2000 >= curve.count { curve.append(CrashTrail.footprintMB()) }
            peak = max(peak, CrashTrail.footprintMB())
        }
        pump(1)
        let typed = CrashTrail.footprintMB()
        print("STRESS typing keys=\(keys) picks=\(shown) seconds=\(Int(now() - began)) main " + percentiles(times))
        print("STRESS typing memory start=\(Int(start)) peak=\(Int(peak)) end=\(Int(typed)) curve=\(curve.map { Int($0) }) " + CrashTrail.breakdown())
        XCTAssertGreaterThan(keys, 2000)
        press(.returnKey)

        // 二、狂切面板（表情、貼圖、顏文字、符號、剪貼簿、設定…）
        let panels: [ToolbarItem] = [.emoji, .kaomoji, .symbols, .stickers, .fancy, .clipboard, .settings]
        var panelTimes: [Double] = [], panelCurve: [Double] = []
        for round in 0..<12 {
            for item in panels {
                let t = now()
                autoreleasepool { all(TopBarView.self, in: vc.view).first?.onToolbar?(item) }
                vc.view.layoutIfNeeded()
                panelTimes.append((now() - t) * 1000)
                pump(0.05)
                peak = max(peak, CrashTrail.footprintMB())
                autoreleasepool { all(TopBarView.self, in: vc.view).first?.onToolbar?(item) }   // 再按一次關掉
                pump(0.02)
            }
            if round % 2 == 1 { panelCurve.append(CrashTrail.footprintMB()) }
        }
        print("STRESS panels opens=\(panelTimes.count) " + percentiles(panelTimes) + " curve=\(panelCurve.map { Int($0) }) " + CrashTrail.breakdown())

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
}
