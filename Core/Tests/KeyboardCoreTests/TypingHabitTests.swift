import XCTest
@testable import KeyboardCore

/// 使用者回報過的打字情境（要有打包流程產生的 zhuyin.sqlite 才會跑）。
final class TypingHabitTests: XCTestCase {
    private func engine() throws -> ZhuyinEngine {
        guard let url = Self.dictionaryURL(), let db = SQLiteDB(path: url.path) else {
            throw XCTSkip("沒有 zhuyin.sqlite，略過打字習慣測試")
        }
        return ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
    }

    private func session(_ e: ZhuyinEngine, _ keys: String, context: String = "") -> ZhuyinSession {
        let s = ZhuyinSession()
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        for ch in keys { _ = s.type(ch) }
        s.refresh(context: context)
        return s
    }

    /// ↵ 完整路徑：自己挑過的詞，存檔、鍵盤重新開始後再打一次，按 ↵ 送出的就是它，而且和候選第一個一樣
    func testReturnKeySendsThePickedWordAfterReopening() throws {
        guard let dict = Self.dictionaryURL() else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("learned.json")
        func open() throws -> ZhuyinEngine {
            ZhuyinEngine(db: try XCTUnwrap(SQLiteDB(path: dict.path)), userModel: UserPhraseModel(fileURL: file))
        }
        let typed = ["ㄨㄛㄏㄎㄒ", "ㄐㄊㄨㄢ", "ㄕˋㄕˋ", "ㄒㄧㄤㄧㄠ", "ㄏㄎㄞ", "ㄓㄉㄠ", "ㄇㄊㄧㄢ", "ㄋㄏㄠ"]
        var picked: [String: String] = [:]
        let first = try open()
        for keys in typed {
            let s = session(first, keys)
            let full = s.composer.readings.count
            // 不是第一個、整段的候選
            guard let i = s.candidates.indices.dropFirst().first(where: { s.candidates[$0].span == full && s.candidates[$0].text.count == full }) else { continue }
            picked[keys] = s.candidates[i].text
            _ = s.pick(i, learn: true)
        }
        XCTAssertGreaterThanOrEqual(picked.count, 6, "\(picked)")
        let again = try open()
        for (keys, want) in picked.sorted(by: { $0.key < $1.key }) {
            let s = session(again, keys)
            let shown = s.candidates.first?.text
            XCTAssertEqual(s.commitAll(), want, keys)
            XCTAssertEqual(shown, want, keys)
        }
        // 按 ↵ 不會把它的等級弄低：再開一次還是第一個
        let third = try open()
        for (keys, want) in picked { XCTAssertEqual(session(third, keys).candidates.first?.text, want, keys) }
        print("RETURN picked: \(picked)")
    }

    /// 單獨打的韻母（ㄢ）是完整的字「安」，前面的 ㄨㄢ 不能被當成兩個字的簡拼
    func testBareRhymeIsAWholeSyllable() throws {
        let e = try engine()
        let s = session(e, "ㄨㄢㄢ")
        XCTAssertEqual(s.composer.readings, ["ㄨㄢ*", "ㄢ*"])
        XCTAssertEqual(s.candidates.first?.text, "晚安")
        // 候選列不會再出現只吃掉 ㄨㄢ 的「晚安」（選了它再選「按」就會學成「晚安按」）
        let trap = s.candidates.filter { $0.span < 2 && $0.text.count > $0.span }.map { $0.text }
        XCTAssertTrue(trap.isEmpty, "\(trap)")
    }

    /// 打完整的 ㄉㄧ 後面接單獨的 ㄧ（一）：是「第一個」，不是把 ㄉㄧ 拆成 ㄉ＋ㄧ 的「都有一個」
    func testFullSyllableNotSplitBeforeBareMedial() throws {
        let e = try engine()
        let s = session(e, "ㄉㄧㄧㄍㄜㄔㄨㄒ")
        let first = s.candidates.first?.text ?? ""
        XCTAssertTrue(first.hasPrefix("第一個"), "\(s.composer.readings) \(s.candidates.prefix(5).map { $0.text })")
    }

