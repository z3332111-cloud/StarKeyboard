import XCTest
@testable import KeyboardCore

/// 學習分級（GPT 交叉審查 P0-1、P1-8）：自己點選 > 自己按送出接受 > 鍵盤自動記。
/// 還有合併存檔（P0-3）、清理時一起清索引（P1-5）。
final class LearningTierTests: XCTestCase {
    private func engine(_ m: UserPhraseModel) throws -> ZhuyinEngine {
        guard let url = TypingHabitTests.dictionaryURL(), let db = SQLiteDB(path: url.path) else {
            throw XCTSkip("沒有 zhuyin.sqlite")
        }
        return ZhuyinEngine(db: db, userModel: m)
    }

    private func session(_ e: ZhuyinEngine, _ keys: String) -> ZhuyinSession {
        let s = ZhuyinSession()
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        for ch in keys { _ = s.type(ch) }
        s.refresh(context: "")
        return s
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tier-\(UUID().uuidString).json")
    }

    /// 同音詞：A 鍵盤自動記了 10 次，B 自己點選 2 次 → B 排前面
    func testPickedBeatsAutoEvenWithFewerCounts() throws {
        let m = UserPhraseModel(fileURL: nil)
        for _ in 0..<10 { m.record(reading: "ㄐㄧㄠˋ-ㄕˋ", phrase: "教室") }
        for _ in 0..<2 { m.record(reading: "ㄐㄧㄠˋ-ㄕ", phrase: "教師", chosen: true) }
        let e = try engine(m)
        let list = session(e, "ㄐㄧㄠㄕ").candidates.map { $0.text }
        XCTAssertEqual(list.first, "教師", "\(list.prefix(5))")
        XCTAssertEqual(list.dropFirst().first, "教室")
        // 簡拼也一樣
        XCTAssertEqual(session(e, "ㄐㄕ").candidates.first?.text, "教師")
    }

    /// Dot 實測：完整注音選過國安局，再打 ㄍㄢㄐ（ㄍㄢ 要拆成 ㄍ＋ㄢ）只排第二。選過的要第一個
    func testPickedSplitWordComesFirstForInitials() throws {
        let m = UserPhraseModel(fileURL: nil)
        let e = try engine(m)
        let s = session(e, "ㄍㄨㄛˊㄢㄐㄩˊ")
        guard let i = s.candidates.firstIndex(where: { $0.text == "國安局" }) else { return XCTFail("沒有國安局") }
        _ = s.pick(i, learn: true)
        XCTAssertEqual(session(e, "ㄍㄢㄐ").candidates.first?.text, "國安局")
    }

    /// 使用者回報：注音容易被拆開、組不成一個字。選過「動物、食物、是我」之後，打 ㄉㄨ、ㄕㄨ、ㄕㄨㄛ 還是一個字，句子裡也一樣
    func testLearnedWordsDoNotBreakASyllableApart() throws {
        for times in [1, 3, 20] {
            let m = UserPhraseModel(fileURL: nil)
            for (r, p) in [("ㄉㄨㄥˋ-ㄨˋ", "動物"), ("ㄕˊ-ㄨˋ", "食物"), ("ㄕˋ-ㄨㄛˇ", "是我"), ("ㄎㄜˇ-ㄞˋ", "可愛"), ("ㄗˋ-ㄨㄛˇ", "自我")] {
                for _ in 0..<times { m.record(reading: r, phrase: p, tier: .picked) }
            }
            let e = try engine(m)
            for (keys, want) in [("ㄕㄨ", "書"), ("ㄕㄨㄛ", "說"), ("ㄎㄞ", "開"), ("ㄨㄛㄑㄩㄎㄢㄕㄨ", "我去看書"), ("ㄨㄛㄇㄞㄕㄨ", "我買書"),
                                 ("ㄋㄧㄕㄨㄛㄕㄣㄇㄜ", "你說什麼"), ("ㄊㄧㄥㄨㄛㄕㄨㄛ", "聽我說"), ("ㄎㄨㄞㄉㄧㄢㄗㄨㄛ", "快點做")] {
                XCTAssertEqual(session(e, keys).candidates.first?.text, want, "選過 \(times) 次，打 \(keys)")
            }
            let du = session(e, "ㄉㄨ")
            XCTAssertEqual(du.composer.readings, ["ㄉㄨ*"])
            XCTAssertEqual(du.candidates.first?.text.count, 1)
            XCTAssertEqual(du.candidates.dropFirst().first?.text, "動物", "選過的詞還在旁邊")
            // 真的要打那些詞也還打得出來：不打聲調在前幾個，打聲調就是第一個
            let shu = session(e, "ㄕㄨ").candidates.prefix(4).map { $0.text }
            XCTAssertTrue(shu.contains("食物"), "\(shu)")
            XCTAssertEqual(session(e, "ㄕˊㄨˋ").candidates.first?.text, "食物")
            // 聲調都打了，最近選的「是我」也不能跑進來
            for _ in 0..<3 { m.record(reading: "ㄕˋ-ㄨㄛˇ", phrase: "是我", tier: .picked) }
            let typed = session(e, "ㄕˊㄨˋ").candidates.map { $0.text }
            XCTAssertEqual(typed.first, "食物"); XCTAssertFalse(typed.prefix(8).contains("是我"), "\(typed.prefix(8))")
            XCTAssertEqual(session(e, "ㄕˋㄨㄛˇ").candidates.first?.text, "是我")
            XCTAssertEqual(session(e, "ㄨㄢㄢ").candidates.first?.text, "晚安")
            // 真的是兩個字的照樣拆得開
            XCTAssertEqual(session(e, "ㄓㄜㄕㄨㄛㄉㄜ").candidates.first?.text, "這是我的")
        }
    }

