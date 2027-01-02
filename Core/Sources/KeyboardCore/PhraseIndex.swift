import Foundation

/// 注音字典的索引。
///
/// 字詞來自小麥注音 McBopomofo（MIT，https://github.com/openvanilla/McBopomofo）。
/// 以前鍵盤打開時把整個字典（十七萬多筆）讀進記憶體，iPhone 的鍵盤只能用大約 50～70MB，
/// 加上背景照片和字體就會超過、被系統強制關掉（閃退）。
/// 現在改成要用時才去 SQLite 查（都有索引，一次不到 1 毫秒），只留最近查過的一小部分在記憶體。
/// 對外的用法（byReading[key]、rows[id]…）和以前一樣，選字引擎不用改。
/// 兩個引擎（注音、拼音）共用同一個索引。
final class PhraseIndex {
    struct Row {
        let reading: String
        let phrase: String
        let score: Double
    }

    /// 用 key 查出一串 row id（查不到是 nil）
    struct Lookup<Key: Hashable> {
        fileprivate let fetch: (Key) -> [Int]?
        subscript(key: Key) -> [Int]? { fetch(key) }
    }

    /// 用 row id 拿到那一筆
    struct Rows {
        fileprivate let fetch: (Int) -> Row
        subscript(id: Int) -> Row { fetch(id) }
    }

    private let db: SQLiteDB
    private let lock = NSLock()
    private var rowCache: [Int: Row] = [:]
    private var lookupCache: [String: [Int]] = [:]
    private var ngramCache: [String: Int] = [:]
    private let hasNgrams: Bool
    /// 語料的總字數、不同的字有幾個（算單字機率用；打包時存在 ngrams 表的 #N、#V）
    private let totals: (n: Double, v: Double)

    /// 單音節（沒聲調）的所有開頭，組字時用來判斷注音能不能接在一起（只有一千多筆，留在記憶體）
    let prefixes: Set<String>
    /// 可以自己成一個字的音節（沒聲調），例如 ㄩ、ㄐㄩㄝ；「ㄐ」不是
    let syllables: Set<String>
    /// 人名（公眾人物、歷史人物；一千多筆）。沒打過的不主動推薦（舊字典沒有這張表，就是空的）
    let people: Set<String>
    /// 機關、地名（一千多筆）。只打聲母時沒選過的排在一般詞後面
    let proper: Set<String>

    private var obscureCache: [String: Bool] = [:]

    /// 冷僻詞（字典裡最低那幾級，三萬多筆，不整張放記憶體）：用主鍵查，查過的記著
    func isObscure(_ phrase: String) -> Bool {
        lock.lock()
        if let known = obscureCache[phrase] { lock.unlock(); return known }
        lock.unlock()
        var found = false
        db.run("SELECT 1 FROM obscure WHERE phrase = ?1", [.text(phrase)]) { _ in found = true }
        lock.lock()
        if obscureCache.count >= 2000 { obscureCache.removeAll() }
        obscureCache[phrase] = found
        lock.unlock()
        return found
    }

    // 暫存上限：超過就整個清掉重來，記憶體不會一直長
    private static let maxRows = 6000
    private static let maxLookups = 800
    private static let maxNgrams = 12000

    private init(db: SQLiteDB, prefixes: Set<String>, syllables: Set<String>, hasNgrams: Bool, totals: (n: Double, v: Double),
                 people: Set<String>, proper: Set<String>) {
        self.db = db
        self.people = people
        self.proper = proper
        self.totals = totals
        self.prefixes = prefixes
        self.syllables = syllables
        self.hasNgrams = hasNgrams
    }

    static func load(from db: SQLiteDB) -> PhraseIndex {
        var prefixes = Set<String>()
        var syllables = Set<String>()
        db.run("SELECT DISTINCT plain FROM phrases WHERE plain NOT LIKE '%-%'") { stmt in
            var prefix = ""
            let plain = SQLiteDB.text(stmt, 0)
            syllables.insert(plain)
            for ch in plain {
                prefix.append(ch)
                prefixes.insert(prefix)
            }
        }
        var n = 0.0, v = 0.0
        db.run("SELECT gram, n FROM ngrams WHERE gram IN ('#N', '#V')") { stmt in
            if SQLiteDB.text(stmt, 0) == "#N" { n = SQLiteDB.double(stmt, 1) } else { v = SQLiteDB.double(stmt, 1) }
        }
        // 舊字典沒有總數：不用前後文（避免亂加分）
        let hasNgrams = n > 0 && v > 0
        var people = Set<String>()
        db.run("SELECT phrase FROM people") { stmt in people.insert(SQLiteDB.text(stmt, 0)) }
        var proper = Set<String>()
        db.run("SELECT phrase FROM proper") { stmt in proper.insert(SQLiteDB.text(stmt, 0)) }
        return PhraseIndex(db: db, prefixes: prefixes, syllables: syllables, hasNgrams: hasNgrams, totals: (max(n, 1), max(v, 1)),
                           people: people, proper: proper)
    }

    // MARK: 對外的查法（和以前的記憶體版本一樣）

    var rows: Rows { Rows { [unowned self] id in self.row(id) } }

    /// 有聲調的完整讀音 → 分數最高的 80 筆
    var byReading: Lookup<String> {
        Lookup { [unowned self] key in
            self.query("r|" + key, "WHERE reading = ?1 ORDER BY score DESC, phrase ASC LIMIT 80", [.text(key)])
        }
    }

    /// 拿掉聲調的讀音（拼音）
    var byPlain: Lookup<String> {
        Lookup { [unowned self] key in
            self.query("p|" + key, "WHERE plain = ?1 ORDER BY score DESC, phrase ASC LIMIT 80", [.text(key)])
        }
    }

