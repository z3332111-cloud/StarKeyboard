import XCTest
@testable import KeyboardCore

/// 選字記憶：使用者一個一個選字組出來的詞，打兩次就要學會（使用者回報「夏夏」打十幾遍都學不會）。
/// 要有打包流程產生的 zhuyin.sqlite 才會跑。
final class LearningTests: XCTestCase {
    private func engine() throws -> ZhuyinEngine {
        guard let url = TypingHabitTests.dictionaryURL(), let db = SQLiteDB(path: url.path) else {
            throw XCTSkip("沒有 zhuyin.sqlite，略過選字記憶測試")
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

    /// 像使用者那樣：打一串注音，從候選列一個一個點想要的字，直到整串選完
    private func typeByPicking(_ e: ZhuyinEngine, _ keys: String, _ chars: [String], context: String = "") {
        let s = session(e, keys, context: context)
        for ch in chars {
            guard let i = s.candidates.firstIndex(where: { $0.text == ch }) else {
                XCTFail("候選列沒有「\(ch)」：\(s.candidates.prefix(12).map { $0.text })")
                return
            }
            _ = s.pick(i, learn: true)
            if s.composer.isComposing { s.refresh(context: context) }
        }
    }

    private func first(_ e: ZhuyinEngine, _ keys: String, context: String = "") -> String {
        session(e, keys, context: context).candidates.first?.text ?? ""
    }

    /// 使用者回報「記不住打過的詞」：每次送出整句都會自動記，紀錄滿了以後，自己點選過的詞也被擠掉。
    /// 現在自己點的最後才丟
    func testChosenWordsSurviveWhenLearningIsFull() {
        let m = UserPhraseModel(fileURL: nil)
        m.entryLimit = 40
        m.record(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏", chosen: true)
        for i in 0..<200 {
            m.record(reading: "ㄅㄚ-ㄅㄚ\(i)", phrase: "自動\(i)")
        }
        XCTAssertTrue(m.hasExact(reading: "ㄒㄧㄚˋ-ㄒㄧㄚˋ", phrase: "夏夏"))
        XCTAssertFalse(m.hasExact(reading: "ㄅㄚ-ㄅㄚ0", phrase: "自動0"))
    }

    /// 送出的字和斷詞不一樣時，只能記送出的字（以前送出「哈哈哈哈」卻記成「恍恍惚惚」）
    func testCommitLearnsOnlyWhatWasSent() throws {
        let m = UserPhraseModel(fileURL: nil)
        guard let url = TypingHabitTests.dictionaryURL(), let db = SQLiteDB(path: url.path) else {
            throw XCTSkip("沒有 zhuyin.sqlite")
        }
        let e = ZhuyinEngine(db: db, userModel: m)
        let s = session(e, "ㄏㄏㄏㄏ")
        XCTAssertEqual(s.commitAll(), "哈哈哈哈")
        XCTAssertFalse(m.summary(recent: 50).recent.contains("恍恍惚惚"))
        XCTAssertFalse(m.hasLearned(phrase: "恍恍惚惚"))
        // 一般的整句照樣記
        let t = session(e, "ㄐㄧㄣㄊㄧㄢㄕㄨㄎㄜㄋㄞㄏㄜ")
        XCTAssertEqual(t.commitAll(), "今天是無可奈何")
        XCTAssertTrue(m.hasLearned(phrase: "無可奈何"))
    }

    func testNameLearnedAfterTwoTimes() throws {
        let e = try engine()
        for (keys, label) in [("ㄒㄧㄚˋㄒㄧㄚˋ", "有聲調"), ("ㄒㄧㄚㄒㄧㄚ", "沒聲調")] {
            let before = first(e, keys)
            typeByPicking(e, keys, ["夏", "夏"])
            typeByPicking(e, keys, ["夏", "夏"])
            XCTAssertEqual(first(e, keys), "夏夏", "\(label)：學兩次之後第一個應該是夏夏（學之前是 \(before)）")
        }
    }

    func testLearnedNameInsideSentence() throws {
        let e = try engine()
        typeByPicking(e, "ㄒㄧㄚˋㄒㄧㄚˋ", ["夏", "夏"])
        typeByPicking(e, "ㄒㄧㄚˋㄒㄧㄚˋ", ["夏", "夏"])
        let s = first(e, "ㄨㄛˇㄍㄣㄒㄧㄚˋㄒㄧㄚˋㄑㄩˋ")
        XCTAssertTrue(s.contains("夏夏"), "句子裡也要用學過的夏夏：\(s)")
    }

    /// 選了第一個字、剩下的按空白送出：也要整個詞記起來
    func testPickThenSpaceLearnsWholeWord() throws {
        let e = try engine()
        for _ in 0..<2 {
            let s = session(e, "ㄒㄧㄚˋㄒㄧㄚˋ")
            guard let i = s.candidates.firstIndex(where: { $0.text == "夏" }) else { return XCTFail("沒有夏") }
            _ = s.pick(i, learn: true)
            s.refresh(context: "")
            if let j = s.candidates.firstIndex(where: { $0.text == "夏" }) { _ = s.pick(j, learn: true) }
        }
        XCTAssertEqual(first(e, "ㄒㄧㄚˋㄒㄧㄚˋ"), "夏夏")
    }

    /// 不要的詞可以移除：移除後不再出現在候選，也不會被組進句子
    func testBlockedPhraseDisappears() throws {
        let e = try engine()
        let keys = "ㄒㄧㄚˋㄒㄧㄚˋ"
        let top = first(e, keys)
        XCTAssertFalse(top.isEmpty)
        e.block(phrase: top)
        let s = session(e, keys)
        XCTAssertFalse(s.candidates.contains { $0.text == top }, "\(top) 移除了還在：\(s.candidates.prefix(8).map { $0.text })")
        e.unblock(phrase: top)
        XCTAssertTrue(session(e, keys).candidates.contains { $0.text == top })
    }
}

extension LearningTests {
    /// 一個字一個字分開打（同一個鍵盤）：打「ㄒㄧㄚˋ」挑「夏」送出，再打一次挑「夏」，兩輪之後打 ㄒㄧㄚˋㄒㄧㄚˋ 第一個是夏夏
    func testNameTypedOneCharAtATime() throws {
        let e = try engine()
        let s = ZhuyinSession()
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        var text = "我跟"
        for round in 0..<2 {
            for _ in 0..<2 {
                for ch in "ㄒㄧㄚˋ" { _ = s.type(ch) }
                s.refresh(context: text)
                guard let i = s.candidates.firstIndex(where: { $0.text == "夏" }) else {
                    return XCTFail("第 \(round + 1) 輪候選列沒有夏：\(s.candidates.prefix(12).map { $0.text })")
                }
                text += s.pick(i, learn: true)
            }
            text += "，"
        }
        XCTAssertEqual(first(e, "ㄒㄧㄚˋㄒㄧㄚˋ"), "夏夏")
    }
}
