import UIKit
import XCTest
import ImageIO

/// 照真的用法用：夜肺主題＋背景照片＋chenyu 字體，iOS 同時留著好幾個畫面，換輸入框、換 App、開面板、打字混著來。
/// 只在快速診斷（QUICK_DIAG）和長時間測試（SOAK_MINUTES）時跑，每一項都從剛啟動的程式開始
@MainActor
final class RealUseTests: XCTestCase {
    /// 有「完整取用」的鍵盤：剪貼簿、和 App 同步設定那些都會真的跑
    final class FullKeyboard: KeyboardViewController {
        let host = FakeTextHost()
        override var textDocumentProxy: UITextDocumentProxy { host }
        override var needsInputModeSwitchKey: Bool { true }
        var access = true
        override var hasFullAccess: Bool { access }
    }

    private let env = ProcessInfo.processInfo.environment
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) } }
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private var window: UIWindow!
    private var oldTheme = "", oldFont = "", oldPhoto = false, oldSpace = "", photos: [String] = []

    override func setUpWithError() throws {
        try XCTSkipUnless(env["QUICK_DIAG"] == "1" || env["SOAK_MINUTES"] != nil, "只在診斷時跑")
        let roots = [Bundle.main.bundleURL, Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StarKeyboard.app"),
                     Bundle(for: Self.self).bundleURL.deletingLastPathComponent()]
        KeyboardViewController.testResources = try XCTUnwrap(roots.flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex"), $0.appendingPathComponent("StarKeyboardExtension.appex")] }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("zhuyin.sqlite").path) }, "要用正式字典")
        KeyboardViewController.allowsRestart = false
        let fm = FileManager.default, settings = KeyboardSettings.shared
        (oldTheme, oldFont, oldPhoto, oldSpace) = (settings.themeID, settings.fontID, settings.themePhoto, settings.spaceStyle)
        let packs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/theme-packs")
        let themes = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ThemePacks")
        try fm.createDirectory(at: themes, withIntermediateDirectories: true)
        for name in ThemePacks.files("night-lungs") where !fm.fileExists(atPath: themes.appendingPathComponent(name + ".png").path) {
            try fm.copyItem(at: packs.appendingPathComponent(name + ".png"), to: themes.appendingPathComponent(name + ".png"))
        }
        XCTAssertTrue(ThemePacks.isReady("night-lungs"))
        settings.themeID = "night-lungs"
        // 字體由工作流程先下載到 Mac 的這個位置
        let font = URL(fileURLWithPath: "/tmp/nuonuo-chenyu.ttf")
        if !FontPacks.isReady("chenyu"), fm.fileExists(atPath: font.path) {
            let to = FontPacks.file("chenyu")
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: font, to: to)
        }
        // 沒拿到、或讀了卻退回系統字，量到的記憶體就不算數：直接失敗，不要悄悄換成系統字體
        XCTAssertTrue(FontPacks.isReady("chenyu"), "沒有 chenyu 字體，這次的數字不能用")
        settings.fontID = "chenyu"
        XCTAssertNotEqual(KeyFonts.font("chenyu", text: "ㄅ", size: 20).familyName, UIFont.rounded(20, .regular).familyName, "字體沒有真的載入")
        // 空白鍵放自己的動圖（存的時候不縮，打開時最多 48 格）
        try SpaceArt.save(gifData: try gif(frames: 60, side: 300))
        settings.spaceStyle = "image"
        XCTAssertGreaterThan(SpaceArt.image()?.images?.count ?? 0, 20, "空白鍵的動圖沒有載入")
        SpaceArt.trim()
        // 手機拍的那種大照片，三張輪流
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        photos = (0..<3).map { "bg-real-\($0).jpg" }
        for (n, f) in photos.enumerated() {
            try autoreleasepool {
                try UIGraphicsImageRenderer(size: CGSize(width: 3024, height: 4032), format: format).jpegData(withCompressionQuality: 0.8) { c in
                    for i in 0..<252 { UIColor(hue: CGFloat((i * 7 + n * 40) % 252) / 252, saturation: 0.6, brightness: 0.9, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: i * 16, width: 3024, height: 16)) }
                }.write(to: staging.appendingPathComponent(f))
            }
        }
        _ = try settings.restorePhotos(photos.map { KeyboardSettings.BgPhoto(file: $0) }, index: 0, from: staging)
        settings.themePhoto = true
        // 一次只關一項，比較哪一項最吃記憶體
        switch env["VARIANT"] ?? "" {
        case "font": settings.fontID = "system"
        case "photo": settings.themePhoto = false
        default: break
        }
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 932))
        window.isHidden = false
        // 從頭盯到尾，不只在鍵盤顯示的時候
        stall = StallSampler(name.split(separator: " ").last.map { String($0.dropLast()) } ?? "")
    }

    private var stall: StallSampler?
    override func tearDown() {
        stall?.stop(); stall = nil
        guard window != nil else { return }
        let settings = KeyboardSettings.shared
        settings.themeID = oldTheme; settings.fontID = oldFont; settings.themePhoto = oldPhoto; settings.spaceStyle = oldSpace
        SpaceArt.clear()
        CrashTrail.remainingForTest = nil
        for f in photos { if let i = settings.photos.firstIndex(where: { $0.file == f }) { settings.removePhoto(at: i) } }
        Boards.testDelay = 0
        CrashTrail.stuckForTest = nil
        KeyboardViewController.testResources = nil
        KeyboardViewController.allowsRestart = true
        window.isHidden = true
        window = nil
    }

    private func gif(frames: Int, side: CGFloat) throws -> Data {
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, frames, nil))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        for i in 0..<frames {
            autoreleasepool {
                let img = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { c in
                    UIColor(hue: CGFloat(i) / CGFloat(frames), saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                    c.cgContext.fillEllipse(in: CGRect(x: CGFloat(i), y: 20, width: side / 2, height: side / 2))
                }
                CGImageDestinationAddImage(dest, img.cgImage!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]] as CFDictionary)
            }
        }
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func show(_ vc: KeyboardViewController) {
        autoreleasepool {
            vc.loadViewIfNeeded()
            vc.view.frame = CGRect(x: 0, y: 600, width: 430, height: 330)
            vc.beginAppearanceTransition(true, animated: false)
            window.addSubview(vc.view)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
        }
    }
    private func hide(_ vc: KeyboardViewController) {
        autoreleasepool {
            vc.beginAppearanceTransition(false, animated: false)
            vc.view.removeFromSuperview()
            vc.endAppearanceTransition()
        }
    }
    private func press(_ vc: KeyboardViewController, _ action: KeyAction) {
        autoreleasepool { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: action)) }
    }

    /// 畫面上每一層留著的圖有多大（MB）。模擬器的記憶體數字不含這一塊，真的手機會算進鍵盤的上限
    private func layerMB(_ vcs: [KeyboardViewController]) -> Double {
        autoreleasepool {
            var bytes = 0.0, seen = Set<ObjectIdentifier>()
            func add(_ l: CALayer) {
                if let c = l.contents as AnyObject?, seen.insert(ObjectIdentifier(c)).inserted {
                    if CFGetTypeID(c) == CGImage.typeID { let i = c as! CGImage; bytes += Double(i.bytesPerRow * i.height) }
                    else { bytes += Double(l.bounds.width * l.bounds.height * l.contentsScale * l.contentsScale) * 4 }
                }
                l.sublayers?.forEach(add)
                if let m = l.mask { add(m) }
            }
            for vc in vcs { if let v = vc.viewIfLoaded { add(v.layer) } }
            return bytes / 1_048_576
        }
    }

    private let lines = ["ㄋㄧˇㄏㄠˇ", "ㄨㄛㄇㄣㄑㄩㄔㄈㄢ", "ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧㄏㄣㄏㄠ", "ㄗㄞˋㄌㄨˋㄕㄤˋ", "ㄅㄨㄧㄠㄊㄞㄨㄢㄕㄨㄟ", "ㄒㄧㄝˋㄒㄧㄝˋㄋㄧˇ", "ㄇㄍㄒ", "ㄎㄜˇㄧˇㄇㄚ˙"]

    /// 12:33 那次的情況：三個畫面、兩分鐘內開關十幾次、字典還沒好就打字；新舊畫面誰先誰後兩種都有。
    /// 剪貼簿很慢時，鍵盤的反應不能跟著慢
    func testReopenQuicklyWhileLoading() throws {
        var stuck: [String] = []
        CrashTrail.stuckForTest = { s in DispatchQueue.main.async { stuck.append(s) } }
        let baseAlive = KeyboardViewController.alive, baseBoards = KeyboardViewController.aliveBoards
        var worst: [Double] = []
        for (label, delay) in [("剪貼簿正常", 0.0), ("剪貼簿要 3 秒才回", 3.0), ("剪貼簿正常（再一次）", 0.0)] {
            Boards.testDelay = delay
            let watch = MainWatch(limit: 0.1)
            watch.start()
            var opens: [Double] = [], types: [Double] = [], curve: [Int] = [], screens: [FullKeyboard] = []
            var last: FullKeyboard?
            for round in 0..<15 {
                autoreleasepool {
                    if screens.count < 3 { screens.append(FullKeyboard()) } else if round % 5 == 4 { screens[round % 3] = FullKeyboard() }
                    let vc = screens[round % 3], old = last
                    if let old, round % 2 == 0, old !== vc { hide(old) }
                    let t = now()
                    show(vc)
                    opens.append((now() - t) * 1000)
                    if let old, round % 2 == 1, old !== vc { hide(old) }   // 新的先出現，舊的才收起
                    last = vc
                    for c in lines[round % lines.count] {
                        let t = now()
                        press(vc, .zhuyin(c))
                        types.append((now() - t) * 1000)
                        pump(0.03)
                    }
                    press(vc, .returnKey)
                }
                pump(round % 3 == 0 ? 2.5 : 0.3)
                curve.append(Int(CrashTrail.footprintMB()))
            }
            if let last { hide(last) }
            last = nil
            watch.stop()
            let longest = watch.takeLongest() * 1000
            worst.append(longest)
            print("REAL reopen \(label) 打開最慢=\(Int(opens.max() ?? 0))ms 打字最慢=\(Int(types.max() ?? 0))ms 主畫面最久沒反應=\(Int(longest))ms 記憶體=\(curve) 圖層=\(String(format: "%.1f", layerMB(screens)))MB 畫面=\(KeyboardViewController.alive - baseAlive) 底板=\(KeyboardViewController.aliveBoards - baseBoards)")
            autoreleasepool { screens.removeAll() }
            pump(4)
            print("REAL reopen \(label) 都放掉後 畫面=\(KeyboardViewController.alive - baseAlive) 底板=\(KeyboardViewController.aliveBoards - baseBoards) 記憶體=\(Int(CrashTrail.footprintMB())) " + CrashTrail.breakdown())
        }
        for s in stuck { print("REAL reopen 卡住超過 1 秒：\(s)") }
        for e in CrashTrail.screens.events.suffix(30) { print("REAL event \(e)") }
        XCTAssertLessThan(worst[1], max(worst[0], worst[2]) + 1500, "剪貼簿慢的時候，主畫面不能跟著停")
        XCTAssertEqual(KeyboardViewController.alive, baseAlive, "沒有人用的畫面還活著")
        // 底板：拿一個什麼都沒有的系統底板，用一樣的方式開關當對照。連空的都留著，就是系統抓著，不是我們
        var plain: [PlainController] = []
        for i in 0..<6 {
            autoreleasepool {
                let vc = PlainController()
                vc.loadViewIfNeeded(); vc.view.frame = CGRect(x: 0, y: 600, width: 430, height: 330)
                vc.beginAppearanceTransition(true, animated: false); window.addSubview(vc.view); vc.endAppearanceTransition()
                pump(0.3)
                vc.beginAppearanceTransition(false, animated: false); vc.view.removeFromSuperview(); vc.endAppearanceTransition()
                plain.append(vc)
            }
            if i % 2 == 1 { pump(0.3) }
        }
        XCTAssertEqual(PlainBoard.alive, 6)
        plain.removeAll()
        pump(4)
        let ours = KeyboardViewController.aliveBoards - baseBoards, left = KeyboardViewController.leftBoards
        print("REAL 底板對照 空的系統底板留著=\(PlainBoard.alive)／6 我們的留著=\(ours)／18 裡面還有東西=\(left.notEmpty)")
        stall?.stop()   // 下面這個會等外部工具，不是鍵盤卡住
        if let a = left.address { HostTools.ask("leaks", "stall-board", a) }
        XCTAssertEqual(left.notEmpty, 0, "留著的底板裡還有我們的東西")
        if PlainBoard.alive == 0 { XCTAssertEqual(ours, 0, "系統的底板都放掉了，我們的還留著") }
    }

    private final class PlainBoard: UIInputView {
        static var alive = 0
        override init(frame: CGRect, inputViewStyle: UIInputView.Style) { Self.alive += 1; super.init(frame: frame, inputViewStyle: inputViewStyle) }
        required init?(coder: NSCoder) { fatalError() }
        deinit { Self.alive -= 1 }
    }
    private final class PlainController: UIInputViewController {
        override func loadView() { view = PlainBoard(frame: .zero, inputViewStyle: .keyboard) }
    }

    /// 一打開就快滿了（真機紀錄：剩 17MB）：先用省記憶體的樣子，能打字、選字對、字不掉、大東西都不載；清出空間才換回來
    func testOpeningWithAlmostNoRoom() {
        let settings = KeyboardSettings.shared
        let look = (settings.themeID, settings.fontID, settings.spaceStyle, settings.keyEffect)
        let first = FullKeyboard()
        show(first)
        for _ in 0..<60 where !first.dictionaryReady { pump(0.5) }
        for _ in 0..<20 where !first.holdsPhoto { pump(0.5) }
        XCTAssertTrue(first.dictionaryReady); XCTAssertTrue(first.holdsPhoto, "平常要看得到照片")
        XCTAssertGreaterThan(SpaceArt.megabytes, 1); XCTAssertGreaterThan(FoxLetterWatercolor.megabytes, 1)
        var old = first
        for left in [17.0, 24, 39] {
            let full = CrashTrail.footprintMB()
            CrashTrail.remainingForTest = left
            hide(old)
            let decoded = KeyboardViewController.photoDecodes.all
            let vc = FullKeyboard()
            show(vc)
            let note = "剩 \(Int(left))MB"
            XCTAssertTrue(KeyboardViewController.lowLoad, note)
            func nothingBig(_ when: String) {
                XCTAssertFalse(vc.holdsPhoto, "\(note) \(when) 不能放照片")
                XCTAssertEqual(SpaceArt.megabytes, 0, "\(note) \(when) 不能讀空白鍵圖")
                XCTAssertEqual(FoxLetterWatercolor.megabytes, 0, "\(note) \(when) 不能讀鍵帽圖")
                XCTAssertEqual(KeyFonts.count, 0, "\(note) \(when) 不能做自訂字體")
                XCTAssertEqual(KeyboardViewController.photoDecodes.all, decoded, "\(note) \(when) 不能解照片")
            }
            nothingBig("剛打開")
            for c in "ㄋㄧˇㄏㄠˇ" { press(vc, .zhuyin(c)) }
            XCTAssertEqual(vc.typedReadings.count, 2, note)
            pump(1)
            press(vc, .returnKey)
            pump(0.3)
            XCTAssertEqual(vc.host.text, "你好", note)
            // 打到一半不換樣子，字也不能不見
            for c in "ㄇㄚ" { press(vc, .zhuyin(c)) }
            for _ in 0..<3 { vc.checkMemoryNow(); pump(0.7) }
            XCTAssertEqual(vc.typedReadings.count, 1, note)
            nothingBig("打字中")
            let after = CrashTrail.footprintMB()
            print("REAL 快滿時打開 \(note) 原本=\(Int(full)) 省記憶體的樣子=\(Int(after)) " + CrashTrail.breakdown())
            XCTAssertLessThan(after, full + 3, "\(note) 沒有降下來")
            press(vc, .backspace); press(vc, .backspace)
            pump(4)
            XCTAssertTrue(KeyboardViewController.lowLoad, "\(note) 還不夠，不能換回來")
            nothingBig("還不夠")
            CrashTrail.remainingForTest = 110
            for _ in 0..<24 where !vc.holdsPhoto { pump(0.5) }
            XCTAssertFalse(KeyboardViewController.lowLoad, note)
            XCTAssertTrue(vc.holdsPhoto, "\(note) 夠了要把照片放回來")
            XCTAssertGreaterThan(SpaceArt.megabytes, 1, "\(note) 夠了要把空白鍵圖放回來")
            XCTAssertEqual(vc.host.text, "你好", note)
            old = vc
        }
        XCTAssertEqual(settings.themeID, look.0); XCTAssertEqual(settings.fontID, look.1)
        XCTAssertEqual(settings.spaceStyle, look.2); XCTAssertEqual(settings.keyEffect, look.3)
        hide(old)
        pump(1)
        for line in CrashTrail.lastStages.suffix(40) { print("REAL 每一步 \(line)") }
        XCTAssertTrue(CrashTrail.lastStages.contains { $0.contains("背景清完") })
        XCTAssertTrue(CrashTrail.lastStages.contains { $0.contains("系統分類") && $0.contains("資料") }, "明細要有系統分類")
    }

    /// 還有 55MB、或清一下就夠：一打開就是原本的樣子，不能先變簡單再慢慢換回來（回報過：先是超大的系統字，再來按鍵圖，最後背景）
    func testOpeningWithEnoughRoomKeepsTheLook() {
        let first = FullKeyboard()
        show(first)
        for _ in 0..<60 where !first.dictionaryReady { pump(0.5) }
        for _ in 0..<20 where !first.holdsPhoto { pump(0.5) }
        var old = first
        defer { CrashTrail.remainingForTest = nil; CrashTrail.afterCleanForTest = nil; hide(old); pump(1) }
        for (left, after) in [(55.0, 55.0), (46, 46), (17, 60)] {
            // 先讓收起時把圖、字體都放掉，量到的才是全部重讀要多用的
            CrashTrail.remainingForTest = left
            hide(old)
            pump(2)
            CrashTrail.afterCleanForTest = after
            let before = CrashTrail.footprintMB()
            var peak = before
            let start = CACurrentMediaTime()
            let vc = FullKeyboard()
            show(vc)
            let note = "剩 \(Int(left))MB、清完 \(Int(after))MB"
            XCTAssertFalse(KeyboardViewController.lowLoad, note)
            peak = max(peak, CrashTrail.footprintMB())
            for _ in 0..<80 where !vc.holdsPhoto { pump(0.05); peak = max(peak, CrashTrail.footprintMB()) }
            let shown = Int((CACurrentMediaTime() - start) * 1000)
            XCTAssertTrue(vc.holdsPhoto, "\(note) 照片要回來")
            // 打幾個字，字體、字表也讀進來
            for c in "ㄋㄧˇㄏㄠˇ" { press(vc, .zhuyin(c)); pump(0.05); peak = max(peak, CrashTrail.footprintMB()) }
            press(vc, .returnKey)
            for _ in 0..<60 { pump(0.05); peak = max(peak, CrashTrail.footprintMB()) }
            XCTAssertGreaterThan(SpaceArt.megabytes, 1, note)
            XCTAssertEqual(vc.host.text, "你好", note)
            // 模擬器的記憶體數字不含畫面上的圖，真機會算：加進來
            let layers = layerMB([vc])
            let rise = peak - before + layers
            print("REAL 原本的樣子打開 \(note) 背景出現=\(shown)ms 打開前=\(Int(before)) 最高=\(Int(peak)) 畫面的圖=\(Int(layers)) 合計多用=\(Int(rise)) 換算最少剩=\(Int(after - rise))")
            XCTAssertGreaterThan(after - rise, 20, "\(note) 全部讀完剩太少，不能放寬")
            old = vc
        }
    }

    /// 收起後被暫停，「重新開始」的檢查拖到下次打開才輪到：不能在打開的那一刻結束程式
    func testALateCheckDoesNotRestart() {
        KeyboardViewController.forgetParked()
        var restarts = 0
        KeyboardViewController.onRestart = { restarts += 1 }
        KeyboardViewController.pretendHigh = true
        KeyboardViewController.allowsRestart = true
        defer {
            KeyboardViewController.restartLateness = 2
            KeyboardViewController.pretendHigh = false; KeyboardViewController.onRestart = nil; KeyboardViewController.allowsRestart = false
        }
        let vc = FullKeyboard()
        show(vc); pump(3.5)
        KeyboardViewController.restartLateness = -1   // 每次都算晚到
        hide(vc); pump(7)
        XCTAssertEqual(restarts, 0)
        KeyboardViewController.restartLateness = 2
        show(vc); pump(0.5); hide(vc); pump(7)
        XCTAssertGreaterThan(restarts, 0, "準時輪到還是要做")
    }

    /// 清完還是不夠、一直用簡單的樣子：收起來不到 1 秒也要重新開始，下次打開才是原本的樣子；只是換輸入框（馬上又有畫面）不可以
    func testAShortHideRestartsWhenStillLow() {
        KeyboardViewController.forgetParked()
        var restarts = 0
        KeyboardViewController.onRestart = { restarts += 1 }
        KeyboardViewController.allowsRestart = true
        CrashTrail.remainingForTest = 20
        defer { CrashTrail.remainingForTest = nil; KeyboardViewController.onRestart = nil; KeyboardViewController.allowsRestart = false }
        let a = FullKeyboard(), b = FullKeyboard()
        show(a)
        for _ in 0..<60 where !a.dictionaryReady { pump(0.5) }
        pump(3.5)
        XCTAssertTrue(KeyboardViewController.lowLoad)
        hide(a); show(b); pump(4)
        XCTAssertEqual(restarts, 0, "換輸入框時不能重新開始")
        for c in "ㄋㄧˇ" { press(b, .zhuyin(c)) }
        pump(0.5); press(b, .returnKey); pump(0.5)
        XCTAssertEqual(b.host.text, "你")
        // 同一時間量這台機器繞一圈要多久：低優先權、一般優先權各從半秒後開始，和鍵盤自己的檢查一樣
        let began = CACurrentMediaTime()
        func since() -> Int { Int((CACurrentMediaTime() - began) * 1000) }
        var restartAt: Int?, hops: [String] = []
        KeyboardViewController.onRestart = { restarts += 1; if restartAt == nil { restartAt = since() } }
        for (name, qos) in [("低", DispatchQoS.QoSClass.utility), ("一般", .userInitiated)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let start = since()
                DispatchQueue.global(qos: qos).async { let back = since(); DispatchQueue.main.async { hops.append("\(name)優先權 輪到 \(start)、背景 \(back)、回來 \(since())") } }
            }
        }
        hide(b)
        let hidden = since()
        pump(0.95)
        let inTime = restarts
        if inTime == 0 { pump(6) }
        print("REAL 收起後重新開始 收起花了 \(hidden)ms 重新開始在 \(restartAt.map { "\($0)ms" } ?? "沒有") \(hops)")
        if inTime == 0 { for e in (UserDefaults.standard.stringArray(forKey: "crashTrail") ?? []).suffix(14) + CrashTrail.screens.events.suffix(8) { print("REAL 收起後重新開始 紀錄 \(e)") } }
        XCTAssertGreaterThan(inTime, 0, "收起來不到 1 秒也要清")
    }

    /// 這個程式現在開著哪些資料庫檔；連結數 0 表示檔案在開著的時候被刪掉或換掉了
    private func openDatabases() -> String {
        (0..<256).compactMap { fd -> String? in
            var info = stat(), name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fstat(Int32(fd), &info) == 0 else { return nil }
            let known = fcntl(Int32(fd), F_GETPATH, &name) != -1, path = known ? String(cString: name) : "沒有路徑"
            guard !known || path.hasSuffix(".sqlite") || path.contains(".db") else { return nil }
            guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return "fd\(fd) 連結=\(info.st_nlink) 大小=\(info.st_size) …\(path.suffix(110))"
        }.joined(separator: "｜")
    }

    /// 找原因用：記憶體只剩 20MB 時打 ㄋㄧˇ 送出，曾經送出「你好」。每一步都印出注音、候選、輸入框的字
    func testTraceOneSyllableWhenLow() {
        KeyboardViewController.forgetParked()
        CrashTrail.remainingForTest = 20
        defer { CrashTrail.remainingForTest = nil; KeyboardViewController.forgetParked() }
        let a = FullKeyboard(), b = FullKeyboard()
        var files = ""
        let began = CACurrentMediaTime()
        print("REAL 資料庫檔 字典路徑 \(KeyboardViewController.resource("zhuyin", "sqlite")?.path ?? "")")
        func say(_ step: String, _ vc: FullKeyboard) {
            print("REAL 一個音 \(step) 注音=\(vc.typedReadings) 候選=\(vc.shownCandidates.prefix(5)) 是最新的=\(vc.candidatesAreCurrent) 輸入框=「\(vc.host.text)」 收著=\(KeyboardViewController.parkedCount)")
            let now = openDatabases()
            if now != files { files = now; print("REAL 資料庫檔 \(step)（第 \(String(format: "%.1f", CACurrentMediaTime() - began)) 秒）\(now)") }
        }
        show(a)
        for _ in 0..<60 where !a.dictionaryReady { pump(0.5) }
        print("REAL 一個音 打之前記得的字 \(a.learnedForTest.prefix(1500))")
        pump(3.5); say("第一個畫面", a)
        hide(a); say("第一個收起", a); show(b); say("第二個出現", b)
        for i in 1...8 { pump(0.5); say("第二個出現後 \(i) 次", b) }
        for round in 1...4 {
            b.host.place("", cursor: 0)
            for c in "ㄋㄧˇ" { press(b, .zhuyin(c)); say("第\(round)輪 按 \(c)", b) }
            pump(0.5); say("第\(round)輪 等半秒", b)
            press(b, .returnKey); say("第\(round)輪 剛送出", b)
            pump(0.5); say("第\(round)輪 送出後半秒", b)
            XCTAssertEqual(b.host.text, "你", "第 \(round) 輪")
        }
        hide(b); pump(0.5)
    }

    /// 收起約半秒又打開、換輸入框時還有沒送出的字、存檔還在進行：不能在畫面出現時結束，字都要在
    func testReopeningAroundTheRestart() {
        KeyboardViewController.forgetParked()
        var restarts = 0, wrong = 0
        let a = FullKeyboard(), b = FullKeyboard()
        KeyboardViewController.onRestart = { restarts += 1; if a.showingNow || b.showingNow { wrong += 1 } }
        KeyboardViewController.allowsRestart = true
        CrashTrail.remainingForTest = 20
        defer { CrashTrail.remainingForTest = nil; KeyboardViewController.onRestart = nil; KeyboardViewController.allowsRestart = false; KeyboardViewController.forgetParked() }
        show(a)
        for _ in 0..<60 where !a.dictionaryReady { pump(0.5) }
        pump(3.5)
        XCTAssertTrue(KeyboardViewController.lowLoad)
        var text = ""
        for gap in [0.1, 0.3, 0.4, 0.45, 0.5, 0.55, 0.6, 0.8] {
            // 剛送出就收起來：選過的字正在存
            for c in "ㄋㄧˇ" { press(a, .zhuyin(c)) }
            pump(0.3); press(a, .returnKey); text += "你"
            pump(0.45)
            let before = restarts
            hide(a); pump(gap); show(a); pump(0.7)
            print("REAL 收起 \(gap) 秒再打開 重新開始=\(restarts - before) 出現時結束=\(wrong)")
            if gap < 0.45 { XCTAssertEqual(restarts, before, "\(gap) 秒就打開，還沒輪到") }
            XCTAssertEqual(a.host.text, text, "\(gap)")
        }
        XCTAssertEqual(wrong, 0, "畫面已經出現就不能結束")
        // 還有沒送出的字：換輸入框慢了 0.8 秒也不能結束
        let before = restarts
        for c in "ㄏㄠˇ" { press(a, .zhuyin(c)) }
        hide(a); pump(0.8); show(b); pump(1)
        XCTAssertEqual(restarts, before, "還有沒送出的字")
        XCTAssertTrue(KeyboardViewController.parkedCount > 0 || !a.typedReadings.isEmpty || !b.typedReadings.isEmpty, "沒送出的字要留著")
        hide(b)
    }

    /// 記憶體偏高時的「自己重新開始」：任何畫面在顯示、或剛剛還在打字都不可以；還有沒送出的字也不可以，都送出、存好了才可以
    func testNeverRestartsWhileAScreenIsShowing() {
        KeyboardViewController.forgetParked()
        var wrong = 0, restarts = 0
        var screens = (0..<3).map { _ in FullKeyboard() }
        KeyboardViewController.onRestart = { if screens.contains(where: { $0.showingNow }) { wrong += 1 }; restarts += 1 }
        KeyboardViewController.pretendHigh = true
        KeyboardViewController.allowsRestart = true
        defer { KeyboardViewController.pretendHigh = false; KeyboardViewController.onRestart = nil; KeyboardViewController.allowsRestart = false }
        show(screens[0])
        for round in 1..<10 {
            let old = screens[(round - 1) % 3], new = screens[round % 3]
            if round % 2 == 0 { hide(old); show(new) } else { show(new); hide(old) }
            press(new, .zhuyin("ㄅ"))
            pump(1)
        }
        pump(21)   // 舊畫面的 5 秒、20 秒檢查都到了，最後一個還開著
        XCTAssertEqual(restarts, 0, "有人在用，不能重新開始")
        hide(screens[0])
        pump(7)
        XCTAssertGreaterThan(KeyboardViewController.parkedCount, 0)
        XCTAssertEqual(restarts, 0, "還有沒送出的字，不能重新開始")
        // 一個一個打開，把沒送出的刪掉，再全部收起來
        for s in screens {
            show(s)
            for _ in 0..<12 where !s.typedReadings.isEmpty || !s.typedLetters.isEmpty { press(s, .backspace) }
            hide(s); pump(0.2)
        }
        KeyboardViewController.forgetParked()
        let theme = KeyboardSettings.shared.themeID
        pump(8)
        print("REAL restart 正在用=\(wrong) 全部收起後=\(restarts)")
        XCTAssertEqual(wrong, 0)
        XCTAssertEqual(KeyboardSettings.shared.themeID, theme)
        XCTAssertGreaterThan(restarts, 0, "全部收起來、記憶體又高，要重新開始")
        screens.removeAll()
    }

    /// 50 次快速開關、200 次面板開關。VARIANT：什麼都不設＝全開，font＝只用系統字體，photo＝只關背景照片
    func testOpenCloseAndPanels() throws {
        let label = (env["VARIANT"] ?? "").isEmpty ? "全開" : env["VARIANT"]!
        let screens = (0..<3).map { _ in FullKeyboard() }
        show(screens[0])
        for _ in 0..<60 where !screens[0].dictionaryReady { pump(0.5) }
        pump(2)
        let first = CrashTrail.footprintMB()
        var opened: [Int] = [], hidden: [Int] = [], panels: [Int] = []
        for i in 1...50 {
            hide(screens[(i - 1) % 3]); pump(0.1)
            if i % 10 == 0 { hidden.append(Int(CrashTrail.footprintMB())) }
            show(screens[i % 3])
            for c in "ㄋㄧˇㄏㄠˇ" { press(screens[i % 3], .zhuyin(c)) }
            pump(0.4)
            if i % 10 == 0 { opened.append(Int(CrashTrail.footprintMB())) }
        }
        let vc = screens[50 % 3], items: [ToolbarItem] = [.emoji, .kaomoji, .symbols, .stickers, .clipboard, .settings]
        for i in 0..<200 {
            autoreleasepool {
                all(TopBarView.self, in: vc.view).first?.onToolbar?(items[i % 6]); vc.view.layoutIfNeeded(); pump(0.05)
                all(TopBarView.self, in: vc.view).first?.onToolbar?(items[i % 6])
            }
            pump(0.03)
            if i % 20 == 19 { panels.append(Int(CrashTrail.footprintMB())) }
        }
        print("REAL variant \(label) 一開始=\(Int(first)) 打開=\(opened) 收起=\(hidden) 面板=\(panels) 圖層=\(String(format: "%.1f", layerMB(screens)))MB " + CrashTrail.breakdown())
        for s in screens where s.showingNow { hide(s) }
    }

    /// 連續用很久：每分鐘記一次記憶體。SOAK_MINUTES 分鐘
    func testRealUseForALongTime() throws {
        guard let minutes = env["SOAK_MINUTES"].flatMap(Double.init) else { throw XCTSkip("沒有指定要跑多久") }
        var seed: UInt64 = 20270102
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        var stuck: [String: Int] = [:]
        CrashTrail.stuckForTest = { s in DispatchQueue.main.async { stuck[s, default: 0] += 1 } }
        let watch = MainWatch(limit: 0.1)
        watch.start()
        var screens: [FullKeyboard] = [FullKeyboard()]
        var current = screens[0]
        show(current)
        for _ in 0..<60 where !current.dictionaryReady { pump(0.5) }
        XCTAssertTrue(current.dictionaryReady)
        let began = now()
        var curve: [Double] = [], keys = 0, opens = 0, panels = 0, minute = 0, peak = 0.0
        while now() - began < minutes * 60 {
            autoreleasepool {
                switch next(12) {
                case 0, 1:   // 換輸入框、換 App：有時候用舊畫面，有時候 iOS 做一個新的，最多留四個
                    let old = current
                    if screens.count < 4 { screens.append(FullKeyboard()) } else if next(3) == 0 { screens.removeFirst(); screens.append(FullKeyboard()) }
                    let vc = screens[next(screens.count)]
                    if vc !== old {
                        if next(2) == 0 { hide(old); pump(Double(next(10)) / 10); show(vc) } else { show(vc); pump(0.05); hide(old) }
                        current = vc
                    } else { hide(vc); pump(0.5); show(vc) }
                    opens += 1
                case 2:
                    let item: ToolbarItem = [.emoji, .kaomoji, .symbols, .stickers, .clipboard, .settings][next(6)]
                    all(TopBarView.self, in: current.view).first?.onToolbar?(item)
                    current.view.layoutIfNeeded()
                    pump(1 + Double(next(20)) / 10)
                    all(TopBarView.self, in: current.view).first?.onToolbar?(item)
                    panels += 1
                case 3:
                    current.host.documentIdentifier = UUID()
                    pump(2)
                case 4: for _ in 0..<(1 + next(12)) { press(current, .backspace); keys += 1; pump(0.08) }
                default:
                    for c in lines[next(lines.count)] { press(current, .zhuyin(c)); keys += 1; pump(0.06 + Double(next(12)) / 100) }
                    switch next(4) {
                    case 0: press(current, .returnKey)
                    case 1: press(current, .space)
                    case 2: press(current, .text("，"))
                    default: all(TopBarView.self, in: current.view).first?.pressCandidate(0)
                    }
                    keys += 1
                }
            }
            pump(0.05)
            peak = max(peak, CrashTrail.footprintMB())
            if Int((now() - began) / 60) > minute {
                minute = Int((now() - began) / 60)
                curve.append(CrashTrail.footprintMB())
                print(String(format: "REAL soak %d 分 %.0fMB 最高 %.0f 圖層 %.1fMB ", minute, curve.last!, peak, layerMB(screens))
                    + "畫面 \(KeyboardViewController.alive) 底板 \(KeyboardViewController.aliveBoards) 鍵 \(keys) 開關 \(opens) 面板 \(panels) 最久沒反應 \(Int(watch.takeLongest() * 1000))ms " + CrashTrail.breakdown())
                if minute == 10 || minute == Int(minutes) - 1 {
                    // 不等它：heap、vmmap 看的時候會把程式停住，下一分鐘量到的「沒反應」不能算是鍵盤的
                    HostTools.askNow("heap", "soak-\(minute)"); HostTools.askNow("vmmap", "soak-vm-\(minute)")
                    print("REAL soak 第 \(minute + 1) 分有外部工具在看，那一分鐘的停頓不算鍵盤的")
                }
            }
        }
        watch.stop()
        hide(current)
        print("REAL soak 曲線=\(curve.map { Int($0) }) 最高=\(Int(peak)) 卡住=\(stuck)")
        func mean(_ a: ArraySlice<Double>) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
        let n = curve.count
        if n >= 9 { XCTAssertLessThan(mean(curve[(n * 2 / 3)...]) - mean(curve[(n / 3)..<(n * 2 / 3)]), 10, "用久了記憶體一直漲") }
        autoreleasepool { screens.removeAll(); current = FullKeyboard() }
        pump(4)
        print("REAL soak 都放掉後 畫面=\(KeyboardViewController.alive) 底板=\(KeyboardViewController.aliveBoards) 記憶體=\(Int(CrashTrail.footprintMB()))")
    }
}