    /// 前面打的是完整音節，後面只打聲母：中間的 ㄔㄨ 不拆成 ㄔ＋ㄨ（個出現，不是個吃完）
    func testFullSyllableNotSplitAfterFullSyllable() throws {
        XCTAssertEqual(ZhuyinEngine.settleSplits(["ㄍㄜ*~", "ㄔㄨ*~", "ㄒ*"]), ["ㄍㄜ*", "ㄔㄨ*", "ㄒ*"])
        // 全都是簡拼時照樣可以拆（ㄋ ㄏ ㄎㄞ：你好可愛）
        XCTAssertEqual(ZhuyinEngine.settleSplits(["ㄋ*", "ㄏ*", "ㄎㄞ*~"]), ["ㄋ*", "ㄏ*", "ㄎㄞ*~"])
    }

    /// 使用者回報：沒打聲調的「回房間」變成「會房間」、「閃退」變成「閃推」。
    /// 就算常選「會」（學過很多次），整個詞還是贏
    func testReportedPhrasesWithoutTones() throws {
        let e = try engine()
        for _ in 0..<5 {
            e.learn(readings: ["ㄏㄨㄟˋ"], text: "會")
            e.learn(readings: ["ㄏㄨㄟ*"], text: "會")
        }
        XCTAssertEqual(session(e, "ㄏㄨㄟㄈㄤㄐㄧㄢ").candidates.first?.text, "回房間")
        XCTAssertEqual(session(e, "ㄕㄢㄊㄨㄟ").candidates.first?.text, "閃退")
        XCTAssertEqual(session(e, "ㄕㄨㄚㄈㄟ").candidates.first?.text, "耍廢")
        // 只打「ㄏㄨㄟ」還是學過的「會」
        XCTAssertEqual(session(e, "ㄏㄨㄟ").candidates.first?.text, "會")
    }

    /// 同一個音連打好幾次是故意重複：晚安安安安不會被換成晚安按
    func testRepeatedSyllablesStayRepeated() throws {
        let e = try engine()
        let s = session(e, "ㄨㄢㄢㄢㄢㄢ")
        XCTAssertEqual(s.candidates.first?.text, "晚安安安安", "\(s.candidates.prefix(5).map { $0.text })")
    }

    /// 常選的單字（ㄏ 選「會」）不會把一長串的「哈哈哈」拆成「會會會」；只打一個 ㄏ 時「會」還是第一個
    func testFrequentSingleCharDoesNotBreakLongRuns() throws {
        let e = try engine()
        for _ in 0..<5 {
            e.learn(readings: ["ㄏ*"], text: "會")
            e.learn(readings: ["ㄏㄨㄟˋ"], text: "會")
        }
        for n in [2, 3, 6, 12, 13] {
            let s = session(e, String(repeating: "ㄏ", count: n))
            XCTAssertEqual(s.candidates.first?.text, String(repeating: "哈", count: n), "\(n): \(s.candidates.prefix(4).map { $0.text })")
        }
        XCTAssertEqual(session(e, "ㄏ").candidates.first?.text, "會")
    }

    /// 學過的單字在同音字裡還是會勝出（常選「妳」就是「妳」）
    func testLearnedSingleCharStillWinsAmongHomophones() throws {
        let e = try engine()
        for _ in 0..<3 { e.learn(readings: ["ㄋㄧˇ"], text: "妳") }
        XCTAssertEqual(session(e, "ㄋㄧˇ").candidates.first?.text, "妳")
        let best = e.bestSegments(["ㄋㄧˇ"]).map { $0.text }.joined()
        XCTAssertEqual(best, "妳")
    }

    /// 選過的字詞存成檔案，重新打開鍵盤（新的引擎讀同一個檔）還記得，而且排第一
    func testLearningSurvivesReopeningTheKeyboard() throws {
        guard let url = Self.dictionaryURL(), let db = SQLiteDB(path: url.path) else { throw XCTSkip("沒有字典") }
        let index = PhraseIndex.load(from: db)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("learned.json")

        let first = UserPhraseModel(fileURL: file, asynchronousWrites: true)
        let before = ZhuyinEngine(index: index, userModel: first)
        let s = session(before, "ㄌㄞˊㄕˋ")
        let pick = try XCTUnwrap(s.candidates.firstIndex { $0.text == "來" }, "\(s.candidates.prefix(8).map { $0.text })")
        _ = s.pick(pick, learn: true)
        s.refresh(context: "來")
        let next = try XCTUnwrap(s.candidates.firstIndex { $0.text == "是" })
        _ = s.pick(next, learn: true)
        first.flushPendingWrites()
        XCTAssertNil(first.summary().problem)
        XCTAssertGreaterThan(first.summary().count, 0)

        let reopened = ZhuyinEngine(index: index, userModel: UserPhraseModel(fileURL: file))
        XCTAssertEqual(session(reopened, "ㄌㄞˊㄕˋ").candidates.first?.text, "來是")
        XCTAssertEqual(session(reopened, "ㄌㄞㄕ").candidates.first?.text, "來是")
        XCTAssertTrue(reopened.userModel.summary().recent.contains("來是"))
    }