    /// 每個音節的第一個注音（簡拼）。後面還要一筆一筆比，所以拿多一點
    var byAbbr: Lookup<String> {
        Lookup { [unowned self] key in
            self.query("a|" + key, "WHERE abbr = ?1 ORDER BY score DESC, phrase ASC LIMIT 2000", [.text(key)])
        }
    }

    /// 以這個完整音節開頭、而且更長的詞
    var longerByFirst: Lookup<String> {
        Lookup { [unowned self] first in
            self.query("f|" + first, "WHERE reading > ?1 AND reading < ?2 ORDER BY score DESC, phrase ASC LIMIT 160",
                       [.text(first + "-"), .text(first + "-\u{10FFFF}")])
        }
    }

    /// 以這個沒聲調的音節開頭（或只開了頭）的更長詞
    var longerByFirstPlain: Lookup<String> {
        Lookup { [unowned self] head in
            self.query("h|" + head,
                       "WHERE plain > ?1 AND plain < ?2 AND plain LIKE '%-%' ORDER BY score DESC, phrase ASC LIMIT 160",
                       [.text(head), .text(head + "\u{10FFFF}")])
        }
    }

    /// 以這個字開頭的詞，給聯想詞用
    var byFirstChar: Lookup<Character> {
        Lookup { [unowned self] ch in
            let s = String(ch)
            return self.query("c|" + s, "WHERE phrase >= ?1 AND phrase < ?2 ORDER BY score DESC, phrase ASC LIMIT 500",
                              [.text(s), .text(s + "\u{10FFFF}")])
        }
    }

    /// 候選詞接在前面兩個字後面，像不像真的句子：用開放語料算的字串次數（tools/train_lm.py），
    /// 比較「接在前文後面」和「單獨出現」的機率，正的是加分、負的是扣分（以 10 為底的對數）。
    /// 看候選詞的前兩個字：第一個字接在前文後面、第二個字接在「前文最後一個字＋第一個字」後面。
    func contextBonus(tail: String, phrase: String) -> Double {
        guard hasNgrams, !tail.isEmpty, let first = phrase.first else { return 0 }
        let t = Array(tail.suffix(2))
        let a = t.count == 2 ? String(t[0]) : ""
        let b = String(t[t.count - 1])
        let x = String(first)
        var s = log10(trigram(x, a, b)) - log10(unigram(x))
        if phrase.count > 1 {
            let y = String(phrase[phrase.index(after: phrase.startIndex)])
            s += log10(trigram(y, b, x)) - log10(bigram(y, x))
        }
        return s
    }

    // 平滑過的機率：沒看過的接法退回比較短的（三字 → 兩字 → 單字）

    private func unigram(_ x: String) -> Double {
        (Double(ngramCount(x)) + 0.5) / (totals.n + 0.5 * totals.v)
    }

    private func bigram(_ x: String, _ b: String) -> Double {
        (Double(ngramCount(b + x)) + 3 * unigram(x)) / (Double(ngramCount(b)) + 3)
    }

    private func trigram(_ x: String, _ a: String, _ b: String) -> Double {
        guard !a.isEmpty else { return bigram(x, b) }
        return (Double(ngramCount(a + b + x)) + 3 * bigram(x, b)) / (Double(ngramCount(a + b)) + 3)
    }

    /// 現在暫存了多少（測試和量記憶體用）
    var cacheCounts: (rows: Int, lookups: Int, ids: Int, ngrams: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (rowCache.count, lookupCache.count, lookupCache.values.reduce(0) { $0 + $1.count }, ngramCache.count)
    }

    /// 記憶體快不夠時：丟掉暫存
    func trimCaches() {
        lock.lock()
        defer { lock.unlock() }
        rowCache.removeAll()
        lookupCache.removeAll()
        ngramCache.removeAll()
        obscureCache.removeAll()
    }

    // MARK: 實際去 SQLite 查

    private func query(_ cacheKey: String, _ whereClause: String, _ args: [SQLiteDB.Value]) -> [Int]? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = lookupCache[cacheKey] { return cached.isEmpty ? nil : cached }
        if lookupCache.count > Self.maxLookups { lookupCache.removeAll() }
        if rowCache.count > Self.maxRows { rowCache.removeAll() }
        var ids: [Int] = []
        db.run("SELECT rowid, reading, phrase, score FROM phrases " + whereClause, args) { stmt in
            let id = Int(SQLiteDB.double(stmt, 0))
            ids.append(id)
            if self.rowCache[id] == nil {
                self.rowCache[id] = Row(reading: SQLiteDB.text(stmt, 1), phrase: SQLiteDB.text(stmt, 2),
                                   score: SQLiteDB.double(stmt, 3))
            }
        }
        lookupCache[cacheKey] = ids
        return ids.isEmpty ? nil : ids
    }

    private func row(_ id: Int) -> Row {
        lock.lock()
        defer { lock.unlock() }
        if let r = rowCache[id] { return r }
        var found = Row(reading: "", phrase: "", score: -99)
        db.run("SELECT reading, phrase, score FROM phrases WHERE rowid = ?1", [.int(id)]) { stmt in
            found = Row(reading: SQLiteDB.text(stmt, 0), phrase: SQLiteDB.text(stmt, 1), score: SQLiteDB.double(stmt, 2))
        }
        if rowCache.count >= Self.maxRows { rowCache.removeAll() }
        rowCache[id] = found
        return found
    }

    private func ngramCount(_ gram: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if let n = ngramCache[gram] { return n }
        if ngramCache.count > Self.maxNgrams { ngramCache.removeAll() }
        var n = 0
        db.run("SELECT n FROM ngrams WHERE gram = ?1", [.text(gram)]) { stmt in n = Int(SQLiteDB.double(stmt, 0)) }
        ngramCache[gram] = n
        return n
    }
}
