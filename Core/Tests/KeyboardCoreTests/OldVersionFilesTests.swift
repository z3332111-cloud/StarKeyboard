import XCTest
@testable import KeyboardCore

/// 大家是直接蓋在舊版上更新的：v0.19.0 實際寫出來的檔案（假資料），新版要全部讀得到，接著用也不能把舊的弄丟
final class OldVersionFilesTests: XCTestCase {
    private let files = [
        "clipboard.json": #"{"categories":["工作"],"items":[{"id":"22B22BCD-AD91-446B-864A-6B702744187A","date":820574710.8713139,"text":"內容 49 😀\n第二行","pinned":false},{"id":"33B61A8A-C6E8-4AEA-8F78-23E525ED22F8","date":820574710.8707798,"text":"釘選的","pinned":true,"category":"工作"}]}"#,
        "emoticons.json": #"{"custom":["(=^･ω･^=)","ʕ•ᴥ•ʔ"],"stickers":[],"symbols":["★☆"],"stickerFolders":["貓貓"],"recents":{}}"#,
        "learned.json": #"{"chosen":["ㄇ*\t貓1","ㄇㄠ\t貓1"],"recency":{"ㄇㄠ":{"貓1":4},"ㄇ*":{"貓1":4},"ㄋㄧˇ-ㄏㄠˇ":{"妮好":2},"ㄋ*-ㄏ*":{"妮好":2}},"blocked":["壞詞"],"counts":{"ㄇㄠ":{"貓1":43},"ㄇ*":{"貓1":43},"ㄋㄧˇ-ㄏㄠˇ":{"妮好":2},"ㄋ*-ㄏ*":{"妮好":2},"":{"貓1":43,"妮好":2}},"clock":4}"#,
        "shortcuts.json": #"[{"code":"tel","phrase":"電話"},{"code":"dz","phrase":"地址一段"}]"#,
    ]

    func testFilesFromV0190AreAllKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, json) in files { try Data(json.utf8).write(to: dir.appendingPathComponent(name)) }
        for round in 0..<2 {
            let learned = UserPhraseModel(fileURL: dir.appendingPathComponent("learned.json"), asynchronousWrites: false)
            let clip = ClipboardStore(fileURL: dir.appendingPathComponent("clipboard.json"), limit: 200)
            let short = ShortcutStore(fileURL: dir.appendingPathComponent("shortcuts.json"))
            let emo = EmoticonStore(directory: dir)
            XCTAssertEqual(learned.pickCount(reading: "ㄇㄠ", phrase: "貓1"), 43, "第 \(round) 次打開")
            XCTAssertEqual(learned.pickCount(reading: "ㄋㄧˇ-ㄏㄠˇ", phrase: "妮好"), 2)
            XCTAssertTrue(learned.blockedPhrases.contains("壞詞"))
            XCTAssertTrue(clip.items.contains { $0.text == "內容 49 😀\n第二行" })
            XCTAssertEqual(clip.items.filter { $0.pinned }.map(\.text), ["釘選的"])
            XCTAssertEqual(clip.items.first { $0.pinned }?.category, "工作")
            XCTAssertEqual(short.matching("dz"), ["地址一段"]); XCTAssertEqual(short.matching("tel"), ["電話"])
            XCTAssertTrue(emo.custom.contains("(=^･ω･^=)")); XCTAssertEqual(emo.customSymbols, ["★☆"])
            // 更新之後接著用：再存一次，舊的要還在
            learned.record(reading: "ㄍㄡˇ", phrase: "狗")
            _ = clip.add("更新後新的"); short.add(code: "new\(round)", phrase: "新片語"); emo.addCustom("新\(round)")
        }
    }
}
