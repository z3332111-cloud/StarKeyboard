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
                print(String(format: "MEMORY screen %d shown %.1f hidden %.1f", i, shown, after.last!))
            }
        }
        let keysAlive = keys.filter { $0.view != nil }.count
        print("MEMORY keys made=\(keys.count) alive=\(keysAlive)")
        XCTAssertGreaterThan(keys.count, 100)
        XCTAssertEqual(keysAlive, 0, "收起來的畫面，按鍵要真的放掉")
        // 同一個畫面一直開關
        for i in 1...10 {
            show(screens[0]); hide(screens[0])
            print(String(format: "MEMORY reopen %d hidden %.1f", i, CrashTrail.footprintMB()))
        }
        // iOS 放手之後，畫面自己要能放掉
        autoreleasepool { screens.removeAll() }
        pump(1)
        print(String(format: "MEMORY released %.1f alive=%d", CrashTrail.footprintMB(), KeyboardViewController.alive - base))
        XCTAssertEqual(KeyboardViewController.alive, base, "沒有人用的畫面還活著：有東西抓著它")
        print(String(format: "MEMORY per hidden screen %.2fMB", (after[7] - after[1]) / 6))
    }
}