    /// 舊版學到的「晚安按」不會再蓋過晚安
    func testOldSplitLearningDoesNotWin() throws {
        let e = try engine()
        e.learn(readings: ["ㄨㄢ*~", "ㄢ*"], text: "晚安按")
        XCTAssertEqual(session(e, "ㄨㄢㄢ").candidates.first?.text, "晚安")
    }

    /// 沒打聲調時學過的詞要排前面（ㄌㄞ 後面接 ㄕ，組字器會標成可能是簡拼，以前因此對不上學習紀錄）
    func testLearnedPhraseWinsWhenTypingWithoutTones() throws {
        let e = try engine()
        e.learn(readings: ["ㄌㄞˊ", "ㄕˋ"], text: "來是")
        let s = session(e, "ㄌㄞㄕ")
        XCTAssertEqual(s.candidates.first?.text, "來是", "\(s.composer.readings) \(s.candidates.prefix(5).map { $0.text })")
    }

    /// 選過的單字、雙字詞排在第二個開始，完整符合的詞仍是第一個
    func testLearnedWordsComeRightAfterTheFullMatch() throws {
        let e = try engine()
        e.learn(readings: ["ㄨㄢˇ"], text: "晚")
        let s = session(e, "ㄨㄢˇㄢ")
        XCTAssertEqual(s.candidates.first?.text, "晚安")
        XCTAssertEqual(s.candidates.dropFirst().first?.text, "晚")
    }

    /// 聯想：不推薦地名（淡水、淡水河、淡江大學），自己打過的最前面
    func testAssociationsSkipPlacesAndPreferHabits() throws {
        let e = try engine()
        let plain = e.associations(after: "淡")
        for place in ["水", "水河", "江", "江大學", "水線"] {
            XCTAssertFalse(plain.contains(place), "\(place) in \(plain.prefix(10))")
        }
        XCTAssertTrue(plain.contains("淡"), "\(plain.prefix(10))")
        e.learn(readings: ["ㄉㄢˋ", "ㄉㄧㄥˋ"], text: "淡定")
        XCTAssertEqual(e.associations(after: "淡").first, "定")
        e.learn(readings: ["ㄉㄢˋ", "ㄕㄨㄟˇ"], text: "淡水")
        XCTAssertTrue(e.associations(after: "淡").contains("水"))
        XCTAssertTrue(PlaceNames.isPlace("淡江大學"))
        XCTAssertFalse(PlaceNames.isPlace("超市"))
        XCTAssertFalse(PlaceNames.isPlace("晚安"))
    }

    /// 使用者回報：沒打聲調時「是」＋「無」黏成 ㄕㄨ（書），成語打完整還是出不來，變成亂拼的字
    func testGluedSyllablesSplitWhenTheSentenceNeedsIt() throws {
        let e = try engine()
        XCTAssertEqual(session(e, "ㄓㄣㄉㄜㄕㄨㄎㄜㄋㄞㄏㄜ").candidates.first?.text, "真的是無可奈何")
        XCTAssertEqual(session(e, "ㄐㄧㄥㄉㄧㄓㄨㄚ").candidates.first?.text, "井底之蛙")
        XCTAssertEqual(session(e, "ㄓㄣㄉㄜㄕㄞㄅㄨㄕㄕㄡ").candidates.first?.text, "真的是愛不釋手")
        XCTAssertEqual(session(e, "ㄓㄜㄕㄨㄛㄉㄜ").candidates.first?.text, "這是我的")
    }

    /// 真的是一個字的（書、說、刷牙、輸入）不能被拆開
    func testGluedSyllablesStayTogetherForRealWords() throws {
        let e = try engine()
        for (keys, word) in [("ㄕㄨ", "書"), ("ㄕㄨㄛ", "說"), ("ㄕㄨㄚㄧㄚ", "刷牙"), ("ㄕㄨㄖㄨ", "輸入"),
                             ("ㄎㄢㄕㄨ", "看書"), ("ㄕㄨㄣㄅㄧㄢ", "順便"), ("ㄕㄜㄏㄨㄟ", "社會")] {
            XCTAssertEqual(session(e, keys).candidates.first?.text, word, keys)
        }
    }

