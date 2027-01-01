import XCTest
@testable import KeyboardCore

/// 手機鎖定時，受保護的檔案「在，但是讀不到」。這時候打開鍵盤，不能把原本的剪貼簿、表符、快捷片語當成空的蓋掉。
/// 測試用「同名的資料夾」模擬讀不到：檔案存在，但讀內容會失敗；解鎖就把真正的檔案放回來。
final class LockedFileTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func lock(_ name: String) throws -> () throws -> Void {
        let fm = FileManager.default
        let url = dir.appendingPathComponent(name), away = dir.appendingPathComponent(name + ".away")
        try fm.moveItem(at: url, to: away)
        try fm.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        return {
            try fm.removeItem(at: url)
            try fm.moveItem(at: away, to: url)
        }
    }

    func testClipboardSurvivesOpeningWhileLocked() throws {
        let url = dir.appendingPathComponent("clipboard.json")
        let first = ClipboardStore(fileURL: url)
        first.add("很重要的地址")
        first.add("昨天複製的")
        let unlock = try lock("clipboard.json")
        let store = ClipboardStore(fileURL: url)
        XCTAssertTrue(store.items.isEmpty)
        store.add("鎖定時複製的")
        try unlock()
        store.add("解鎖後複製的")
        let texts = Set(ClipboardStore(fileURL: url).items.map { $0.text })
        XCTAssertEqual(texts, ["很重要的地址", "昨天複製的", "鎖定時複製的", "解鎖後複製的"])
        XCTAssertEqual(Set(store.items.map { $0.text }), texts)
    }

    func testShortcutsSurviveOpeningWhileLocked() throws {
        let url = dir.appendingPathComponent("shortcuts.json")
        ShortcutStore(fileURL: url).add(code: "地址", phrase: "台北市某某路一號")
        let unlock = try lock("shortcuts.json")
        let store = ShortcutStore(fileURL: url)
        store.add(code: "早", phrase: "早安呀")
        try unlock()
        store.add(code: "晚", phrase: "晚安")
        XCTAssertEqual(Set(ShortcutStore(fileURL: url).items.map { $0.code }), ["地址", "早", "晚"])
    }

    func testEmoticonsAndStickersSurviveOpeningWhileLocked() throws {
        let first = EmoticonStore(directory: dir)
        first.addCustom("(我的最愛)")
        let ref = try XCTUnwrap(first.addSticker(pngData: Data([1, 2, 3])))
        let before = first.custom
        let unlock = try lock("emoticons.json")
        let store = EmoticonStore(directory: dir)
        store.pushRecent("😀", kind: "emoji")
        try unlock()
        store.pushRecent("😂", kind: "emoji")
        let again = EmoticonStore(directory: dir)
        XCTAssertEqual(again.custom, before)
        XCTAssertEqual(again.stickers, [ref])
        XCTAssertEqual(again.recents("emoji"), ["😂", "😀"])
    }

    func testUnlockNoticeBringsEverythingBackWithoutTyping() throws {
        let url = dir.appendingPathComponent("clipboard.json")
        ClipboardStore(fileURL: url).add("原本的")
        let unlock = try lock("clipboard.json")
        let store = ClipboardStore(fileURL: url)
        XCTAssertFalse(store.reloadIfLocked())
        try unlock()
        XCTAssertTrue(store.reloadIfLocked())
        XCTAssertEqual(store.items.map { $0.text }, ["原本的"])
    }

    private struct Full: Error {}

    /// 晏澈複查找到的：讀回來了，但合併後那一次存檔失敗。這時候還不能放行，不然下一次存檔一樣會蓋掉原本的
    func testMergeThatCannotBeSavedDoesNotUnlock() throws {
        let clips = dir.appendingPathComponent("clipboard.json"), codes = dir.appendingPathComponent("shortcuts.json")
        ClipboardStore(fileURL: clips).add("原本的")
        ShortcutStore(fileURL: codes).add(code: "地址", phrase: "台北市某某路一號")
        let first = EmoticonStore(directory: dir)
        first.addCustom("(我的最愛)")
        let ref = try XCTUnwrap(first.addSticker(pngData: Data([1, 2, 3])))
        let unlocks = try ["clipboard.json", "shortcuts.json", "emoticons.json"].map(lock)
        let clip = ClipboardStore(fileURL: clips), short = ShortcutStore(fileURL: codes), emo = EmoticonStore(directory: dir)
        for unlock in unlocks { try unlock() }

        let files = [clip.file, short.file, emo.file]
        for f in files { f.beforeWrite = { throw Full() } }
        clip.add("新的")
        short.add(code: "早", phrase: "早安")
        emo.pushRecent("😀", kind: "emoji")
        XCTAssertTrue(files.allSatisfy { $0.isLocked }, "還沒存好就不能放行")
        XCTAssertEqual(ClipboardStore(fileURL: clips).items.map { $0.text }, ["原本的"], "原檔要好好的")

        for f in files { f.beforeWrite = nil }
        clip.add("更新的")
        short.add(code: "晚", phrase: "晚安")
        emo.pushRecent("😂", kind: "emoji")
        XCTAssertEqual(Set(ClipboardStore(fileURL: clips).items.map { $0.text }), ["原本的", "新的", "更新的"])
        XCTAssertEqual(Set(ShortcutStore(fileURL: codes).items.map { $0.code }), ["地址", "早", "晚"])
        let again = EmoticonStore(directory: dir)
        XCTAssertTrue(again.custom.contains("(我的最愛)"))
        XCTAssertEqual(again.stickers, [ref])
        XCTAssertEqual(again.recents("emoji"), ["😂", "😀"])
    }

    func testDamagedFileIsKeptAside() throws {
        let url = dir.appendingPathComponent("shortcuts.json")
        try Data("壞掉了".utf8).write(to: url)
        let store = ShortcutStore(fileURL: url)
        store.add(code: "早", phrase: "早安")
        XCTAssertEqual(ShortcutStore(fileURL: url).items.count, 1, "壞檔不能害新的存不進去")
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("damaged") }
        XCTAssertEqual(kept.count, 1, "壞掉的那份要留著")
    }
}
