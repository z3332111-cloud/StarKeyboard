import XCTest
import UIKit

@MainActor
final class PasteKeyTests: XCTestCase {
    private func bar() -> TopBarView {
        let b = TopBarView(style: KeyboardSettings.shared.style())
        b.frame = CGRect(x: 0, y: 0, width: 390, height: 44)
        return b
    }

    private func key(_ bar: TopBarView) throws -> UIButton {
        try XCTUnwrap(bar.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "貼上剛複製的文字" })
    }

    func testShowsWhileTypingWithoutCoveringCandidates() throws {
        let b = bar(), paste = try key(b)
        let typing = TopBarView.Content.candidates(composition: "ㄋㄧˇ", items: ["你", "妳", "擬"], trailing: .expand)
        b.show(typing)
        XCTAssertTrue(paste.isHidden, "沒複製過就沒有")
        b.pasteKey = .always
        b.show(typing)
        XCTAssertFalse(paste.isHidden)
        let scroll = try XCTUnwrap(b.subviews.first { $0 is UIScrollView && $0.frame.height > 20 })
        XCTAssertLessThanOrEqual(scroll.frame.maxX, paste.frame.minX)
        for other in b.subviews where other is UIButton && other !== paste && !other.isHidden {
            XCTAssertFalse(other.frame.intersects(paste.frame), "不能和旁邊的按鈕疊在一起")
        }
        var taps = 0
        b.onPaste = { taps += 1 }
        paste.sendActions(for: .touchUpInside)
        XCTAssertEqual(taps, 1)
    }

    func testOldCopyStaysOnlyInTheToolbar() throws {
        let b = bar(), paste = try key(b)
        b.pasteKey = .toolbarOnly
        b.show(.toolbar)
        XCTAssertFalse(paste.isHidden)
        b.show(.candidates(composition: "", items: ["好"], trailing: .close))
        XCTAssertTrue(paste.isHidden)
        b.pasteKey = .always
        b.show(.editor(prompt: "翻譯：", text: "", extra: "", confirm: "翻譯"))
        XCTAssertTrue(paste.isHidden, "編輯框有自己的貼上")
    }
}
