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
    private func withPhoto(_ body: () throws -> Void) throws {
        let settings = KeyboardSettings.shared, file = "bg-panel-test.jpg"
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400)).image { c in UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 400)) }
        try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: staging.appendingPathComponent(file))
        _ = try settings.restorePhotos([KeyboardSettings.BgPhoto(file: file)], index: 0, from: staging)
        defer { if let i = settings.photos.firstIndex(where: { $0.file == file }) { settings.removePhoto(at: i) } }
        try body()
    }

    private func withKeyboard(_ body: (KeyboardViewController) throws -> Void) throws {
        KeyboardViewController.allowsRestart = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { KeyboardViewController.allowsRestart = true; window.isHidden = true }
        let vc = KeyboardViewController()
        vc.loadViewIfNeeded()
        vc.view.frame = CGRect(x: 0, y: 500, width: 390, height: 320)
        vc.beginAppearanceTransition(true, animated: false)
        window.addSubview(vc.view)
        vc.endAppearanceTransition()
        vc.view.layoutIfNeeded()
        pump(0.5)
        try body(vc)
        vc.beginAppearanceTransition(false, animated: false)
        vc.view.removeFromSuperview()
        vc.endAppearanceTransition()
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
                var at20 = 0.0, peak = start, times: [Double] = []
                for i in 1...100 {
                    let t = ProcessInfo.processInfo.systemUptime
                    toggle(item, vc)
                    times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                    pump(0.02)
                    peak = max(peak, CrashTrail.footprintMB())
                    toggle(item, vc)
                    pump(0.01)
                    if i == 20 { at20 = CrashTrail.footprintMB() }
                }
                pump(0.5)
                let end = CrashTrail.footprintMB(), sorted = times.sorted()
                print(String(format: "PANEL memory %@ start=%.1f after20=%.1f after100=%.1f peak=%.1f open_p50=%.0fms p95=%.0fms ", item.rawValue, start, at20, end, peak, sorted[50], sorted[95]) + CrashTrail.breakdown())
                XCTAssertLessThan(end - start, 8, "\(item.rawValue) 開關 100 次後一直漲")
            }
        } }
    }
}
