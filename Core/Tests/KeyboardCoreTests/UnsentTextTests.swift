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

    /// 已知問題，等使用者決定怎麼處理（整串留著、標出是哪個音，點「照打送出」才送注音）。
    /// 現在 iPhone 會把沒有字的音丟掉、其他的照送。UNKNOWN_SOUND=1 可以看到它失敗
    func testSoundWithoutACharacterIsNotSilentlyDropped() throws {
        guard ProcessInfo.processInfo.environment["UNKNOWN_SOUND"] != nil else { throw XCTSkip("等使用者決定") }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        let db = try XCTUnwrap(SQLiteDB(path: url.appendingPathComponent("Keyboard/Resources/zhuyin.sqlite").path))
        for keys in ["ㄨㄛˇㄇˇ", "ㄇˇㄨㄛˇ", "ㄨㄛˇㄇˇㄏㄠˇ", "ㄇˇ"] {
            let s = ZhuyinSession()
            s.engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
            for c in keys { _ = s.type(c) }
            let n = s.composer.readings.count
            let text = s.commitAll()
            XCTAssertTrue(text.count == n || s.composer.isComposing, "打了 \(n) 個音，送出 \(text.count) 個字，其他不見了")
        }
    }
}