    /// 拆開的地方記在按鍵清單裡：重新照按鍵打一次（游標編輯）還是拆開的，畫面上看不到記號
    func testGluedSplitSurvivesReplay() {
        var c = ZhuyinComposer()
        for k in "ㄕ·ㄨㄎㄜ" { if k == ZhuyinComposer.openBreak { c.breakOpen() } else { c.input(k) } }
        XCTAssertEqual(c.readings.map(ZhuyinEngine.display), ["ㄕ", "ㄨ", "ㄎㄜ"])
        var again = ZhuyinComposer()
        again.replay(c.keys)
        XCTAssertEqual(again.readings, c.readings)
        XCTAssertFalse(ZhuyinComposer.display(c.keys[...]).contains(ZhuyinComposer.openBreak))
        // 刪到拆開的地方再打，接回去
        c.backspace(); c.backspace(); c.backspace()
        c.input("ㄨ")
        XCTAssertEqual(c.readings, ["ㄕㄨ*"])
    }

    /// 使用者回報：簡拼常常跑出公眾人物的名字（ㄏㄍㄩ → 韓國瑜）。沒打過的人名不主動推薦；打過一次就會出來
    func testPeopleNamesOnlyAfterTyped() throws {
        let e = try engine()
        try XCTSkipIf(!e.knowsPeople, "舊字典沒有人名表")
        XCTAssertFalse(session(e, "ㄏㄍㄩ").candidates.prefix(10).contains { $0.text == "韓國瑜" })
        XCTAssertFalse(session(e, "ㄐㄐㄧㄨ").candidates.prefix(10).contains { $0.text == "賈靜雯" })
        // 完整打注音還是找得到
        XCTAssertTrue(session(e, "ㄏㄢˊㄍㄨㄛˊㄩˊ").candidates.prefix(5).contains { $0.text == "韓國瑜" })
        e.learn(readings: ["ㄏㄢˊ", "ㄍㄨㄛˊ", "ㄩˊ"], text: "韓國瑜", chosen: true)
        XCTAssertEqual(session(e, "ㄏㄍㄩ").candidates.first?.text, "韓國瑜")
        // 一般的簡拼不受影響
        XCTAssertTrue(session(e, "ㄇㄉㄌ").candidates.prefix(3).contains { $0.text == "麥當勞" })
    }

    /// GPT 實測：ㄍㄢㄐ 的 ㄍㄢ 被拆成 ㄍ＋ㄢ，國安局、公安局插在感覺後面。照打的音就有常用詞時，拆音長詞往後
    func testSplitReadingDoesNotPushInstitutionsAhead() throws {
        let e = try engine()
        for (keys, want, odd) in [("ㄍㄢㄐ", "感覺", "國安局"), ("ㄍㄢㄐ", "感覺", "公安局"), ("ㄍㄢㄏ", "乾旱", "國安會"),
                                  ("ㄍㄞㄐ", "改進", "古埃及")] {
            let list = session(e, keys).candidates.map { $0.text }
            XCTAssertEqual(list.first, want, keys)
            // 機關、地名沒完整打出注音就不列
            XCTAssertFalse(list.contains(odd), "\(keys) 不該有 \(odd)")
        }
        // 一般的詞（感恩節）拆音拼出來的：拿掉拆音加分，照原本多常用插進照打的詞裡，不是全部丟到最後
        let gen = session(e, "ㄍㄣㄐ").candidates.map { $0.text }
        XCTAssertEqual(gen.first, "根據")
        XCTAssertEqual(Array(gen.prefix(3)), ["根據", "跟進", "根基"], "前三個照打的詞不被拆音詞擠掉")
        XCTAssertTrue(gen.prefix(10).contains("感恩節"), "\(gen.prefix(10))")
        // Dot 實測：洗衣店（ㄒㄧㄉ）、吃晚餐（ㄔㄨㄘ）以前被排到第 84、25 名
        XCTAssertTrue(session(e, "ㄒㄧㄉ").candidates.prefix(10).contains { $0.text == "洗衣店" })
        XCTAssertTrue(session(e, "ㄔㄨㄘ").candidates.prefix(10).contains { $0.text == "吃晚餐" })
        // 完整注音照樣第一個（有沒有聲調都一樣）
        XCTAssertEqual(session(e, "ㄍㄨㄛˊㄢㄐㄩˊ").candidates.first?.text, "國安局")
        XCTAssertEqual(session(e, "ㄍㄨㄛㄢㄐㄩ").candidates.first?.text, "國安局")
        // 簡拼本來就要拆的照樣拆
        XCTAssertEqual(session(e, "ㄎㄜㄞ").candidates.first?.text, "可愛")
        XCTAssertEqual(session(e, "ㄨㄢㄢ").candidates.first?.text, "晚安")
    }

