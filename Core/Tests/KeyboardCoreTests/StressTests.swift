import XCTest
@testable import KeyboardCore

/// 極限測試：正式字典、大量快速按鍵、一直學新詞。量每次算候選字的時間和記憶體，看會不會越來越慢、越用越多。
/// STRESS_KEYS 可以加大按鍵數（預設 12000）。
final class StressTests: XCTestCase {
    func testManyKeysStayFastAndBounded() throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let total = ProcessInfo.processInfo.environment["STRESS_KEYS"].flatMap(Int.init) ?? 12000
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: UserPhraseModel.backupURL(for: file)) }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: file, asynchronousWrites: true))
        let s = ZhuyinSession()
        s.engine = engine
        s.composer.validPrefixes = engine.syllablePrefixes()
        s.composer.validSyllables = engine.completeSyllables()
        var readings: [String] = []
        db.run("SELECT reading FROM phrases WHERE length(phrase) BETWEEN 2 AND 4 AND score > -5.5 ORDER BY phrase LIMIT 20000") { readings.append(SQLiteDB.text($0, 0)) }
        var seed: UInt64 = 20270102
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }

        var text = "", times: [Double] = [], keys = 0, sent = 0, longest = 0, mark = 0
        var memory: [Double] = [], most = (0, 0, 0), withCandidates = 0
        var slow: [String: [Double]] = [:], worst = (ms: 0.0, what: "", length: 0)
        func refresh(_ what: String = "type") {
            let t = ProcessInfo.processInfo.systemUptime
            s.refresh(context: String(text.suffix(40)))
            let ms = (ProcessInfo.processInfo.systemUptime - t) * 1000
            times.append(ms)
            slow[what, default: []].append(ms)
            if ms > worst.ms { worst = (ms, what, s.composer.readings.count) }
        }
        let began = ProcessInfo.processInfo.systemUptime
        // 最多跑一分半；跑不完就是太慢，數字會印出來
        while keys < total, ProcessInfo.processInfo.systemUptime - began < 90 {
            let tones = next(2) == 0
            for c in readings[next(readings.count)] where c != "-" && (tones || !"ˊˇˋ˙".contains(c)) {
                text += s.type(c); keys += 1; refresh()
            }
            longest = max(longest, s.composer.readings.count)
            switch next(12) {
            case 0: for _ in 0..<next(12) { if !s.backspace(), !text.isEmpty { text.removeLast() }; keys += 1; refresh("delete") }
            case 1...3: if !s.candidates.isEmpty { text += s.pick(next(min(8, s.candidates.count)), learn: true); keys += 1; sent += 1; refresh("pick") }
            case 4, 5: text += s.enter(); keys += 1; sent += 1; refresh()
            case 6: if case .commit(let t) = s.space() { text += t; sent += 1 }; keys += 1; refresh()
            case 7: for _ in 0..<next(6) { _ = s.moveCursor(-1); keys += 1 }; refresh("cursor")
            default: break   // 不送出，一直接著打，組字區越來越長
            }
            if text.count > 4000 { text = String(text.suffix(200)) }
            if keys % 50 < 8 {
                let c = engine.cacheCounts
                most = (max(most.0, c.rows), max(most.1, c.ids), max(most.2, c.ngrams))
            }
            if !s.candidates.isEmpty { withCandidates += 1 }
            if keys / (total / 10) > mark { mark = keys / (total / 10); memory.append(Self.residentMB()) }
        }
        text += s.commitAll()
        XCTAssertFalse(PhoneticText.containsPhonetic(text))
        let seconds = ProcessInfo.processInfo.systemUptime - began
        let sorted = times.sorted()
        func p(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        let tenth = times.count / 10
        let early = times.prefix(tenth).sorted()[tenth / 2], late = times.suffix(tenth).sorted()[tenth / 2]
        print(String(format: "STRESS keys=%d sent=%d longest=%d seconds=%.1f p50=%.2fms p95=%.2fms p99=%.2fms max=%.1fms first_tenth_p50=%.2f last_tenth_p50=%.2f",
                     keys, sent, longest, seconds, p(0.5), p(0.95), p(0.99), sorted.last ?? 0, early, late))
        for (k, v) in slow.sorted(by: { $0.key < $1.key }) {
            let x = v.sorted()
            print(String(format: "STRESS op %@ n=%d p50=%.1f p95=%.1f max=%.1f", k, x.count, x[x.count / 2], x[x.count * 95 / 100], x.last ?? 0))
        }
        print("STRESS worst \(worst)")
        print("STRESS caches peak rows=\(most.0) ids=\(most.1) ngrams=\(most.2) steps_with_candidates=\(withCandidates)")
        XCTAssertGreaterThan(withCandidates, sent / 2, "真的有候選字")
        print("STRESS memory " + memory.map { String(format: "%.0f", $0) }.joined(separator: " "))
        XCTAssertLessThan(late, early * 4 + 2, "用越久越慢")
        if memory.count >= 8, memory[1] > 0 { XCTAssertLessThan(memory.last! - memory[2], 40, "記憶體一直漲") }
    }

    private static func residentMB() -> Double {
        #if os(Linux)
        guard let s = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8), let pages = Double(s.split(separator: " ")[1]) else { return 0 }
        return pages * 4096 / 1_048_576
        #else
        return 0
        #endif
    }

    static func dictionary() -> String? {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let p = url.appendingPathComponent("Keyboard/Resources/zhuyin.sqlite").path
            if FileManager.default.fileExists(atPath: p) { return p }
            url.deleteLastPathComponent()
        }
        return nil
    }
}

