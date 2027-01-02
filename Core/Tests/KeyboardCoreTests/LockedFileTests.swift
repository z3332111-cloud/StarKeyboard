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
        XCTAssertTrue(files.allSatisfy { $0.needsSave }, "還沒存好就要記著")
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

    // MARK: 晏澈複查的三點

    /// 名字已經很長，加上「damaged-…」就超過上限：壞檔改名一定會失敗
    private var longName: String { String(repeating: "a", count: 225) + ".json" }

    func testDamagedFileThatCannotBeMovedIsNeverOverwritten() throws {
        let url = dir.appendingPathComponent(longName)
        let bad = Data("壞掉了，但也許還救得回來".utf8)
        try bad.write(to: url)
        let clip = ClipboardStore(fileURL: url)
        clip.add("新的")
        XCTAssertEqual(try Data(contentsOf: url), bad, "移不走就不能蓋掉")
        XCTAssertEqual(clip.items.map { $0.text }, ["新的"], "新的先留在記憶體")
        let short = ShortcutStore(fileURL: url)
        short.add(code: "早", phrase: "早安")
        XCTAssertEqual(try Data(contentsOf: url), bad)
        let model = UserPhraseModel(fileURL: url)
        model.record(reading: "ㄗㄠˇ", phrase: "早")
        XCTAssertEqual(try Data(contentsOf: url), bad, "選字記憶也一樣")
        XCTAssertEqual(model.loadState, .unavailable)
    }

    func testTwoDamagedFilesInTheSameSecondAreBothKept() throws {
        let url = dir.appendingPathComponent("shortcuts.json")
        for text in ["壞一", "壞二", "壞三"] {
            try Data(text.utf8).write(to: url)
            ShortcutStore(fileURL: url).add(code: "早", phrase: "早安")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("damaged") }.count, 3)
        XCTAssertEqual(ShortcutStore(fileURL: url).items.count, 1)
    }

    /// 連「檔案在不在」都查不到（不是確定不存在）：不能當成新的開始
    func testUnknownWhetherTheFileExistsCountsAsLocked() throws {
        let fm = FileManager.default
        let home = dir.appendingPathComponent("home"), away = dir.appendingPathComponent("away")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        let clips = home.appendingPathComponent("clipboard.json"), learned = home.appendingPathComponent("learned.json")
        ClipboardStore(fileURL: clips).add("原本的")
        UserPhraseModel(fileURL: learned).record(reading: "ㄗㄠˇ", phrase: "早")
        try fm.moveItem(at: home, to: away)
        try fm.createSymbolicLink(at: home, withDestinationURL: home)   // 指向自己的捷徑：查不下去
        XCTAssertFalse(fm.fileExists(atPath: clips.path))
        let clip = ClipboardStore(fileURL: clips), model = UserPhraseModel(fileURL: learned)
        XCTAssertTrue(clip.file.isLocked)
        XCTAssertEqual(model.loadState, .unavailable)
        clip.add("新的")
        try fm.removeItem(at: home)
        try fm.moveItem(at: away, to: home)
        clip.add("更新的")
        XCTAssertEqual(Set(ClipboardStore(fileURL: clips).items.map { $0.text }), ["原本的", "新的", "更新的"])
    }

    /// 選字記憶：主檔不見、備份在但讀不到時，不能從空的開始（之後備份會被蓋掉）
    func testLearnedBackupThatCannotBeReadIsWaitedFor() throws {
        let url = dir.appendingPathComponent("learned.json"), bak = UserPhraseModel.backupURL(for: url)
        UserPhraseModel(fileURL: url).record(reading: "ㄗㄠˇ", phrase: "早")
        try FileManager.default.moveItem(at: url, to: bak)
        let unlock = try lock(bak.lastPathComponent)
        let model = UserPhraseModel(fileURL: url)
        XCTAssertEqual(model.loadState, .unavailable)
        try unlock()
        XCTAssertTrue(model.retryLoadIfNeeded())
        XCTAssertEqual(model.loadState, .restored)
    }

    /// 解鎖合併的是自己的清單：圖檔一時看不到，清單也要留著
    func testStickerListKeepsEntriesWhoseFileIsNotVisibleYet() throws {
        let first = EmoticonStore(directory: dir)
        let a = try XCTUnwrap(first.addSticker(pngData: Data([1]))), b = try XCTUnwrap(first.addSticker(pngData: Data([2])))
        let unlock = try lock("emoticons.json")
        let store = EmoticonStore(directory: dir)
        let picture = try XCTUnwrap(first.stickerURL(a)), hidden = dir.appendingPathComponent("hidden.png")
        try FileManager.default.moveItem(at: picture, to: hidden)
        try unlock()
        store.pushRecent("😀", kind: "emoji")
        try FileManager.default.moveItem(at: hidden, to: picture)
        XCTAssertEqual(Set(EmoticonStore(directory: dir).stickers.map { $0.id }), [a.id, b.id])
    }

    /// 主檔和備份都壞了：兩份都要留著，不能被之後的存檔蓋掉
    func testDamagedLearnedBackupIsKeptToo() throws {
        for mainToo in [true, false] {
            let home = dir.appendingPathComponent(mainToo ? "both" : "backup-only")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let url = home.appendingPathComponent("learned.json"), bad = Data("壞掉的備份".utf8)
            if mainToo { try Data("壞掉的主檔".utf8).write(to: url) }
            try bad.write(to: UserPhraseModel.backupURL(for: url))
            UserPhraseModel(fileURL: url).record(reading: "ㄗㄠˇ", phrase: "早")
            _ = UserPhraseModel(fileURL: url)   // 第二次打開會寫新的備份
            let kept = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("damaged") }
            XCTAssertEqual(kept.count, mainToo ? 2 : 1)
            XCTAssertTrue(try kept.contains { try Data(contentsOf: $0) == bad })
        }
    }

    /// 主檔讀得到但內容變少了：舊備份的詞多很多，要另外留著
    func testSmallerMainDoesNotReplaceAFullerBackup() throws {
        let url = dir.appendingPathComponent("learned.json"), backup = UserPhraseModel.backupURL(for: url)
        let full = dir.appendingPathComponent("full.json")
        let m = UserPhraseModel(fileURL: full)
        for (r, p) in [("ㄗㄠˇ", "早"), ("ㄨㄢˇ", "晚"), ("ㄏㄠˇ", "好")] { m.record(reading: r, phrase: p) }
        let three = try Data(contentsOf: full)
        UserPhraseModel(fileURL: url).record(reading: "ㄗㄠˇ", phrase: "早")
        try? FileManager.default.removeItem(at: backup)
        try three.write(to: backup)
        _ = UserPhraseModel(fileURL: url)
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("damaged") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [three])
        XCTAssertEqual(try Data(contentsOf: backup), try Data(contentsOf: url))
    }

    /// 同一個讀音可以有很多個詞：要比詞數，不能只比讀音數
    func testFullerBackupWithTheSameReadingsIsKept() throws {
        let url = dir.appendingPathComponent("learned.json"), backup = UserPhraseModel.backupURL(for: url)
        let full = dir.appendingPathComponent("full.json")
        let m = UserPhraseModel(fileURL: full)
        for p in ["是", "事", "試", "式", "市"] { m.record(reading: "ㄕˋ", phrase: p) }
        let many = try Data(contentsOf: full)
        UserPhraseModel(fileURL: url).record(reading: "ㄕˋ", phrase: "是")
        try? FileManager.default.removeItem(at: backup)
        try many.write(to: backup)
        _ = UserPhraseModel(fileURL: url)
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("damaged") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [many])
    }

    /// 主檔好、舊備份一時讀不到：鍵盤照常學，但不動那份備份
    func testUnreadableBackupIsNotReplaced() throws {
        let url = dir.appendingPathComponent("learned.json"), backup = UserPhraseModel.backupURL(for: url)
        UserPhraseModel(fileURL: url).record(reading: "ㄗㄠˇ", phrase: "早")
        try? FileManager.default.removeItem(at: backup)
        try Data("舊備份".utf8).write(to: backup)
        let unlock = try lock("learned.bak.json")
        UserPhraseModel(fileURL: url).record(reading: "ㄨㄢˇ", phrase: "晚")
        try unlock()
        XCTAssertEqual(try Data(contentsOf: backup), Data("舊備份".utf8))
        XCTAssertTrue(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("晚"))
    }

    private func pictures() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("stickers").path)) ?? []).sorted()
    }

    /// 清單存不進去：不能說加好了，圖也不要留著佔空間
    func testStickerIsNotAddedWhenTheListCannotBeSaved() throws {
        let store = EmoticonStore(directory: dir)
        let old = try XCTUnwrap(store.addSticker(pngData: Data([1])))
        store.file.beforeWrite = { throw Full() }
        XCTAssertNil(store.addSticker(pngData: Data([2])))
        XCTAssertEqual(store.stickers, [old])
        XCTAssertEqual(pictures(), [old.file])
        store.file.beforeWrite = nil
        XCTAssertNotNil(store.addSticker(pngData: Data([3])))
        XCTAssertEqual(EmoticonStore(directory: dir).stickers.count, 2)
    }

    /// 刪貼圖：清單沒存成就什麼都不動（以前圖先刪掉，重開後清單裡還在、圖卻沒了）
    func testStickerStaysWhenTheListCannotBeSaved() throws {
        let store = EmoticonStore(directory: dir)
        let a = try XCTUnwrap(store.addSticker(pngData: Data([1]))), b = try XCTUnwrap(store.addSticker(pngData: Data([2])))
        var pictureWhenSaving: Bool?
        store.file.beforeWrite = { [unowned store] in
            pictureWhenSaving = FileManager.default.fileExists(atPath: store.stickerURL(a)!.path)
            throw Full()
        }
        XCTAssertFalse(store.removeSticker(a))
        XCTAssertEqual(pictureWhenSaving, true, "清單還沒存好，圖不能先刪")
        XCTAssertEqual(store.stickers, [b, a])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.stickerURL(a))), Data([1]))
        XCTAssertEqual(EmoticonStore(directory: dir).stickers, [b, a])
        store.file.beforeWrite = nil
        XCTAssertTrue(store.removeSticker(a))
        XCTAssertEqual(EmoticonStore(directory: dir).stickers, [b])
        XCTAssertEqual(pictures(), [b.file])
    }

    /// 存檔失敗的其他改動留在記憶體裡，之後補存；不會安靜地不見
    func testFailedSavesAreRetried() throws {
        let clips = dir.appendingPathComponent("clipboard.json"), codes = dir.appendingPathComponent("shortcuts.json")
        let clip = ClipboardStore(fileURL: clips), short = ShortcutStore(fileURL: codes), emo = EmoticonStore(directory: dir)
        for f in [clip.file, short.file, emo.file] { f.beforeWrite = { throw Full() } }
        clip.add("甲"); short.add(code: "早", phrase: "早安"); emo.addCustom("(甲)")
        XCTAssertTrue(clip.file.needsSave && short.file.needsSave && emo.file.needsSave)
        XCTAssertFalse(clip.saveAgain() || short.saveAgain() || emo.saveAgain())
        for f in [clip.file, short.file, emo.file] { f.beforeWrite = nil }
        XCTAssertTrue(clip.saveAgain() && short.saveAgain() && emo.saveAgain())
        XCTAssertEqual(ClipboardStore(fileURL: clips).items.map { $0.text }, ["甲"])
        XCTAssertEqual(ShortcutStore(fileURL: codes).items.map { $0.code }, ["早"])
        XCTAssertTrue(EmoticonStore(directory: dir).custom.contains("(甲)"))
    }

    /// 別人（另一個還活著的鍵盤程式）改過檔案：合在一起，不能用自己舊的蓋掉
    func testFileChangedBySomeoneElseIsMergedNotOverwritten() throws {
        let clips = dir.appendingPathComponent("clipboard.json"), codes = dir.appendingPathComponent("shortcuts.json")
        let clipA = ClipboardStore(fileURL: clips), clipB = ClipboardStore(fileURL: clips)
        clipA.add("A 加的"); clipB.add("B 加的"); clipA.add("A 又加的")
        XCTAssertEqual(Set(ClipboardStore(fileURL: clips).items.map { $0.text }), ["A 加的", "B 加的", "A 又加的"])
        let shortA = ShortcutStore(fileURL: codes), shortB = ShortcutStore(fileURL: codes)
        shortA.add(code: "一", phrase: "1"); shortB.add(code: "二", phrase: "2")
        XCTAssertEqual(Set(ShortcutStore(fileURL: codes).items.map { $0.code }), ["一", "二"])
        let emoA = EmoticonStore(directory: dir), emoB = EmoticonStore(directory: dir)
        let a = try XCTUnwrap(emoA.addSticker(pngData: Data([1]))), b = try XCTUnwrap(emoB.addSticker(pngData: Data([2])))
        XCTAssertEqual(Set(EmoticonStore(directory: dir).stickers.map { $0.file }), [a.file, b.file])
    }

    /// 兩邊合在一起時，任何一邊刪掉的都不能再跑回來
    func testDeletedItemsDoNotComeBack() throws {
        let clips = dir.appendingPathComponent("clipboard.json"), codes = dir.appendingPathComponent("shortcuts.json")
        let a = ClipboardStore(fileURL: clips); a.add("留"); a.add("A 刪"); a.add("B 刪")
        let b = ClipboardStore(fileURL: clips)
        func id(_ s: ClipboardStore, _ t: String) throws -> UUID { try XCTUnwrap(s.items.first { $0.text == t }).id }
        a.file.beforeWrite = { throw Full() }
        a.remove(try id(a, "A 刪"))          // 刪了但還沒存成
        b.remove(try id(b, "B 刪"))          // 別人先寫了
        b.add("B 新加")
        a.file.beforeWrite = nil
        XCTAssertTrue(a.saveAgain())
        XCTAssertEqual(Set(a.items.map { $0.text }), ["留", "B 新加"])
        XCTAssertEqual(Set(ClipboardStore(fileURL: clips).items.map { $0.text }), ["留", "B 新加"])

        let c = ShortcutStore(fileURL: codes); c.add(code: "一", phrase: "1"); c.add(code: "二", phrase: "2")
        let d = ShortcutStore(fileURL: codes); d.remove(d.items[0]); c.add(code: "三", phrase: "3")
        XCTAssertEqual(Set(ShortcutStore(fileURL: codes).items.map { $0.code }), ["一", "三"])

        let e = EmoticonStore(directory: dir)
        let x = try XCTUnwrap(e.addSticker(pngData: Data([1]))), y = try XCTUnwrap(e.addSticker(pngData: Data([2])))
        let f = EmoticonStore(directory: dir)
        XCTAssertTrue(f.removeSticker(x))
        let z = try XCTUnwrap(e.addSticker(pngData: Data([3])))
        XCTAssertEqual(EmoticonStore(directory: dir).stickers.map { $0.file }, [z.file, y.file])
        XCTAssertEqual(pictures().sorted(), [z.file, y.file].sorted())
    }

    /// 合併和這次的改動要一次寫進去。分兩次寫、第二次失敗，清單裡會有一張圖已經刪掉的貼圖
    func testMergeAndChangeAreWrittenTogether() throws {
        let a = EmoticonStore(directory: dir), b = EmoticonStore(directory: dir)
        let old = try XCTUnwrap(b.addSticker(pngData: Data([1])))
        var writes = 0
        a.file.beforeWrite = { writes += 1; if writes > 1 { throw Full() } }
        let added = a.addSticker(pngData: Data([2]))
        XCTAssertEqual(writes, 1)
        XCTAssertNotNil(added)
        a.file.beforeWrite = { throw Full() }
        _ = b.addSticker(pngData: Data([3]))
        XCTAssertNil(a.addSticker(pngData: Data([4])))
        let saved = EmoticonStore(directory: dir).stickers
        XCTAssertEqual(saved.count, 3); XCTAssertTrue(saved.contains(old))
        for ref in saved { XCTAssertTrue(pictures().contains(ref.file), "清單裡有、圖卻不見了") }
    }

    /// 取消釘選、改分類：不能因為和別人的檔案合併就變回去
    func testUnpinAndCategoryChangesSurviveAMerge() throws {
        let clips = dir.appendingPathComponent("clipboard.json")
        let a = ClipboardStore(fileURL: clips)
        try a.addCategory("甲"); try a.addCategory("乙")
        a.add("字"); a.add("釘"); a.add("別人改")
        func id(_ s: ClipboardStore, _ t: String) -> UUID { s.items.first { $0.text == t }!.id }
        a.togglePin(id(a, "釘")); try a.assign(id(a, "字"), to: "甲")
        let b = ClipboardStore(fileURL: clips)
        a.file.beforeWrite = { throw Full() }
        a.togglePin(id(a, "釘"))                                  // 取消釘選，還沒存成
        b.togglePin(id(b, "別人改")); try b.assign(id(b, "字"), to: "乙")
        a.file.beforeWrite = nil
        XCTAssertTrue(a.saveAgain())
        let c = ClipboardStore(fileURL: clips)
        XCTAssertEqual(c.items.first { $0.text == "釘" }?.pinned, false)
        XCTAssertEqual(c.items.first { $0.text == "別人改" }?.pinned, true)
        XCTAssertEqual(c.items.first { $0.text == "字" }?.category, "乙")

        let e = EmoticonStore(directory: dir)
        let folder = try e.addStickerFolder("貓"), ref = try XCTUnwrap(e.addSticker(pngData: Data([1]), folder: folder))
        let f = EmoticonStore(directory: dir)
        e.moveSticker(ref.id, to: nil); _ = f.addSticker(pngData: Data([2]))
        XCTAssertNil(EmoticonStore(directory: dir).stickers.first { $0.file == ref.file }?.category)
    }

    /// 匯入剪貼簿時，別人剛加的分類不能被蓋掉
    func testImportKeepsACategoryAddedElsewhere() throws {
        let clips = dir.appendingPathComponent("clipboard.json")
        let a = ClipboardStore(fileURL: clips), b = ClipboardStore(fileURL: clips)
        try b.addCategory("別人的")
        _ = try a.importEntries([], categories: ["匯入的"])
        XCTAssertEqual(Set(ClipboardStore(fileURL: clips).categories), ["別人的", "匯入的"])
    }

    /// 兩個畫面在不同的執行緒同時一直存同一個檔案：一筆都不能少
    func testTwoStoresSavingAtTheSameTimeLoseNothing() throws {
        let clips = dir.appendingPathComponent("clipboard.json"), codes = dir.appendingPathComponent("shortcuts.json")
        let done = DispatchGroup()
        for who in ["甲", "乙", "丙"] {
            DispatchQueue.global().async(group: done) { [dir = dir!] in
                let a = ClipboardStore(fileURL: clips, limit: 500), b = EmoticonStore(directory: dir), c = ShortcutStore(fileURL: codes)
                for n in 0..<30 {
                    _ = a.add("\(who)\(n)"); _ = b.addSticker(pngData: Data("\(who)\(n)".utf8)); _ = c.add(code: "\(who)\(n)", phrase: "x")
                }
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 120), .success)
        XCTAssertEqual(ClipboardStore(fileURL: clips, limit: 500).items.count, 90)
        let stickers = EmoticonStore(directory: dir).stickers
        XCTAssertEqual(stickers.count, 90); XCTAssertEqual(Set(stickers.map { $0.file }), Set(pictures()))
        XCTAssertEqual(ShortcutStore(fileURL: codes).items.count, 90)
    }

    /// 清單讀不到：不能說貼圖刪好了
    func testRemovingAStickerWhileLockedIsNotReportedAsDone() throws {
        let ref = try XCTUnwrap(EmoticonStore(directory: dir).addSticker(pngData: Data([1])))
        let unlock = try lock("emoticons.json")
        let store = EmoticonStore(directory: dir)
        XCTAssertFalse(store.removeSticker(ref))
        try unlock()
        XCTAssertTrue(store.removeSticker(ref))
        XCTAssertEqual(pictures(), [])
    }

    /// 匯入備份時清單寫不進去：圖要還在備份資料夾裡，再試一次一張都不少
    func testFailedBackupImportCanBeRetried() throws {
        let other = dir.appendingPathComponent("backup"), files = other.appendingPathComponent("stickers")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let from = EmoticonStore(directory: other)
        for n in 1...3 { XCTAssertNotNil(from.addSticker(pngData: Data([UInt8(n)]))) }
        let data = try Data(contentsOf: other.appendingPathComponent("emoticons.json"))
        let store = EmoticonStore(directory: dir)
        store.file.beforeWrite = { throw Full() }
        XCTAssertThrowsError(try store.mergeBackup(data, files: files))
        XCTAssertEqual(pictures(), [])
        store.file.beforeWrite = nil
        let result = try store.mergeBackup(data, files: files)
        XCTAssertEqual(result.stickers, 3); XCTAssertEqual(result.missing, 0); XCTAssertEqual(pictures().count, 3)
    }
}

