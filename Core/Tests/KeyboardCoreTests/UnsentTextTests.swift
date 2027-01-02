import XCTest
@testable import KeyboardCore

/// 打了的字不能不見
final class UnsentTextTests: XCTestCase {
    /// 字典還沒載好就按送出：什麼都不送，打的也要留著（以前整串清掉）
    func testNothingIsLostBeforeTheDictionaryIsReady() {
        let s = ZhuyinSession()
        for c in "ㄋㄧˇㄏㄠˇ" { XCTAssertEqual(s.type(c), "") }
        let typed = s.composer.keys
        XCTAssertEqual(s.commitAll(), "")
        XCTAssertEqual(s.enter(), "")
        XCTAssertEqual(s.composer.keys, typed)
    }

    /// 打到很長、字典還沒好：前面那段也要留著
    func testLongTextIsKeptBeforeTheDictionaryIsReady() {
        let s = ZhuyinSession()
        for _ in 0..<(ZhuyinSession.overflowSyllables + 30) { for c in "ㄋㄧˇ" { XCTAssertEqual(s.type(c), "") } }
        XCTAssertEqual(s.composer.syllables.count, ZhuyinSession.overflowSyllables + 30)
    }

    private func session() throws -> ZhuyinSession {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        let s = ZhuyinSession()
        s.engine = ZhuyinEngine(db: try XCTUnwrap(SQLiteDB(path: url.appendingPathComponent("Keyboard/Resources/zhuyin.sqlite").path)), userModel: UserPhraseModel(fileURL: nil))
        return s
    }

    /// 有的音沒有字（ㄇˇ）：不能把它拿掉只送其他的。整串留著，說得出是哪個音；改好就送得出去
    func testSoundWithoutACharacterIsNotSilentlyDropped() throws {
        for keys in ["ㄨㄛˇㄇˇ", "ㄇˇㄨㄛˇ", "ㄨㄛˇㄇˇㄏㄠˇ", "ㄇˇ"] {
            for how in 0..<3 {
                let s = try session()
                for c in keys { _ = s.type(c) }
                let before = s.composer.keys
                s.refresh(context: "")
                switch how {
                case 0: XCTAssertEqual(s.commitAll(), "", keys); XCTAssertEqual(s.missing, "ㄇˇ", keys)
                case 1: if case .commit(let t) = s.space() { XCTFail("按空白送出了「\(t)」，少一個音") }
                default: if let c = s.candidates.first, c.span == s.composer.readings.count { XCTAssertEqual(s.soundWithoutCharacter(c), "ㄇˇ", keys) }
                }
                XCTAssertEqual(s.composer.keys, before, keys)
            }
        }
        let s = try session()
        for c in "ㄨㄛˇㄇˇ" { _ = s.type(c) }
        XCTAssertEqual(s.commitAll(), "")
        _ = s.backspace(); while s.composer.readings.count > 1 { _ = s.backspace() }
        for c in "ㄏㄠˇ" { _ = s.type(c) }
        XCTAssertEqual(s.commitAll().count, 2); XCTAssertNil(s.missing)
    }

    /// 很長、中間有沒有字的音：前面的先送，從那個音開始都留著
    func testOverflowStopsAtTheSoundWithoutACharacter() throws {
        let s = try session()
        var sent = ""
        func add(_ k: String) { for c in k { sent += s.type(c) } }
        for _ in 0..<100 { add("ㄋㄧˇ") }
        add("ㄇˇ")
        for _ in 0..<(ZhuyinSession.overflowSyllables - 90) { add("ㄏㄠˇ") }
        XCTAssertEqual(sent.count, 100)
        XCTAssertEqual(s.composer.readings.first, "ㄇˇ")
        XCTAssertEqual(s.composer.readings.count, ZhuyinSession.overflowSyllables - 89)
    }
}