extension StressTests {
    /// 一直打、都不送出：句子越長，每按一個鍵要算多久。不能越長越慢到跟不上手指
    func testLongSentenceStaysFast() throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let sentences = ["ㄨㄛㄇㄣㄐㄧㄣㄊㄧㄢㄨㄢㄕㄤㄑㄩㄔㄈㄢㄏㄠㄅㄨㄏㄠ", "ㄗㄨㄟㄐㄧㄣㄊㄧㄢㄑㄧㄅㄧㄢㄌㄥㄌㄜㄧㄠㄐㄧㄉㄜㄉㄨㄛㄔㄨㄢㄧㄈㄨ",
                         "ㄨㄛㄕㄨㄛㄉㄜㄕㄕㄨㄨㄟㄕㄣㄇㄜㄋㄧㄕㄚㄅㄨㄅㄨㄓㄉㄠ", "ㄇㄧㄥㄊㄧㄢㄗㄠㄕㄤㄐㄧㄉㄧㄢㄐㄧㄢㄇㄧㄢ"]
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")))
        let s = ZhuyinSession()
        s.engine = engine
        s.composer.validPrefixes = engine.syllablePrefixes()
        s.composer.validSyllables = engine.completeSyllables()
        var groups: [Int: [Double]] = [:], i = 0
        let began = ProcessInfo.processInfo.systemUptime
        while s.composer.readings.count < 110, ProcessInfo.processInfo.systemUptime - began < 40 {
            for c in sentences[i % sentences.count] {
                if ProcessInfo.processInfo.systemUptime - began > 40 { break }
                _ = s.type(c)
                let t = ProcessInfo.processInfo.systemUptime
                s.refresh(context: "")
                groups[s.composer.readings.count / 10, default: []].append((ProcessInfo.processInfo.systemUptime - t) * 1000)
            }
            i += 1
        }
        // 一段一段從前面選字（每選一次就學一次）：剩下的句子重新算要多久
        var picks: [Double] = []
        while s.composer.readings.count > 40, picks.count < 12 {
            _ = s.pick(min(1, s.candidates.count - 1), learn: true)
            let t = ProcessInfo.processInfo.systemUptime
            s.refresh(context: "")
            picks.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
        }
        let sorted = picks.sorted()
        print(String(format: "STRESS pick in long sentence n=%d p50=%.0fms max=%.0fms", picks.count, sorted.isEmpty ? 0 : sorted[sorted.count / 2], sorted.last ?? 0))
        for (g, v) in groups.sorted(by: { $0.key < $1.key }) {
            let x = v.sorted()
            XCTAssertLessThan(x[x.count / 2], 1000, "句子長到 \(g * 10) 個字時跟不上打字")
            print(String(format: "STRESS length %3d+ p50=%.1fms p95=%.1fms max=%.1fms", g * 10, x[x.count / 2], x[x.count * 95 / 100], x.last ?? 0))
        }
    }

    /// 只算新打的部分，結果要和整句重算一模一樣
    func testReusedSegmentationMatchesFullOne() throws {
        guard let path = Self.dictionary(), let a = SQLiteDB(path: path), let b = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        func session(_ db: SQLiteDB) -> (ZhuyinSession, ZhuyinEngine) {
            let e = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil)), s = ZhuyinSession()
            s.engine = e
            s.composer.validPrefixes = e.syllablePrefixes()
            s.composer.validSyllables = e.completeSyllables()
            return (s, e)
        }
        let (warm, _) = session(a), (cold, coldEngine) = session(b)
        var now = 0.0
        warm.clock = { now }
        cold.clock = { now }
        var steps = 0
        // 有聲調、沒聲調、只打聲母，中間刪掉幾個再重打，也換前文
        for (i, keys) in ["ㄨㄛˇㄇㄣ˙ㄐㄧㄣㄊㄧㄢㄨㄢˇㄕㄤˋㄑㄩˋ", "ㄨㄛㄕㄨㄛㄉㄜㄕㄨㄎㄜㄋㄞㄏㄜ", "ㄇㄍㄒㄋㄏㄨㄇ", "ㄅㄨㄧㄠㄊㄞㄨㄢ←←←ㄨㄢˇㄕㄨㄟˋㄌㄚ"].enumerated() {
            let context = ["", "他跟我說", "等一下", "好"][i]
            for c in keys {
                now += 0.15
                if c == "←" { _ = warm.backspace(); _ = cold.backspace() } else { _ = warm.type(c); _ = cold.type(c) }
                warm.refresh(context: context)
                coldEngine.trimCaches()
                cold.refresh(context: context)
                XCTAssertEqual(warm.composer.readings, cold.composer.readings)
                XCTAssertEqual(warm.candidates.map { $0.text }, cold.candidates.map { $0.text }, "\(keys) 打到 \(c)")
                steps += 1
            }
            XCTAssertEqual(warm.commitAll(), cold.commitAll())
        }
        XCTAssertGreaterThan(steps, 60)
        // 長句一段一段選字、邊選邊學：留著沒受影響的暫存，結果要和全部清掉重算一樣
        for keys in ["ㄨㄛˇㄇㄣ˙ㄐㄧㄣㄊㄧㄢㄨㄢˇㄕㄤˋㄑㄩˋㄔㄈㄢˋ", "ㄨㄛㄕㄨㄛㄉㄜㄕㄨㄎㄜㄋㄞㄏㄜㄅㄨㄏㄠㄏㄜ", "ㄇㄍㄒㄋㄏㄨㄇ"] {
            for c in keys {
                now += 0.15
                _ = warm.type(c)
                _ = cold.type(c)
                warm.refresh(context: "")
            }
            cold.refresh(context: "")
            var n = 0
            while warm.composer.isComposing, n < 20 {
                // 挑短的（一、兩個字），才會一直從中間接著算
                guard let i = warm.candidates.firstIndex(where: { $0.span <= 1 + n % 2 }) ?? warm.candidates.indices.last else { break }
                let x = warm.pick(i, learn: true), y = cold.pick(i, learn: true)
                XCTAssertEqual(x, y)
                coldEngine.trimCaches()
                warm.refresh(context: x)
                cold.refresh(context: y)
                XCTAssertEqual(warm.candidates.map { $0.text }, cold.candidates.map { $0.text }, "\(keys) 第 \(n) 次選字後")
                n += 1
            }
            _ = warm.commitAll()
            _ = cold.commitAll()
            XCTAssertGreaterThan(n, 1)
        }
    }

    /// 改中間的注音、改聲調、移除詞、選後面的候選、重複的字、1 到 180 個音節：
    /// 每一步的候選（字、用幾個音、種類、讀音）都要和重新算的一樣
    func testReusedSegmentationMatchesAfterEveryKindOfEdit() throws {
        guard let path = Self.dictionary(), let a = SQLiteDB(path: path), let b = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        func session(_ db: SQLiteDB) -> ZhuyinSession {
            let e = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil)), s = ZhuyinSession()
            s.engine = e
            s.composer.validPrefixes = e.syllablePrefixes()
            s.composer.validSyllables = e.completeSyllables()
            return s
        }
        let warm = session(a), cold = session(b)
        var now = 0.0, steps = 0
        warm.clock = { now }
        cold.clock = { now }
        func check(_ what: String, context: String = "") {
            warm.refresh(context: context)
            cold.engine?.trimCaches()
            cold.refresh(context: context)
            XCTAssertEqual(warm.composer.readings, cold.composer.readings, what)
            XCTAssertEqual(warm.candidates, cold.candidates, what)
            steps += 1
        }
        func both(_ f: (ZhuyinSession) -> Void) { now += 0.15; f(warm); f(cold) }
        func type(_ keys: String) { for c in keys { both { _ = $0.type(c) } } }
        type("ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧˋㄏㄣˇㄏㄠˇ"); check("打完")
        // 第一個、中間、最後一個音：移過去刪掉再補別的，再移回最後面
        for back in [14, 9, 2] {
            both { _ = $0.moveCursor(-back) }; check("移到中間 \(back)")
            both { _ = $0.backspace() }; check("刪 \(back)")
            type("ㄢ"); check("插 \(back)")
            both { _ = $0.moveCursor(99) }; check("移回去 \(back)")
        }
        both { _ = $0.backspace() }; check("刪聲調")
        type("ˋ"); check("換聲調")
        check("換前文", context: "他跟我說")
        // 選不是第一個的候選、移除一個詞，馬上再打同樣的
        for round in 0..<3 {
            let i = min(2, warm.candidates.count - 1)
            both { _ = $0.pick(i, learn: true) }
            check("選後面的 \(round)")
        }
        both { _ = $0.commitAll() }
        both { $0.engine?.block(phrase: "天氣") }
        type("ㄊㄧㄢㄑㄧˋ"); check("移除之後")
        both { $0.engine?.unblock(phrase: "天氣") }; check("找回之後")
        both { _ = $0.commitAll() }
        type("ㄏㄚㄏㄚㄏㄚㄏㄚㄉㄨㄟˋㄉㄨㄟˋㄉㄨㄟˋ"); check("重複的字")
        both { _ = $0.commitAll() }
        // 一路打到很長：在 1、2、50、180 個音節前後逐鍵比
        for n in 1...180 {
            type(["ㄨㄛˇ", "ㄇㄣ˙", "ㄑㄩˋ", "ㄔ", "ㄈㄢˋ"][n % 5])
            if n <= 2 || (49...51).contains(n) || n >= 179 { check("\(n) 個音節") } else if n % 10 == 0 { warm.refresh(context: ""); cold.refresh(context: "") }
        }
        XCTAssertGreaterThan(steps, 25)
    }

    /// 畫面上還是上一拍的候選，手指就點下去：不能套到新打的注音上
    func testStaleCandidateIsNotAppliedToNewKeys() throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let e = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil)), s = ZhuyinSession()
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        func type(_ keys: String) { for c in keys { _ = s.type(c) } }
        // ㄋㄧ 的「你」，點的時候已經變成 ㄋㄧㄠ：不送，也不能吃掉打好的注音
        type("ㄋㄧ"); s.refresh(context: "")
        XCTAssertTrue(s.isCurrent(0))
        type("ㄠ")
        let typed = s.composer.readings
        XCTAssertFalse(s.isCurrent(0))
        XCTAssertEqual(s.pick(0, learn: true), "")
        XCTAssertEqual(s.composer.readings, typed)
        s.refresh(context: "")
        XCTAssertNotEqual(s.pick(0, learn: true), "", "重新查過就可以選")
        _ = s.commitAll()
        // 前面那個音已經打完：後面多打一個，點的還是同一個字
        type("ㄋㄧˇ"); s.refresh(context: "")
        let first = s.candidates[0].text
        type("ㄏ")
        XCTAssertEqual(s.pick(0, learn: true), first)
        XCTAssertEqual(s.composer.readings.count, 1)
    }

    private func session(learned: [(String, String)] = []) throws -> ZhuyinSession {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let model = UserPhraseModel(fileURL: nil), s = ZhuyinSession()
        for (r, p) in learned { model.record(reading: r, phrase: p, chosen: true) }
        let e = ZhuyinEngine(db: db, userModel: model)
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        return s
    }

    private func learned(_ s: ZhuyinSession) throws -> NSDictionary {
        let data = try XCTUnwrap(s.engine).backupLearning().data
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    /// 最後一個鍵打完還沒查候選就送出（標點、貼上、換語言）：要送照新的注音選的字，學到的也要一樣
    func testSendingRightAfterAKeyUsesWhatWasTyped() throws {
        for (shown, more) in [("ㄋㄧ", "ㄠ"), ("ㄋㄧ", "ˋ"), ("ㄅㄨㄧㄠㄊㄞㄨㄢㄕㄨ", "ㄟˇ"), ("ㄉㄢˋㄍ", "ㄠ"), ("ㄓㄣㄉㄜㄕㄨ", "ㄎㄜ")] {
            let quick = try session(), slow = try session()
            for c in shown { _ = quick.type(c); _ = slow.type(c) }
            quick.refresh(context: "")
            let old = quick.candidates.first?.text
            for c in more { _ = quick.type(c); _ = slow.type(c) }
            slow.refresh(context: "")
            let want = slow.commitAll(), got = quick.commitAll(context: "")
            XCTAssertEqual(got, want, "\(shown)＋\(more)")
            if more == "ㄠ", shown == "ㄋㄧ" { XCTAssertNotEqual(got, old) }
            XCTAssertEqual(try learned(quick), try learned(slow), "學到的要一樣")
        }
    }

    /// 背景查詢還沒回來就又打字、刪字、移動游標：過期的結果不能改到正在打的注音；最後的候選、送出、學到的都和同步查一樣
    func testLateLookupNeverTouchesNewerTyping() throws {
        let live = try session(), plain = try session(), e = try XCTUnwrap(live.engine)
        func look(_ context: String = "") -> ZhuyinSession.Lookup { ZhuyinSession.lookup(live.composer, cursor: live.cursor, engine: e, context: context) }
        func both(_ f: (ZhuyinSession) -> Void) { f(live); f(plain) }
        var rejected = 0
        let edits: [(String, (ZhuyinSession) -> Void)] = [
            ("再打", { _ = $0.type("ㄋ") }), ("刪掉", { _ = $0.backspace() }), ("游標進去", { _ = $0.moveCursor(-3) }),
            ("中間插", { _ = $0.type("ˋ") }), ("中間刪", { _ = $0.backspace() }), ("游標回來", { _ = $0.moveCursor(99) }),
        ]
        both { s in for c in "ㄓㄣㄉㄜㄕㄨㄎㄜㄋㄞㄏㄜ" { _ = s.type(c) } }
        for (what, edit) in edits {
            let late = look()                // 查的時候是舊的
            both(edit)
            let keys = live.composer.keys, cursor = live.cursor
            XCTAssertFalse(live.apply(late), what)
            XCTAssertEqual(live.composer.keys, keys, what)
            XCTAssertEqual(live.cursor, cursor, what)
            rejected += 1
            XCTAssertTrue(live.apply(look("他說")), what)
            plain.refresh(context: "他說")
            XCTAssertEqual(live.composer.keys, plain.composer.keys, what)
            XCTAssertEqual(live.candidates, plain.candidates, what)
        }
        XCTAssertEqual(rejected, edits.count)
        XCTAssertEqual(live.pick(1, learn: true), plain.pick(1, learn: true))
        XCTAssertTrue(live.apply(look("他說")))
        plain.refresh(context: "他說")
        XCTAssertEqual(live.commitAll(), plain.commitAll())
        XCTAssertEqual(try learned(live), try learned(plain))
    }

    /// 注音沒變、前文變了（App 插了字、換了輸入框）：送出前照新的前文重查；前文只是長度不同就不用
    func testContextChangeMakesCandidatesStale() throws {
        var differs = 0
        for keys in ["ㄅㄚ", "ㄌㄜ", "ㄅㄚㄇㄣ", "ㄗㄞ", "ㄕ", "ㄉㄜ"] {
            for (old, new) in [("", "他把"), ("我們去吃", "快一點"), ("今天很", "")] {
                let moved = try session(), plain = try session()
                for c in keys { _ = moved.type(c); _ = plain.type(c) }
                moved.refresh(context: old)
                let shown = moved.candidates
                XCTAssertTrue(moved.isFresh(after: "前面很長的一段字" + old) || old.count < 3)
                XCTAssertFalse(moved.isFresh(after: new))
                plain.refresh(context: new)
                if shown != plain.candidates { differs += 1 }
                XCTAssertEqual(moved.commitAll(context: new), plain.commitAll(context: new), keys)
                XCTAssertEqual(try learned(moved), try learned(plain), keys)
            }
        }
        XCTAssertGreaterThan(differs, 0, "前文沒有影響的話這個測試就沒有意義")
    }

    /// 和模擬器壓力測試一樣的按鍵順序，從空的暫存開始：每按一下查幾次字典、算多久。
    /// 手機查一次字典比電腦慢得多，所以限制的是次數
    func testSameKeysAsTheScreenTestKeepQueriesLow() throws {
        let words = ["ㄋㄧˇㄏㄠˇ", "ㄨㄛㄇㄣㄑㄩㄔㄈㄢ", "ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧㄏㄣㄏㄠ", "ㄗㄞˋㄌㄨˋㄕㄤˋ", "ㄅㄨㄧㄠㄊㄞㄨㄢㄕㄨㄟ", "ㄒㄧㄝˋㄒㄧㄝˋㄋㄧˇ", "ㄉㄢˋㄍㄠ", "ㄇㄍㄒ", "ㄎㄜˇㄧˇㄇㄚ˙"]
        let s = try session(), e = try XCTUnwrap(s.engine)
        var seed: UInt64 = 20270102
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        WaitTrace.on = true
        defer { WaitTrace.on = false }
        var key = 0, text = "", steps: [(queries: Int, ms: Double, what: String)] = []
        func step(_ what: String, _ f: () -> Void) {
            let q = WaitTrace.totals.queries, t = WaitTrace.now(), n = s.composer.readings.count
            f()
            steps.append((WaitTrace.totals.queries - q, WaitTrace.now() - t, "\(what) \(n)音節 第\(key)鍵"))
        }
        func context() -> String { String(text.suffix(20)) }
        // 有個音沒有對應的字就不送、整串留著：人會刪掉它，這裡也刪（不刪的話見下一項）
        func clearIfStuck() { if s.missing != nil { while s.composer.isComposing, s.backspace() {} } }
        while key < 900 {
            for c in words[next(words.count)] {
                step("打字") { text += s.type(c); s.refresh(context: context()) }
                key += 1
            }
            switch next(8) {
            case 0, 1, 2: step("選字") { text += s.pick(0, learn: true); s.refresh(context: context()); _ = e.associations(after: context()) }
            case 3: step("換行送出") { text += s.commitAll(context: context()) }
            case 4: for _ in 0..<6 { step("刪除") { if !s.backspace() { text = String(text.dropLast()) }; s.refresh(context: context()) }; key += 1 }
            case 5: step("空白") { if case .commit(let t) = s.space() { text += t }; s.refresh(context: context()) }
            case 6: step("標點") { text += s.commitAll(context: context()) + "，"; _ = e.associations(after: context()) }
            default: break
            }
            clearIfStuck()
            key += 1
        }
        let q = steps.map { $0.queries }.sorted(), ms = steps.map { $0.ms }.sorted()
        print(String(format: "STRESS queries steps=%d total=%d p50=%d p95=%d p99=%d max=%d ms p50=%.1f p95=%.1f p99=%.1f max=%.1f",
                     q.count, q.reduce(0, +), q[q.count / 2], q[q.count * 95 / 100], q[q.count * 99 / 100], q[q.count - 1],
                     ms[ms.count / 2], ms[ms.count * 95 / 100], ms[ms.count * 99 / 100], ms[ms.count - 1]))
        for x in steps.sorted(by: { $0.queries > $1.queries }).prefix(8) { print(String(format: "STRESS most queries %d %.1fms ", x.queries, x.ms) + x.what) }
        for x in steps.sorted(by: { $0.ms > $1.ms }).prefix(8) { print(String(format: "STRESS longest %d %.1fms ", x.queries, x.ms) + x.what) }
        // 以前暫存滿了就整個清空，詞要一筆一筆重查：這一串要查 31 萬次，最多的一下 9297 次
        XCTAssertLessThan(q.reduce(0, +), 60_000)
        XCTAssertLessThan(q[q.count - 1], 2_500)
    }

    /// 第一個音沒有對應的字、一直送不出去，後面還一直打到 200 個音：不能越來越慢，刪掉那個音就全部送得出去
    func testVeryLongUnsentTextStaysUsable() throws {
        let s = try session()
        WaitTrace.on = true
        defer { WaitTrace.on = false }
        for c in "ㄇˇ" { _ = s.type(c) }
        let words = ["ㄋㄧˇㄏㄠˇ", "ㄐㄧㄣㄊㄧㄢㄊㄧㄢㄑㄧˋㄏㄣˇㄏㄠˇ", "ㄗㄞˋㄌㄨˋㄕㄤˋ", "ㄒㄧㄝˋㄒㄧㄝˋㄋㄧˇ"]
        var most = 0, slow = 0, n = 0
        while s.composer.readings.count < 200 {
            for c in words[n % words.count] {
                let q = WaitTrace.totals.queries, t = WaitTrace.now()
                XCTAssertEqual(s.type(c), "")
                s.refresh(context: "")
                most = max(most, WaitTrace.totals.queries - q)
                if WaitTrace.now() - t > 300 { slow += 1 }
            }
            n += 1
        }
        print("STRESS unsent syllables=\(s.composer.readings.count) most=\(most) over300ms=\(slow)")
        XCTAssertLessThan(most, 2_500)
        XCTAssertLessThan(slow, 5)
    }

    /// 換了輸入框：前一個框選過的字不能和這裡的接成一個詞；沒換的話要接
    func testPicksAreNotJoinedAcrossTextFields() throws {
        let word = ["ㄍㄨㄛˊ", "ㄐㄧㄚ"]
        for moved in [false, true] {
            for commits in [false, true] {
                let s = try session(), e = try XCTUnwrap(s.engine)
                for c in "ㄍㄨㄛˊㄐㄧㄚ" { _ = s.type(c) }
                s.refresh(context: "")
                XCTAssertEqual(s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "國" }), learn: true), "國")
                s.contextMoved(to: moved ? "" : "國", elsewhere: moved)
                s.refresh(context: moved ? "" : "國")
                let last = commits ? s.commitAll() : s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "家" }), learn: true)
                XCTAssertEqual(last, "家")
                XCTAssertEqual(e.wasPicked(readings: word, text: "國家"), !moved, "moved=\(moved) commits=\(commits)")
            }
        }
    }

    /// 輪流打好幾組候選很多的聲母，暫存一直換批：詞和清單要一起留、一起丟，不能又變成一筆一筆重查
    func testSwitchingBetweenBigListsDoesNotRefetchRows() throws {
        let s = try session(), e = try XCTUnwrap(s.engine)
        let groups = ["ㄕㄐ", "ㄅㄒ", "ㄉㄕ", "ㄓㄍ", "ㄐㄕ", "ㄒㄕ", "ㄕㄉ", "ㄅㄕ", "ㄍㄓ", "ㄏㄕ"]
        WaitTrace.on = true
        defer { WaitTrace.on = false }
        var most = 0, total = 0, peak = (rows: 0, ids: 0), memory: [Double] = [Self.residentMB()]
        for _ in 0..<12 {
            for g in groups {
                let q = WaitTrace.totals.queries
                for c in g { _ = s.type(c); s.refresh(context: "") }
                let n = WaitTrace.totals.queries - q, c = e.cacheCounts
                most = max(most, n); total += n
                peak = (max(peak.rows, c.rows), max(peak.ids, c.ids))
                while s.composer.isComposing { _ = s.backspace() }
                s.refresh(context: "")
            }
            memory.append(Self.residentMB())
        }
        print("STRESS big lists total=\(total) most=\(most) peak_rows=\(peak.rows) peak_ids=\(peak.ids) memory=\(memory.map { Int($0) })")
        XCTAssertLessThan(most, 500)
        XCTAssertLessThanOrEqual(peak.ids, 110_000)
    }

    /// 同一個輸入框，前面選的字已經不在游標前面：不接；看不到前文的 App 照常學
    func testPicksAreNotJoinedWhenThePreviousPartIsGone() throws {
        for (before, joined) in [("中國", true), ("", false), ("國很大", false), (nil, true)] as [(String?, Bool)] {
            let s = try session(), e = try XCTUnwrap(s.engine)
            for c in "ㄍㄨㄛˊㄐㄧㄚ" { _ = s.type(c) }
            s.refresh(context: "")
            _ = s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "國" }), learn: true)
            s.contextMoved(to: before ?? "", elsewhere: false, before: before)
            s.refresh(context: before ?? "")
            XCTAssertEqual(s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "家" }), learn: true), "家")
            XCTAssertEqual(e.wasPicked(readings: ["ㄍㄨㄛˊ", "ㄐㄧㄚ"], text: "國家"), joined, before ?? "看不到")
        }
        // 分開打的兩個字（夏、夏）也一樣
        for (before, joined) in [("夏", true), ("夏天", false)] {
            let s = try session(), e = try XCTUnwrap(s.engine)
            for (n, context) in ["", before].enumerated() {
                for c in "ㄒㄧㄚˋ" { _ = s.type(c) }
                s.refresh(context: context)
                s.contextMoved(to: context, elsewhere: false, before: n == 0 ? nil : context)
                _ = s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "夏" }), learn: true)
            }
            XCTAssertEqual(e.wasPicked(readings: ["ㄒㄧㄚˋ", "ㄒㄧㄚˋ"], text: "夏夏"), joined, before)
        }
    }

    /// 先選「國」再選「家」，中間發生各種事：該接成「國家」的要接，不該接的不接
    func testJoiningAcrossWhatHappensInTheApp() throws {
        typealias Step = (ZhuyinSession) -> Void
        let cases: [(String, String?, Bool, Step)] = [
            ("App 還沒更新", "", true, { _ in }),
            ("更新了", "國", true, { $0.noticed("國") }),
            ("看到之後整欄清空", "", false, { $0.noticed("國"); $0.noticed("") }),
            ("看到之後游標移到別處", "別的字", false, { $0.noticed("國") }),
            ("沒看到更新就移走", "別的字", false, { _ in }),
            ("從來看不到前文", nil, true, { $0.noticed(nil) }),
            ("看不到前文，但在鍵盤上刪了字或移了游標", nil, false, { $0.breakWord() }),
        ]
        for (name, before, joined, happens) in cases {
            let s = try session(), e = try XCTUnwrap(s.engine)
            for c in "ㄍㄨㄛˊㄐㄧㄚ" { _ = s.type(c) }
            s.refresh(context: "")
            let first: String? = before == nil ? nil : ""
            s.contextMoved(to: "", elsewhere: false, before: first)
            _ = s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "國" }), learn: true)
            happens(s)
            s.contextMoved(to: before ?? "", elsewhere: false, before: before)
            s.refresh(context: before ?? "")
            XCTAssertEqual(s.pick(try XCTUnwrap(s.candidates.firstIndex { $0.text == "家" }), learn: true), "家")
            XCTAssertEqual(e.wasPicked(readings: ["ㄍㄨㄛˊ", "ㄐㄧㄚ"], text: "國家"), joined, name)
            XCTAssertTrue(e.wasPicked(readings: ["ㄐㄧㄚ"], text: "家"), name + "：單一個字照常學")
        }
    }
}