/// 兩個鍵盤畫面同時開著、各自記著剪貼簿：後面那個不能用舊的內容蓋掉前面那個剛做的事
final class TwoScreensStoreTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private var clips: URL { dir.appendingPathComponent("clipboard.json") }
    private func id(_ s: ClipboardStore, _ text: String) -> UUID { s.items.first { $0.text == text }!.id }

    /// 只放得下一個：那邊剛釘住「甲」，這邊還以為沒釘就把它擠掉
    func testAJustPinnedItemIsNotSqueezedOut() {
        ClipboardStore(fileURL: clips, limit: 1).add("甲")
        let here = ClipboardStore(fileURL: clips, limit: 1), there = ClipboardStore(fileURL: clips, limit: 1)
        there.togglePin(id(there, "甲"))
        here.add("乙")
        let now = ClipboardStore(fileURL: clips, limit: 1)
        XCTAssertEqual(Set(now.items.map { $0.text }), ["甲", "乙"])
        XCTAssertTrue(now.items.first { $0.text == "甲" }?.pinned ?? false)
    }

    func testAJustFiledItemIsNotSqueezedOut() throws {
        ClipboardStore(fileURL: clips, limit: 1).add("甲")
        let here = ClipboardStore(fileURL: clips, limit: 1), there = ClipboardStore(fileURL: clips, limit: 1)
        try there.addCategory("工作"); try there.assign(id(there, "甲"), to: "工作")
        here.add("乙")
        XCTAssertEqual(ClipboardStore(fileURL: clips, limit: 1).items.first { $0.text == "甲" }?.category, "工作")
    }

    /// 那邊釘住、這邊改字：同一個東西，改好的字要是釘住的，也不能變成兩個
    func testEditingKeepsThePinFromTheOtherScreen() {
        ClipboardStore(fileURL: clips, limit: 1).add("甲")
        let here = ClipboardStore(fileURL: clips, limit: 1), there = ClipboardStore(fileURL: clips, limit: 1)
        there.togglePin(id(there, "甲"))
        XCTAssertTrue(here.updateText(id(here, "甲"), "甲改"))
        there.add("乙"); there.add("丙")
        let now = ClipboardStore(fileURL: clips, limit: 1)
        XCTAssertEqual(now.items.filter { $0.pinned }.map { $0.text }, ["甲改"])
        XCTAssertEqual(Set(now.items.map { $0.text }), ["甲改", "丙"])
    }

    /// 兩邊畫面上都是沒釘，兩邊都按了釘：是釘住，不是變回沒釘
    func testPinningOnBothScreensStaysPinned() {
        ClipboardStore(fileURL: clips).add("甲")
        let here = ClipboardStore(fileURL: clips), there = ClipboardStore(fileURL: clips)
        there.togglePin(id(there, "甲")); here.togglePin(id(here, "甲"))
        XCTAssertEqual(ClipboardStore(fileURL: clips).items.map { $0.pinned }, [true])
    }

    /// 檔案壞了，兩個畫面同時打開：一邊已經移走壞的、存好新的，另一邊不能把新的也當成壞的移走
    func testADamagedFileIsSetAsideOnlyOnce() throws {
        try Data("壞掉".utf8).write(to: clips)
        let other = DispatchGroup()
        _ = GuardedFile(clips).read { _ in
            // 讀到壞的、還沒移走的那一刻，另一個畫面打開並存了東西
            other.enter()
            DispatchQueue.global().async { ClipboardStore(fileURL: self.clips).add("新的"); other.leave() }
            _ = other.wait(timeout: .now() + 0.5)
            return false
        }
        XCTAssertEqual(other.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(ClipboardStore(fileURL: clips).items.map { $0.text }, ["新的"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("damaged") }.count, 1)
    }

    /// 還原貼圖：清單存好之前，備份那邊的圖都要還在（這時候被系統關掉，再還原一次才不會少圖）
    func testRestoringStickersKeepsTheSourceUntilTheListIsSaved() throws {
        let from = EmoticonStore(directory: dir.appendingPathComponent("a")), ref = from.addSticker(pngData: Data([1, 2, 3]))!
        let list = try Data(contentsOf: from.file.url!), source = from.stickerURL(ref)!
        let to = EmoticonStore(directory: dir.appendingPathComponent("b"))
        var stillThere: Bool?
        to.file.beforeWrite = { stillThere = FileManager.default.fileExists(atPath: source.path) }
        XCTAssertEqual(try to.mergeBackup(list, files: from.stickerDirectory!).stickers, 1)
        XCTAssertEqual(stillThere, true)
        XCTAssertEqual(try Data(contentsOf: to.stickerURL(to.stickers[0])!), Data([1, 2, 3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "存好之後暫存的要清掉，不佔空間")
    }

    /// 表符、片語：那邊剛刪的，這邊再加別的時不會跑回來；那邊剛加的也都在
    func testEmoticonsAndPhrasesFollowTheOtherScreen() throws {
        let a = EmoticonStore(directory: dir), b = EmoticonStore(directory: dir)
        let folder = try a.addStickerFolder("貓")
        let sticker = a.addSticker(pngData: Data([1]))!
        b.addCustom("(甲)"); XCTAssertEqual(try b.addStickerFolder("狗"), "狗")
        b.moveSticker(sticker.id, to: folder); b.pushRecent("x", kind: "k")
        a.pushRecent("y", kind: "k")
        let now = EmoticonStore(directory: dir)
        XCTAssertEqual(Set(now.stickerFolders), ["貓", "狗"]); XCTAssertEqual(now.stickers.map { $0.category }, ["貓"])
        XCTAssertEqual(now.recents("k"), ["y", "x"]); XCTAssertEqual(now.custom.first, "(甲)")
    }
}
