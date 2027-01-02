import XCTest
@testable import KeyboardCore

final class PairPasteTests: XCTestCase {
    private let doc = UUID()

    /// 在 prefix｜suffix 中間打出一組符號，之後游標前後變成 before｜after，要退幾格
    private func back(_ open: String, _ close: String, typedAfter prefix: String = "", typedBefore suffix: String = "",
                      _ before: String, _ after: String = "", selected: String? = nil, later: TimeInterval = 0, document: UUID? = nil) -> Int {
        let now = Date()
        return PairPaste(open: open, close: close, at: now.addingTimeInterval(-later), document: doc, before: prefix, after: suffix)
            .stepsBack(document: document ?? doc, before: before, after: after, selected: selected, at: now)
    }

    func testCursorSlippedOutOfThePairJustTyped() {
        XCTAssertEqual(back("「", "」", typedAfter: "他說", "他說「」"), 1)
        XCTAssertEqual(back("(", ")", typedBefore: "後面還有字", "()", "後面還有字"), 1)
        XCTAssertEqual(back("`", "`", typedAfter: "看這個 ", "看這個 ``"), 1)
        XCTAssertEqual(back("```", "```", "``````"), 3)
        XCTAssertEqual(back("||```", "```||", "||``````||"), 5)
        let long = String(repeating: "很長的文章", count: 30)
        XCTAssertEqual(back("「", "」", typedAfter: long, String(long.suffix(60)) + "「」"), 1, "系統給的前文長短不一定")
    }

    func testAlreadyInsidePastesWhereTheCursorIs() {
        XCTAssertEqual(back("「", "」", typedAfter: "他說", "他說「", "」"), 0)
        XCTAssertEqual(back("```", "```", "```", "```"), 0)
        XCTAssertEqual(back("`", "`", "`", "`"), 0)
    }

    func testSelectionIsSimplyReplaced() {
        XCTAssertEqual(back("「", "」", "「」", selected: "要換掉的字"), 0)
        XCTAssertEqual(back("「", "」", "「」", selected: ""), 1)
    }

    /// 晏澈複查：別的文件、同一份文件別的地方，剛好也有一樣的空符號
    func testSameMarksSomewhereElseAreLeftAlone() {
        let other = UUID()
        XCTAssertEqual(back("「", "」", "「」", document: other), 0, "別的文件，前後沒有字可以比對")
        XCTAssertEqual(back("「", "」", typedAfter: "今天晚上要一起吃飯", "另外一份文件的內容「」", document: other), 0)
        XCTAssertEqual(back("「", "」", typedAfter: "第一段「」第二段", "第一段「」"), 0, "同一份文件的另一組")
        XCTAssertEqual(back("「", "」", typedAfter: "第一段", typedBefore: "第二段「」", "第一段「」第二段「」"), 0)
        XCTAssertEqual(back("`", "`", typedAfter: "a ``b", "a ``b``"), 1)
        XCTAssertEqual(back("`", "`", typedAfter: "a", "a ``b``"), 0)
        XCTAssertEqual(back("||", "||", "||||秘密||||"), 0)
        XCTAssertEqual(back("「", "」", "「你好」"), 0)
        XCTAssertEqual(back("「", "」", "()"), 0, "不是剛打的那一組")
        XCTAssertEqual(back("「", "」", "「」。"), 0)
        XCTAssertEqual(back("「", "」", typedBefore: "後面", "「」", "被別的 App 改掉"), 0)
    }

    /// 切去別的 App 複製再回來：同一個輸入框才可以。兩份文件內容可能一模一樣（同一個範本），
    /// 編號不同就算前後的字全部一樣也照游標的位置貼
    func testComingBackFromAnotherApp() {
        XCTAssertEqual(back("「", "」", "「」", later: 300), 1)
        XCTAssertEqual(back("「", "」", typedAfter: "今天晚上他跟我說", "今天晚上他跟我說「」", later: 300, document: UUID()), 0)
    }

    /// 移完游標再確認：真的在那組符號裡面才貼
    func testChecksAgainAfterMovingTheCursor() {
        let p = PairPaste(open: "「", close: "」", document: doc, before: "他說", after: "。好")
        func inside(_ before: String?, _ after: String?, selected: String? = nil, document: UUID? = nil) -> Bool {
            p.isInside(document: document ?? doc, before: before, after: after, selected: selected)
        }
        XCTAssertTrue(inside("他說「", "」。好"))
        XCTAssertFalse(inside("他說「」", "。好"), "系統還沒更新，或根本沒移動")
        XCTAssertFalse(inside("他說「", "」。好", document: UUID()))
        XCTAssertFalse(inside("他說「", "」。好", selected: "字"))
        XCTAssertFalse(inside(nil, "」。好"))
        XCTAssertFalse(inside("他說「", nil))
        XCTAssertFalse(inside("別的「", "」。好"))
        XCTAssertFalse(inside("他說「", "」，別的"))
        let end = PairPaste(open: "||```", close: "```||", document: doc, before: "", after: "")
        XCTAssertTrue(end.isInside(document: doc, before: "||```", after: "```||", selected: ""))
    }

    func testOldPairIsForgotten() {
        XCTAssertEqual(back("「", "」", "「」", later: 601), 0)
    }
}