    /// 自己按送出接受的，排在自動記的前面、自己點選的後面
    func testAcceptedSitsBetweenPickedAndAuto() {
        let m = UserPhraseModel(fileURL: nil)
        for _ in 0..<5 { m.record(reading: "ㄅ*-ㄅ*", phrase: "自動") }
        m.record(reading: "ㄅ*-ㄅ*", phrase: "接受", tier: .accepted)
        m.record(reading: "ㄅ*-ㄅ*", phrase: "點選", tier: .picked)
        let names = ["自動", "接受", "點選"].sorted { a, b in
            UserPhraseModel.ranks(m.preference(reading: "ㄅ*-ㄅ*", phrase: a), before: m.preference(reading: "ㄅ*-ㄅ*", phrase: b)) ?? false
        }
        XCTAssertEqual(names, ["點選", "接受", "自動"])
        // 等級只會往上升：點選過的，之後被自動記到也還是點選
        m.record(reading: "ㄅ*-ㄅ*", phrase: "點選")
        XCTAssertEqual(m.preference(reading: "ㄅ*-ㄅ*", phrase: "點選").tier, .picked)
    }

    /// 點了前面的字、剩下的按送出：點的字是「點選」，整個詞是「接受」；沒點任何字直接送出只是「自動」
    func testPickThenReturnMarksWholeWordAccepted() throws {
        let m = UserPhraseModel(fileURL: nil)
        let e = try engine(m)
        let s = session(e, "ㄋㄧˇㄏㄠˇㄇㄚ˙")
        let all = s.composer.readings
        guard let i = s.candidates.firstIndex(where: { $0.text == "你" }) else { return XCTFail("沒有「你」") }
        _ = s.pick(i, learn: true)
        s.refresh(context: "")
        let rest = s.commitAll()
        XCTAssertEqual(m.preference(reading: ZhuyinEngine.learnKey(all.prefix(1)), phrase: "你").tier, .picked)
        XCTAssertEqual(m.preference(reading: ZhuyinEngine.learnKey(all), phrase: "你" + rest).tier, .accepted)

        let plain = UserPhraseModel(fileURL: nil)
        let e2 = try engine(plain)
        let s2 = session(e2, "ㄋㄧˇㄏㄠˇ")
        let key = ZhuyinEngine.learnKey(s2.composer.readings)
        let sent = s2.commitAll()
        let pref = plain.preference(reading: key, phrase: sent)
        XCTAssertGreaterThan(pref.count, 0)
        XCTAssertEqual(pref.tier, .auto, "沒點過字直接送出不算接受")
    }

    /// 等級要存進檔案；沒有 accepted 欄的舊檔照樣讀得到
    func testTiersSurviveSaveAndOldFilesStillLoad() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let m = UserPhraseModel(fileURL: url)
        m.record(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏", tier: .accepted)
        m.record(reading: "ㄇㄠ-ㄇㄧ", phrase: "貓咪", tier: .picked)
        let again = UserPhraseModel(fileURL: url)
        XCTAssertEqual(again.preference(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏").tier, .accepted)
        XCTAssertEqual(again.preference(reading: "ㄇㄠ-ㄇㄧ", phrase: "貓咪").tier, .picked)

        let old = #"{"counts":{"ㄋㄧˇ-ㄏㄠˇ":{"你好":3},"":{"你好":3}},"recency":{},"clock":3,"chosen":["ㄋㄧˇ-ㄏㄠˇ\t你好"]}"#
        try Data(old.utf8).write(to: url)
        let legacy = UserPhraseModel(fileURL: url)
        XCTAssertEqual(legacy.loadState, .loaded)
        XCTAssertEqual(legacy.preference(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "你好").tier, .picked)
    }

    /// 合併存檔：一口氣記很多次，最後存下來的就是最新的狀態
    func testCoalescedSavesKeepLatestState() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let m = UserPhraseModel(fileURL: url, asynchronousWrites: true)
        for i in 0..<300 { m.record(reading: "ㄅㄚ-ㄅㄚ\(i)", phrase: "詞\(i)") }
        m.block("詞5")
        m.flushPendingWrites()
        let again = UserPhraseModel(fileURL: url)
        XCTAssertEqual(again.summary().count, 299)
        XCTAssertTrue(again.isBlocked("詞5"))
        XCTAssertTrue(again.hasExact(reading: "ㄅㄚ-ㄅㄚ299", phrase: "詞299"))
    }

    /// 清理、移除詞的時候，讀音索引一起清掉，不會一直長
    func testIndexShrinksWithTrimAndForget() {
        let m = UserPhraseModel(fileURL: nil)
        m.entryLimit = 100
        for i in 0..<20_000 { m.record(reading: "ㄅㄚ-ㄅㄚ\(i)", phrase: "詞\(i)") }
        // 每個詞：完整讀音＋簡拼兩格；簡拼大家共用同一個
        XCTAssertLessThanOrEqual(m.indexedReadings, 110)
        m.record(reading: "ㄇㄠ-ㄇㄧ", phrase: "貓咪", chosen: true)
        let withCat = m.indexedReadings
        m.block("貓咪")
        XCTAssertEqual(m.indexedReadings, withCat - 2, "貓咪的完整讀音和簡拼都要拿掉")
        // 拿掉索引之後照樣查得到、不會閃退
        _ = m.phrases(for: "ㄇ*-ㄇ*")
        _ = m.preference(reading: "ㄇ*-ㄇ*", phrase: "貓咪")
        m.reset()
        XCTAssertEqual(m.indexedReadings, 0)
    }
}
