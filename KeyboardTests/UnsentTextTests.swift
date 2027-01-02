import UIKit
import XCTest

/// 打到一半換輸入框、收起來、字典還沒好：字不能不見，也不能自己跑進別的輸入框
@MainActor
final class UnsentFieldTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) } }
    private var window: UIWindow!
    private var empty: URL!

    override func setUp() {
        KeyboardViewController.allowsRestart = false
        KeyboardViewController.forgetParked()
        // 這一組都是「沒有字典」的情況：前面的測試載好的字典會整個程式共用，要先放掉
        empty = FileManager.default.temporaryDirectory.appendingPathComponent("no-dictionary-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        KeyboardViewController.testResources = empty
        KeyboardViewController.forgetSharedEnginesForTest()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
    }
    override func tearDown() {
        window.isHidden = true; window = nil
        KeyboardViewController.testResources = nil
        KeyboardViewController.forgetSharedEnginesForTest()
        try? FileManager.default.removeItem(at: empty)
        Boards.testDelay = 0
        Boards.beforeReading = nil
        CrashTrail.remainingForTest = nil
        KeyboardViewController.forgetParked()
        KeyboardViewController.allowsRestart = true
    }

    private func show(_ vc: KeyboardViewController) {
        vc.loadViewIfNeeded()
        vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
        vc.beginAppearanceTransition(true, animated: false)
        window.addSubview(vc.view)
        vc.endAppearanceTransition()
        vc.view.layoutIfNeeded()
    }
    private func hide(_ vc: KeyboardViewController) {
        vc.beginAppearanceTransition(false, animated: false)
        vc.view.removeFromSuperview()
        vc.endAppearanceTransition()
    }
    private func type(_ vc: KeyboardViewController, _ s: String) { for c in s { press(vc, .zhuyin(c)) } }
    private func press(_ vc: KeyboardViewController, _ a: KeyAction) { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: a)) }
    private func chips(_ vc: KeyboardViewController) -> [String] {
        vc.view.layoutIfNeeded()
        return all(TopBarView.self, in: vc.view).flatMap { all(UIButton.self, in: $0) }.filter { !$0.isHidden }.compactMap { $0.title(for: .normal) }
    }

    func testReturnAndPunctuationWaitForTheDictionary() {
        let vc = HostedKeyboard()
        show(vc)
        XCTAssertFalse(vc.dictionaryReady, "這裡沒有放字典")
        type(vc, "ㄋㄧˇㄏㄠˇ")
        press(vc, .returnKey); press(vc, .text("，")); press(vc, .text("「"))
        XCTAssertEqual(vc.host.text, "", "注音還沒變成字，標點不能先跑進去")
        XCTAssertEqual(vc.typedReadings.count, 2, "打的不能不見")
        hide(vc)
    }

    func testUnsentTextDoesNotFollowIntoAnotherField() {
        let vc = HostedKeyboard()
        show(vc)
        let first = vc.host.documentIdentifier
        type(vc, "ㄋㄧˇㄏㄠˇ")
        vc.host.documentIdentifier = UUID()
        vc.textDidChange(nil)
        XCTAssertEqual(vc.typedReadings, [], "新的輸入框從空的開始")
        XCTAssertFalse(chips(vc).contains { $0.contains("沒送出") }, "別的欄位不跳提示：\(chips(vc))")
        type(vc, "ㄇㄚ")
        XCTAssertEqual(vc.typedReadings.count, 1)
        press(vc, .backspace); press(vc, .backspace)
        XCTAssertFalse(chips(vc).contains { $0.contains("你") || $0.contains("ㄋ") }, "別的欄位不能看到內容")
        vc.host.documentIdentifier = first
        vc.textDidChange(nil)
        XCTAssertEqual(vc.typedReadings.count, 2, "回到原本那一欄，自動放回來")
        XCTAssertEqual(vc.host.text, "")
        hide(vc)
    }

    /// App 沒通知就換了輸入框，直接按下一個鍵
    func testFieldChangedWithoutAnyNotice() {
        let vc = HostedKeyboard()
        show(vc)
        type(vc, "ㄋㄧˇ")
        vc.host.documentIdentifier = UUID()
        press(vc, .returnKey)
        XCTAssertEqual(vc.typedReadings, [])
        XCTAssertEqual(vc.host.text.trimmingCharacters(in: .newlines), "")
        hide(vc)
    }

    /// 沒通知就換欄，再連打好幾個鍵：新欄的字不能被當成舊欄的收走，先收起來的也不能被蓋掉
    func testSeveralKeysAfterASilentFieldChange() {
        let vc = HostedKeyboard()
        show(vc)
        let first = vc.host.documentIdentifier
        type(vc, "ㄋㄧˇㄏㄠˇ")
        vc.host.documentIdentifier = UUID()
        type(vc, "ㄇㄚ˙ㄇㄚ˙ㄇㄚ˙")
        XCTAssertEqual(vc.typedReadings.count, 3, "新欄打的都在")
        XCTAssertEqual(KeyboardViewController.parkedCount, 1)
        vc.host.documentIdentifier = first
        vc.textDidChange(nil)
        XCTAssertEqual(vc.typedReadings.count, 2, "舊欄的自動放回來，兩段都留著")
        XCTAssertEqual(KeyboardViewController.parkedCount, 1)
        hide(vc)
    }

    /// 驗證碼、密碼類的欄位：不收、不問、不放回去
    func testPrivateFieldsKeepNothing() {
        let vc = HostedKeyboard()
        vc.host.textContentType = .oneTimeCode
        show(vc)
        type(vc, "ㄋㄧˇ")
        vc.host.textContentType = nil; vc.host.documentIdentifier = UUID()
        vc.textDidChange(nil)
        XCTAssertEqual(vc.typedReadings, [])
        XCTAssertEqual(KeyboardViewController.parkedCount, 0, "在驗證碼欄打的不收")
        type(vc, "ㄇㄚ")
        vc.host.textContentType = .newPassword; vc.host.documentIdentifier = UUID()
        vc.textDidChange(nil)
        XCTAssertFalse(chips(vc).contains { $0.contains("沒送出") }, "到了密碼欄不問")
        XCTAssertEqual(vc.typedReadings, [])
        hide(vc)
    }

    /// 有的 App 每次問都給不一樣的編號：不能害人打不了字
    func testUnstableFieldNumberDoesNotBreakTyping() {
        final class Odd: KeyboardViewController {
            final class Host: NSObject, UITextDocumentProxy {
                var documentIdentifier: UUID { UUID() }
                var documentContextBeforeInput: String?, documentContextAfterInput: String?, selectedText: String?
                var documentInputMode: UITextInputMode? { nil }
                var hasText: Bool { false }
                func adjustTextPosition(byCharacterOffset offset: Int) {}
                func insertText(_ text: String) {}
                func deleteBackward() {}
                func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
                func unmarkText() {}
            }
            let host = Host()
            override var textDocumentProxy: UITextDocumentProxy { host }
        }
        let vc = Odd()
        show(vc)
        type(vc, "ㄋㄧˇㄏㄠˇㄇㄚ˙")
        XCTAssertEqual(vc.typedReadings.count, 3)
        hide(vc)
    }

    /// 收起來再打開，iOS 換了一個新畫面，還是同一個輸入框
    func testUnsentTextSurvivesANewScreen() {
        let a = HostedKeyboard()
        show(a); type(a, "ㄋㄧˇㄏㄠˇ"); hide(a)
        let b = HostedKeyboard()
        b.host.documentIdentifier = a.host.documentIdentifier
        show(b)
        XCTAssertEqual(b.typedReadings.count, 2)
        hide(b)
    }

    /// 排隊等剪貼簿的時候收起鍵盤或關掉紀錄：內容連讀都不能讀
    func testClipboardIsNotReadAfterHidingOrTurningOff() {
        let settings = KeyboardSettings.shared, old = settings.clipboardHistoryEnabled, count = settings.lastPasteboardChange
        defer { settings.clipboardHistoryEnabled = old; settings.lastPasteboardChange = count }
        for off in [false, true] {
            settings.clipboardHistoryEnabled = true
            settings.lastPasteboardChange = -5
            UIPasteboard.general.string = "測試用假資料"
            Boards.testDelay = 0.6
            let vc = RealUseTests.FullKeyboard()
            show(vc)
            Boards.contentReads = 0
            if off { settings.clipboardHistoryEnabled = false } else { hide(vc) }
            pump(3)
            XCTAssertEqual(Boards.contentReads, 0, off ? "關掉紀錄之後還讀了內容" : "收起來之後還讀了內容")
            if off { hide(vc) }
            Boards.testDelay = 0
            pump(0.5)
        }
    }

    /// 問完「是什麼類型」、真的要讀內容的前一刻，才關掉紀錄、收起鍵盤、換了內容：都不能讀
    func testClipboardIsCheckedAgainRightBeforeReading() {
        let settings = KeyboardSettings.shared, old = settings.clipboardHistoryEnabled, count = settings.lastPasteboardChange
        defer { settings.clipboardHistoryEnabled = old; settings.lastPasteboardChange = count }
        for how in ["照常", "關掉", "收起來", "換了內容", "換了欄"] {
            settings.clipboardHistoryEnabled = true
            settings.lastPasteboardChange = -5
            UIPasteboard.general.string = "測試用假資料"
            Boards.contentReads = 0
            let vc = RealUseTests.FullKeyboard()
            var asked = 0, readsBeforeSecond: Int?
            Boards.beforeReading = {
                DispatchQueue.main.sync {
                    asked += 1
                    if asked == 2 { readsBeforeSecond = Boards.contentReads }
                    guard asked == 1 else { return }
                    if how == "關掉" { settings.clipboardHistoryEnabled = false }
                    if how == "收起來" { self.hide(vc) }
                    if how == "換了欄" { vc.host.documentIdentifier = UUID(); vc.textDidChange(nil) }
                    if how == "換了內容" { UIPasteboard.general.string = "另一份假資料"; settings.clipboardHistoryEnabled = false }
                }
            }
            show(vc)
            pump(2)
            XCTAssertGreaterThan(asked, 0, "\(how)：這次沒有走到讀取，等於沒測到")
            // 換了欄：那一次不讀，下一秒在新的一欄重新確認過才可以
            if how == "換了欄" { XCTAssertEqual(readsBeforeSecond ?? Boards.contentReads, 0, how) }
            else if how == "照常" { XCTAssertGreaterThan(Boards.contentReads, 0) } else { XCTAssertEqual(Boards.contentReads, 0, how) }
            Boards.beforeReading = nil
            if how != "收起來" { hide(vc) }
            pump(0.3)
        }
    }

    /// 拼音、假名：字典還沒好就按空白、換行、切鍵盤，打的字母都要在
    func testLettersStayWithoutADictionary() {
        let vc = HostedKeyboard()
        show(vc)
        XCTAssertFalse(vc.dictionaryReady, "這裡沒有放字典")
        for c in "nihao" { press(vc, .pinyin(c)) }
        press(vc, .space); press(vc, .text("，"))
        XCTAssertEqual(vc.typedLetters, "nihao"); XCTAssertEqual(vc.host.text, "")
        press(vc, .returnKey)   // 換行是照打的字母送出，不用字典
        XCTAssertEqual(vc.host.text, "nihao"); XCTAssertEqual(vc.typedLetters, "")
        hide(vc)
    }

    /// 韓文、日文很長一段：空白、標點、換行都按，一個字都不能少也不能多（這兩種不用字典）
    func testLongKoreanAndJapanese() {
        let vc = HostedKeyboard()
        show(vc)
        for _ in 0..<40 { for c in "ㅇㅏㄴㄴㅕㅇㅎㅏㅅㅔㅇㅛ" { press(vc, .jamo(c)) }; press(vc, .text(".")) }
        XCTAssertEqual(vc.host.text, String(repeating: "안녕하세요.", count: 40))
        vc.host.place("", cursor: 0); vc.textDidChange(nil)
        for _ in 0..<40 { for c in "konnichiha" { press(vc, .romaji(c)) } }
        // 每滿 60 個字母前面的先送出：已經送出的加上還在打的，要剛好是打過的全部
        XCTAssertLessThan(vc.typedLetters.count, 60)
        XCTAssertEqual(vc.host.text + Romaji.finalize(vc.typedLetters), String(repeating: "こんにちは", count: 40))
        press(vc, .returnKey)
        XCTAssertEqual(vc.host.text, String(repeating: "こんにちは", count: 40)); XCTAssertEqual(vc.typedLetters, "")
        hide(vc)
    }

    /// 韓文拼到一半換了欄（系統有說、沒說、不給編號）：別欄最後剛好也是同一個字，不能被刪掉重寫
    func testKoreanNeverDeletesInAnotherField() {
        for how in ["有編號", "沒通知", "不給編號"] {
            let vc = HostedKeyboard()
            vc.host.hidesIdentifier = how == "不給編號"
            show(vc)
            for c in "ㄱㅏ" { press(vc, .jamo(c)); vc.textDidChange(nil) }
            XCTAssertEqual(vc.host.text, "가", how + "：同一欄要照常拼在一起")
            vc.host.place("나는 가", cursor: 4); vc.host.documentIdentifier = UUID()
            if how != "沒通知" { vc.textDidChange(nil) }
            for c in "ㄴㅏ" { press(vc, .jamo(c)); vc.textDidChange(nil) }
            XCTAssertEqual(vc.host.text, "나는 가나", how)
            vc.host.place("가", cursor: 1); vc.host.documentIdentifier = UUID()
            if how != "沒通知" { vc.textDidChange(nil) }
            press(vc, .backspace)
            XCTAssertEqual(vc.host.text, "", how + "：刪除在新的一欄就是刪一個字")
            hide(vc)
        }
    }

    /// 自動紀錄剪貼簿，問到一半收回了「完整取用」：內容不能讀
    func testClipboardIsNotReadWithoutPermission() {
        let settings = KeyboardSettings.shared, old = settings.clipboardHistoryEnabled, count = settings.lastPasteboardChange
        defer { settings.clipboardHistoryEnabled = old; settings.lastPasteboardChange = count }
        settings.clipboardHistoryEnabled = true
        settings.lastPasteboardChange = -5
        UIPasteboard.general.string = "測試用假資料"
        Boards.testDelay = 0.6
        let vc = RealUseTests.FullKeyboard()
        show(vc)
        Boards.contentReads = 0
        vc.access = false
        pump(3)
        XCTAssertEqual(Boards.contentReads, 0)
        vc.access = true
        hide(vc)
        Boards.testDelay = 0
        pump(0.7)
    }

    /// 打字中記憶體一路變少再變多：打的字都要在
    func testTypingSurvivesLowMemory() {
        let vc = HostedKeyboard()
        show(vc)
        var n = 0
        for left in [70.0, 55, 39, 24, 24, 80, 30] {
            CrashTrail.remainingForTest = left
            type(vc, "ㄋㄧˇ"); n += 1
            vc.checkMemoryNow()
            pump(0.05)
            XCTAssertEqual(vc.typedReadings.count, n, "剩 \(Int(left))MB 時字不見了")
        }
        hide(vc)
    }

    /// 設定面板關掉後滑桿都要放掉（高度那條以前自己抓著自己，開一次就多留一條）；單獨的滑桿當對照
    func testSlidersAreReleased() {
        struct Weak { weak var s: UISlider? }
        var alone: [Weak] = [], panel: [Weak] = []
        for _ in 0..<20 {
            autoreleasepool {
                let s = UISlider(frame: CGRect(x: 0, y: 0, width: 200, height: 30))
                window.addSubview(s); s.layoutIfNeeded(); alone.append(Weak(s: s)); s.removeFromSuperview()
            }
        }
        let oldOpen = SettingsPanelView.openSections
        SettingsPanelView.openSections = ["大小", "選字列"]   // 滑桿在收起來的那幾段裡
        defer { SettingsPanelView.openSections = oldOpen }
        let vc = HostedKeyboard()
        show(vc)
        for _ in 0..<20 {
            autoreleasepool {
                let bar = all(TopBarView.self, in: vc.view).first
                bar?.onToolbar?(.settings); vc.view.layoutIfNeeded(); pump(0.02)
                panel += all(UISlider.self, in: vc.view).map { Weak(s: $0) }
                bar?.onToolbar?(.settings)
            }
            pump(0.02)
        }
        pump(1)
        let a = alone.filter { $0.s != nil }.count, b = panel.filter { $0.s != nil }.count
        print("REAL 滑桿 單獨留著=\(a)／20 面板看過=\(panel.count) 留著=\(b)")
        XCTAssertGreaterThan(panel.count, 20)
        XCTAssertEqual(a, 0)
        XCTAssertEqual(b, 0)
        hide(vc)
    }
}
