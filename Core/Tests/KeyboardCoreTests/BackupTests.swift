import XCTest
@testable import KeyboardCore

/// 測試用：代替具名剪貼簿
private final class MemoryBoard: BackupBoard {
    var changeCount = 0
    var content: (message: BackupMessage, data: Data?)?
    /// 模擬漏掉：每寫幾次就丟掉一次（0 = 不丟）
    var loseEvery = 0
    private var writes = 0
    func read() -> (message: BackupMessage, data: Data?)? { content }
    func write(_ message: BackupMessage, data: Data?) {
        writes += 1
        if loseEvery > 0, writes % loseEvery == 0 { return }
        content = (message, data); changeCount += 1
    }
    func clear() { content = nil; changeCount += 1 }
}

private final class FakeHost: BackupHost {
    var payload = Data()
    var received: Data?
    var applied = 0
    var made = 0
    var failure: Error?
    /// 先不做完，等測試叫它做
    var hold = false
    var pending: (() -> Void)?

    private func run(_ body: @escaping () -> Void) { if hold { pending = body } else { body() } }

    func makeBackup(to url: URL, clipboard: Bool, done: @escaping (Result<[String: Int], Error>) -> Void) {
        made += 1
        run {
            if let failure = self.failure { done(.failure(failure)); return }
            done(Result {
                try BackupArchive.write([("learned.json", .data(self.payload))], summary: ["words": 3], app: "test", to: url)
                return ["words": 3]
            })
        }
    }

    func applyBackup(_ url: URL, done: @escaping (Result<[String: Int], Error>) -> Void) {
        applied += 1
        run {
            if let failure = self.failure { done(.failure(failure)); return }
            done(Result {
                let dir = url.deletingLastPathComponent().appendingPathComponent("out-" + UUID().uuidString)
                let r = try BackupArchive.Reader(url)
                try r.verify()
                try r.extractAll(to: dir)
                self.received = try Data(contentsOf: dir.appendingPathComponent("learned.json"))
                return ["words": 3]
            })
        }
    }
}

final class BackupTests: XCTestCase {
    private var dir: URL!
    private let oldChunk = BackupLink.chunkSize

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("backup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        BackupLink.chunkSize = oldChunk
        try? FileManager.default.removeItem(at: dir)
    }

