import Foundation

/// 用中文找表情符號：打「蛋糕」「珍奶」「台灣」就找得到 🍰🧋🇹🇼。
/// 關鍵字來自 Unicode CLDR 的繁體中文表符註解（tools/build_emoji_keywords.py 產生 emoji_zh.txt），
/// 再加上 EmojiSuggestions 手寫的常用說法（哈哈、晚安…）。和安卓 EmojiSearch.kt 同一套規則。
final class EmojiSearch {
    struct Entry {
        let emoji: String
        /// 第一個是名稱，後面是關鍵字
        let words: [String]
    }

    let entries: [Entry]
    /// 關鍵字 → 有這個關鍵字的表情（照面板順序）
    private let index: [String: [Int]]
    private let byEmoji: [String: Int]

    /// 一個關鍵字對到太多表情（「臉」「動物」「食物」）：打字時不拿來推薦，太吵
    static let broadLimit = 10

    init(text: String) {
        var list: [Entry] = []
        var index: [String: [Int]] = [:]
        var byEmoji: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let emoji = String(parts[0])
            guard byEmoji[emoji] == nil else { continue }
            let words = parts[1].split(separator: "|").map(String.init).filter { !$0.isEmpty }
            guard !words.isEmpty else { continue }
            byEmoji[emoji] = list.count
            list.append(Entry(emoji: emoji, words: words))
        }
        // 名稱剛好是這個詞的排前面（「台灣」先 🇹🇼 再 🧋），再來是關鍵字有這個詞的
        for (i, entry) in list.enumerated() { index[entry.words[0], default: []].append(i) }
        for (i, entry) in list.enumerated() {
            for w in Set(entry.words.dropFirst()) where w != entry.words[0] { index[w, default: []].append(i) }
        }
        // 手寫的常用說法也當關鍵字（「笑死」→ 🤣😂）
        for (word, emojis) in EmojiSuggestions.table {
            for e in emojis {
                guard let i = byEmoji[e] ?? byEmoji[e.replacingOccurrences(of: "\u{FE0F}", with: "")] else { continue }
                if !(index[word]?.contains(i) ?? false) { index[word, default: []].insert(i, at: 0) }
            }
        }
        self.entries = list
        self.index = index
        self.byEmoji = byEmoji
    }

    convenience init?(url: URL) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        self.init(text: text)
    }

    /// 打字找：名稱完全一樣最前面，再來關鍵字一樣、開頭一樣、包含這幾個字
    func search(_ raw: String, limit: Int = 80) -> [String] {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        var best: [Int: Int] = [:]
        func note(_ i: Int, _ score: Int) {
            if let old = best[i], old <= score { return }
            best[i] = score
        }
        // 手寫的常用說法（哈哈、晚安）排最前
        if let hand = EmojiSuggestions.table.first(where: { $0.0 == q }) {
            for e in hand.1 { if let i = byEmoji[e] { note(i, 0) } }
        }
        for (i, entry) in entries.enumerated() {
            for (k, w) in entry.words.enumerated() {
                let score: Int
                if w == q { score = k == 0 ? 1 : 2 }
                else if w.hasPrefix(q) { score = k == 0 ? 3 : 4 }
                else if w.contains(q) { score = 5 }
                else if q.count >= 2, q.contains(w), w.count >= 2 { score = 6 }   // 打「好想睡覺」也找得到「睡覺」
                else { continue }
                note(i, score)
            }
        }
        return best.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }
            .prefix(limit).map { entries[$0.key].emoji }
    }

    /// 句尾的語助詞：「下雨了」「好冷喔」也看得出是「下雨」「好冷」
    private static let particles: Set<Character> = ["了", "啦", "喔", "哦", "耶", "呢", "吧", "啊", "呀", "欸", "囉", "嗎", "唷", "齁", "捏"]

    /// 打字時推薦：前面的字結尾剛好是某個關鍵字（越長越優先），最多 limit 個
    func suggest(after text: String, limit: Int = 3) -> [String] {
        var chars = Array(text.trimmingCharacters(in: .whitespaces))
        var dropped = 0
        while let last = chars.last, Self.particles.contains(last), dropped < 2, chars.count > 1 { chars.removeLast(); dropped += 1 }
        var out = EmojiSuggestions.after(String(chars))
        guard !chars.isEmpty else { return Array(out.prefix(limit)) }
        // 從長到短：四個字、三個字、兩個字、一個字（一個字要對得很準才算）
        for n in stride(from: min(6, chars.count), through: 1, by: -1) {
            guard out.count < limit else { break }
            let tail = String(chars[(chars.count - n)...])
            guard let hits = index[tail], hits.count <= Self.broadLimit else { continue }
            // 一個字（「好」「火」）：只有名稱就是這個字的才算（🔥 叫「火」；「好」只是很多表情的關鍵字之一）
            let picked = n == 1 ? hits.filter { entries[$0].words[0] == tail } : hits
            guard !picked.isEmpty else { continue }
            for i in picked where !out.contains(entries[i].emoji) {
                out.append(entries[i].emoji)
                if out.count >= limit { break }
            }
            break   // 只用最長那個對到的詞，不要把短的也加進來（「生日快樂」不要再加「快樂」的）
        }
        return Array(out.prefix(limit))
    }
}