    /// 使用者：機關、地名、冷僻詞平常不會用簡拼打，要用的時候會打完整注音（聲調可打可不打）。
    /// 沒完整打出注音就不列；完整注音、或是選過一次，就會出來
    func testInstitutionsPlacesAndObscureWordsNeedFullReading() throws {
        let m = UserPhraseModel(fileURL: nil)
        guard let url = Self.dictionaryURL(), let db = SQLiteDB(path: url.path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let e = ZhuyinEngine(db: db, userModel: m)
        try XCTSkipIf(!e.isNameOrPlace("立法院"), "舊字典沒有機關地名表")
        func list(_ keys: String) -> [String] { session(e, keys).candidates.map { $0.text } }
        XCTAssertFalse(list("ㄌㄈㄩ").contains("立法院"))
        XCTAssertFalse(list("ㄨㄐㄅ").contains("外交部"))
        // 理髮院、老規矩是語料最少那一級（-7.04），但是日常會用：不算冷僻（Dot 實測回報）
        XCTAssertTrue(list("ㄌㄈㄩ").prefix(5).contains("理髮院"))
        XCTAssertTrue(list("ㄌㄍㄐ").prefix(10).contains("老規矩"))
        XCTAssertFalse(list("ㄉㄕㄏ").contains("淡水河"), "台灣地名開頭的河")
        XCTAssertFalse(list("ㄐㄔㄐ").contains("警察局"))
        XCTAssertFalse(list("ㄓㄧㄩ").contains("眾議員"))
        // 完整注音（有沒有聲調都一樣）
        XCTAssertEqual(list("ㄌㄧˋㄈㄚˇㄩㄢˋ").first, "立法院")
        XCTAssertEqual(list("ㄌㄧㄈㄚㄩㄢ").first, "立法院")
        XCTAssertEqual(list("ㄊㄞㄅㄟㄕ").first, "台北市")
        XCTAssertEqual(list("ㄌㄠㄍㄨㄟㄐㄩ").first, "老規矩")
        // 選過一次，簡拼就會出來
        e.learn(readings: ["ㄌㄧˋ", "ㄈㄚˇ", "ㄩㄢˋ"], text: "立法院", chosen: true)
        XCTAssertEqual(list("ㄌㄈㄩ").first, "立法院")
    }

    /// 亂按聲母時硬湊的句子（去冰孔子）不放第一個，也不記
    func testGuessedInitialSentenceIsNotFirstNorLearned() throws {
        let m = UserPhraseModel(fileURL: nil)
        guard let url = Self.dictionaryURL(), let db = SQLiteDB(path: url.path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let e = ZhuyinEngine(db: db, userModel: m)
        let s = session(e, "ㄑㄅㄎㄗ")
        XCTAssertNotEqual(s.candidates.first?.kind, .sentence)
        XCTAssertEqual(s.candidates.dropFirst().first?.kind, .sentence, "整句還在第二個")
        _ = s.commitAll()
        XCTAssertEqual(m.summary().count, 0, "亂按送出的不記")
    }

    /// 使用者截圖：ㄔㄚㄅㄨㄉ 展開一大片紗布、砂布、差度（猜按錯鍵的詞）。音都打對、整串是個詞時不列這些
    func testNoTypoGuessesWhenTypedWordIsRight() throws {
        let e = try engine()
        let list = session(e, "ㄔㄚㄅㄨㄉ").candidates.map { $0.text }
        XCTAssertEqual(list.first, "差不多")
        for odd in ["紗布", "砂布", "差度", "插標", "差別"] { XCTAssertFalse(list.contains(odd), odd) }
    }

    static func dictionaryURL() -> URL? {
        if let env = ProcessInfo.processInfo.environment["TYPING_DICTIONARY"] {
            let url = URL(fileURLWithPath: env)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        var url = URL(fileURLWithPath: #file).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = url.appendingPathComponent("Keyboard/Resources/zhuyin.sqlite")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            url.deleteLastPathComponent()
        }
        return nil
    }
}