    private func bytes(_ n: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) }) }

    // MARK: 備份檔

    func testArchiveRoundTrip() throws {
        XCTAssertEqual(CRC32.update(0, Data("123456789".utf8)), 0xCBF4_3926)
        let photo = dir.appendingPathComponent("p.jpg")
        let big = bytes(700_000)   // 超過一小段（256KB）
        try big.write(to: photo)
        let url = dir.appendingPathComponent("a.nuonuo")
        try BackupArchive.write([("learned.json", .data(Data("{}".utf8))), ("photos/bg-1.jpg", .file(photo)), ("empty.json", .data(Data()))],
                                summary: ["photos": 1], app: "0.20.0", to: url)
        let r = try BackupArchive.Reader(url)
        try r.verify()
        XCTAssertEqual(r.manifest.summary, ["photos": 1])
        let out = dir.appendingPathComponent("out")
        try r.extractAll(to: out)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("photos/bg-1.jpg")), big)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("learned.json")), Data("{}".utf8))
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("empty.json")).count, 0)
    }

    func testDamagedFilesAreRefused() throws {
        let url = dir.appendingPathComponent("a.nuonuo")
        try BackupArchive.write([("learned.json", .data(bytes(5000)))], summary: [:], app: "t", to: url)
        let good = try Data(contentsOf: url)
        func open(_ d: Data) throws { let u = dir.appendingPathComponent("b.nuonuo"); try d.write(to: u); try BackupArchive.Reader(u).verify() }
        XCTAssertNoThrow(try open(good))
        for cut in [0, 5, 11, 20, good.count - 1] {
            XCTAssertThrowsError(try open(good.prefix(cut)), "少了一截（剩 \(cut)）")
        }
        XCTAssertThrowsError(try open(good + Data([0])), "多了一截")
        var flipped = good
        flipped[flipped.count - 100] ^= 1
        XCTAssertThrowsError(try open(flipped)) { XCTAssertEqual($0 as? BackupFailure, .damaged) }
        XCTAssertThrowsError(try open(Data("{\"format\":\"nuonuo-clipboard\"}".utf8))) { XCTAssertEqual($0 as? BackupFailure, .notBackup) }
    }

    func testUnsafeNamesAndNewerVersionsAreRefused() throws {
        for bad in ["", "../x", "a/../b", "/etc", "a/b/c", ".hidden", "a/.b", "a b", "中文", "a\\b", "a/"] {
            XCTAssertFalse(BackupArchive.isSafe(bad), bad)
        }
        for ok in ["learned.json", "learned-pinyin.json", "stickers/1B2C-3D.png", "photos/bg-old.jpg"] {
            XCTAssertTrue(BackupArchive.isSafe(ok), ok)
        }
        // 目錄自己寫：檔名想跑到別的資料夾、版本比較新
        func craft(name: String, version: Int, size: Int = 1) throws -> URL {
            let json = Data("{\"format\":\"nuonuo-backup\",\"version\":\(version),\"created\":0,\"app\":\"x\",\"summary\":{},\"entries\":[{\"name\":\"\(name)\",\"size\":\(size),\"crc\":0}]}".utf8)
            let u = dir.appendingPathComponent("c.nuonuo")
            try (BackupArchive.magic + Data([0, 0, UInt8(json.count >> 8), UInt8(json.count & 0xFF)]) + json + Data([1])).write(to: u)
            return u
        }
        XCTAssertNoThrow(try BackupArchive.Reader(craft(name: "a.json", version: 1)))
        XCTAssertThrowsError(try BackupArchive.Reader(craft(name: "../a.json", version: 1)))
        XCTAssertThrowsError(try BackupArchive.Reader(craft(name: "a.json", version: 1, size: Int.max)))
        XCTAssertThrowsError(try BackupArchive.Reader(craft(name: "a.json", version: 1, size: -1)))
        XCTAssertThrowsError(try BackupArchive.Reader(craft(name: "a.json", version: 2))) { XCTAssertEqual($0 as? BackupFailure, .newer) }
    }

    /// 檢查碼對、但太大或內容不對：動到資料之前就要擋下
    func testOversizedAndWrongContentsAreRefused() throws {
        let url = dir.appendingPathComponent("a.nuonuo")
        for name in ["learned.json", "clipboard.json", "settings.json"] {
            let big = Data(count: BackupArchive.maxSize(of: name) + 1)
            XCTAssertThrowsError(try BackupArchive.write([(name, .data(big))], summary: [:], app: "t", to: url), name)
            // 別人做的檔案，目錄寫得很大
            let json = Data("{\"format\":\"nuonuo-backup\",\"version\":1,\"created\":0,\"app\":\"x\",\"summary\":{},\"entries\":[{\"name\":\"\(name)\",\"size\":\(big.count),\"crc\":0}]}".utf8)
            try (BackupArchive.magic + Data([0, 0, UInt8(json.count >> 8), UInt8(json.count & 0xFF)]) + json + big).write(to: url)
            XCTAssertThrowsError(try BackupArchive.Reader(url), name)
        }
        for name in ["learned.json", "learned-pinyin.json", "clipboard.json", "shortcuts.json", "emoticons.json"] {
            try BackupArchive.write([(name, .data(Data("[1,2".utf8)))], summary: [:], app: "t", to: url)
            let r = try BackupArchive.Reader(url)
            XCTAssertNoThrow(try r.verify())
            XCTAssertThrowsError(try r.checkContents(), name)
        }
        // 詞多得不合理
        let words = (0..<61_000).map { "\"\($0)\":1" }.joined(separator: ",")
        XCTAssertFalse(UserPhraseModel.canRead(Data("{\"counts\":{\"ㄚ\":{\(words)}},\"recency\":{},\"clock\":1}".utf8)))
    }

    /// 真的存滿的資料也要備份得起來、檢查得過
    func testFullDataFitsLimits() throws {
        let m = UserPhraseModel(fileURL: nil)
        let a = ["ㄅ", "ㄆ", "ㄇ", "ㄈ", "ㄉ", "ㄊ", "ㄋ", "ㄌ", "ㄍ", "ㄎ"], b = ["ㄨㄤˋ", "ㄧㄥˇ", "ㄧㄤˊ", "ㄨㄢˇ", "ㄧㄢˋ", "ㄨㄟˊ", "ㄧㄠˇ", "ㄨㄣˋ", "ㄧㄝˇ", "ㄩㄢˊ"]
        var counts: [String: [String: Int]] = ["": [:]], recency: [String: [String: Int]] = [:], chosen: [String] = []
        for i in 0..<UserPhraseModel.entryCap {
            let word = String("一二三四五六七八九十".shuffled().prefix(4)) + "字\(i)"
            let reading = [i % 10, i / 10 % 10, i / 100 % 10, i / 1000].map { a[$0] + b[$0] }.joined(separator: "-")
            counts[reading, default: [:]][word] = 12; counts[""]![word] = 12
            recency[reading, default: [:]][word] = 123_456; chosen.append(reading + "\t" + word)
        }
        try m.mergeBackup(JSONSerialization.data(withJSONObject: ["counts": counts, "recency": recency, "clock": 123_456, "chosen": chosen]))
        XCTAssertGreaterThan(m.wordCount, 5_500)
        let learned = try m.backupData()
        let clips = ClipboardStore(fileURL: dir.appendingPathComponent("clipboard.json"), limit: 200)
        for i in 0..<200 { clips.add("第\(i)筆" + String(repeating: "很長的文字", count: 500)) }
        let url = dir.appendingPathComponent("a.nuonuo")
        print("BACKUP full learned=\(learned.count) clipboard=\(try Data(contentsOf: dir.appendingPathComponent("clipboard.json")).count)")
        try BackupArchive.write([("learned.json", .data(learned)), ("clipboard.json", .file(dir.appendingPathComponent("clipboard.json")))], summary: [:], app: "t", to: url)
        let r = try BackupArchive.Reader(url)
        try r.verify()
        try r.checkContents()
        XCTAssertEqual(try r.data("learned.json"), learned)
        XCTAssertNil(try r.data("shortcuts.json"))
    }

    // MARK: App 和鍵盤一問一答

    private struct Pair { let app: BackupAppSide; let kb: BackupKeyboardSide; let host: FakeHost; let toKB: MemoryBoard; let toApp: MemoryBoard }

    private func pair(_ payload: Data = Data()) -> Pair {
        BackupLink.chunkSize = 1000
        let a = MemoryBoard(), b = MemoryBoard(), host = FakeHost()
        host.payload = payload
        let kb = BackupKeyboardSide(inbox: a, outbox: b, directory: dir.appendingPathComponent("kb"))
        kb.host = host
        return Pair(app: BackupAppSide(outbox: a, inbox: b, directory: dir.appendingPathComponent("app")), kb: kb, host: host, toKB: a, toApp: b)
    }

    private let start = Date().timeIntervalSince1970

    /// 兩邊輪流看，直到做完
    private func run(_ p: Pair, from t0: Double, steps: Int = 400, step: Double = 0.1) -> Double {
        var t = t0
        for _ in 0..<steps where p.app.isRunning { t += step; p.kb.poll(now: t); p.app.tick(now: t) }
        return t
    }

    func testExportThenImport() throws {
        let p = pair(bytes(12_345))
        p.app.startExport(clipboard: true, now: start)
        XCTAssertEqual(p.app.state, .waiting)
        var t = run(p, from: start)
        guard case .exported(let url, let summary) = p.app.state else { return XCTFail("\(p.app.state)") }
        XCTAssertEqual(summary, ["words": 3])
        XCTAssertEqual(p.host.made, 1)
        t += 1
        p.kb.poll(now: t)
        XCTAssertFalse(p.kb.isBusy)
        XCTAssertNil(p.toApp.content, "傳完要清掉，不能留在剪貼簿")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("kb").path), [], "鍵盤的暫存檔要刪掉")

        p.app.startImport(url, now: t)
        t = run(p, from: t)
        XCTAssertEqual(p.app.state, .imported(["words": 3]))
        XCTAssertEqual(p.host.received, p.host.payload)
        XCTAssertEqual(p.host.applied, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testLostMessagesAreSentAgain() throws {
        let p = pair(bytes(5_000))
        p.toApp.loseEvery = 3
        p.toKB.loseEvery = 4
        p.app.startExport(clipboard: true, now: start)
        let t = run(p, from: start, steps: 5000)
        guard case .exported(let url, _) = p.app.state else { return XCTFail("\(p.app.state)") }
        p.app.startImport(url, now: t)
        _ = run(p, from: t, steps: 5000)
        XCTAssertEqual(p.app.state, .imported(["words": 3]))
        XCTAssertEqual(p.host.received, p.host.payload)
        XCTAssertEqual(p.host.applied, 1, "重複問不能合併兩次")
    }

    func testKeyboardOpenedLateAndSlowWork() throws {
        let p = pair(bytes(10))
        p.host.hold = true
        p.app.startExport(clipboard: true, now: start)
        var t = start
        // 兩分鐘後才把鍵盤叫出來：一直等，不會失敗
        while t < start + 120 { t += 0.5; p.app.tick(now: t) }
        XCTAssertEqual(p.app.state, .waiting)
        // 鍵盤整理了一分鐘：App 知道它還在做
        while t < start + 180 { t += 0.5; p.kb.poll(now: t); p.app.tick(now: t) }
        XCTAssertEqual(p.app.state, .working)
        XCTAssertEqual(p.host.made, 1)
        p.host.pending?()
        _ = run(p, from: t)
        guard case .exported = p.app.state else { return XCTFail("\(p.app.state)") }
    }

    func testKeyboardDisappearsHalfway() throws {
        let p = pair(bytes(50_000))
        p.app.startExport(clipboard: true, now: start)
        var t = run(p, from: start, steps: 10)
        XCTAssertTrue(p.app.isRunning)
        // 鍵盤被系統關掉
        for _ in 0..<400 where p.app.isRunning { t += 0.1; p.app.tick(now: t) }
        guard case .failed = p.app.state else { return XCTFail("\(p.app.state)") }
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("app").path)
        XCTAssertEqual(left, [], "沒收完的檔案不能留著讓人以為是備份")
        XCTAssertNil(p.toApp.content, "傳到一半的內容不要留在剪貼簿")
        // App 被直接關掉、下次打開也會清
        p.toApp.write(BackupMessage(session: "x", op: .chunk), data: Data([1]))
        p.toKB.write(BackupMessage(session: "x", op: .import), data: Data([1]))
        _ = BackupAppSide(outbox: p.toKB, inbox: p.toApp, directory: dir.appendingPathComponent("app2"))
        XCTAssertNil(p.toApp.content)
        XCTAssertNil(p.toKB.content)
    }

    func testKeyboardRestartsHalfway() throws {
        for importing in [false, true] {
            let p = pair(bytes(50_000))
            if importing {
                let url = dir.appendingPathComponent("x.nuonuo")
                try BackupArchive.write([("learned.json", .data(p.host.payload))], summary: [:], app: "t", to: url)
                p.app.startImport(url, now: start)
            } else {
                p.app.startExport(clipboard: true, now: start)
            }
            let t = run(p, from: start, steps: 10)
            // 重新開始的鍵盤：不記得傳到哪
            let fresh = BackupKeyboardSide(inbox: p.toKB, outbox: p.toApp, directory: dir.appendingPathComponent("kb"))
            fresh.host = p.host
            _ = run(Pair(app: p.app, kb: fresh, host: p.host, toKB: p.toKB, toApp: p.toApp), from: t)
            guard case .failed = p.app.state else { return XCTFail("\(importing) \(p.app.state)") }
            XCTAssertEqual(p.host.applied, 0, "沒收完就不能合併")
        }
    }

    func testAppDisappearsAndStaleRequestIsIgnored() throws {
        let p = pair(bytes(50_000))
        p.app.startExport(clipboard: true, now: start)
        let t = run(p, from: start, steps: 10)
        XCTAssertTrue(p.kb.isBusy)
        p.kb.poll(now: t + 0.1)
        p.kb.poll(now: t + 60)
        XCTAssertFalse(p.kb.isBusy, "App 不見了：鍵盤不要一直等")
        XCTAssertNil(p.toKB.content, "傳到一半的內容不要留在剪貼簿")
        XCTAssertNil(p.toApp.content)
        // 留在剪貼簿裡的舊問題：之後打開鍵盤不能自己開始備份
        p.toKB.write(BackupMessage(session: "old", op: .export, time: t), data: nil)
        let fresh = BackupKeyboardSide(inbox: p.toKB, outbox: p.toApp, directory: dir.appendingPathComponent("kb"))
        fresh.host = p.host
        let made = p.host.made
        fresh.poll(now: t + 600)
        XCTAssertEqual(p.host.made, made)
    }

    /// 還在整理就取消、馬上再按一次：不能兩份同時寫同一個檔案，第一份做完也不能算成第二份的
    func testCancelWhileWorkingThenStartAgain() throws {
        let p = pair(bytes(3_000))
        p.host.hold = true
        p.app.startExport(clipboard: true, now: start)
        p.kb.poll(now: start + 0.1); p.app.tick(now: start + 0.1)
        XCTAssertEqual(p.host.made, 1)
        p.app.cancel()
        p.kb.poll(now: start + 0.2)
        p.app.startExport(clipboard: true, now: start + 0.3)
        for i in 0..<20 { let t = start + 0.4 + Double(i) * 0.1; p.kb.poll(now: t); p.app.tick(now: t) }
        XCTAssertEqual(p.host.made, 1, "第一份還沒做完，第二份要等")
        XCTAssertTrue(p.kb.isBusy)
        p.host.hold = false
        p.host.pending?()
        _ = run(p, from: start + 3)
        XCTAssertEqual(p.host.made, 2)
        guard case .exported(let url, _) = p.app.state else { return XCTFail("\(p.app.state)") }
        XCTAssertNoThrow(try BackupArchive.Reader(url).verify())
    }

    func testKeyboardFailureReachesApp() throws {
        let p = pair()
        p.host.failure = BackupFailure.unreadable
        p.app.startExport(clipboard: true, now: start)
        _ = run(p, from: start)
        XCTAssertEqual(p.app.state, .failed(BackupFailure.unreadable.errorDescription!))
        // 再試一次就好
        p.host.failure = nil
        p.app.startExport(clipboard: true, now: start + 50)
        _ = run(p, from: start + 50)
        guard case .exported = p.app.state else { return XCTFail("\(p.app.state)") }
    }

    // MARK: 合併

    private func state(_ m: UserPhraseModel) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: m.backupData()) as? NSDictionary)
    }

    func testLearningSurvivesMoveToAnotherPhone() throws {
        let old = UserPhraseModel(fileURL: nil)
        for _ in 0..<3 { old.record(reading: "ㄨㄛˇ-ㄏㄠˇ-ㄎㄞ-ㄒㄧㄣ", phrase: "我好開心", tier: .picked) }
        old.record(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "你好", tier: .accepted)
        old.record(reading: "ㄗㄠˇ-ㄢ", phrase: "早安", tier: .auto)
        old.block("怪詞")
        let url = dir.appendingPathComponent("learned.json")
        let new = UserPhraseModel(fileURL: url)
        XCTAssertEqual(try new.mergeBackup(old.backupData()), 3)
        XCTAssertEqual(try state(new), try state(old))
        XCTAssertEqual(new.preference(reading: "ㄨ*-ㄏ*-ㄎ*-ㄒ*", phrase: "我好開心").tier, .picked)
        XCTAssertTrue(new.isBlocked("怪詞"))
        // 同一份再匯入一次：什麼都不變
        XCTAssertEqual(try new.mergeBackup(old.backupData()), 0)
        XCTAssertEqual(try state(new), try state(old))
        // 有存進檔案；重新打開還在
        XCTAssertEqual(try state(UserPhraseModel(fileURL: url)), try state(old))
        // 合併之後新選的算最新
        new.record(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "妳好", tier: .auto)
        XCTAssertGreaterThan(new.preference(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "妳好").recency, new.preference(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "你好").recency)
    }

    func testMergeKeepsWhatIsAlreadyHere() throws {
        let backup = UserPhraseModel(fileURL: nil)
        backup.record(reading: "ㄗㄠˇ-ㄢ", phrase: "早安", tier: .auto)
        backup.record(reading: "ㄏㄨㄞˋ-ㄘˊ", phrase: "壞詞", tier: .picked)
        backup.block("晚安")
        let here = UserPhraseModel(fileURL: nil)
        for _ in 0..<5 { here.record(reading: "ㄗㄠˇ-ㄢ", phrase: "早安", tier: .picked) }
        here.record(reading: "ㄨㄢˇ-ㄢ", phrase: "晚安", tier: .picked)
        here.block("壞詞")
        try here.mergeBackup(backup.backupData())
        XCTAssertEqual(here.preference(reading: "ㄗㄠˇ-ㄢ", phrase: "早安").count, 5)
        XCTAssertEqual(here.preference(reading: "ㄗㄠˇ-ㄢ", phrase: "早安").tier, .picked)
        XCTAssertFalse(here.isBlocked("晚安"), "現在學過的詞不被備份裡的移除蓋掉")
        XCTAssertTrue(here.isBlocked("壞詞"))
        XCTAssertFalse(here.hasLearned(phrase: "壞詞"), "現在移除的詞不會被叫回來")
    }

    func testBrokenLearningNumbersDoNotCrash() throws {
        let m = UserPhraseModel(fileURL: nil)
        let bad = "{\"counts\":{\"ㄗㄠˇ-ㄢ\":{\"早安\":\(Int.max),\"負\":-5},\"\":{\"早安\":\(Int.max)},\"-\":{\"怪\":1}},\"recency\":{\"ㄗㄠˇ-ㄢ\":{\"早安\":\(Int.max)}},\"clock\":\(Int.max),\"chosen\":[\"沒有tab\",\"不存在\\t詞\"]}"
        try m.mergeBackup(Data(bad.utf8))
        m.record(reading: "ㄗㄠˇ-ㄢ", phrase: "早安", tier: .picked)
        XCTAssertFalse(m.hasLearned(phrase: "負"))
        _ = m.phrases(for: "ㄗㄠˇ-ㄢ")
        XCTAssertThrowsError(try m.mergeBackup(Data("壞掉".utf8)))
        XCTAssertTrue(m.hasLearned(phrase: "早安"))
    }

    /// 合併完說成功之前，檔案裡就要有；存不進去就不能說成功
    func testMergeReportsSuccessOnlyAfterSaving() throws {
        let old = UserPhraseModel(fileURL: nil)
        old.record(reading: "ㄗㄠˇ-ㄢ", phrase: "早安", tier: .picked)
        let url = dir.appendingPathComponent("learned.json")
        let model = UserPhraseModel(fileURL: url, asynchronousWrites: true)
        try model.mergeBackup(old.backupData())
        XCTAssertTrue(model.flushAndCheck())
        XCTAssertTrue(UserPhraseModel(fileURL: url).hasLearned(phrase: "早安"))
        // 存檔的位置變成資料夾：寫不進去
        let blocked = dir.appendingPathComponent("blocked.json")
        let bad = UserPhraseModel(fileURL: blocked, asynchronousWrites: true)
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("x"), withIntermediateDirectories: true)
        try bad.mergeBackup(old.backupData())
        XCTAssertFalse(bad.flushAndCheck())
        XCTAssertFalse(old.flushAndCheck(), "沒有檔案可以存：不能當成存好了")
    }

    func testLargeLearningStaysWithinLimit() throws {
        let a = UserPhraseModel(fileURL: nil), b = UserPhraseModel(fileURL: nil)
        a.entryLimit = 100; b.entryLimit = 100
        let syllables = ["ㄅㄚ", "ㄆㄚ", "ㄇㄚ", "ㄈㄚ", "ㄉㄚ", "ㄊㄚ", "ㄋㄚ", "ㄌㄚ"]
        for i in 0..<40 { a.record(reading: syllables[i % 8] + "-" + syllables[i / 8], phrase: "甲\(i)", tier: .picked) }
        for i in 0..<40 { b.record(reading: syllables[i % 8] + "-" + syllables[i / 8], phrase: "乙\(i)", tier: .auto) }
        try a.mergeBackup(b.backupData())
        for i in 0..<40 { XCTAssertTrue(a.hasLearned(phrase: "甲\(i)"), "滿了先丟自動記的，自己點過的留著") }
    }

    func testClipboardMerge() throws {
        let file = dir.appendingPathComponent("clipboard.json")
        let old = ClipboardStore(fileURL: file, limit: 10)
        old.add("最舊", date: Date(timeIntervalSince1970: 100))
        old.add("有分類", date: Date(timeIntervalSince1970: 200))
        old.add("兩邊都有", date: Date(timeIntervalSince1970: 300))
        try old.addCategory("地址")
        try old.assign(old.items.first { $0.text == "有分類" }!.id, to: "地址")
        old.togglePin(old.items.first { $0.text == "兩邊都有" }!.id)
        let data = try Data(contentsOf: file)
        let new = ClipboardStore(fileURL: dir.appendingPathComponent("new.json"), limit: 2)
        new.add("現在的", date: Date(timeIntervalSince1970: 250))
        new.add("兩邊都有", date: Date(timeIntervalSince1970: 400))
        let r = try new.mergeBackup(data)
        XCTAssertEqual(r.added, 2, "兩邊都有的變成釘選，空出一個位子")
        XCTAssertEqual(r.duplicates, 1)
        XCTAssertTrue(new.items.contains { $0.text == "現在的" }, "不能擠掉現在的")
        XCTAssertEqual(new.items.first { $0.text == "有分類" }?.category, "地址")
        XCTAssertEqual(new.items.first { $0.text == "兩邊都有" }?.pinned, true)
        XCTAssertEqual(new.items.map { $0.date }, new.items.map { $0.date }.sorted(by: >))
        let again = try new.mergeBackup(data)
        XCTAssertEqual(again.added, 0)
        XCTAssertThrowsError(try new.mergeBackup(Data("x".utf8)))
    }

    func testEmoticonsStickersAndShortcutsMerge() throws {
        let oldDir = dir.appendingPathComponent("old"), newDir = dir.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let old = EmoticonStore(directory: oldDir)
        old.addCustom("(我的)")
        old.addSymbols("♬")
        try old.addStickerFolder("貓貓")
        let cat = try XCTUnwrap(old.addSticker(pngData: Data([1, 2, 3]), folder: "貓貓"))
        let lost = try XCTUnwrap(old.addSticker(pngData: Data([4])))
        try FileManager.default.removeItem(at: XCTUnwrap(old.stickerURL(lost)))
        let data = try Data(contentsOf: oldDir.appendingPathComponent("emoticons.json"))
        let new = EmoticonStore(directory: newDir)
        let mine = try XCTUnwrap(new.addSticker(pngData: Data([9])))
        let r = try new.mergeBackup(data, files: XCTUnwrap(old.stickerDirectory))
        XCTAssertEqual(r.stickers, 1, "圖檔不見的那張跳過")
        XCTAssertEqual(r.missing, 1, "而且要說出來")
        XCTAssertEqual(new.custom, old.custom)
        XCTAssertEqual(new.customSymbols, ["♬"])
        XCTAssertEqual(new.stickers.map { $0.file }, [mine.file, cat.file])
        XCTAssertEqual(new.stickers.last?.category, "貓貓")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(new.stickerURL(cat))), Data([1, 2, 3]))
        XCTAssertEqual(try new.mergeBackup(data, files: XCTUnwrap(old.stickerDirectory)).stickers, 0)
        XCTAssertEqual(EmoticonStore(directory: newDir).stickers.count, 2, "有存進檔案")

        let s1 = ShortcutStore(fileURL: dir.appendingPathComponent("s1.json"))
        s1.add(code: "ad", phrase: "地址"); s1.add(code: "hi", phrase: "哈囉")
        let s2 = ShortcutStore(fileURL: dir.appendingPathComponent("s2.json"))
        s2.add(code: "hi", phrase: "哈囉")
        XCTAssertEqual(try s2.mergeBackup(Data(contentsOf: dir.appendingPathComponent("s1.json"))), 1)
        XCTAssertEqual(ShortcutStore(fileURL: dir.appendingPathComponent("s2.json")).items.count, 2)
    }
}
