import XCTest
@testable import KeyboardCore

final class EmojiSearchTests: XCTestCase {
    private static func dataURL() -> URL? {
        var url = URL(fileURLWithPath: #file).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = url.appendingPathComponent("Keyboard/Resources/emoji_zh.txt")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            url.deleteLastPathComponent()
        }
        return nil
    }

    private func search() throws -> EmojiSearch {
        let url = try XCTUnwrap(Self.dataURL(), "找不到 emoji_zh.txt")
        return try XCTUnwrap(EmojiSearch(url: url))
    }

    func testSearchFindsByChineseWord() throws {
        let s = try search()
        XCTAssertGreaterThan(s.entries.count, 1500)
        XCTAssertTrue(s.search("蛋糕").prefix(3).contains("🍰"))
        XCTAssertEqual(s.search("台灣").first, "🇹🇼")
        XCTAssertTrue(s.search("珍奶").contains("🧋"))
        XCTAssertTrue(s.search("好想睡覺").prefix(3).contains("😴"))
        XCTAssertTrue(s.search("").isEmpty)
        XCTAssertTrue(s.search("　").isEmpty)
    }

    func testSuggestAfterTyping() throws {
        let s = try search()
        XCTAssertTrue(s.suggest(after: "我想吃蛋糕").contains("🍰"))
        XCTAssertEqual(s.suggest(after: "生日快樂").first, "🎂")
        XCTAssertTrue(s.suggest(after: "外面下雨了").contains("☔"))
        XCTAssertEqual(s.suggest(after: "我愛台灣").first, "🇹🇼")
        // 很常見的一個字不要亂推薦
        XCTAssertTrue(s.suggest(after: "今天天氣很好").isEmpty)
        XCTAssertTrue(s.suggest(after: "我的").isEmpty)
        XCTAssertLessThanOrEqual(s.suggest(after: "好想睡覺").count, 3)
        XCTAssertTrue(s.suggest(after: "").isEmpty)
    }

    func testSplitEmoticons() {
        let text = "(˶ᵔ ᵕ ᵔ˶)\n(๑•̀ㅂ•́)و✧  ( ´ ▽ ` )ﾉ\t(・ω・)\n\n  ʕ•ᴥ•ʔ  "
        XCTAssertEqual(EmoticonStore.splitEmoticons(text), ["(˶ᵔ ᵕ ᵔ˶)", "(๑•̀ㅂ•́)و✧", "( ´ ▽ ` )ﾉ", "(・ω・)", "ʕ•ᴥ•ʔ"])
    }

    func testAddCustomBatchKeepsOrderAndDedupes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EmoticonStore(directory: dir)
        store.addCustom("(・ω・)")
        let n = store.addCustomBatch(["A", "B", "A", " ", "(・ω・)"])
        XCTAssertEqual(n, 3)
        XCTAssertEqual(Array(store.custom.prefix(3)), ["A", "B", "(・ω・)"])
        XCTAssertEqual(store.custom.filter { $0 == "(・ω・)" }.count, 1)
        XCTAssertEqual(EmoticonStore(directory: dir).custom.prefix(3), ["A", "B", "(・ω・)"])
    }
}
