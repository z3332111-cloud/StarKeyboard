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

    private func withKeyboard(_ given: KeyboardViewController? = nil, _ body: (KeyboardViewController) throws -> Void) throws {
        KeyboardViewController.allowsRestart = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { KeyboardViewController.allowsRestart = true; window.isHidden = true }
        let vc = given ?? KeyboardViewController()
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
            func press(_ keys: String) {
                for c in keys { allViews(vc.view).compactMap { $0 as? KeyboardGridView }.first?.onKey?(KeySpec(face: .text(""), action: .zhuyin(c))) }
            }
            func waitForCandidates() { for _ in 0..<100 where vc.shownCandidates.count < 3 { pump(0.05) } }
            let bar = try XCTUnwrap(allViews(vc.view).compactMap { $0 as? TopBarView }.first)
            press("ㄋㄧ")
            waitForCandidates()
            XCTAssertGreaterThan(vc.shownCandidates.count, 2)
            press("ㄠ")                       // 不等新的候選
            let typed = vc.typedReadings
            bar.onCandidate?(0)
            XCTAssertEqual(vc.typedReadings, typed, "打好的注音不能被舊的候選吃掉")
            XCTAssertFalse(vc.shownCandidates.isEmpty, "要換成新的候選讓人重選")
            bar.onCandidate?(0)
            XCTAssertTrue(vc.typedReadings.isEmpty)
        }
    }

    /// 手指按下去之後候選換了：放開時不能送出另一個字
    func testCandidateThatChangedUnderTheFingerIsNotSent() throws {
        let bar = TopBarView(style: KeyboardSettings.shared.style())
        bar.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        var sent: [Int] = []
        bar.onCandidate = { sent.append($0) }
        bar.show(.candidates(composition: "ㄋㄧ", items: ["你", "尼"], trailing: .expand))
        let first = try XCTUnwrap(allViews(bar).compactMap { $0 as? UIButton }.first { $0.title(for: .normal) == "你" })
        first.sendActions(for: .touchDown)
        bar.show(.candidates(composition: "ㄋㄧㄠ", items: ["鳥", "尿"], trailing: .expand))
        first.sendActions(for: .touchUpInside)
        XCTAssertEqual(sent, [])
        first.sendActions(for: .touchDown)
        first.sendActions(for: .touchUpInside)
        XCTAssertEqual(sent, [0])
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

    /// 500 張貼圖：只解開看得到的。和以前一次全部解開比
    func testFiveHundredStickersOnlyDecodeWhatIsShown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EmoticonStore(directory: dir)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).pngData { c in
            for i in 0..<8 { UIColor(hue: CGFloat(i) / 8, saturation: 0.7, brightness: 0.9, alpha: 1).setFill(); c.fill(CGRect(x: i * 64, y: 0, width: 64, height: 512)) }
        }
        for _ in 0..<500 { _ = store.addSticker(pngData: png) }
        XCTAssertEqual(store.stickers.count, 500)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.isHidden = false
        defer { window.isHidden = true }
        pump(0.3)
        let start = CrashTrail.footprintMB()
        let t = ProcessInfo.processInfo.systemUptime
        let panel = EmojiPanelView(kind: .stickers, store: store, style: KeyboardSettings.shared.style())
        panel.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
        window.addSubview(panel)
        panel.layoutIfNeeded()
        let open = (ProcessInfo.processInfo.systemUptime - t) * 1000
        func shown() -> [ChipCell] { allViews(panel).compactMap { $0 as? ChipCell }.filter { $0.hasImage } }
        for _ in 0..<60 where shown().count < 10 { pump(0.05) }
        XCTAssertGreaterThan(shown().count, 9, "看得到的貼圖要有圖")
        let opened = CrashTrail.footprintMB()
        // 一路滑到底再滑回來
        let list = try XCTUnwrap(allViews(panel).compactMap { $0 as? UICollectionView }.first)
        var peak = opened
        for down in [true, false] {
            let steps = 60
            for i in 0...steps {
                let y = max(0, list.contentSize.height - list.bounds.height) * CGFloat(down ? i : steps - i) / CGFloat(steps)
                list.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                pump(0.03)
                peak = max(peak, CrashTrail.footprintMB())
            }
        }
        for _ in 0..<60 where shown().count < 10 { pump(0.05) }
        XCTAssertGreaterThan(shown().count, 9, "滑回來也要有圖")
        let scrolled = CrashTrail.footprintMB()
        panel.removeFromSuperview()
        // 對照：以前的寫法，500 張小圖同時留著
        let all = autoreleasepool { store.stickers.compactMap { store.stickerURL($0) }.compactMap { UIImage.downsampled(url: $0, maxSide: 180) } }
        let allBytes = all.compactMap { $0.cgImage }.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        print(String(format: "PANEL stickers500 start=%.1f open=%.1f scrolled=%.1f peak=%.1f open_time=%.0fms old_way_images=%.1fMB (%d)", start, opened, scrolled, peak, open, Double(allBytes) / 1_048_576, all.count))
        XCTAssertLessThan(peak - start, 40)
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
            XCTAssertNotNil(overlay)
        }
        pump(0.5)
        XCTAssertNil(overlay)
    }
}
