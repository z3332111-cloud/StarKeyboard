import UIKit
import XCTest

/// 快速找原因：剛打開鍵盤的前幾個鍵、第一次選字卡在哪裡；設定面板一直開關會不會漲。
/// 每一項都要在剛啟動的程式裡單獨跑才準，所以平常的全套測試會略過（打包時選 quick 才跑）
@MainActor
final class FirstKeysTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) } }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QUICK_DIAG"] == "1", "只在快速診斷時跑")
    }

    private static func isMark(_ s: String) -> Bool { s.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) } }
    private static func hasEmoji(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F } }

    func testNormal() throws { try firstKeys("原本", nil) }
    func testWithoutEmoji() throws { try firstKeys("不放表情", { !Self.hasEmoji($0) }) }
    func testOnlyWords() throws { try firstKeys("只放文字", { !Self.hasEmoji($0) && !Self.isMark($0) }) }

    /// 主執行緒超過 1 秒沒回來，就請 Mac 看它停在哪裡
    private final class Watch {
        private let lock = NSLock()
        private var since: Double?, stopped = false, asked = 0
        init(_ label: String) {
            Thread.detachNewThread { [self] in
                while true {
                    usleep(50_000)
                    lock.lock()
                    let late = since.map { WaitTrace.now() - $0 > 1000 + Double(asked) * 5000 } ?? false, done = stopped
                    if late { asked += 1 }
                    let n = asked
                    lock.unlock()
                    if done { return }
                    if late, n <= 3 { HostTools.askNow("sample", "stall-\(label)-\(n)") }
                }
            }
        }
        func begin() { lock.lock(); since = WaitTrace.now(); lock.unlock() }
        func end() { lock.lock(); since = nil; lock.unlock() }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }

    private func firstKeys(_ label: String, _ filter: ((String) -> Bool)?) throws {
        let roots = [Bundle.main.bundleURL, Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StarKeyboard.app"),
                     Bundle(for: Self.self).bundleURL.deletingLastPathComponent()]
        KeyboardViewController.testResources = try XCTUnwrap(roots.flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex"), $0.appendingPathComponent("StarKeyboardExtension.appex")] }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("zhuyin.sqlite").path) }, "要用正式字典")
        KeyboardViewController.allowsRestart = false
        TopBarView.testFilter = filter
        WaitTrace.on = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let watch = Watch(["原本": "normal", "不放表情": "noemoji", "只放文字": "words"][label] ?? "x")
        defer {
            watch.stop(); WaitTrace.on = false; window.isHidden = true; TopBarView.testFilter = nil
            KeyboardViewController.allowsRestart = true; KeyboardViewController.testResources = nil
        }
        let zero = WaitTrace.now()
        func at(_ t: Double) -> Int { Int(t - zero) }
        var peak = CrashTrail.footprintMB(), slowest = 0.0
        func timed(_ what: String, _ body: () -> Void) {
            _ = WaitTrace.takeParts()
            let from = WaitTrace.now()
            watch.begin()
            autoreleasepool(invoking: body)
            watch.end()
            let ms = WaitTrace.now() - from
            slowest = max(slowest, ms)
            peak = max(peak, CrashTrail.footprintMB())
            print("FIRST \(label) \(what) at=\(at(from)) took=\(Int(ms))ms " + WaitTrace.takeParts().prefix(10).map { "\($0.name) \(Int($0.ms))" }.joined(separator: "、"))
        }
        let vc = KeyboardViewController()
        timed("打開鍵盤") {
            vc.loadViewIfNeeded()
            vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
            vc.beginAppearanceTransition(true, animated: false)
            window.addSubview(vc.view)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
        }
        for _ in 0..<120 where !vc.dictionaryReady { pump(0.25) }
        XCTAssertTrue(vc.dictionaryReady)
        print("FIRST \(label) 字典好了 at=\(at(WaitTrace.now()))")
        for round in 1...2 {
            for (i, c) in "ㄨㄛㄇㄣㄑㄩ".enumerated() {
                timed("第\(round)輪第\(i + 1)鍵") { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
                pump(0.002)
            }
            let asked = WaitTrace.now()
            while !vc.candidatesAreCurrent, WaitTrace.now() - asked < 20_000 { pump(0.01) }
            print("FIRST \(label) 第\(round)輪等候選 \(Int(WaitTrace.now() - asked))ms")
            // 送出整句後，選字列會換成標點、聯想詞和表情：上次就是卡在這一下
            timed("第\(round)輪選字") { all(TopBarView.self, in: vc.view).first?.pressCandidate(0) }
            timed("第\(round)輪畫出來") { pump(0.3) }
        }
        for m in WaitTrace.takeMarks() { print("FIRST \(label) \(m.name) at=\(at(m.at))") }
        print("FIRST \(label) 最慢=\(Int(slowest))ms 記憶體最高=\(Int(peak))MB")
        autoreleasepool { vc.beginAppearanceTransition(false, animated: false); vc.view.removeFromSuperview(); vc.endAppearanceTransition() }
    }

    private struct Weak { weak var view: UIView? }

    /// 設定面板單獨開關 300 次：前 100 次漲的是不是第一次載入，之後還會不會漲
    func testSettingsPanelAlone() throws {
        KeyboardViewController.allowsRestart = false
        WaitTrace.on = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { KeyboardViewController.allowsRestart = true; window.isHidden = true }
        let vc = KeyboardViewController()
        autoreleasepool {
            vc.loadViewIfNeeded()
            vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
            vc.beginAppearanceTransition(true, animated: false)
            window.addSubview(vc.view)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
        }
        pump(1)
        // 滑桿在收起來的那幾段裡，要展開才有；每次都真的拉一下「選字列高度」再關掉
        let settings = KeyboardSettings.shared, oldHeight = settings.candidateBarHeight, oldOpen = SettingsPanelView.openSections
        SettingsPanelView.openSections = ["選字列"]
        defer { settings.candidateBarHeight = oldHeight; SettingsPanelView.openSections = oldOpen }
        func toggle() { autoreleasepool { all(TopBarView.self, in: vc.view).first?.onToolbar?(.settings); vc.view.layoutIfNeeded() } }
        var curve = [Int(CrashTrail.footprintMB())], held: [Weak] = [], sliders: [Weak] = [], left: [Int] = []
        for i in 1...300 {
            let before = autoreleasepool { Set(all(UIView.self, in: vc.view).map(ObjectIdentifier.init)) }
            toggle()
            XCTAssertTrue(vc.panelIsOpen)
            autoreleasepool {
                let found = all(UISlider.self, in: vc.view)
                sliders += found.map { Weak(view: $0) }
                for (n, s) in found.enumerated() { s.value = s.minimumValue + (s.maximumValue - s.minimumValue) * Float((i + n) % 5) / 4; s.sendActions(for: .valueChanged) }
            }
            if i % 20 == 0 { autoreleasepool { held += all(UIView.self, in: vc.view).filter { !before.contains(ObjectIdentifier($0)) }.map { Weak(view: $0) } } }
            pump(0.02)
            toggle()
            pump(0.01)
            if i % 10 == 0 { curve.append(Int(CrashTrail.footprintMB())) }
            if i == 10 || i == 100 { left.append(sliders.filter { $0.view != nil }.count) }
            if i == 10 || i == 100 { HostTools.ask("vmmap", "settings-\(i)"); HostTools.ask("heap", "settings-heap-\(i)") }
        }
        pump(1)
        HostTools.ask("vmmap", "settings-300"); HostTools.ask("heap", "settings-heap-300")
        left.append(sliders.filter { $0.view != nil }.count)
        XCTAssertGreaterThanOrEqual(sliders.count, 300, "沒有看到滑桿，等於沒測到")
        XCTAssertEqual(left.last, 0, "關掉的設定面板還留著滑桿")
        let alive = held.filter { $0.view != nil }.count
        print("FIRST 設定面板 每10次=\(curve) 看過的畫面=\(held.count) 還留著=\(alive) 滑桿看過=\(sliders.count) 第10、100、300次還留著=\(left) " + CrashTrail.breakdown())
    }
}
