import UIKit
import XCTest

/// 備份在真的 iOS 上才測得到的部分：具名剪貼簿、設定的型別、照片
final class KeyboardBackupTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kbbackup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private final class Host: BackupHost {
        let payload: Data
        var received: Data?
        init(_ payload: Data) { self.payload = payload }
        func makeBackup(to url: URL, clipboard: Bool, done: @escaping (Result<[String: Int], Error>) -> Void) {
            done(Result { try BackupArchive.write([("a.json", .data(payload))], summary: ["words": 1], app: "t", to: url); return ["words": 1] })
        }
        func applyBackup(_ url: URL, done: @escaping (Result<[String: Int], Error>) -> Void) {
            done(Result {
                let r = try BackupArchive.Reader(url)
                try r.verify()
                let out = url.deletingLastPathComponent().appendingPathComponent("out")
                try r.extractAll(to: out)
                received = try Data(contentsOf: out.appendingPathComponent("a.json"))
                return ["words": 1]
            })
        }
    }

    /// 真的經過具名剪貼簿、超過好幾塊
    func testTransferThroughNamedPasteboards() throws {
        let host = Host(Data((0..<2_600_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
        let id = UUID().uuidString
        let a = PasteboardBoard("test.app." + id), b = PasteboardBoard("test.kb." + id)
        let kb = BackupKeyboardSide(inbox: a, outbox: b, directory: dir.appendingPathComponent("kb"))
        kb.host = host
        let app = BackupAppSide(outbox: a, inbox: b, directory: dir.appendingPathComponent("app"))
        func run() {
            let end = Date().addingTimeInterval(40)
            while app.isRunning, Date() < end { kb.poll(); app.tick(); RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        app.startExport(clipboard: true)
        run()
        guard case .exported(let url, _) = app.state else { return XCTFail("\(app.state)") }
        kb.poll()
        XCTAssertNil(b.read(), "傳完要清掉")
        app.startImport(url)
        run()
        XCTAssertEqual(app.state, .imported(["words": 1]))
        XCTAssertEqual(host.received, host.payload)
    }

    func testSettingsRoundTripAndFiltering() throws {
        let name = "backup-test-" + UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        d.set("milktea", forKey: "themeID")
        d.set(false, forKey: "keySound")
        d.set(1.25, forKey: "heightScale")
        d.set(0xFFAABB, forKey: "keyTextColor")
        d.set(["zhuyin", "english"], forKey: "modes")
        d.set(Double.infinity, forKey: "fontScale")
        d.set(true, forKey: "allowOnlineTranslation")
        d.set(99, forKey: "latestBuild")
        let v = try BackupSettings.decode(BackupSettings.collect(d))
        XCTAssertEqual(v["themeID"] as? String, "milktea")
        XCTAssertEqual(v["keySound"] as? Bool, false)
        XCTAssertEqual(v["heightScale"] as? Double, 1.25)
        XCTAssertEqual(v["keyTextColor"] as? Int, 0xFFAABB)
        XCTAssertEqual(v["modes"] as? [String], ["zhuyin", "english"])
        XCTAssertNil(v["fontScale"], "不合理的數字不要（也不能讓鍵盤閃退）")
        XCTAssertNil(v["allowOnlineTranslation"], "會把文字送出去的開關不跟著備份走")
        XCTAssertNil(v["latestBuild"])
        XCTAssertTrue(BackupSettings.clean(["heightScale": 50, "themeID": 3, "keySound": "x", "怪": 1]).isEmpty)
        XCTAssertThrowsError(try BackupSettings.decode(Data("[]".utf8)))
    }

    /// 之後新增設定時會提醒：App 會傳給鍵盤的外觀設定，備份都要有
    func testEveryLookSettingIsBackedUp() {
        let known = BackupSettings.bools.union(BackupSettings.numbers.keys).union(BackupSettings.strings).union(BackupSettings.lists)
        XCTAssertEqual(AppPick.keys.filter { !known.contains($0) }, [])
    }

    func testPhotosAreAddedOnce() throws {
        let settings = KeyboardSettings.shared
        let file = "bg-test-\(UUID().uuidString).jpg"
        defer { if let i = settings.photos.firstIndex(where: { $0.file == file }) { settings.removePhoto(at: i) } }
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent(file))
        let photo = KeyboardSettings.BgPhoto(file: file, fx: 0.1, fy: 0.2, zoom: 2)
        let missing = KeyboardSettings.BgPhoto(file: "bg-missing.jpg")
        let bad = KeyboardSettings.BgPhoto(file: "../x.jpg")
        XCTAssertEqual(try settings.restorePhotos([photo, missing, bad], index: 0, from: dir), 1)
        XCTAssertTrue(settings.photos.contains(photo))
        XCTAssertEqual(try settings.restorePhotos([photo], index: 0, from: dir), 0)
    }
}
