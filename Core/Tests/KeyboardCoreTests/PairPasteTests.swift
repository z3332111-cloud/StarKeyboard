import XCTest
@testable import KeyboardCore

final class PairPasteTests: XCTestCase {
    private func back(_ open: String, _ close: String, _ before: String, _ after: String = "", selected: String? = nil, later: TimeInterval = 0) -> Int {
        let now = Date()
        return PairPaste(open: open, close: close, at: now.addingTimeInterval(-later)).stepsBack(before: before, after: after, selected: selected, now: now)
    }

    func testCursorSlippedOutOfThePairJustTyped() {
        XCTAssertEqual(back("「", "」", "他說「」"), 1)
        XCTAssertEqual(back("(", ")", "()", "後面還有字"), 1)
        XCTAssertEqual(back("`", "`", "看這個 ``"), 1)
        XCTAssertEqual(back("```", "```", "``````"), 3)
        XCTAssertEqual(back("||```", "```||", "||``````||"), 5)
        XCTAssertEqual(back("「", "」", "「」", later: 300), 1, "切去別的 App 複製再回來")
    }

    func testAlreadyInsidePastesWhereTheCursorIs() {
        XCTAssertEqual(back("「", "」", "他說「", "」"), 0)
        XCTAssertEqual(back("```", "```", "```", "```"), 0)
        XCTAssertEqual(back("`", "`", "``", "`"), 0)
    }

    func testSelectionIsSimplyReplaced() {
        XCTAssertEqual(back("「", "」", "「」", selected: "要換掉的字"), 0)
        XCTAssertEqual(back("「", "」", "「」", selected: ""), 1)
    }

    /// 晏澈複查：左右一樣的符號，可能是別段文字的結尾
    func testClosingMarksOfOtherTextAreLeftAlone() {
        XCTAssertEqual(back("`", "`", "a ``b``"), 0)
        XCTAssertEqual(back("`", "`", "```"), 0)
        XCTAssertEqual(back("||", "||", "||秘密||"), 0)
        XCTAssertEqual(back("||", "||", "||||秘密||||"), 0)
        XCTAssertEqual(back("「", "」", "「你好」"), 0)
        XCTAssertEqual(back("「", "」", "()"), 0, "不是剛打的那一組")
        XCTAssertEqual(back("「", "」", "「」。"), 0)
    }

    func testOldPairIsForgotten() {
        XCTAssertEqual(back("「", "」", "「」", later: 601), 0)
    }
}
