import XCTest
import UIKit

/// 「跟 iPhone 內建一樣」的注音排法：每顆鍵的位置要和內建注音一樣
final class ZhuyinIPhoneLayoutTests: XCTestCase {
    private func context(globe: Bool = false, emoji: Bool = true) -> KeyLayouts.Context {
        KeyLayouts.Context(mode: .zhuyin, layer: .letters, shift: .off, needsGlobe: globe,
            returnTitle: "換行", spaceTitle: "注音", nextModeTitle: "英", zhuyinIPhone: true, showEmojiKey: emoji)
    }

    func testRowsMatchBuiltInKeyboard() {
        let layout = KeyLayouts.layout(context())
        XCTAssertEqual(layout.columns, 11)
        XCTAssertEqual(layout.rows.count, 5)
        XCTAssertEqual(layout.rows.map { $0.count }.prefix(4), [11, 10, 10, 11])
        XCTAssertEqual(layout.rows[0].last?.action, .zhuyin("ㄦ"))
        XCTAssertEqual(layout.rows[3].last?.action, .backspace)
        XCTAssertEqual(layout.rowOffsets[1], 1.0 / 3, accuracy: 0.001)
        XCTAssertEqual(layout.rowOffsets[2], 2.0 / 3, accuracy: 0.001)
        // 最下面：123、中英、表情、空白、換行，沒有逗號鍵
        XCTAssertEqual(layout.rows[4].first?.action, .layer(.numbers))
        XCTAssertEqual(layout.rows[4].last?.action, .returnKey)
        XCTAssertFalse(layout.rows[4].contains { $0.action == .text("，") })
        XCTAssertTrue(layout.rows[4].contains { $0.action == .panel(.emoji) })
    }

    func testEmojiKeyCanBeHidden() {
        for c in [context(emoji: false)] {
            XCTAssertFalse(KeyLayouts.layout(c).rows.flatMap { $0 }.contains { $0.action == .panel(.emoji) })
        }
        var english = context(emoji: false)
        english.mode = .english
        english.zhuyinIPhone = false
        let row = KeyLayouts.layout(english).rows.last ?? []
        XCTAssertFalse(row.contains { $0.action == .panel(.emoji) })
        // 英文空白鍵左邊：點一下是逗號，按住有句號
        let punct = row.first { $0.popup == KeySpec.englishDotPopup }
        XCTAssertEqual(punct?.action, .text(","))
        XCTAssertEqual(punct?.popup.prefix(2), [",", "."])
    }

    @MainActor
    func testKeysStayInsideKeyboard() {
        let style = KeyboardStyle(theme: KeyboardTheme.named("milktea"), shape: .rounded, keyAlpha: 1, fontScale: 1, gapScale: 1,
                                  fontID: KeyFont.system.rawValue, finish: .flat, shapeScale: 1, motion: KeyMotion.none.rawValue)
        let grid = KeyboardGridView(style: style)
        grid.frame = CGRect(x: 0, y: 0, width: 390, height: 260)
        grid.setLayout(KeyLayouts.layout(context()))
        grid.layoutIfNeeded()
        for key in grid.keys {
            XCTAssertTrue(grid.bounds.insetBy(dx: -0.5, dy: -0.5).contains(key.frame), "\(key.spec.face)")
        }
        // 第三排第一顆（ㄇ）比第二排第一顆（ㄆ）更右邊，第二排又比第一排（ㄅ）右邊
        let b = grid.keys[0].frame.minX, p = grid.keys[11].frame.minX, m = grid.keys[21].frame.minX
        XCTAssertLessThan(b, p)
        XCTAssertLessThan(p, m)
    }
}
