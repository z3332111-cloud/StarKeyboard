import XCTest
@testable import KeyboardCore

/// 字典檔在開著的時候被換掉：連線失效後要自己重新打開，不能只剩學過的字
final class LostDictionaryTests: XCTestCase {
    func testKeepsWorkingWhenTheFileIsReplaced() throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("words.sqlite"), spare = dir.appendingPathComponent("spare.sqlite"), old = dir.appendingPathComponent("old.sqlite")
        do {
            let db = try XCTUnwrap(SQLiteDB(path: file.path, readOnly: false))
            ZhuyinEngine.createSchema(in: db)
            for (reading, text, score) in [("ㄋㄧˇ", "你", -2.0), ("ㄋㄧˇ", "妳", -3.0), ("ㄏㄠˇ", "好", -2.0), ("ㄋㄧˇ-ㄏㄠˇ", "你好", -3.0)] {
                ZhuyinEngine.insert(into: db, reading: reading, phrase: text, score: score)
            }
        }
        try fm.copyItem(at: file, to: spare)
        let db = try XCTUnwrap(SQLiteDB(path: file.path))
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
        func send(_ keys: String) -> String {
            let s = ZhuyinSession(); s.engine = engine
            s.composer.validPrefixes = engine.syllablePrefixes()
            for c in keys { _ = s.type(c) }
            s.refresh(context: "")
            return s.commitAll(context: "")
        }
        XCTAssertEqual(send("ㄋㄧˇㄏㄠˇ"), "你好")   // 教過「你好」，沒有單獨教過「你」
        // 同一個路徑放新的檔案；原本開著的那個壞掉
        try fm.moveItem(at: file, to: old)
        try fm.moveItem(at: spare, to: file)
        let size = try XCTUnwrap(try fm.attributesOfItem(atPath: old.path)[.size] as? Int)
        let handle = try FileHandle(forWritingTo: old)
        handle.write(Data(repeating: 0x5A, count: size)); handle.closeFile()
        engine.trimCaches()
        XCTAssertEqual(send("ㄋㄧˇ"), "你", "不能只剩學過的「你好」")
        XCTAssertEqual(send("ㄋㄧˇㄏㄠˇ"), "你好")
    }

    /// 檔案真的壞了、重開也沒用：不能每查一次就重開一次，打字會卡住；檔案好了要自己恢復
    func testDoesNotKeepReopeningABrokenFile() throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("words.sqlite")
        do {
            let db = try XCTUnwrap(SQLiteDB(path: file.path, readOnly: false))
            ZhuyinEngine.createSchema(in: db)
            ZhuyinEngine.insert(into: db, reading: "ㄋㄧˇ", phrase: "你", score: -2)
        }
        let good = try Data(contentsOf: file)
        let db = try XCTUnwrap(SQLiteDB(path: file.path))
        func count() -> Int { var n = 0; return db.run("SELECT phrase FROM phrases") { _ in n += 1 } ? n : -1 }
        func overwrite(_ data: Data) throws { let h = try FileHandle(forWritingTo: file); h.write(data); h.closeFile() }
        XCTAssertEqual(count(), 1)
        XCTAssertEqual(db.reopens, 0, "平常不會重開")
        try overwrite(Data(repeating: 0x5A, count: good.count))
        let began = ProcessInfo.processInfo.systemUptime
        for _ in 0..<2000 { XCTAssertEqual(count(), -1) }
        let took = ProcessInfo.processInfo.systemUptime - began
        XCTAssertLessThanOrEqual(db.reopens, 2 + Int(took), "壞掉時一秒最多重開一次")
        XCTAssertLessThan(took, 2)
        try overwrite(good)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertEqual(count(), 1, "檔案好了要恢復")
    }
}
