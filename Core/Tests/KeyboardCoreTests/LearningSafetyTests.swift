import XCTest
@testable import KeyboardCore

/// 學習紀錄不能被「空的」蓋掉（使用者回報「閃退後忘記打過的詞」）。
/// 實測過：讀不到檔那一刻建立的紀錄，只要再學一個字，整個詞庫就剩那一個字。
final class LearningSafetyTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("learned.json") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("learning-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func seed(_ n: Int = 50) -> UserPhraseModel {
        let m = UserPhraseModel(fileURL: url)
        for i in 0..<n { m.record(reading: "ㄅㄚ-ㄅㄚ\(i)", phrase: "測試\(i)", chosen: true) }
        return m
    }

    /// 檔案在、但這一刻讀不到（用資料夾佔住同一個路徑來模擬鎖定中的檔案保護）
    private func makeUnreadable() throws -> Data {
        let good = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return good
    }

    private func makeReadable(_ data: Data) throws {
        try FileManager.default.removeItem(at: url)
        try data.write(to: url)
    }

    func testUnreadableFileIsNeverOverwritten() throws {
        _ = seed()
        let good = try makeUnreadable()
        let m = UserPhraseModel(fileURL: url)
        XCTAssertEqual(m.loadState, .unavailable)
        XCTAssertNotNil(m.summary().problem, "讀不到要讓使用者看得到")
        m.record(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏", chosen: true)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue, "讀不到時不能寫")
        try makeReadable(good)
        XCTAssertEqual(try Data(contentsOf: url), good, "原本的詞庫一個字都不能少")

        // 解鎖後補讀：原本的 50 個加上這段時間學的
        XCTAssertTrue(m.retryLoadIfNeeded())
        XCTAssertEqual(m.loadState, .loaded)
        XCTAssertTrue(m.hasExact(reading: "ㄅㄚ-ㄅㄚ0", phrase: "測試0"))
        XCTAssertTrue(m.hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
        let again = UserPhraseModel(fileURL: url)
        XCTAssertTrue(again.hasExact(reading: "ㄅㄚ-ㄅㄚ49", phrase: "測試49"))
        XCTAssertTrue(again.hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
        XCTAssertNil(again.summary().problem)
    }

    func testStillUnreadableKeepsWaiting() throws {
        _ = seed()
        let good = try makeUnreadable()
        let m = UserPhraseModel(fileURL: url)
        m.record(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏")
        XCTAssertFalse(m.retryLoadIfNeeded())
        XCTAssertEqual(m.loadState, .unavailable)
        // 讀不到期間還是記得剛學的（候選用得到）
        XCTAssertTrue(m.hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
        try makeReadable(good)
        XCTAssertTrue(m.retryLoadIfNeeded())
        XCTAssertTrue(UserPhraseModel(fileURL: url).hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
    }

    /// 讀不到的時候使用者移除詞、清除學習：解鎖後照樣生效
    func testBlockAndResetWhileUnreadableAreReplayed() throws {
        _ = seed()
        let good = try makeUnreadable()
        let m = UserPhraseModel(fileURL: url)
        m.block("測試3")
        try makeReadable(good)
        XCTAssertTrue(m.retryLoadIfNeeded())
        XCTAssertFalse(m.hasExact(reading: "ㄅㄚ-ㄅㄚ3", phrase: "測試3"))
        XCTAssertTrue(m.isBlocked("測試3"))
        XCTAssertTrue(m.hasExact(reading: "ㄅㄚ-ㄅㄚ4", phrase: "測試4"))

        let good2 = try makeUnreadable()
        let r = UserPhraseModel(fileURL: url)
        r.reset()
        r.record(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏")
        try makeReadable(good2)
        XCTAssertTrue(r.retryLoadIfNeeded())
        XCTAssertFalse(r.hasExact(reading: "ㄅㄚ-ㄅㄚ4", phrase: "測試4"), "清除學習要生效")
        XCTAssertTrue(r.hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
    }

    /// 壞檔：另外留著（不刪），從上一份好的備份救回來
    func testDamagedFileIsKeptAndBackupRestored() throws {
        _ = seed()
        _ = UserPhraseModel(fileURL: url)   // 讀得到的這一次會留備份
        XCTAssertTrue(FileManager.default.fileExists(atPath: UserPhraseModel.backupURL(for: url).path))
        try Data("{壞掉".utf8).write(to: url)
        let m = UserPhraseModel(fileURL: url)
        XCTAssertEqual(m.loadState, .restored)
        XCTAssertTrue(m.hasExact(reading: "ㄅㄚ-ㄅㄚ0", phrase: "測試0"))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains { $0.contains("damaged") }, "壞檔要留著：\(names)")
    }

    func testDamagedWithoutBackupStartsOverButKeepsFile() throws {
        try Data("{壞掉".utf8).write(to: url)
        let m = UserPhraseModel(fileURL: url)
        XCTAssertEqual(m.loadState, .startedOverAfterDamage)
        XCTAssertNotNil(m.summary().problem)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains { $0.contains("damaged") })
    }

    func testMissingFileUsesBackup() throws {
        _ = seed()
        _ = UserPhraseModel(fileURL: url)
        try FileManager.default.removeItem(at: url)
        let m = UserPhraseModel(fileURL: url)
        XCTAssertEqual(m.loadState, .restored)
        XCTAssertTrue(m.hasExact(reading: "ㄅㄚ-ㄅㄚ0", phrase: "測試0"))
    }

    func testFreshStartHasNoProblem() {
        let m = UserPhraseModel(fileURL: url)
        XCTAssertEqual(m.loadState, .fresh)
        XCTAssertNil(m.summary().problem)
    }

    /// 背景寫入：等寫完再讀回來，最後一筆一定在
    func testAsynchronousWritesLandAfterFlush() {
        let m = UserPhraseModel(fileURL: url, asynchronousWrites: true)
        for i in 0..<200 { m.record(reading: "ㄅㄚ-ㄅㄚ\(i)", phrase: "測試\(i)") }
        m.flushPendingWrites()
        XCTAssertTrue(UserPhraseModel(fileURL: url).hasExact(reading: "ㄅㄚ-ㄅㄚ199", phrase: "測試199"))
    }

    func testCandidateTicketAcrossThreads() {
        let ticket = CandidateTicket()
        let first = ticket.issue()
        XCTAssertTrue(ticket.isCurrent(first))
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in _ = ticket.issue() }
        XCTAssertFalse(ticket.isCurrent(first))
        let last = ticket.issue()
        XCTAssertTrue(ticket.isCurrent(last))
    }
}
