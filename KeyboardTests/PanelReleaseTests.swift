import UIKit
import XCTest

/// 面板關掉之後要真的消失。以前設定面板裡的按鈕互相抓著，每開一次就多佔一份記憶體，關掉也還不回來。
@MainActor
final class PanelReleaseTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func allViews(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(allViews) }
    private struct Weak { weak var view: UIView? }
    private static let panels: [ToolbarItem] = [.settings, .emoji, .kaomoji, .symbols, .stickers, .clipboard]

    /// 放一張背景照片：設定面板才會有照片縮圖那一排
    private func withPhoto(_ body: @MainActor () throws -> Void) throws {
        let settings = KeyboardSettings.shared, file = "bg-panel-test.jpg"
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400)).image { c in UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 400)) }
        try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: staging.appendingPathComponent(file))
        _ = try settings.restorePhotos([KeyboardSettings.BgPhoto(file: file)], index: 0, from: staging)
        defer { if let i = settings.photos.firstIndex(where: { $0.file == file }) { settings.removePhoto(at: i) } }
        try body()
    }

    private func withKeyboard(_ given: KeyboardViewController? = nil, _ body: @MainActor (KeyboardViewController) throws -> Void) throws {
        KeyboardViewController.allowsRestart = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { KeyboardViewController.allowsRestart = true; window.isHidden = true }
        let vc = given ?? KeyboardViewController()
        // 真的鍵盤每處理完一個動作就清一次；測試不清的話，收掉的畫面會留到整個測試結束
        autoreleasepool {
            vc.loadViewIfNeeded()
            vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
            vc.beginAppearanceTransition(true, animated: false)
            window.addSubview(vc.view)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
        }
        pump(0.5)
        try body(vc)
        autoreleasepool {
            vc.beginAppearanceTransition(false, animated: false)
            vc.view.removeFromSuperview()
            vc.endAppearanceTransition()
        }
    }

    private func toggle(_ item: ToolbarItem, _ vc: KeyboardViewController) {
        autoreleasepool {
            allViews(vc.view).compactMap { $0 as? TopBarView }.first?.onToolbar?(item)
            vc.view.layoutIfNeeded()
        }
    }

    func testClosedPanelsAreReallyReleased() throws {
        try withPhoto { try withKeyboard { vc in
            for item in Self.panels {
                var held: [Weak] = []
                toggle(item, vc)
                XCTAssertTrue(vc.panelIsOpen, item.rawValue)
                pump(0.3)
                autoreleasepool {
                    let panel = vc.openPanelView
                    held = panel.map { allViews($0).map { Weak(view: $0) } } ?? []
                }
                let controls = autoreleasepool { held.filter { $0.view is UIControl }.count }
                toggle(item, vc)
                pump(0.6)
                let left = autoreleasepool { held.compactMap { $0.view }.map { String(describing: type(of: $0)) } }
                print("PANEL release \(item.rawValue) views=\(held.count) controls=\(controls) left=\(left.count)")
                XCTAssertGreaterThan(held.count, 5)
                XCTAssertFalse(vc.panelIsOpen)
                XCTAssertEqual(left.count, 0, "\(item.rawValue) 關掉後還留著：\(Set(left))")
            }
        } }
    }

    /// 設定裡點選項、換照片、重建畫面之後也要放得掉
    func testSettingsPanelIsReleasedAfterUse() throws {
        try withPhoto {
            weak var gone: SettingsPanelView?
            autoreleasepool {
                let settings = KeyboardSettings.shared
                let panel = SettingsPanelView(settings: settings, hasFullAccess: true, style: settings.style(),
                                              shortcuts: ShortcutStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
                gone = panel
                panel.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
                panel.layoutIfNeeded()
                let height = settings.candidateBarHeight, color = settings.candidateColor, text = settings.candidateTextColor, key = settings.keyTextColor
                // 每一段平常是收起來的：先全部展開
                @MainActor func header(_ state: String) -> UIButton? { allViews(panel).compactMap { $0 as? UIButton }.first { $0.accessibilityValue == state } }
                for _ in 0..<40 { guard let b = header("已收起") else { break }; b.sendActions(for: .touchUpInside) }
                XCTAssertNil(header("已收起"))
                panel.layoutIfNeeded()
                let sliders = allViews(panel).compactMap { $0 as? UISlider }
                XCTAssertGreaterThan(sliders.count, 6)
                // 調色盤的滑桿：預覽和漸層要照樣跟著變
                for s in sliders { s.sendActions(for: .valueChanged) }
                settings.candidateBarHeight = height
                settings.candidateColor = color
                settings.candidateTextColor = text
                settings.keyTextColor = key
                let photos = allViews(panel).compactMap { $0 as? UIButton }.filter { $0.tag == 71 }
                XCTAssertEqual(photos.count, settings.photos.count)
                photos.last?.sendActions(for: .touchUpInside)
                XCTAssertEqual(photos.last?.layer.borderWidth, 3)
                // 展開了哪幾段會記著：收回去，不影響別的測試
                for _ in 0..<40 { guard let b = header("已展開") else { break }; b.sendActions(for: .touchUpInside) }
            }
            pump(0.5)
            XCTAssertNil(gone)
        }
    }

    func testEachPanelOpenedManyTimesDoesNotGrow() throws {
        try withPhoto { try withKeyboard { vc in
            for item in Self.panels {
                for _ in 0..<3 { toggle(item, vc); pump(0.02); toggle(item, vc) }   // 先暖機：第一次會載圖和字
                pump(0.5)
                let start = CrashTrail.footprintMB()
                XCTAssertGreaterThan(start, 1)
                var at20 = 0.0, peak = start, times: [Double] = [], curve: [Double] = []
                let suspect = item == .kaomoji || item == .symbols
                if suspect { HostTools.ask("vmmap", "\(item.rawValue)-before") }
                // 系統自己的畫面暫存會分幾次各多 13MB 左右，之後就平了（前面的測試先跑過的話一開始就是平的）。
                // 真的漏的話會一直漲：至少開關 100 次，最近 40 次還在漲就再多試，到 200 次都沒平就是漏
                var growing: Double { curve.count < 5 ? .infinity : curve[curve.count - 1] - curve[curve.count - 5] }
                for i in 1...200 {
                    if i > 100, (i - 1) % 10 == 0, growing < 4 { break }
                    let t = ProcessInfo.processInfo.systemUptime
                    toggle(item, vc)
                    times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                    pump(0.02)
                    peak = max(peak, CrashTrail.footprintMB())
                    toggle(item, vc)
                    pump(0.01)
                    if i == 20 { at20 = CrashTrail.footprintMB() }
                    if i % 10 == 0 { curve.append(CrashTrail.footprintMB()) }
                }
                pump(0.5)
                let end = CrashTrail.footprintMB(), sorted = times.sorted()
                print(String(format: "PANEL memory %@ start=%.1f after20=%.1f end=%.1f peak=%.1f open_p50=%.0fms p95=%.0fms ", item.rawValue, start, at20, end, peak, sorted[sorted.count / 2], sorted[sorted.count * 95 / 100]) + CrashTrail.breakdown())
                print("PANEL curve \(item.rawValue) \(curve.map { Int($0) })")
                if suspect { HostTools.ask("vmmap", "\(item.rawValue)-after") }
                XCTAssertLessThan(growing, 4, "\(item.rawValue) 開關 \(times.count) 次還在漲")
            }
        } }
    }

    // MARK: - 晏澈 09:25 複查

    /// 打包好的鍵盤（正式字典在裡面）
    private func resources() -> URL? {
        let here = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        return [Bundle.main.bundleURL, here.appendingPathComponent("StarKeyboard.app"), here]
            .flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex"), $0.appendingPathComponent("StarKeyboardExtension.appex")] }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("zhuyin.sqlite").path) }
    }

    /// 剛打了新的鍵、畫面上還是上一拍的候選，馬上點下去：不能把舊的字套到新的注音上
    func testTappingAnOldCandidateRightAfterAKeyDoesNotSendIt() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        try withKeyboard { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            XCTAssertTrue(vc.dictionaryReady)
            @MainActor func press(_ keys: String) {
                for c in keys { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
            }
            @MainActor func waitForCandidates() { for _ in 0..<100 where vc.shownCandidates.count < 3 { pump(0.05) } }
            let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first)
            press("ㄋㄧ")
            waitForCandidates()
            XCTAssertGreaterThan(vc.shownCandidates.count, 2)
            press("ㄠ")                       // 不等新的候選
            let typed = vc.typedReadings
            bar.pressCandidate(0)
            XCTAssertEqual(vc.typedReadings, typed, "打好的注音不能被舊的候選吃掉")
            pump(1.5)                          // 背景查好、換成新的候選
            bar.pressCandidate(0)
            XCTAssertTrue(vc.typedReadings.isEmpty, "新的候選可以選")
        }
    }

    /// 字典一時打不開：打的字留著，過一下自己再試，載好就送得出去（以前失敗一次，這個畫面就一直沒有字典）
    func testDictionaryIsTriedAgainAfterAFailure() throws {
        KeyboardViewController.forgetSharedEnginesForTest()
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        KeyboardViewController.testResources = empty
        KeyboardViewController.dictionaryRetry = 0.3
        defer { KeyboardViewController.testResources = nil; KeyboardViewController.dictionaryRetry = 3; try? FileManager.default.removeItem(at: empty) }
        let keyboard = HostedKeyboard()
        try withKeyboard(keyboard) { vc in
            let grid = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first)
            for c in "ㄋㄧˇㄏㄠˇ" { grid.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
            pump(1)
            XCTAssertFalse(vc.dictionaryReady)
            grid.onKey?(KeySpec(face: .text(""), action: .returnKey))
            XCTAssertEqual(keyboard.host.text, ""); XCTAssertEqual(vc.typedReadings.count, 2)
            KeyboardViewController.testResources = try XCTUnwrap(resources())
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            XCTAssertTrue(vc.dictionaryReady)
            for _ in 0..<100 where !vc.candidatesAreCurrent || vc.shownCandidates.isEmpty { pump(0.05) }
            grid.onKey?(KeySpec(face: .text(""), action: .returnKey))
            XCTAssertEqual(keyboard.host.text, "你好"); XCTAssertEqual(vc.typedReadings, [])
        }
    }

    /// 剛打完字馬上按標點：送出去的要是照新的注音選的字
    func testPunctuationRightAfterAKeySendsWhatWasTyped() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        let keyboard = HostedKeyboard()
        try withKeyboard(keyboard) { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            @MainActor func press(_ a: KeyAction) { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: a)) }
            press(.zhuyin("ㄋ")); press(.zhuyin("ㄧ"))
            for _ in 0..<100 where !vc.candidatesAreCurrent { pump(0.05) }
            let old = try XCTUnwrap(vc.shownCandidates.first)
            press(.zhuyin("ㄠ"))
            press(.text("，"))
            XCTAssertTrue(keyboard.host.text.hasSuffix("，"), keyboard.host.text)
            XCTAssertEqual(keyboard.host.text.count, 2)
            XCTAssertFalse(keyboard.host.text.hasPrefix(old), "送出了上一拍的「\(old)」")
        }
    }

    /// 「貼上」鍵：游標滑到剛打的符號外面，要確認移回裡面了才貼；確認不了就不貼
    func testPasteGoesInsideTheMarksOnlyWhenConfirmed() throws {
        let board = UIPasteboard.general, saved = board.string
        defer { board.string = saved }
        board.string = "內容"
        for (lag, refuses, want) in [(0.0, false, "他說「內容」"), (0.08, false, "他說「內容」"), (0.0, true, "他說「」")] {
            let keyboard = HostedKeyboard()
            try withKeyboard(keyboard) { vc in
                let host = keyboard.host
                host.place("他說", cursor: 2)
                allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .text("「」")))
                XCTAssertEqual(host.text, "他說「」")
                host.place("他說「」", cursor: 4)      // 手指點到符號外面
                host.lag = lag
                host.refusesToMove = refuses
                allViews(vc.view).compactMap { $0 as? TopBarView }.first?.onPaste?()
                pump(0.6)
                XCTAssertEqual(host.text, want, "lag=\(lag) refuses=\(refuses)")
                if refuses {   // 再按一次：照游標的位置貼
                    allViews(vc.view).compactMap { $0 as? TopBarView }.first?.onPaste?()
                    pump(0.3)
                    XCTAssertEqual(host.text, "他說「」內容")
                }
            }
        }
    }

    /// 「貼上」還在確認位置的時候：連按兩下只貼一次、只移一次游標；換輸入框或按別的鍵就不貼，晚到的也不能亂動
    func testPasteWhileStillConfirming() throws {
        let board = UIPasteboard.general, saved = board.string
        defer { board.string = saved }
        board.string = "內容"
        @MainActor func run(_ act: @MainActor (KeyboardViewController, FakeTextHost, @MainActor () -> Void) -> Void, _ want: String, _ what: String) throws {
            let keyboard = HostedKeyboard()
            try withKeyboard(keyboard) { vc in
                let host = keyboard.host
                host.place("他說", cursor: 2)
                allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .text("「」")))
                host.place("他說「」", cursor: 4)
                host.lag = 0.1
                @MainActor func paste() { allViews(vc.view).compactMap { $0 as? TopBarView }.first?.onPaste?() }
                paste()
                pump(0.04)
                act(vc, host, paste)
                pump(0.6)
                XCTAssertEqual(host.text, want, what)
            }
        }
        try run({ _, _, paste in paste(); paste() }, "他說「內容」", "連按")
        try run({ _, host, _ in host.documentIdentifier = UUID(); host.place("別的輸入框", cursor: 5) }, "別的輸入框", "換輸入框")
        try run({ vc, _, _ in
            allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .text("，")))
        }, "他說「，」", "按了別的鍵")
        // 取消後游標其實已經在裡面、只是系統還沒說：馬上再按一次，不能又往回移一格（會變成「他說內容「」」）
        try run({ vc, host, paste in
            let here = host.documentIdentifier
            host.documentIdentifier = UUID(); vc.textDidChange(nil)
            host.documentIdentifier = here; vc.textDidChange(nil)
            paste()
        }, "他說「內容」", "切走再切回來馬上重按")
        try run({ vc, _, _ in vc.viewWillDisappear(false) }, "他說「」", "開始收起來")
        try run({ vc, host, _ in host.documentIdentifier = UUID(); vc.textDidChange(nil) }, "他說「」", "系統說換了輸入框")
        try run({ _, host, _ in host.hidesIdentifier = true }, "他說「」", "中途不知道是哪個輸入框")
    }

    /// 在一個輸入框選「國」、剩下的還沒選就切走：剩下的不能跑進新的那一欄，也不能學成「國家」。
    /// 同一欄但前面的字被清掉：照送，一樣不能學成「國家」
    func testWordsAreNotJoinedAcrossTextFields() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil; KeyboardViewController.forgetParked() }
        // 換輸入框；不知道是哪個輸入框；同一個輸入框但前面的字被清掉
        for (how, press) in [("點候選", nil), ("標點", KeyAction.text("，")), ("編號不明", nil), ("不給編號、最後一個字一樣", nil), ("清掉文字", nil)] as [(String, KeyAction?)] {
            KeyboardViewController.forgetParked()
            let keyboard = HostedKeyboard()
            try withKeyboard(keyboard) { vc in
                for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
                @MainActor func wait() { for _ in 0..<100 where !vc.candidatesAreCurrent { pump(0.05) } }
                keyboard.host.hidesIdentifier = how.hasPrefix("不給編號")
                for c in "ㄍㄨㄛˊㄐㄧㄚ" { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
                wait()
                let word = ["ㄍㄨㄛˊ", "ㄐㄧㄚ"]
                XCTAssertEqual(vc.typedReadings.count, 2)
                XCTAssertFalse(vc.hasLearned(word, "國家"))
                let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first)
                bar.pressCandidate(try XCTUnwrap(vc.shownCandidates.firstIndex(of: "國")))
                XCTAssertEqual(keyboard.host.text, "國")
                vc.textDidChange(nil)
                XCTAssertEqual(vc.typedReadings.count, 1, "自己送的字不是換欄，剩下的要還在：\(how)")
                switch how {
                case "不給編號、最後一個字一樣": keyboard.host.place("我愛國", cursor: 3)
                case "編號不明": keyboard.host.hidesIdentifier = true
                case "清掉文字": keyboard.host.place("", cursor: 0)
                default: keyboard.host.documentIdentifier = UUID(); keyboard.host.place("", cursor: 0)
                }
                vc.textDidChange(nil)
                if how != "清掉文字" {
                    XCTAssertEqual(vc.typedReadings, [], how)
                    XCTAssertEqual(KeyboardViewController.parkedCount, 1, how)
                    if let press { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: press)) }
                    XCTAssertFalse(keyboard.host.text.contains("家"), how + keyboard.host.text)
                    XCTAssertFalse(vc.hasLearned(word, "國家"), how)
                    return
                }
                wait()
                if let press = press {
                    allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: press))
                } else {
                    bar.pressCandidate(try XCTUnwrap(vc.shownCandidates.firstIndex(of: "家")))
                }
                XCTAssertTrue(keyboard.host.text.contains("家"), how + keyboard.host.text)
                XCTAssertFalse(vc.hasLearned(word, "國家"), how)
            }
        }
    }

    /// 拼音打到滿 60 個字母會先送前面：最後一個字母讓音變了（ma→man）也要照新的送，全部加起來一個字都不能少
    func testSixtyPinyinLetters() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        for (word, last) in [("hao", "mantou"), ("zhongguo", "manman"), ("ni", "xianzai")] {
            let keyboard = HostedKeyboard()
            try withKeyboard(keyboard) { vc in
                for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
                @MainActor func press(_ a: KeyAction) { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: a)) }
                let typed = String(repeating: word, count: 57 / word.count) + last + String(repeating: word, count: 30 / word.count) + last
                for c in typed { press(.pinyin(c)); XCTAssertLessThan(vc.typedLetters.count, 60) }
                XCTAssertFalse(keyboard.host.text.isEmpty)
                press(.text("，"))
                XCTAssertEqual(vc.typedLetters, "")
                let syllables = (57 / word.count + 30 / word.count) * (word == "zhongguo" ? 2 : 1) + 4
                XCTAssertEqual(keyboard.host.text.count, syllables + 1, "\(typed) → \(keyboard.host.text)")
                XCTAssertFalse(keyboard.host.text.dropLast().contains { $0.isASCII }, keyboard.host.text)
            }
        }
    }

    /// 引擎還在查很久的字時收起鍵盤、或系統說記憶體不夠：主畫面不能停下來等它
    func testHidingDoesNotWaitForTheEngine() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        try withKeyboard(HostedKeyboard()) { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            vc.keepEngineBusy(2)
            pump(0.1)
            for (what, work) in [("記憶體警告", { vc.didReceiveMemoryWarning() }), ("收起來", { vc.viewWillDisappear(false); vc.viewDidDisappear(false) })] as [(String, () -> Void)] {
                let t = CACurrentMediaTime()
                work()
                XCTAssertLessThan(CACurrentMediaTime() - t, 0.5, what)
            }
            pump(2.5)
        }
    }

    /// 舊畫面取消貼上時，不能清掉新畫面剛打的那組符號
    func testCancellingInOneScreenKeepsTheOtherScreensPair() throws {
        let board = UIPasteboard.general, saved = board.string
        defer { board.string = saved }
        board.string = "內容"
        let old = HostedKeyboard(), new = HostedKeyboard()
        func grid(_ k: HostedKeyboard) -> KeyboardGridView? { allViews(k.view).compactMap { $0 as? KeyboardGridView }.first }
        func paste(_ k: HostedKeyboard) { allViews(k.view).compactMap { $0 as? TopBarView }.first?.onPaste?() }
        let pair = KeySpec(face: .text(""), action: .text("「」"))
        try withKeyboard(new) { _ in
            try withKeyboard(old) { _ in
                grid(old)?.onKey?(pair)
                old.host.place("「」", cursor: 2)
                old.host.lag = 0.5
                paste(old)                     // 舊畫面還在確認位置
                grid(new)?.onKey?(pair)        // 新畫面打了一組
                old.viewWillDisappear(false)   // 舊畫面才收起來
                new.host.place("「」", cursor: 2)
                paste(new)
                pump(0.4)
                XCTAssertEqual(new.host.text, "「內容」")
                XCTAssertEqual(old.host.text, "「」", "舊的那次不能再貼")
            }
        }
    }

    /// 輸入框編號是空值（系統沒有接著輸入框）：不能閃退，當成「不知道」，照游標的位置貼
    func testUnknownDocumentIsHandled() throws {
        final class Empty: NSObject { @objc var documentIdentifier: NSUUID? }
        final class Nothing: NSObject {}
        XCTAssertNil(KeyboardViewController.documentID(of: Empty()))
        XCTAssertNil(KeyboardViewController.documentID(of: Nothing()))
        let host = FakeTextHost()
        XCTAssertEqual(KeyboardViewController.documentID(of: host), host.documentIdentifier)
        let board = UIPasteboard.general, saved = board.string
        defer { board.string = saved }
        board.string = "內容"
        let keyboard = HostedKeyboard()
        try withKeyboard(keyboard) { vc in
            let host = keyboard.host
            host.hidesIdentifier = true
            allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .text("「」")))
            XCTAssertEqual(host.text, "「」")
            host.place("「」", cursor: 2)
            vc.textDidChange(nil)
            allViews(vc.view).compactMap { $0 as? TopBarView }.first?.onPaste?()
            pump(0.4)
            XCTAssertEqual(host.text, "「」內容")
        }
    }

    /// 注音打到一半，App 自己插了字：選字要照新的前文重查
    func testHostTextChangeRefreshesCandidates() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        let keyboard = HostedKeyboard()
        try withKeyboard(keyboard) { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            for c in "ㄅㄚ" { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
            for _ in 0..<100 where !vc.candidatesAreCurrent { pump(0.05) }
            XCTAssertTrue(vc.candidatesMatchText)
            keyboard.host.place("快走", cursor: 2)
            XCTAssertFalse(vc.candidatesMatchText)
            vc.textDidChange(nil)
            for _ in 0..<100 where !vc.candidatesMatchText { pump(0.05) }
            XCTAssertTrue(vc.candidatesMatchText)
            keyboard.host.documentIdentifier = UUID()
            vc.textDidChange(nil)      // 換輸入框也不能出錯
            pump(0.3)
            XCTAssertEqual(vc.typedReadings, [], "沒送出的不跟過去")
        }
    }

    /// 手指按下去之後候選換了：放開時不能送出另一個字
    func testCandidateThatChangedUnderTheFingerIsNotSent() throws {
        let bar = TopBarView(style: KeyboardSettings.shared.style())
        bar.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        var sent: [AnyHashable?] = [], shown = ["你", "尼"]
        bar.onCandidateDown = { shown[$0] }
        bar.onCandidate = { sent.append($1) }
        bar.show(.candidates(composition: "ㄋㄧ", items: shown, trailing: .expand))
        let first = try XCTUnwrap(allViews(bar).compactMap { $0 as? UIButton }.first { $0.title(for: .normal) == "你" })
        first.sendActions(for: .touchDown)
        shown = ["鳥", "尿"]
        bar.show(.candidates(composition: "ㄋㄧㄠ", items: shown, trailing: .expand))
        first.sendActions(for: .touchUpInside)
        XCTAssertEqual(sent, ["你"], "交給鍵盤的是按下去那一刻的，不是放開時的")
        first.sendActions(for: .touchDown)
        first.sendActions(for: .touchUpInside)
        XCTAssertEqual(sent, ["你", "鳥"])
    }

    /// 打好注音、等候選查好
    private func typeAndWait(_ vc: KeyboardViewController, _ keys: String) {
        for c in keys { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
        for _ in 0..<100 where !vc.candidatesAreCurrent || vc.shownCandidates.isEmpty { pump(0.05) }
    }

    /// A 有沒送出的字 → 到 B 打一樣的字 → 按住 B 的候選（或按空白、換行、標點）→ 已經切回 A、系統還沒說 → 放開。
    /// 這一下不能送到任何一欄，也不能學；下一下才送 A 的
    func testAPressThatCrossesFieldsSendsNothing() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil; KeyboardViewController.forgetParked() }
        for (how, key, want) in [("點候選", nil, "你好"), ("空白", .space, "你好"), ("換行", .returnKey, "你好"), ("標點", .text("，"), "你好，")] as [(String, KeyAction?, String)] {
            KeyboardViewController.forgetParked()
            let keyboard = HostedKeyboard()
            try withKeyboard(keyboard) { vc in
                for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
                let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first), host = keyboard.host
                let word = ["ㄋㄧˇ", "ㄏㄠˇ"], learned = vc.hasLearned(word, "你好")
                let a = host.documentIdentifier
                typeAndWait(vc, "ㄋㄧˇㄏㄠˇ")
                host.documentIdentifier = UUID(); vc.textDidChange(nil)
                XCTAssertEqual(vc.typedReadings, [], how)
                typeAndWait(vc, "ㄋㄧˇㄏㄠˇ")
                XCTAssertEqual(vc.shownCandidates.first, "你好")
                @MainActor func act(_ whileDown: () -> Void = {}) {
                    guard let key else { bar.pressCandidate(0, whileDown: whileDown); return }
                    whileDown()
                    allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: key))
                }
                act { host.documentIdentifier = a }
                XCTAssertEqual(host.text, "", how)
                XCTAssertEqual(vc.typedReadings.count, 2, "A 的要完整放回來：" + how)
                XCTAssertEqual(KeyboardViewController.parkedCount, 1, "B 的收著：" + how)
                XCTAssertEqual(vc.hasLearned(word, "你好"), learned, how)
                for _ in 0..<100 where !vc.candidatesAreCurrent || vc.shownCandidates.isEmpty { pump(0.05) }
                act()
                XCTAssertEqual(host.text, want, how)
                XCTAssertEqual(vc.typedReadings, [], how)
            }
        }
    }

    /// 同一欄：按住時候選換了順序、又多一個字一樣但用掉兩個音的，放開時要送原本看到的那一個
    func testSameWordWithADifferentLengthIsNotMixedUp() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil }
        let keyboard = HostedKeyboard()
        try withKeyboard(keyboard) { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first)
            typeAndWait(vc, "ㄋㄧˇㄏㄠˇ")
            vc.showCandidatesForTest([("你", 1), ("你好", 2)])
            bar.pressCandidate(0) { vc.showCandidatesForTest([("你", 2), ("你", 1)]) }
            XCTAssertEqual(keyboard.host.text, "你")
            XCTAssertEqual(vc.typedReadings, ["ㄏㄠˇ"], "只用掉一個音")
            // 已經不在了：什麼都不送
            vc.showCandidatesForTest([("好", 1)])
            bar.pressCandidate(0) { vc.showCandidatesForTest([("號", 1)]) }
            XCTAssertEqual(keyboard.host.text, "你"); XCTAssertEqual(vc.typedReadings, ["ㄏㄠˇ"])
        }
    }

    /// App 每次都給不一樣的編號：選掉前面一個字，剩下的要留著（系統說的「有變」是自己剛送的字）；
    /// 別的改變就不確定是不是同一欄，不帶過去
    func testUnknownFieldKeepsTheRestOnlyAfterItsOwnText() throws {
        KeyboardViewController.testResources = try XCTUnwrap(resources())
        defer { KeyboardViewController.testResources = nil; KeyboardViewController.forgetParked() }
        let keyboard = HostedKeyboard()
        keyboard.host.changesIdentifier = true
        try withKeyboard(keyboard) { vc in
            for _ in 0..<60 where !vc.dictionaryReady { pump(0.5) }
            let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first)
            typeAndWait(vc, "ㄋㄧˇㄏㄠˇ")
            bar.pressCandidate(try XCTUnwrap(vc.shownCandidates.firstIndex(of: "你")))
            vc.textDidChange(nil)
            XCTAssertEqual(keyboard.host.text, "你"); XCTAssertEqual(vc.typedReadings, ["ㄏㄠˇ"])
            keyboard.host.place("別的內容", cursor: 4); vc.textDidChange(nil)
            XCTAssertEqual(vc.typedReadings, [])
            vc.textDidChange(nil)
            XCTAssertEqual(vc.typedReadings, [], "不確定就不放回來"); XCTAssertEqual(keyboard.host.text, "別的內容")
        }
    }

    /// 按著刪除時面板不見了（關掉、切走 App）：要停，不能繼續刪
    func testHoldingDeleteStopsWhenTheBarGoesAway() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        window.isHidden = false
        defer { window.isHidden = true }
        let bar = PanelBottomBar(style: KeyboardSettings.shared.style())
        bar.frame = CGRect(x: 0, y: 0, width: 390, height: 40)
        window.addSubview(bar)
        var deletes = 0
        bar.onBackspace = { deletes += 1 }
        let key = try XCTUnwrap(bar.subviews.compactMap { $0 as? UIButton }.first { $0.image(for: .normal) != nil })
        key.sendActions(for: .touchDown)
        pump(0.8)
        XCTAssertGreaterThan(deletes, 1)
        bar.removeFromSuperview()
        let n = deletes
        XCTAssertFalse(bar.isDeleting)
        pump(0.4)
        XCTAssertEqual(deletes, n)
    }

    /// 第 n 張貼圖的顏色（每張都不一樣，顯示錯圖就看得出來）
    private func stickerColor(_ n: Int) -> [Int] { [(n % 8) * 32 + 16, (n / 8 % 8) * 32 + 16, (n / 64 % 8) * 32 + 16] }
    private func stickerPNG(_ n: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format).pngData { c in
            let rgb = stickerColor(n).map { CGFloat($0) / 255 }
            UIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }
    }
    private func middleColor(_ image: UIImage) -> [Int] {
        var px = [UInt8](repeating: 0, count: 4)
        guard let cg = image.cgImage, let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.draw(cg, in: CGRect(x: -cg.width / 2, y: -cg.height / 2, width: cg.width, height: cg.height))
        return px.prefix(3).map(Int.init)
    }

    /// 500 張都不一樣的貼圖：只解開看得到的；快速滑動、馬上滑回來、換分類、刪掉之後，每一格都要有圖而且是對的那張
    func testFiveHundredStickersOnlyDecodeWhatIsShown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EmoticonStore(directory: dir)
        let folder = try store.addStickerFolder("一半")
        var number: [UUID: Int] = [:]
        for n in 0..<500 { autoreleasepool { if let r = store.addSticker(pngData: stickerPNG(n), folder: n % 2 == 0 ? folder : nil) { number[r.id] = n } } }
        XCTAssertEqual(number.count, 500)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.isHidden = false
        defer { window.isHidden = true }
        pump(0.3)
        let start = CrashTrail.footprintMB(), t = ProcessInfo.processInfo.systemUptime
        let panel = EmojiPanelView(kind: .stickers, store: store, style: KeyboardSettings.shared.style())
        panel.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        window.addSubview(panel)
        panel.layoutIfNeeded()
        let open = (ProcessInfo.processInfo.systemUptime - t) * 1000
        let list = try XCTUnwrap(allViews(panel).compactMap { $0 as? UICollectionView }.first)
        var checked = 0, wrong = 0, slowest = 0.0
        /// 等畫面停下來：每一格都要有圖（最多等 5 秒），而且顏色是那一張的
        @MainActor func check(_ what: String) {
            let from = ProcessInfo.processInfo.systemUptime
            panel.layoutIfNeeded()
            while panel.visibleStickers.contains(where: { $0.cell.shownImage == nil }), ProcessInfo.processInfo.systemUptime - from < 5 { pump(0.02) }
            slowest = max(slowest, ProcessInfo.processInfo.systemUptime - from)
            XCTAssertGreaterThan(panel.visibleStickers.count, 5, what)
            for (id, cell) in panel.visibleStickers {
                checked += 1
                guard let image = cell.shownImage, let n = number[id] else { wrong += 1; XCTFail("\(what)：有一格是空白的"); continue }
                if zip(middleColor(image), stickerColor(n)).contains(where: { abs($0 - $1) > 8 }) { wrong += 1; XCTFail("\(what)：第 \(n) 張顯示成別張") }
            }
        }
        check("剛打開")
        let opened = CrashTrail.footprintMB()
        var peak = opened
        @MainActor func scroll(to part: CGFloat) { list.setContentOffset(CGPoint(x: 0, y: max(0, list.contentSize.height - list.bounds.height) * part), animated: false) }
        for down in [true, false] {
            for i in 0...60 {
                scroll(to: CGFloat(down ? i : 60 - i) / 60)
                pump(0.02)
                peak = max(peak, CrashTrail.footprintMB())
            }
            check(down ? "滑到底" : "滑回來")
        }
        for i in 0..<10 { scroll(to: i % 2 == 0 ? 1 : 0); pump(0.005) }   // 還沒讀完就馬上滑走又滑回來
        check("上下快速跳")
        // 換分類再換回來、刪掉一張
        let bar = try XCTUnwrap(allViews(panel).compactMap { $0 as? PanelBottomBar }.first)
        for tab in [1, 0, 1, 0] { bar.onTab?(tab); pump(0.005) }
        check("換分類")
        let gone = try XCTUnwrap(panel.visibleStickers.first)
        store.removeSticker(try XCTUnwrap(store.stickers.first { $0.id == gone.id }))
        panel.reload()
        check("刪掉一張")
        XCTAssertFalse(panel.visibleStickers.contains { $0.id == gone.id })
        let scrolled = CrashTrail.footprintMB()
        panel.removeFromSuperview()
        // 對照：以前的寫法，500 張小圖同時留著
        let bytes = autoreleasepool { store.stickers.compactMap { store.stickerURL($0) }.compactMap { UIImage.downsampled(url: $0, maxSide: 180)?.cgImage }.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
        print(String(format: "PANEL stickers500 start=%.1f open=%.1f after=%.1f peak=%.1f open_time=%.0fms checked=%d wrong=%d longest_wait=%.2fs old_way_images=%.1fMB",
                     start, opened, scrolled, peak, open, checked, wrong, slowest, Double(bytes) / 1_048_576))
        XCTAssertLessThan(peak - start, 40)
    }

    /// 主鍵盤的長按刪除：被面板蓋住、收起來時要停
    func testHoldingDeleteOnTheKeyboardStopsWhenCovered() throws {
        try withKeyboard { vc in
            let grid = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first)
            let old = grid.onKey
            defer { grid.onKey = old }
            var fired = 0
            grid.onKey = { _ in fired += 1 }
            let key = try XCTUnwrap(allViews(grid).compactMap { $0 as? KeyButton }.first)
            for cover in [{ self.toggle(.emoji, vc) }, { grid.removeFromSuperview() }] {
                grid.startRepeat(key)
                let before = fired
                pump(0.8)
                XCTAssertGreaterThan(fired, before)
                cover()
                XCTAssertFalse(grid.isRepeating)
                let n = fired
                pump(0.4)
                XCTAssertEqual(fired, n, "蓋住之後還在刪")
                if vc.panelIsOpen { toggle(.emoji, vc) }
            }
        }
    }

    /// 長按候選移除詞：按住的時候候選換了，不能移除換上來的那個
    func testLongPressOnACandidateThatChangedDoesNothing() throws {
        let bar = TopBarView(style: KeyboardSettings.shared.style())
        bar.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        var removed: [AnyHashable?] = [], shown = ["天氣", "天"]
        bar.onCandidateDown = { shown[$0] }
        bar.onCandidateLongPress = { removed.append($1) }
        bar.show(.candidates(composition: "ㄊㄧㄢㄑㄧ", items: shown, trailing: .expand))
        let b = try XCTUnwrap(allViews(bar).compactMap { $0 as? UIButton }.first { $0.title(for: .normal) == "天氣" })
        bar.holdStarted(on: b)
        shown = ["天情", "天"]
        bar.show(.candidates(composition: "ㄊㄧㄢㄑㄧㄥ", items: shown, trailing: .expand))
        bar.longPressed(b)
        XCTAssertEqual(removed, ["天氣"], "交給鍵盤的是按下去那一刻的，已經不在就不會移除")
        bar.holdStarted(on: b)
        bar.longPressed(b)
        XCTAssertEqual(removed, ["天氣", "天情"])
    }

    /// 過期的手寫辨識不要跑
    func testExpiredHandwritingIsSkipped() {
        let never = expectation(description: "過期的不回報")
        never.isInverted = true
        let line = [(0..<20).map { CGPoint(x: 20 + $0 * 5, y: 60) }]
        HandwritingRecognizer.recognize(strokes: line, isCurrent: { false }) { _, _ in never.fulfill() }
        wait(for: [never], timeout: 1)
    }

    /// 匯入的內容還沒確認就收起鍵盤：整份內容要放掉
    func testUnconfirmedClipboardImportIsDroppedWhenHidden() throws {
        weak var overlay: UIView?
        let keyboard = KeyboardViewController()
        try withKeyboard(keyboard) { vc in
            autoreleasepool {
                let before = Set(vc.view.subviews.map { ObjectIdentifier($0) })
                vc.showClipboardTransfer()
                overlay = vc.view.subviews.first { !before.contains(ObjectIdentifier($0)) }
            }
            autoreleasepool { XCTAssertNotNil(overlay?.superview) }
        }
        autoreleasepool { XCTAssertNil(overlay?.superview, "收起來當下就要拿掉") }
        pump(0.5)
        // 還在的話，看是誰抓著
        if let address = autoreleasepool(invoking: { overlay.map { String(UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()), radix: 16) } }) {
            HostTools.ask("leaks", "screen-import", address)
        }
        autoreleasepool { XCTAssertNil(overlay, "整份內容要放掉") }
    }
}
