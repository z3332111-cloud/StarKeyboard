import XCTest
@testable import KeyboardCore

final class PairPasteTests: XCTestCase {
    private let pairs = [("「", "」"), ("(", ")"), ("`", "`"), ("```", "```"), ("~~", "~~"), ("||", "||"), ("||```", "```||")]
    private func closing(_ before: String, _ after: String = "") -> String? {
        PairPaste.closing(before: before, after: after, pairs: pairs.map { (open: $0.0, close: $0.1) })
    }

    func testCursorSlippedOutOfAnEmptyPair() {
        XCTAssertEqual(closing("他說「」"), "」")
        XCTAssertEqual(closing("()", "後面還有字"), ")")
        XCTAssertEqual(closing("看這個 ``"), "`")
        XCTAssertEqual(closing("``````"), "```")
        XCTAssertEqual(closing("||||"), "||")
        XCTAssertEqual(closing("||``````||"), "```||")
    }

    func testAlreadyInsidePastesNormally() {
        XCTAssertNil(closing("他說「", "」"))
        XCTAssertNil(closing("```", "```"))
        XCTAssertNil(closing("||```", "```||"))
        XCTAssertNil(closing("``", "`"), "游標不在一組的正後面")
    }

    func testOtherTextPastesNormally() {
        XCTAssertNil(closing(""))
        XCTAssertNil(closing("你好"))
        XCTAssertNil(closing("「你好」"), "符號裡已經有字，就是要貼在後面")
        XCTAssertNil(closing("```"), "只打了開頭的程式碼框")
        XCTAssertNil(closing("||"), "只打了開頭的防雷")
    }
}
