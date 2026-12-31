import UIKit
import XCTest

/// 當掉紀錄：iOS 同時留著 8 個鍵盤畫面、158MB。這裡模擬一樣的情況，看每個收起來的畫面還佔多少、有沒有放不掉
@MainActor
final class KeyboardMemoryTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func allViews(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(allViews) }

    private struct Weak { weak var view: UIView? }

    /// 用夜肺的圖（從 docs 複製，和手機上下載的是同一份）
    private func installTheme() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/theme-packs")
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ThemePacks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ThemePacks.files("night-lungs") {
            let to = dir.appendingPathComponent(name + ".png")
            if !FileManager.default.fileExists(atPath: to.path) { try FileManager.default.copyItem(at: root.appendingPathComponent(name + ".png"), to: to) }
        }
        XCTAssertTrue(ThemePacks.isReady("night-lungs"))
    }

    func testHiddenScreensDoNotPileUp() throws {
        try installTheme()
        let settings = KeyboardSettings.shared
        let old = settings.themeID
        settings.themeID = "night-lungs"
        KeyboardViewController.allowsRestart = false
        defer { settings.themeID = old; KeyboardViewController.allowsRestart = true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }

        // 和回報的手機一樣有背景照片（插畫主題也放照片）
        let photoFile = "bg-memory-test.jpg"
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1400)).image { c in
            for i in 0..<140 { UIColor(hue: CGFloat(i) / 140, saturation: 0.6, brightness: 0.9, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: i * 10, width: 1000, height: 10)) }
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try XCTUnwrap(photo.jpegData(compressionQuality: 0.8)).write(to: staging.appendingPathComponent(photoFile))
        _ = try settings.restorePhotos([KeyboardSettings.BgPhoto(file: photoFile)], index: 0, from: staging)
        let oldPhoto = settings.themePhoto
        settings.themePhoto = true
        defer {
            settings.themePhoto = oldPhoto
            if let i = settings.photos.firstIndex(where: { $0.file == photoFile }) { settings.removePhoto(at: i) }
        }

        // 每一步都包在 autoreleasepool 裡：不然測試自己暫時拿著的畫面和按鍵，會被誤認成鍵盤沒放掉
        func show(_ vc: UIInputViewController) {
            autoreleasepool {
                vc.loadViewIfNeeded()
                vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
                vc.beginAppearanceTransition(true, animated: false)
                window.addSubview(vc.view)
                vc.endAppearanceTransition()
                vc.view.layoutIfNeeded()
            }
            pump(0.5)
        }
        func hide(_ vc: UIInputViewController) {
            autoreleasepool {
                vc.beginAppearanceTransition(false, animated: false)
                vc.view.removeFromSuperview()
                vc.endAppearanceTransition()
            }
            pump(0.2)
        }
        // 對照組：什麼都沒放的系統鍵盤畫面，和只載入、沒出現過的我們的畫面
        weak var plain: UIInputViewController?
        autoreleasepool { let vc = UIInputViewController(); plain = vc; show(vc); hide(vc) }
        pump(1)
        print("MEMORY control plain alive=\(plain != nil)")
        weak var loadedOnly: KeyboardViewController?
        autoreleasepool { let vc = KeyboardViewController(); loadedOnly = vc; vc.loadViewIfNeeded() }
        pump(1)
        print("MEMORY control loaded only alive=\(loadedOnly != nil)")

        print("MEMORY start \(Int(CrashTrail.footprintMB()))MB alive=\(KeyboardViewController.alive)")
        let base = KeyboardViewController.alive
        var screens: [KeyboardViewController] = []
        var keys: [Weak] = []
        var after: [Double] = []
        for i in 1...8 {
            autoreleasepool {
                let vc = KeyboardViewController()
                show(vc)
                let shown = CrashTrail.footprintMB()
                autoreleasepool { keys += allViews(vc.view).filter { $0 is KeyButton }.map { Weak(view: $0) } }
                hide(vc)
                screens.append(vc)   // iOS 留著不放
                after.append(CrashTrail.footprintMB())
                print(String(format: "MEMORY screen %d shown %.1f hidden %.1f ", i, shown, after.last!) + CrashTrail.breakdown())
            }
        }
        let keysAlive = keys.filter { $0.view != nil }.count
        print("MEMORY keys made=\(keys.count) alive=\(keysAlive)")
        XCTAssertGreaterThan(keys.count, 100)
        XCTAssertEqual(keysAlive, 0, "收起來的畫面，按鍵要真的放掉")
        // 同一個畫面一直開關
        for i in 1...20 {
            show(screens[0]); hide(screens[0])
            print(String(format: "MEMORY reopen %d hidden %.1f ", i, CrashTrail.footprintMB()) + CrashTrail.breakdown())
        }
        // iOS 放手之後，畫面自己要能放掉
        autoreleasepool { screens.removeAll() }
        pump(1)
        print(String(format: "MEMORY released %.1f alive=%d", CrashTrail.footprintMB(), KeyboardViewController.alive - base))
        XCTAssertEqual(KeyboardViewController.alive, base, "沒有人用的畫面還活著：有東西抓著它")
        print(String(format: "MEMORY per hidden screen %.2fMB", (after[7] - after[1]) / 6))
    }

    /// 打很多不同的字、滑很多表情符號，會不會一直佔著記憶體（字的圖存在系統的暫存裡）
    func testGlyphMemory() throws {
        var ready = FontPacks.isReady("chenyu")
        if !ready {
            let wait = expectation(description: "download")
            FontPacks.download("chenyu") { ready = $0; wait.fulfill() }
            self.wait(for: [wait], timeout: 90)
        }
        try XCTSkipUnless(ready, "下載不到字體")
        let common = (0x4E00..<0x4E00 + 6000).compactMap { UnicodeScalar($0).map { String(Character($0)) } }
        let emoji = (0x1F300..<0x1F6C5).compactMap { UnicodeScalar($0).map { String(Character($0)) } }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        func draw(_ title: String, _ texts: [String], font: @escaping (String) -> UIFont) {
            func report(_ s: String) { print(String(format: "MEMORY %@ %@ %.1f ", title, s, CrashTrail.footprintMB()) + CrashTrail.breakdown()) }
            report("before")
            for start in stride(from: 0, to: texts.count, by: 200) {
                autoreleasepool {
                    let host = UIView(frame: window.bounds)
                    for (i, t) in texts[start..<min(start + 200, texts.count)].enumerated() {
                        let l = UILabel(frame: CGRect(x: i % 10 * 39, y: i / 10 * 40, width: 39, height: 40))
                        l.text = t; l.font = font(t)
                        host.addSubview(l)
                    }
                    window.addSubview(host)
                    host.layoutIfNeeded()
                }
                pump(0.05)
                autoreleasepool { window.subviews.forEach { $0.removeFromSuperview() } }
                if start % 1200 == 0 { report("\(start)") }
            }
            pump(0.5)
            report("after")
            KeyFonts.trim()
            CrashTrail.giveBackFreed()
            pump(0.5)
            report("trimmed")
        }
        draw("system", common) { _ in KeyFonts.font("system", size: 24) }
        draw("chenyu", common) { KeyFonts.font("chenyu", text: $0, size: 24) }
        draw("chenyu again", common) { KeyFonts.font("chenyu", text: $0, size: 24) }
        draw("emoji", emoji) { _ in .systemFont(ofSize: 30) }
        draw("emoji again", emoji) { _ in .systemFont(ofSize: 30) }
    }
}
