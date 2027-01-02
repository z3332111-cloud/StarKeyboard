import UIKit

// 全部備份：鍵盤這邊把自己的資料裝進備份檔、把備份檔合併進來（格式和傳送方式在 Core 的 Backup.swift）。

/// 用具名剪貼簿當 App 和鍵盤之間的信箱：只有同一個開發者簽的 App 和鍵盤看得到，不是一般的剪貼簿
final class PasteboardBoard: BackupBoard {
    private static let head = "tw.nuonuo.backup.head"
    private static let body = "tw.nuonuo.backup.body"
    private let board: UIPasteboard?

    init(_ name: String) { board = UIPasteboard(name: UIPasteboard.Name(name), create: true) }

    /// App 寫、鍵盤讀
    static let fromApp = PasteboardBoard("tw.nuonuo.backup.app")
    /// 鍵盤寫、App 讀
    static let fromKeyboard = PasteboardBoard("tw.nuonuo.backup.keyboard")

    var changeCount: Int { board?.changeCount ?? -1 }

    func read() -> (message: BackupMessage, data: Data?)? {
        guard let head = board?.data(forPasteboardType: Self.head),
              let message = try? JSONDecoder().decode(BackupMessage.self, from: head) else { return nil }
        return (message, board?.data(forPasteboardType: Self.body))
    }

    func write(_ message: BackupMessage, data: Data?) {
        guard let head = try? JSONEncoder().encode(message) else { return }
        var item: [String: Any] = [Self.head: head]
        if let data { item[Self.body] = data }
        board?.setItems([item])
    }

    func clear() { board?.setItems([]) }
}

/// 要備份的設定。沒列在這裡的不備份：新版提醒、下載中、當掉紀錄這類只和這支手機有關的，
/// 還有「允許外部網路翻譯」（會把文字送出去，換了手機要自己再打開）
enum BackupSettings {
    static let bools: Set<String> = [
        "associations", "autocorrect", "barRounded", "barTranslucent", "candidateUnderline", "clipboardHistoryEnabled", "coverTopGap",
        "customDark", "fullWidthSymbols", "fuzzyKeys", "fuzzyPhonetic", "fuzzyTones", "glideTyping", "haptics", "keySound",
        "pinyinSimplified", "showEmojiKey", "showPasteKey", "stickerGif", "themePhoto", "walkerOn", "zhuyinTenColumns",
    ]
    /// 數字和合理的範圍（檔案壞掉或被改過時，不會讓鍵盤變成看不到）
    static let numbers: [String: ClosedRange<Double>] = [
        "backgroundFade": 0...1, "candidateBarHeight": 20...120, "candidateColor": -1...16_777_215, "candidateTextColor": -1...16_777_215,
        "clipLimit": 1...500, "customHue": 0...1, "customHue2": -1...1, "customSaturation": 0...1, "customSaturation2": 0...1,
        "fontScale": 0.5...2, "gapScale": 0...2, "heightScale": 0.7...1.8, "keyAlpha": 0...1, "keyDepth": 0...3,
        "keyTextColor": -1...16_777_215, "photoIndex": 0...10_000, "shapeScale": 0.5...2, "stickerSize": 0...10,
    ]
    static let strings: Set<String> = [
        "artFinish", "fontFallbackID", "fontID", "keyEffect", "keyFinish", "keyMotion", "keyShape", "keySoundStyle", "lastMode",
        "photoRotation", "spaceEmoji", "spaceStyle", "themeBeforeFox", "themeID", "translateSource", "translateTarget", "walker", "walkerColor-hamster", "walkerColor-rabbit", "zhuyinLayout",
    ]
    static let lists: Set<String> = ["hiddenTools", "modes"]

    static func clean(_ values: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in values {
            if bools.contains(key), let b = value as? Bool { out[key] = b }
            else if let range = numbers[key], let n = value as? NSNumber, range.contains(n.doubleValue) { out[key] = n }
            else if strings.contains(key), let s = value as? String, s.count <= 100 { out[key] = s }
            else if lists.contains(key), let l = value as? [String], l.count <= 100 { out[key] = l }
        }
        return out
    }

    static func collect(_ defaults: UserDefaults = .standard) throws -> Data {
        var values: [String: Any] = [:]
        for key in bools.union(numbers.keys).union(strings).union(lists) { values[key] = defaults.object(forKey: key) }
        return try JSONSerialization.data(withJSONObject: clean(values), options: .sortedKeys)
    }

    static func decode(_ data: Data) throws -> [String: Any] {
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw BackupFailure.damaged }
        return clean(d)
    }
}

extension BackupArchive.Reader {
    /// 匯入前整份檢查：檢查碼、每一種清單的內容。App 選檔案時查一次，鍵盤動到資料之前再查一次
    func checkEverything() throws {
        try verify()
        try checkContents()
        if let d = try data("settings.json") { _ = try BackupSettings.decode(d) }
        if let d = try data("photos.json"), (try? JSONDecoder().decode([KeyboardSettings.BgPhoto].self, from: d)) == nil { throw BackupFailure.damaged }
        if let d = try data("fonts.json"), (try? JSONDecoder().decode([UserFonts.Item].self, from: d)) == nil { throw BackupFailure.damaged }
    }
}

/// 鍵盤這邊要裝進備份的東西（在主執行緒收集，再到背景寫成檔案）
struct BackupContents {
    var items: [(name: String, source: BackupArchive.Source)] = []
    var summary: [String: Int] = [:]

    mutating func add(_ name: String, _ data: Data) { items.append((name, .data(data))) }

    /// 檔案在才放；名字不合規定的（不會是我們自己存的）跳過。回傳有沒有放
    @discardableResult
    mutating func add(_ name: String, file: URL) -> Bool {
        guard BackupArchive.isSafe(name), FileManager.default.fileExists(atPath: file.path) else { return false }
        items.append((name, .file(file)))
        return true
    }

    /// 存在鍵盤裡的清單檔：不存在就沒有，存在卻讀不到就不能備份（會少東西又不知道）
    mutating func addStored(_ name: String) throws {
        let url = Storage.url(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url) else { throw BackupFailure.unreadable }
        add(name, data)
    }
}
