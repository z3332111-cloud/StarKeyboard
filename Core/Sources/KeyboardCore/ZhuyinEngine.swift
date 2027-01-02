import Foundation

struct Candidate: Equatable {
    enum Kind: Equatable {
        case sentence   // 整串自動組好的句子
        case phrase     // 字典裡的詞或單字
        case literal    // 查不到，直接用注音符號
        case raw        // 使用者要直接送出注音本身（ㄓㄜㄧㄤㄇ）
    }

    let text: String
    let span: Int       // 用掉前面幾個音節
    let kind: Kind
    var reading: String? = nil   // 預測的詞：完整讀音（選了要記成這個，不是只打的那幾個字）
}

/// 注音選字：查小麥注音的字典（SQLite），整串用動態規劃找分數最高的斷詞
final class ZhuyinEngine {
    struct Scored {
        let text: String
        let score: Double
        var corrections: Int = 0
    }

    static let maxPhraseLength = 6
    /// 查不到的音節的分數（字典分數是 log10 機率，大約 -2 到 -8）
    static let unknownPenalty: Double = -30
    /// 使用者自己學到、字典沒有的詞
    static let userPhraseBase: Double = -6

    /// 整份字典。注音和拼音各有一個引擎，但可以共用同一個索引。
    private let index: PhraseIndex
    /// 用哪一欄查：注音用 reading（有聲調），拼音用 plain（沒聲調）
    private let column: String
    // 滿了換一批，不整個清空：很長的句子還沒送出時，整個清空那一下要重查兩萬多次（電腦上就要 2.8 秒）
    private var cache = TwoBatches<String, [Scored]>()
    private var lookupCache = TwoBatches<String, [(phrase: String, score: Double)]>()
    /// 新的一批裡有幾筆
    private var lookupEntries = 0
    private var fuzzyCache = TwoBatches<String, [Scored]>()
    private struct Completion {
        let text: String
        let reading: String
        let score: Double
        /// 聯想用：整個詞（淡水河），和是不是自己打過的
        var whole = ""
        var learned = false
    }
    // 只快取本機查詢；同一句話打不同注音時不重查前文，避免每按一鍵掃字典。
    private var predictionRows: [String: [Completion]] = [:]
    private var contextCache: [String: [Completion]] = [:]
    private var alternativeCache: [String: [(reading: String, penalty: Double)]] = [:]

    /// 容錯：打錯鍵、聲調錯、ㄣㄥ這類模糊音也猜得到
    struct FuzzyOptions: Equatable {
        var keyNeighbors = true   // 打出來的音不存在時，試試旁邊的鍵
        var tones = true          // 聲調打錯或忘了打
        var phonetic = false      // ㄣㄥ、ㄓㄗ、ㄔㄘ、ㄕㄙ 分不清
    }

    private var fuzzyStorage = FuzzyOptions()
    /// 改設定和背景選字可能同時發生（好幾個鍵盤畫面共用同一個引擎）：一定要先拿鎖才清暫存，不然會當掉
    var fuzzy: FuzzyOptions {
        get {
            queryLock.lock()
            defer { queryLock.unlock() }
            return fuzzyStorage
        }
        set {
            queryLock.lock()
            defer { queryLock.unlock() }
            guard newValue != fuzzyStorage else { return }
            fuzzyStorage = newValue
            clearSegmentations()
            fuzzyCache.removeAll()
            alternativeCache.removeAll()
        }
    }

    /// 學過的單字最多比同音字的第一名高多少（整句斷詞用）
    static let learnedSingleLead: Double = 0.3
    /// 整句斷詞時，自己學過的詞每多一個字加多少（只在整句裡用，單獨候選本來就排第一）
    static let learnedPhraseBonus: Double = 2.0
    static let tonePenalty: Double = -2.5
    static let phoneticPenalty: Double = -1.2
    static let neighborPenalty: Double = -2.5
    /// 只打了開頭（ㄋ 當 ㄋㄧ），比打完整的排後面一點
    static let prefixPenalty: Double = -1.0
    /// 簡拼裡的 ㄎㄞ 拆成 ㄎ＋ㄞ 兩個字的讀法加分（前一個字只打了聲母，多半整串都是簡拼）
    static let splitBonus: Double = 2.5
    /// 單獨一個音節（ㄨㄢ）拆開的詞，分數和最好的單字差多少以內才列出來（ㄋㄧ 的「難以」差太多就不列）
    static let loneSplitRange: Double = 1.5
    let userModel: UserPhraseModel
    /// 選字可能在背景跑，和主執行緒的學習、送出共用同一把鎖。
    private let queryLock = TracedLock()

    init(db: SQLiteDB, userModel: UserPhraseModel, column: String = "reading", sharedIndex: PhraseIndex? = nil) {
        // 建索引只發生在鍵盤打開時（或測試建立引擎時），不發生在每個按鍵。
        self.index = sharedIndex ?? PhraseIndex.load(from: db)
        self.userModel = userModel
        self.column = column
    }

    convenience init?(path: String, userModel: UserPhraseModel, column: String = "reading") {
        guard let db = SQLiteDB(path: path) else { return nil }
        self.init(db: db, userModel: userModel, column: column)
    }

    /// 同一份字典、另一份學習紀錄。評測重載學習檔時不必再讀一次字典。
    init(index: PhraseIndex, userModel: UserPhraseModel, column: String = "reading") {
        self.index = index
        self.userModel = userModel
        self.column = column
    }

    func sharingIndex(userModel: UserPhraseModel) -> ZhuyinEngine {
        ZhuyinEngine(index: index, userModel: userModel, column: column)
    }

    // MARK: 字典格式（tools/build_dict.py 也是用這個）

    static func createSchema(in db: SQLiteDB) {
        db.execute("CREATE TABLE IF NOT EXISTS phrases(reading TEXT NOT NULL, plain TEXT NOT NULL, abbr TEXT NOT NULL, phrase TEXT NOT NULL, score REAL NOT NULL)")
        db.execute("CREATE INDEX IF NOT EXISTS idx_reading ON phrases(reading, score DESC)")
        db.execute("CREATE INDEX IF NOT EXISTS idx_plain ON phrases(plain, score DESC)")
        db.execute("CREATE INDEX IF NOT EXISTS idx_abbr ON phrases(abbr, score DESC)")
        db.execute("CREATE INDEX IF NOT EXISTS idx_phrase ON phrases(phrase)")
    }

    static func insert(into db: SQLiteDB, reading: String, phrase: String, score: Double) {
        let plain = String(reading.filter { !Bopomofo.tones.contains($0) })
        let abbr = String(reading.split(separator: "-").compactMap { $0.first })
        db.run("INSERT INTO phrases(reading, plain, abbr, phrase, score) VALUES (?1, ?2, ?3, ?4, ?5)",
               [.text(reading), .text(plain), .text(abbr), .text(phrase), .double(score)])
    }

    /// 畫面上顯示的注音（拿掉查字典用的 * 和 ~）
    static func display(_ reading: String) -> String {
        reading.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "~", with: "")
    }

    /// 可能是兩個字的音節（ㄎㄞ*~、ㄨㄞ*~）拆成兩個只打開頭的字（ㄎ*、ㄞ*）；拆不了回傳 nil
    static func splitAbbreviation(_ reading: String) -> [String]? {
        guard reading.hasSuffix("*~") else { return nil }
        let body = Array(reading.dropLast(2))
        guard body.count == 2, let first = Bopomofo.kind(of: body[0]), first == .initial || first == .medial,
              let next = Bopomofo.kind(of: body[1]), next == .medial || next == .rhyme else { return nil }
        return [String(body[0]) + "*", String(body[1]) + "*"]
    }

    /// 可能是兩個簡拼字的音節（ㄎㄞ），只有前後都是「只打聲母」的簡拼時才拆。
    /// - 後面接打完整的音節：使用者回到完整打法，不拆（ㄏ ㄎㄞ ㄒㄧㄣ 是好開心，不是好可愛心）
    /// - 前面是打完整的音節：使用者正在打完整的字，不拆（ㄍㄜ ㄔㄨ ㄒ 是個出現，不是個吃完…）
    /// - 單獨的 ㄧ、ㄨ、ㄩ 本身就是完整的字（一、無、魚），不算簡拼的證據（ㄉㄧ ㄧ ㄍㄜ 是第一個，不是都有一個）
    static func settleSplits(_ readings: [String]) -> [String] {
        func isBareInitial(_ r: String) -> Bool {
            r.count == 2 && r.hasSuffix("*") && r.first.flatMap { Bopomofo.kind(of: $0) } == .initial
        }
        var out = readings
        for j in out.indices where out[j].hasSuffix("~") {
            let nextOK = j == out.count - 1 || isBareInitial(readings[j + 1])
            let prevOK = j == 0 || isBareInitial(readings[j - 1])
            if !(nextOK && prevOK) { out[j].removeLast() }
        }
        return out
    }

    /// 查學習紀錄用的讀音：拿掉「可能是兩個字」的 ~（帶著 ~ 會對不上，學過的詞就排不到前面）
    static func learnKey<S: Sequence>(_ readings: S) -> String where S.Element == String {
        readings.map { $0.hasSuffix("~") ? String($0.dropLast()) : $0 }.joined(separator: "-")
    }

    /// 讀音合不合 pattern：有 * 的音節只要開頭一樣（聲調不限），其他要完全一樣。合的話回傳要扣的分數
    static func matchPenalty(_ pattern: [Substring], _ reading: [Substring], ignoreTones: Bool = false) -> Double? {
        guard pattern.count == reading.count else { return nil }
        var penalty: Double = 0
        for (want, have) in zip(pattern, reading) {
            guard want.hasSuffix("*") else {
                let h = ignoreTones ? Substring(have.filter { !Bopomofo.tones.contains($0) }) : have
                if want != h { return nil }
                continue
            }
            let head = want.dropLast()
            let plain = String(have.filter { !Bopomofo.tones.contains($0) })
            guard plain.hasPrefix(head) else { return nil }
            // 拼音（ignoreTones）只打聲母時，剛好只有聲母的音（shi＝ㄕ）不該比其他音（suo）優先：不扣分
            if plain.count != head.count && !ignoreTones { penalty += prefixPenalty }
        }
        return penalty
    }

    /// 查字典：讀音裡有沒打完的音節（*）就用開頭注音查，再一個一個比
    private func lookup(_ key: String) -> [(phrase: String, score: Double)] {
        if let cached = lookupCache.new[key] { return cached }
        if let cached = lookupCache.get(key) { lookupEntries += cached.count; return cached }
        var out: [(phrase: String, score: Double)] = []
        defer {
            // 用總筆數管記憶體（大多數組合是空的），不是用幾組：以前 512 組，長句子一輪就滿、一直重查
            if lookupCache.new.count >= 2000 || lookupEntries + out.count > 16000 {
                lookupCache.turnOver()
                lookupEntries = 0
            }
            lookupCache.set(key, out)
            lookupEntries += out.count
        }
        if key.contains("|") {
            // 拼音簡拼 s 可能是 ㄙ 或 ㄕ（寫成「ㄙ|ㄕ*」）：每種組合都查
            var merged: [String: Double] = [:]
            for variant in Self.expandAlternatives(key) {
                for (phrase, score) in lookup(variant) where score > (merged[phrase] ?? -Double.greatestFiniteMagnitude) {
                    merged[phrase] = score
                }
            }
            out = merged.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(80).map { ($0.key, $0.value) }
            return out
        }
        guard key.contains("*") else {
            let ids = column == "plain" ? index.byPlain[key] : index.byReading[key]
            for id in ids ?? [] {
                let row = index.rows[id]
                out.append((row.phrase, row.score))
            }
            return out
        }
        let pattern = key.split(separator: "-")
        let abbr = String(pattern.compactMap { $0.first })
        var best: [String: Double] = [:]
        let toneless = column == "plain"
        // 索引已按分數由高到低。罰分只會更低，所以後面的列不可能再擠進前 80 名時就可以停。
        var floor = -Double.greatestFiniteMagnitude
        for id in index.byAbbr[abbr] ?? [] {
            let row = index.rows[id]
            if best.count >= 80 && row.score <= floor { break }
            guard let penalty = Self.matchPenalty(pattern, row.reading.split(separator: "-"), ignoreTones: toneless) else { continue }
            let s = row.score + penalty
            if let old = best[row.phrase], old >= s { continue }
            best[row.phrase] = s
            if best.count >= 80 {
                floor = best.values.sorted(by: >)[79]
            }
        }
        for (phrase, score) in best.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }).prefix(80) {
            out.append((phrase, score))
        }
        return out
    }

    // MARK: 查詢

    /// 一段注音（例如 ["ㄋㄧˇ", "ㄏㄠˇ"]）對應的所有詞，分數高的在前面
    /// 每個音都打了聲調：要照打的音找，只看聲母記下來的詞（選過「是我」）不能跑進 ㄕˊㄨˋ
    private static func isComplete(_ readings: ArraySlice<String>) -> Bool {
        readings.allSatisfy { $0.last.map { Bopomofo.tones.contains($0) } ?? false }
    }

    /// 拼音、和聲調都打了的注音用。
    /// 選過的詞放進這個讀音的候選：照這個讀音選過的就算；用簡拼（只打 h）選過的，
    /// 要每個字都真的念這個音（ㄋㄏ 選過「妳好」→ 打 ㄋㄧˇㄏㄠˇ 有；h 選過「會」→ 打 hao 沒有）
    private func fits(_ phrase: String, _ readings: ArraySlice<String>, key: String) -> Bool {
        if userModel.hasExact(reading: key, phrase: phrase) { return true }
        let chars = Array(phrase)
        guard chars.count == readings.count else { return false }
        for (c, r) in zip(chars, readings) {
            let one = String(c)
            if !lookup(r).contains(where: { $0.phrase == one }) && !userModel.hasExact(reading: r, phrase: one) { return false }
        }
        return true
    }

    func phrases(_ readings: ArraySlice<String>) -> [Scored] {
        let key = readings.joined(separator: "-")
        if let cached = cache.get(key) { return cached }

        var best: [String: Double] = [:]
        var order: [String] = []
        for (phrase, score) in lookup(key) where best[phrase] == nil && !userModel.isBlocked(phrase) {
            best[phrase] = score
            order.append(phrase)
        }
        for phrase in userModel.phrases(for: key) where best[phrase] == nil && !userModel.isBlocked(phrase)
            && (!(column == "plain" || Self.isComplete(readings)) || fits(phrase, readings, key: key)) {
            best[phrase] = Self.userPhraseBase
            order.append(phrase)
        }

        // 學過的單字只在同音字裡勝出：最多比字典最常用的同音字高一點。
        // 不然常選的字（ㄏ 選「會」）每個字都加很多分，一長串就把「哈哈哈」這種詞拆成「會會會」
        let topSingle = lookup(key).filter { $0.phrase.count == 1 }.map { $0.score }.max()
        var list = order.enumerated().map { (i, phrase) -> (Int, Scored) in
            let raw = best[phrase]!
            var score = raw + userModel.boost(reading: key, phrase: phrase)
            if phrase.count == 1, let top = topSingle {
                score = min(score, max(raw, top + Self.learnedSingleLead))
            }
            return (i, Scored(text: phrase, score: score))
        }
        // 選過一次就排在沒選過的前面；次數一樣再看最近一次，然後才是詞頻。
        list.sort { a, b in
            let pa = userModel.preference(reading: key, phrase: a.1.text)
            let pb = userModel.preference(reading: key, phrase: b.1.text)
            if let first = UserPhraseModel.ranks(pa, before: pb) { return first }
            if a.1.score != b.1.score { return a.1.score > b.1.score }
            return a.0 < b.0
        }
        let result = list.map { $0.1 }
        // 快取要有上限：打字打久了會越存越多，iPhone 鍵盤記憶體很少會被系統關掉
        if cache.new.count >= 1024 { cache.turnOver() }
        cache.set(key, result)
        return result
    }

    /// 和 phrases 一樣，但也算進打錯的可能（每個詞最多猜錯一個音節，分數扣一點）
    func fuzzyPhrases(_ readings: ArraySlice<String>) -> [Scored] {
        let key = readings.joined(separator: "-")
        if let cached = fuzzyCache.get(key) { return cached }
        var best: [String: Double] = [:]
        var order: [String] = []
        var corrections: [String: Int] = [:]
        func merge(_ list: [Scored], _ penalty: Double, corrected: Bool = false) {
            for p in list {
                let s = p.score + penalty
                let errors = corrected ? 1 : 0
                if let old = best[p.text] {
                    if errors < corrections[p.text]! || (errors == corrections[p.text]! && s > old) {
                        best[p.text] = s
                        corrections[p.text] = errors
                    }
                } else {
                    best[p.text] = s
                    corrections[p.text] = errors
                    order.append(p.text)
                }
            }
        }
        // ~ 只是「可能是兩個字」的記號，查字典時拿掉
        let syllables = readings.map { $0.hasSuffix("~") ? String($0.dropLast()) : $0 }
        merge(phrases(syllables[...]), 0)
        // 很長的一串不每個音節都猜錯字（太慢）；詞最多 4 個字時才猜
        for j in syllables.indices where syllables.count <= 4 {
            for alt in alternatives(for: syllables[j]) {
                var variant = syllables
                variant[j] = alt.reading
                merge(phrases(variant[...]), alt.penalty, corrected: true)
            }
        }
        // 簡拼的 ㄎㄞ 也當成 ㄎ＋ㄞ 兩個字試試（第一個組合是都不拆，上面已經查過）
        var variants: [[String]] = [[]]
        for (r, plain) in zip(readings, syllables) {
            let unsplit = variants.map { $0 + [plain] }
            variants = unsplit + (Self.splitAbbreviation(r).map { parts in variants.map { $0 + parts } } ?? [])
        }
        for variant in variants.dropFirst() where variant.count <= Self.maxPhraseLength {
            merge(phrases(variant[...]), Self.splitBonus)
        }
        var list = order.enumerated().map { (i, text) in (i, Scored(text: text, score: best[text]!, corrections: corrections[text]!)) }
        // 容錯只排在符合輸入的候選後面，學習分數不能蓋過已輸入的音。
        list.sort {
            if $0.1.corrections != $1.1.corrections { return $0.1.corrections < $1.1.corrections }
            return $0.1.score != $1.1.score ? $0.1.score > $1.1.score : $0.0 < $1.0
        }
        let result = list.map { $0.1 }
        if fuzzyCache.new.count >= 512 { fuzzyCache.turnOver() }
        fuzzyCache.set(key, result)
        return result
    }

    /// 一個音節可能是哪些音打錯了（只留字典裡真的有的）
    func alternatives(for reading: String) -> [(reading: String, penalty: Double)] {
        if let cached = alternativeCache[reading] { return cached }
        // 沒打聲調的音節（ㄎㄜ*）聲調本來就不限，只猜「按到旁邊的鍵」；只打一個注音的簡拼範圍已經很大，不猜
        let open = reading.hasSuffix("*")
        let body = open ? String(reading.dropLast()) : reading
        if open && body.count < 2 { return [] }
        var syllable = Syllable()
        for c in body { syllable.put(c) }
        var out: [(reading: String, penalty: Double)] = []
        var seen: Set<String> = [body]
        func add(_ s: Syllable, _ penalty: Double) {
            let r = s.reading
            guard s.hasSound, !seen.contains(r) else { return }
            seen.insert(r)
            let key = open ? r + "*" : r
            if !phrases([key][...]).isEmpty { out.append((key, penalty)) }
        }

        if fuzzy.tones && !open {
            for tone in [nil, "ˊ", "ˇ", "ˋ", "˙"] as [Character?] where tone != syllable.tone {
                var s = syllable
                s.tone = tone
                add(s, Self.tonePenalty)
            }
        }
        if fuzzy.phonetic {
            if let i = syllable.initial, let swap = Bopomofo.similar[i] {
                var s = syllable
                s.initial = swap
                add(s, Self.phoneticPenalty)
            }
            if let f = syllable.rhyme, let swap = Bopomofo.similar[f] {
                var s = syllable
                s.rhyme = swap
                add(s, Self.phoneticPenalty)
            }
        }
        // 按到旁邊的鍵（上下左右）：打出來的音根本不存在時多半是按錯；存在的話也試，但扣多一點分
        if fuzzy.keyNeighbors {
            let penalty = phrases([reading][...]).isEmpty ? Self.neighborPenalty : Self.neighborPenalty - 1.5
            for c in body {
                for n in Bopomofo.neighbors[c] ?? [] {
                    var s = syllable
                    switch Bopomofo.kind(of: c) {
                    case .initial: s.initial = nil
                    case .medial: s.medial = nil
                    case .rhyme: s.rhyme = nil
                    case .tone: s.tone = nil
                    case nil: continue
                    }
                    s.put(n)
                    add(s, penalty)
                }
            }
        }
        if alternativeCache.count >= 256 { alternativeCache.removeAll() }
        alternativeCache[reading] = out
        return out
    }

    /// 整串注音分數最高的斷法。contextual 用前後文在同音詞裡挑；關掉就是只看詞頻的對照。
    func bestSegments(_ readings: [String], contextual: Bool = true) -> [Scored] {
        queryLock.lock()
        defer { queryLock.unlock() }
        return segmentation(of: Self.settleSplits(readings), contextual: contextual).map {
            Scored(text: $0.text, score: $0.score)
        }
    }

    /// 前後文的分量：0.6 倍的對數機率差，單一接法最多加減 2.5（用 everyday 測試句調出來的）
    static let contextWeight = 0.6
    static let contextClip = 2.5
    /// 每個位置留幾種「最後兩個字」的走法：後面的字可以回頭改前面的選擇（例如「再看一次」的「再」）
    static let beamWidth = 6

    /// 句尾的語氣詞（太厲害了「吧」、對不起「啦」）：字典和語料多半是新聞和百科，很少有語氣詞，
    /// 不補一點的話句尾會變成「了八」「起拉」。只在整串的最後一個字加分
    static let endingParticles: Set<String> = ["吧", "啦", "耶", "喔", "囉", "嗎", "呢", "啊", "嘛"]
    static let endingParticleBonus = 0.5
    private static let numerals = Set("零一二三四五六七八九十百千萬兩第")

    static func isEndingParticle(_ text: String, after tail: String, reading: String) -> Bool {
        guard endingParticles.contains(text), let last = tail.last, !numerals.contains(last) else { return false }
        // 把門拉、往外拉、向外拉：前面是這些字時，後面多半是動詞
        if text == "啦", tail.contains(where: { "把往向".contains($0) }) { return false }
        // 只打了聲母（ㄅ）：還看不出是不是語氣詞
        return reading.contains { Bopomofo.kind(of: $0).map { $0 != .initial && $0 != .tone } ?? false }
    }

    /// 斷詞，附上每一段用掉的起始音節。呼叫端要已持有 queryLock。
    /// contextual：每個位置照「最後兩個字」留幾條走法，候選詞看接在前文後面像不像真的句子（PhraseIndex.contextBonus）；
    /// 關掉就是只看詞頻、每個位置只留最好的一條（測試用的對照）。錯字修正少的永遠優先。
    private func segmentation(of readings: [String], contextual: Bool) -> [(start: Int, text: String, score: Double)] {
        segmentationResult(of: readings, contextual: contextual).parts
    }

    /// 同一次選字裡同樣的斷詞常常算兩次（湊整句、再檢查整句裡有沒有要藏的詞）：記住最近幾次的結果。
    /// 斷詞看前文和學過的詞，所以前文跟著當 key，學到新詞時清掉
    private var segmentationMemo: [String: (parts: [(start: Int, text: String, score: Double)], errors: Int, score: Double)] = [:]

    /// 整串注音當成一句話有多通順：猜錯幾個音、總分多少（越大越好）。
    /// 給「黏在一起的兩個字要不要拆開」比較用（ㄕㄨ 是「書」還是「是＋無…」）
    /// breaks：哪幾個字是從前一個字拆出來的。跨過拆開處的詞（ㄕ｜ㄨ 食物）不算選過的加分：
    /// 選過「食物」「是我」是記得那個詞，不代表每個「書」「說」都要拆開（想看書 不是 想看食物）
    func sentenceFit(_ readings: [String], before context: String = "", breaks: Set<Int> = []) -> (errors: Int, score: Double) {
        queryLock.lock()
        defer { queryLock.unlock() }
        contextTail = Self.hanTail(context)
        let settled = Self.settleSplits(readings)
        let r = segmentationResult(of: settled, contextual: true, breaks: settled.count == readings.count ? breaks : [])
        return (r.errors, r.score)
    }

    private func segmentationResult(of readings: [String], contextual: Bool, breaks: Set<Int> = [])
        -> (parts: [(start: Int, text: String, score: Double)], errors: Int, score: Double) {
        let memoKey = (contextual ? "c" + contextTail : "-") + "|" + readings.joined(separator: "-") + (breaks.isEmpty ? "" : "|\(breaks.sorted())")
        if let known = segmentationMemo[memoKey] { return known }
        let result = computeSegmentation(of: readings, contextual: contextual, breaks: breaks)
        if segmentationMemo.count >= 16 { segmentationMemo.removeAll() }
        segmentationMemo[memoKey] = result
        return result
    }

    /// 斷詞走到某個位置的一條走法
    private struct PathState {
        var score: Double
        var errors: Int
        var start: Int
        var fromTail: String
        var text: String
        var partScore: Double
    }

    /// 最近幾次斷詞每個位置的走法。打字時只有最後面在變，前面一樣的不用重算；
    /// 以前每按一鍵都整句重算，一句話打到幾十個字還沒送出時會越來越卡。學到新詞就清掉
    private var recentRuns: [(context: String, readings: [String], states: [[String: PathState]])] = []
    /// 每按一鍵最多試 1＋ZhuyinSession.gluedLimit 種拆法，再算一次候選：留夠才接得上
    private static let recentRunLimit = 8

    var cacheCounts: (rows: Int, lookups: Int, ids: Int, ngrams: Int) { index.cacheCounts }

    private func clearSegmentations() {
        segmentationMemo.removeAll()
        recentRuns.removeAll()
    }

    private func computeSegmentation(of readings: [String], contextual: Bool, breaks: Set<Int> = [])
        -> (parts: [(start: Int, text: String, score: Double)], errors: Int, score: Double) {
        let n = readings.count
        guard n > 0 else { return ([], 0, 0) }
        typealias State = PathState
        func better(_ e: Int, _ s: Double, than old: State?) -> Bool {
            guard let old else { return true }
            return e < old.errors || (e == old.errors && s > old.score)
        }
        /// 誰比較好：錯得少、分數高；都一樣時用 key 決定（每次都一樣，不看字典的順序）
        func ranksFirst(_ a: (key: String, value: State), _ b: (key: String, value: State)) -> Bool {
            if a.value.errors != b.value.errors { return a.value.errors < b.value.errors }
            if a.value.score != b.value.score { return a.value.score > b.value.score }
            return a.key < b.key
        }
        var states = [[String: State]](repeating: [:], count: n + 1)
        states[0][contextual ? contextTail : ""] = State(score: 0, errors: 0, start: 0, fromTail: "", text: "", partScore: 0)
        // 上次算過、前面一樣的部分直接拿來用。最後一個位置有句尾加分，不能共用
        var done = 0
        let runKey = breaks.isEmpty ? contextTail : contextTail + "|\(breaks.sorted())"
        if contextual {
            var source: [[String: PathState]] = []
            for run in recentRuns where run.context == runKey {
                let limit = min(run.readings.count, n) - 1
                var same = 0
                while same < limit, run.readings[same] == readings[same] { same += 1 }
                if same > done { done = same; source = run.states }
            }
            if done > 0 { states.replaceSubrange(0...done, with: source[0...done]) }
        }
        for i in (done + 1)...n {
            var next: [String: State] = [:]
            for k in 1...min(Self.maxPhraseLength, i) {
                let start = i - k
                guard !states[start].isEmpty else { continue }
                let pool = fuzzyPhrases(readings[start..<i]).filter { !PhoneticText.containsPhonetic($0.text) }
                if let floor = pool.first?.corrections {
                    let options = contextual
                        ? Array(pool.prefix(6).filter { $0.corrections == floor })
                        : Array(pool.prefix(1))
                    let spanKey = Self.learnKey(readings[start..<i])
                    let crossing = breaks.contains { $0 > start && $0 < i }
                    // 照固定順序走（字典的順序每次開鍵盤都不一樣）：分數一樣時才不會這次「我好開心」、下次「我好可惜」
                    for (tail, prev) in states[start].sorted(by: { $0.key < $1.key }) {
                        for opt in options {
                            // 自己選過的詞：前後文不能把它擠掉（給前後文能給的最高分），選字記憶才不會失靈
                            let picked = contextual && userModel.preference(reading: spanKey, phrase: opt.text).count > 0
                            let learned = picked && !crossing
                            // 學過的詞（兩個字以上）再多加一點：不然「夏」+「下去」會把學過的「夏夏」拆掉
                            let extra = !contextual ? 0
                                : learned ? Self.contextWeight * Self.contextClip + Self.learnedPhraseBonus * Double(opt.text.count - 1)
                                : Self.contextWeight * min(Self.contextClip, max(-Self.contextClip, index.contextBonus(tail: tail, phrase: opt.text)))
                                + (i == n && k == 1 && start > 0 && Self.isEndingParticle(opt.text, after: tail, reading: readings[start]) ? Self.endingParticleBonus : 0)
                            let own = picked && crossing ? opt.score - userModel.boost(reading: spanKey, phrase: opt.text) : opt.score
                            let s = prev.score + own + extra
                            let e = prev.errors + opt.corrections
                            let key = contextual ? String((tail + opt.text).suffix(2)) : ""
                            if better(e, s, than: next[key]) {
                                next[key] = State(score: s, errors: e, start: start, fromTail: tail, text: opt.text, partScore: own + extra)
                            }
                        }
                    }
                } else if k == 1 {
                    for (tail, prev) in states[start].sorted(by: { $0.key < $1.key }) {
                        let s = prev.score + Self.unknownPenalty
                        let e = prev.errors + 1
                        // 查不到就留空，不要把注音或聲調送進文章。
                        if better(e, s, than: next[tail]) {
                            next[tail] = State(score: s, errors: e, start: start, fromTail: tail, text: "", partScore: Self.unknownPenalty)
                        }
                    }
                }
            }
            if next.count > Self.beamWidth {
                let kept = next.sorted { ranksFirst($0, $1) }.prefix(Self.beamWidth)
                next = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
            }
            states[i] = next
        }
        if contextual {
            if recentRuns.count >= Self.recentRunLimit { recentRuns.removeFirst() }
            recentRuns.append((runKey, readings, states))
        }
        guard let bestEnd = states[n].min(by: { ranksFirst($0, $1) }) else { return ([], n, -Double.infinity) }
        var key = bestEnd.key
        var parts: [(start: Int, text: String, score: Double)] = []
        var i = n
        while i > 0, let st = states[i][key] {
            parts.append((st.start, st.text, st.partScore))
            if st.start >= i { break }
            i = st.start
            key = st.fromTail
        }
        return (parts.reversed(), bestEnd.value.errors, bestEnd.value.score)
    }

    /// 送出整句時要記住的每一段（讀音、字）。
    func segmentSpans(_ readings: [String]) -> [(readings: [String], text: String)] {
        queryLock.lock()
        defer { queryLock.unlock() }
        let readings = Self.settleSplits(readings)
        let parts = segmentation(of: readings, contextual: true)
        return parts.enumerated().map { index, part in
            let end = index + 1 < parts.count ? parts[index + 1].start : readings.count
            return (Array(readings[part.start..<end]), part.text)
        }
    }

    /// 只打了聲母（每個音節最多一個注音）。這時罕見詞要讓給常見詞。
    static func isInitialsQuery(_ readings: [String]) -> Bool {
        !readings.isEmpty && readings.allSatisfy { reading in
            (reading.split(separator: "|").first ?? "").filter { $0 != "*" && $0 != "~" && !Bopomofo.tones.contains($0) }.count <= 1
        }
    }

    /// 「ㄙ|ㄕ*-ㄇ*」→「ㄙ*-ㄇ*」「ㄕ*-ㄇ*」
    static func expandAlternatives(_ key: String) -> [String] {
        var out = [""]
        for (i, part) in key.split(separator: "-").enumerated() {
            let options: [String] = part.contains("|")
                ? part.replacingOccurrences(of: "*", with: "").split(separator: "|").map { $0 + "*" }
                : [String(part)]
            out = out.flatMap { pre in options.map { i == 0 ? $0 : pre + "-" + $0 } }
        }
        return out
    }

    /// 只打聲母時，調整後分數低於這條線、又沒學過的詞，排在常見詞後面。
    /// 聲母查詢每個音節約扣 1，所以線畫在完整讀音罕見線（約 -5）再往下。
    static let initialsRareScore = -6.2

    private struct Ranked {
        var text: String
        var span: Int
        var score: Double
        var corrections: Int
        var order: Int
    }

    /// 候選字：和打進去的音節一樣長的詞在最前面（學過的優先，然後詞頻；完整讀音優先於簡拼）。
    /// 比輸入更長的預測最多兩個，而且不能排在同長度的詞前面。
    func candidates(for readings: [String], before context: String = "") -> [Candidate] {
        queryLock.lock()
        defer { queryLock.unlock() }
        contextTail = Self.hanTail(context)
        let ranked = rankedCandidates(for: readings, before: context)
        guard userModel.hasBlocked else { return ranked }
        return ranked.filter { $0.kind == .literal || $0.kind == .raw || !userModel.isBlocked($0.text) }
    }

    /// 游標前面已經打好的最後兩個漢字：整句選字從這裡接下去（例如前面是「我等一下」，ㄗㄞˋ 比較會選「再」）
    private var contextTail = ""

    /// 字串最後面連在一起的漢字（最多兩個）；最後是標點、空白、換行就是空的（新的一句）
    static func hanTail(_ text: String) -> String {
        var out: [Character] = []
        for ch in text.reversed() {
            guard let v = ch.unicodeScalars.first?.value, ch.unicodeScalars.count == 1,
                  (0x3400...0x9FFF).contains(v) || (0x20000...0x2FFFF).contains(v) else { break }
            out.append(ch)
            if out.count == 2 { break }
        }
        return String(out.reversed())
    }

    /// 改排名之前的舊順序，只給對照評測用。
    func legacyCandidates(for readings: [String], before context: String = "") -> [Candidate] {
        queryLock.lock()
        defer { queryLock.unlock() }
        guard !readings.isEmpty else { return [] }
        let readings = Self.settleSplits(readings)
        var out: [Candidate] = []
        var seen = Set<String>()
        if readings.count > 1 {
            let sentence = segmentation(of: readings, contextual: true).map { $0.text }.joined()
            out.append(Candidate(text: sentence, span: readings.count, kind: .sentence))
            seen.insert(sentence)
        }
        var hasSingle = false
        for k in stride(from: min(Self.maxPhraseLength, readings.count), through: 1, by: -1) {
            for p in fuzzyPhrases(readings[0..<k]) where !seen.contains(p.text) {
                seen.insert(p.text)
                out.append(Candidate(text: p.text, span: k, kind: .phrase))
                if k == 1 { hasSingle = true }
            }
        }
        if !hasSingle {
            out.append(Candidate(text: Self.display(readings[0]), span: 1, kind: .literal))
        }
        if readings.count == 1, let parts = Self.splitAbbreviation(readings[0] + "~"),
           let best = phrases(parts[...]).first, !seen.contains(best.text) {
            let top = fuzzyPhrases(readings[...]).first?.score ?? -.infinity
            if best.score > top - Self.loneSplitRange {
                seen.insert(best.text)
                out.insert(Candidate(text: best.text, span: 1, kind: .phrase), at: best.score > top ? 0 : min(1, out.count))
            }
        }
        let related = completions(after: context)
        if readings.count == 1, !related.isEmpty {
            let scores = Dictionary(fuzzyPhrases(readings[...]).filter { $0.corrections == 0 }.map { ($0.text, $0.score) },
                                    uniquingKeysWith: max)
            let ranked = out.enumerated().filter { $0.element.text.count == 1 && scores[$0.element.text] != nil }
                .map { index, candidate -> (Int, Double) in
                    let support = related.filter {
                        $0.text.hasPrefix(candidate.text) &&
                        Self.matchPenalty([Substring(Self.displayQuery(readings[0]))],
                                          Array($0.reading.split(separator: "-").prefix(1))) != nil
                    }.map { max(0, min(1.8, 5 + $0.score)) }.max() ?? 0
                    return (index, (scores[candidate.text] ?? Self.userPhraseBase) + support)
                }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            if out.first?.text.count == 1, let winner = ranked.first, winner.0 != 0 {
                out.insert(out.remove(at: winner.0), at: 0)
            }
        }
        let pattern = readings.map { Substring(Self.displayQuery($0)) }
        let contextual = related.filter {
            let full = $0.reading.split(separator: "-")
            return full.count > readings.count &&
                Self.matchPenalty(pattern, Array(full.prefix(readings.count))) != nil
        }
        var ordinary = predictions(for: readings)
        if readings.contains(where: { $0.contains("*") }), let leading = out.first, leading.kind != .literal {
            ordinary = ordinary.filter { $0.text.hasPrefix(leading.text) } +
                ordinary.filter { !$0.text.hasPrefix(leading.text) }
        }
        let predicted = contextual.map { (text: $0.text, reading: $0.reading) } + ordinary.map { (text: $0.text, reading: $0.reading) }
        var extras: [Candidate] = []
        for p in predicted where seen.insert(p.text).inserted {
            extras.append(Candidate(text: p.text, span: readings.count, kind: .phrase, reading: p.reading))
            if extras.count == 3 { break }
        }
        out.insert(contentsOf: extras, at: min(1, out.count))
        return out.filter { !$0.text.isEmpty && !PhoneticText.containsPhonetic($0.text) }
    }

    private func rankedCandidates(for readings: [String], before context: String) -> [Candidate] {
        guard !readings.isEmpty else { return [] }
        let readings = Self.settleSplits(readings)
        let n = readings.count
        let initials = Self.isInitialsQuery(readings)
        var exact: [Ranked] = []
        var shorter: [Ranked] = []
        var seen = Set<String>()
        var order = 0
        for k in 1...min(Self.maxPhraseLength, n) {
            for p in fuzzyPhrases(readings[0..<k]) {
                guard !p.text.isEmpty, !PhoneticText.containsPhonetic(p.text), seen.insert(p.text).inserted else { continue }
                let item = Ranked(text: p.text, span: k, score: p.score, corrections: p.corrections, order: order)
                order += 1
                if k == n { exact.append(item) } else { shorter.append(item) }
            }
        }
        // 沒完整打出注音（只打聲母、或是把一個音拆成兩個字）時，人名、機關、地名、冷僻詞都不列。
        // 使用者：這些平常不會用簡拼打，要用的時候會打完整注音（聲調可打可不打）。選過一次就會出來
        func partialGuess(_ item: Ranked) -> Bool {
            let partial = item.text.count > item.span || readings.prefix(item.span).contains(where: { Self.isBareInitial($0, in: readings) })
            return partial && hiddenUntilTyped(item.text, reading: Self.learnKey(readings.prefix(item.span)))
        }
        exact.removeAll(where: partialGuess)
        shorter.removeAll(where: partialGuess)
        exact = sorted(exact, readings: readings, initials: initials)
        shorter = sorted(shorter, readings: readings, initials: initials)
        if n == 1 { exact = promoteContext(exact, readings: readings, context: context) }
        // 拆音（ㄍㄢㄐ 的 ㄍㄢ 拆成 ㄍ＋ㄢ → 感恩節）只在照打的音拼不出常用詞時才加分往前排。
        // 照打的音就有「感覺、乾淨、趕緊」時，沒選過的拆音長詞讓前三個照打的詞先排
        // （洗衣店、吃晚餐常用，不能丟到二、三十名後面；但也不能一整排都是拆音詞）。
        // 你好可愛（聊天常用句）原本就比照打拼出來的詞常用，照樣排前面。只打一個音（ㄎㄞ → 可愛）後面另外處理
        if n > 1, readings.contains(where: { $0.contains("~") }),
           let fit = exact.filter({ $0.corrections == 0 && $0.text.count == n && $0.score > Self.naturalFitScore })
            .map(\.score).max() {
            let late = exact.filter {
                $0.corrections == 0 && $0.text.count > $0.span && $0.score - Self.splitBonus < fit && !userPicked($0, readings: readings)
            }
            if !late.isEmpty {
                let lateTexts = Set(late.map { $0.text })
                exact.removeAll { lateTexts.contains($0.text) && $0.text.count > $0.span }
                // 前三個照打的詞（學過的再往前）一定先排；拆音詞照加分後的分數插在後面，
                // 但最多 splitLateKept 個這樣插，其他的拿掉拆音加分、照原本多常用排（不會一整排都是拆音詞）
                let learnedLead = exact.prefix { userPicked($0, readings: readings) }.count
                var floor = min(learnedLead + Self.splitLateSlot, exact.count)
                for (k, item) in late.sorted(by: { $0.score > $1.score }).enumerated() {
                    let score = k < Self.splitLateKept ? item.score : item.score - Self.splitBonus
                    let byScore = exact.firstIndex { other in
                        other.corrections > 0 || (!userPicked(other, readings: readings) && other.score < score)
                    } ?? exact.count
                    let at = max(floor, byScore)
                    exact.insert(item, at: at)
                    floor = at + 1
                }
            }
        }

        // 每個打出來的音都查得到字：照打的音湊句子，猜按錯鍵的詞排在後面（ㄨㄛˇㄐㄧㄤˋ 是「我降」不是「以降」）
        let allTyped = readings.allSatisfy { !phrases([$0.hasSuffix("~") ? String($0.dropLast()) : $0][...]).isEmpty }
        var sentence = ""
        /// 只打聲母、又沒有一個詞剛好對得上，硬湊出來的句子（ㄑㄅㄎㄗ → 去冰孔子）：不放第一個
        var guessedSentence = false
        let learnedCover = exact.first { $0.corrections == 0 && $0.text.count == n &&
            userModel.preference(reading: Self.learnKey(readings), phrase: $0.text).count > 0 }
        if learnedCover == nil, let c = repeatedChar(readings[...]) {
            // 整串都是同一個音（ㄏㄏㄏㄏ）：哈哈哈哈，不是剛好同聲母的成語（恍恍惚惚）
            sentence = String(repeating: c, count: n)
        } else if let cover = exact.first(where: { $0.corrections == 0 &&
                    ($0.text.count == n || ($0.span == n && preference(of: $0, readings: readings).count > 0)) }) {
            // 選過的拆音詞（完整注音選過國安局，再打 ㄍㄢㄐ）也算整串的詞
            sentence = cover.text
        } else if n > 1, !allTyped, let fixed = exact.first(where: { $0.corrections == 1 && $0.text.count == n }) {
            // 打出來的音拼不成詞，但改掉一個按到旁邊的鍵就是一個詞（ㄋㄜˇㄞˋ → 可愛）：比單字硬湊的句子可靠
            sentence = fixed.text
        } else if n > 1 {
            sentence = composedSentence(readings)
            guessedSentence = initials && n >= Self.guessedSentenceLength
        }
        // 整句是斷詞湊出來的、又有只打聲母的音：句子裡有沒完整打出來的人名、機關、地名、冷僻詞，就不列這個句子
        // （ㄌㄈㄩ 會湊出「立法院」）
        if !sentence.isEmpty, n > 1, readings.contains(where: { Self.isBareInitial($0, in: readings) }),
           !exact.contains(where: { $0.text == sentence }) {
            let parts = segmentation(of: readings, contextual: true)
            for (i, part) in parts.enumerated() where part.text.count >= 2 {
                let end = i + 1 < parts.count ? parts[i + 1].start : readings.count
                guard part.start < end, end <= readings.count else { continue }
                if hiddenUntilTyped(part.text, reading: Self.learnKey(readings[part.start..<end])) {
                    sentence = ""
                    break
                }
            }
        }
        var out: [Candidate] = []
        var listed = Set<String>()
        if n > 1, !sentence.isEmpty, !PhoneticText.containsPhonetic(sentence), !guessedSentence {
            out.append(Candidate(text: sentence, span: n, kind: .sentence))
            listed.insert(sentence)
        }
        // 第二個開始先放自己選過的字詞（單字、雙字詞），完整符合的詞（成語）還是第一個
        func picked(_ item: Ranked) -> Bool {
            item.corrections == 0 && preference(of: item, readings: readings).count > 0
        }
        // 只打一個音節時，學過的字本來就排最前面
        if n > 1 {
            if out.isEmpty, let lead = exact.first(where: { $0.corrections == 0 && $0.text.count == n }) {
                out.append(Candidate(text: lead.text, span: lead.span, kind: .phrase))
                listed.insert(lead.text)
            }
            for item in exact.filter(picked) + shorter.filter(picked) where listed.insert(item.text).inserted {
                out.append(Candidate(text: item.text, span: item.span, kind: .phrase))
            }
        }
        // 音都打得對時，照打的音查到的詞和單字都排在猜錯字的詞前面，不會被一堆用不到的詞擠到後面。
        // 而且打的音整串就是一個詞（ㄔㄚㄅㄨㄉ → 差不多）時，猜「按錯鍵」的詞（紗布、砂布、差度、插標）根本用不到，
        // 使用者回報展開一大片「怪怪的東西」：只留整串都對得上的幾個，只對到前半段的猜錯詞不列
        let typedWord = allTyped && exact.contains { $0.corrections == 0 && $0.text.count == n }
        let ordered = allTyped
            ? exact.filter { $0.corrections == 0 } + shorter.filter { $0.corrections == 0 } +
              (typedWord ? Array(exact.filter { $0.corrections > 0 }.prefix(Self.typoGuessLimit))
                         : exact.filter { $0.corrections > 0 } + shorter.filter { $0.corrections > 0 && $0.text.count == $0.span }
                                                                    .prefix(Self.typoGuessLimit * 2))
            : exact + shorter
        for item in ordered where listed.insert(item.text).inserted {
            out.append(Candidate(text: item.text, span: item.span, kind: .phrase))
        }
        // 硬湊的句子放第二個：第一個是對得上的詞（空白先送出那個詞，剩下的再選），想要整句也還在旁邊
        if guessedSentence, !sentence.isEmpty, !PhoneticText.containsPhonetic(sentence), listed.insert(sentence).inserted {
            out.insert(Candidate(text: sentence, span: n, kind: .sentence), at: min(1, out.count))
        }
        for extra in longerSuggestions(readings: readings, context: context, initials: initials, leading: out.first?.text, seen: &listed) {
            out.append(extra)
        }
        // 單獨一個 ㄨㄢ 也可能是簡拼的兩個字（晚安）：放第二個。
        // 就算常選也不放第一個：選過「動物」「食物」之後，打 ㄉㄨ、ㄕㄨ 是要「都、書」，不能先跳兩個字的
        // 自己選過的其他詞（不打聲調的 食物、事物）跟在後面，最多三個，不打聲調也還選得到
        if readings.count == 1, let parts = Self.splitAbbreviation(readings[0] + "~") {
            let found = phrases(parts[...]), key = Self.learnKey(parts)
            let top = fuzzyPhrases(readings[...]).first?.score ?? -.infinity
            let listed = found.enumerated().filter { i, p in
                i == 0 && p.score > top - Self.loneSplitRange || userModel.preference(reading: key, phrase: p.text).count > 0
            }.prefix(3)
            for (i, (_, p)) in listed.enumerated() {
                let item: Candidate
                if let existing = out.firstIndex(where: { $0.text == p.text }) { item = out.remove(at: existing) }
                else { item = Candidate(text: p.text, span: 1, kind: .phrase) }
                out.insert(item, at: min(1 + i, out.count))
            }
        }
        if !out.contains(where: { $0.span == 1 && $0.kind == .phrase }) {
            out.append(Candidate(text: Self.display(readings[0]), span: 1, kind: .literal))
        }
        // 語料裡幾乎沒出現過的罕用字（㝵、䙷 這種，分數在最低那一級）：沒選過的話放到最後面，
        // 不要擠在常用字前面害人一直往後翻（還是找得到）
        let rare = Set((exact + shorter).filter { item in
            item.text.count == 1 && item.score <= Self.rareCharScore &&
                userModel.preference(reading: Self.learnKey(readings.prefix(item.span)), phrase: item.text).count == 0
        }.map { $0.text })
        if out.count > 2, !rare.isEmpty {
            let head = out[0]
            let rest = out.dropFirst()
            out = [head] + rest.filter { !rare.contains($0.text) } + rest.filter { rare.contains($0.text) }
        }
        return out.filter { !$0.text.isEmpty && !PhoneticText.containsPhonetic($0.text) }
    }

    /// 只打了聲母（ㄐ）：不是完整打出來的字。
    /// ㄓㄔㄕㄖㄗㄘㄙ 自己就是一個字（之、吃、是）：打了聲調、或是前後有完整打的音（ㄊㄞㄅㄟㄕ → 台北市）就算完整；
    /// 整串都只打聲母（ㄓㄧㄩ）才當成簡拼
    static func isBareInitial(_ reading: String, in readings: [String]) -> Bool {
        let head = reading.split(separator: "|").first ?? ""
        if head.contains(where: { Bopomofo.tones.contains($0) }) { return false }
        let core = head.filter { $0 != "*" && $0 != "~" }
        guard core.count == 1, let c = core.first, Bopomofo.initials.contains(c) else { return false }
        return !Syllable.selfSounding.contains(c) || isInitialsQuery(readings)
    }

    /// 這個讀音照打（不猜錯鍵）查得到這個詞：字典裡的詞，或是學過的
    func knows(readings: [String], text: String) -> Bool {
        guard !readings.isEmpty, !text.isEmpty else { return false }
        queryLock.lock()
        defer { queryLock.unlock() }
        let settled = Self.settleSplits(readings)
        if userModel.preference(reading: Self.learnKey(settled), phrase: text).count > 0 { return true }
        return fuzzyPhrases(settled[...]).contains { $0.corrections == 0 && PhoneticText.commit($0.text) == text }
    }

    /// 使用者照這段讀音選過這個詞（任何讀音選過也算）
    private func userPicked(_ item: Ranked, readings: [String]) -> Bool {
        preference(of: item, readings: readings).count > 0 || userModel.hasLearned(phrase: item.text)
    }

    /// 這個候選選過的情形。拆音拼出來的（ㄍㄢㄐ → 國安局）用拆開的讀音（ㄍ-ㄢ-ㄐ）查：
    /// 用完整注音選過國安局，記下的簡拼是 ㄍ*-ㄢ*-ㄐ*，用沒拆的 ㄍㄢ*-ㄐ* 查不到
    private func preference(of item: Ranked, readings: [String]) -> UserPhraseModel.Preference {
        let typed = Array(readings.prefix(item.span))
        let direct = userModel.preference(reading: Self.learnKey(typed), phrase: item.text)
        guard direct.count == 0, item.text.count > item.span else { return direct }
        var extra = item.text.count - item.span
        var parts: [String] = []
        for r in typed {
            if extra > 0, let split = Self.splitAbbreviation(r), split.count > 1 {
                parts += split
                extra -= split.count - 1
            } else {
                parts.append(r.hasSuffix("~") ? String(r.dropLast()) : r)
            }
        }
        guard extra == 0, parts.count == item.text.count else { return direct }
        return userModel.preference(reading: Self.learnKey(parts), phrase: item.text)
    }

    /// 字典有人名表（新字典才有）
    var knowsPeople: Bool { !index.people.isEmpty }

    /// 沒完整打出注音時不列的詞：人名、機關、地名、冷僻詞（兩個字以上、分數在最低那幾級），而且使用者沒選過
    /// 冷僻詞是字典打包時挑的（每個讀音的原始分數都在 -7.0 以下：老規矩、回饋性、可哀；常用成語都在 -6.7 以上）。
    /// 不能用候選上的分數判斷：只打聲母時那個分數已經扣過（珍珠奶茶會被當成冷僻詞）
    private func hiddenUntilTyped(_ text: String, reading: String) -> Bool {
        let hidden = index.people.contains(text) || index.proper.contains(text) || (text.count >= 2 && index.isObscure(text))
        return hidden && userModel.preference(reading: reading, phrase: text).count == 0 && !userModel.hasLearned(phrase: text)
    }

    /// 只打聲母時，幾個音以上硬湊的句子不放第一個
    static let guessedSentenceLength = 3

    /// 照打的音拼出來的詞，分數高過這裡就算「一般會用的詞」（乾旱 -6.4、感覺 -3.5；罕用詞多在 -7.5 以下）
    static let naturalFitScore = -7.0
    /// 拆音長詞前面一定先排幾個照打的詞（學過的不算）
    static let splitLateSlot = 3
    /// 拆音長詞最多幾個照加分後的分數排，其他的照原本多常用排
    static let splitLateKept = 4

    /// 音都打對時，最多列幾個「猜按錯鍵」的詞
    static let typoGuessLimit = 3

    /// 分數低到這裡的單字是語料裡沒出現過的罕用字（小麥注音最低一級是 -7.9 左右）
    static let rareCharScore = -7.75

    private func sorted(_ items: [Ranked], readings: [String], initials: Bool) -> [Ranked] {
        items.sorted { a, b in
            let pa = preference(of: a, readings: readings)
            let pb = preference(of: b, readings: readings)
            // 帶 ~ 的音節本來就可能是兩個字（ㄎㄞ → 可愛），這種拆法要照分數排，不能當成「比較長的預測」。
            if !readings.contains(where: { $0.contains("~") }) {
                let fitA = a.text.count == a.span
                let fitB = b.text.count == b.span
                if fitA != fitB { return fitA }
            }
            // 打對的音優先於聲調猜錯。學過的字只在同樣準的候選裡往前排。
            if a.corrections != b.corrections { return a.corrections < b.corrections }
            if let first = UserPhraseModel.ranks(pa, before: pb) { return first }
            if initials {
                let rareA = pa.count == 0 && a.score < Self.initialsRareScore
                let rareB = pb.count == 0 && b.score < Self.initialsRareScore
                if rareA != rareB { return rareB }
            }
            if a.score != b.score { return a.score > b.score }
            return a.order < b.order
        }
    }

    /// 人名、機關、地名：只打聲母時不主動推薦（要用時打完整注音）
    func isNameOrPlace(_ text: String) -> Bool {
        index.people.contains(text) || index.proper.contains(text)
    }

    /// 前文只在沒學過的單字之間把最合適的那個移到前面，不蓋過已經選過的字。
    private func promoteContext(_ items: [Ranked], readings: [String], context: String) -> [Ranked] {
        guard readings.count == 1 else { return items }
        let related = completions(after: context)
        guard !related.isEmpty else { return items }
        let scores = Dictionary(fuzzyPhrases(readings[...]).filter { $0.corrections == 0 }.map { ($0.text, $0.score) },
                                uniquingKeysWith: max)
        let key = Self.learnKey(readings)
        let learned = items.filter { $0.corrections == 0 && userModel.preference(reading: key, phrase: $0.text).count > 0 }
        var rest = items.filter { item in !learned.contains { $0.text == item.text && $0.span == item.span } }
        func support(_ text: String) -> Double {
            guard text.count == 1 else { return 0 }
            return related.filter {
                $0.text.hasPrefix(text) &&
                Self.matchPenalty([Substring(Self.displayQuery(readings[0]))],
                                  Array($0.reading.split(separator: "-").prefix(1))) != nil
            }.map { max(0, min(1.8, 5 + $0.score)) }.max() ?? 0
        }
        guard let best = rest.indices.max(by: { i, j in
            let si = (scores[rest[i].text] ?? rest[i].score) + support(rest[i].text)
            let sj = (scores[rest[j].text] ?? rest[j].score) + support(rest[j].text)
            if si != sj { return si < sj }
            return rest[i].order > rest[j].order
        }), rest[best].text.count == 1, best != 0 else { return learned + rest }
        let winner = rest.remove(at: best)
        rest.insert(winner, at: 0)
        return learned + rest
    }

    /// 字典詞蓋不住整段時，用斷詞。若多字詞後面又接了同一個字（就是＋是），改成下一個同音字。
    /// 同一個音連打（三次以上）時要重複的字：字典裡有這個音的疊字（哈哈、安安）才算
    private func repeatedChar(_ readings: ArraySlice<String>) -> Character? {
        guard readings.count >= 3, let first = readings.first else { return nil }
        let key = Self.learnKey([first])
        guard readings.allSatisfy({ Self.learnKey([$0]) == key }) else { return nil }
        let start = readings.startIndex
        let twin = fuzzyPhrases(readings[start..<start + 2]).first {
            $0.corrections == 0 && $0.text.count == 2 && Set($0.text).count == 1
        }
        return twin?.text.first
    }

    private func composedSentence(_ readings: [String]) -> String {
        let parts = segmentation(of: readings, contextual: true)
        var joined = parts.map { $0.text }.joined()
        var chars = Array(joined)
        guard chars.count == readings.count else { return joined }
        // 同一個音連打三次以上（ㄏㄏㄏㄏ、ㄢㄢㄢ）整段用同一個字：哈哈哈哈，不要斷成「哈哈哈會」
        var run = 0
        while run < readings.count {
            var end = run + 1
            while end < readings.count && Self.learnKey([readings[end]]) == Self.learnKey([readings[run]]) { end += 1 }
            if let c = repeatedChar(readings[run..<end]) {
                for k in run..<end { chars[k] = c }
            }
            run = end
        }
        joined = String(chars)
        var singleton = Set<Int>()
        var cursor = 0
        for part in parts {
            if part.text.count == 1 { singleton.insert(cursor) }
            cursor += max(part.text.count, 1)
        }
        let n = readings.count
        for k in stride(from: min(Self.maxPhraseLength, n - 1), through: 2, by: -1) {
            guard let word = fuzzyPhrases(readings[0..<k]).first(where: { $0.corrections == 0 && $0.text.count == k }) else { continue }
            let w = Array(word.text)
            guard w.count == k, chars.starts(with: w), chars[k] == w[k - 1], singleton.contains(k) else { continue }
            // 同一個音連打三次以上（晚安安安安、哈哈哈）是故意重複，不換字
            if k + 1 < n, Self.learnKey([readings[k + 1]]) == Self.learnKey([readings[k]]) { continue }
            let banned = String(w[k - 1])
            if let alt = phrases(readings[k...k]).first(where: { $0.text.count == 1 && $0.text != banned }) {
                chars[k] = Array(alt.text)[0]
                return String(chars)
            }
        }
        return joined
    }

    private func longerSuggestions(readings: [String], context: String, initials: Bool, leading: String?, seen: inout Set<String>) -> [Candidate] {
        let related = completions(after: context)
        let pattern = readings.map { Substring(Self.displayQuery($0)) }
        let contextual = related.filter {
            let full = $0.reading.split(separator: "-")
            return full.count > readings.count &&
                Self.matchPenalty(pattern, Array(full.prefix(readings.count))) != nil
        }.map { (text: $0.text, reading: $0.reading, score: $0.score) }
        var ordinary = predictions(for: readings)
        if readings.contains(where: { $0.contains("*") }), let leading, !leading.isEmpty {
            ordinary = ordinary.filter { $0.text.hasPrefix(leading) } + ordinary.filter { !$0.text.hasPrefix(leading) }
        }
        var pool: [(text: String, reading: String, score: Double, order: Int)] = []
        for (i, item) in (contextual + ordinary).enumerated() where item.text.count > readings.count {
            pool.append((item.text, item.reading, item.score, i))
        }
        pool.sort { a, b in
            let pa = userModel.preference(reading: a.reading, phrase: a.text)
            let pb = userModel.preference(reading: b.reading, phrase: b.text)
            if let first = UserPhraseModel.ranks(pa, before: pb) { return first }
            if a.score != b.score { return a.score > b.score }
            return a.order < b.order
        }
        var extras: [Candidate] = []
        for item in pool {
            if hiddenUntilTyped(item.text, reading: item.reading) { continue }
            let picked = userModel.preference(reading: item.reading, phrase: item.text).count
            if initials && picked == 0 && item.score < Self.initialsRareScore { continue }
            guard seen.insert(item.text).inserted else { continue }
            extras.append(Candidate(text: item.text, span: readings.count, kind: .phrase, reading: item.reading))
            if extras.count == 2 { break }
        }
        return extras
    }

    private static func displayQuery(_ reading: String) -> String {
        reading.hasSuffix("~") ? String(reading.dropLast()) : reading
    }

    /// 沒打聲調也先預測詞；保留完整讀音，選取後才能正確學習。
    func predictions(for readings: [String], limit: Int = 8) -> [(text: String, reading: String, score: Double)] {
        guard column == "reading", !readings.isEmpty, readings.count < Self.maxPhraseLength, limit > 0 else { return [] }
        let input = readings.map { Self.displayQuery($0) }
        let pattern = input.map { Substring($0) }
        let key = input.joined(separator: "-")
        let rows: [Completion]
        if let cached = predictionRows[key] {
            rows = cached
        } else {
            var found: [Completion] = []
            let first = input[0]
            let ids: [Int]
            if first.contains("*") {
                let plain = String(first.filter { !Bopomofo.tones.contains($0) && $0 != "*" && $0 != "~" })
                ids = index.longerByFirstPlain[plain] ?? []
            } else {
                ids = index.longerByFirst[String(first)] ?? []
            }
            for id in ids {
                let row = index.rows[id]
                found.append(Completion(text: row.phrase, reading: row.reading, score: row.score))
            }
            if predictionRows.count >= 64 { predictionRows.removeAll() }
            predictionRows[key] = found
            rows = found
        }
        let learned = userModel.learnedPhrases().map {
            Completion(text: $0.phrase, reading: $0.reading, score: Self.userPhraseBase)
        }
        var best: [String: Completion] = [:]
        for row in rows + learned {
            let full = row.reading.split(separator: "-")
            guard full.count > input.count, full.count <= Self.maxPhraseLength,
                  let penalty = Self.matchPenalty(pattern, Array(full.prefix(input.count))) else { continue }
            let score = row.score + penalty + userModel.boost(reading: row.reading, phrase: row.text)
            if let old = best[row.text], old.score >= score { continue }
            best[row.text] = Completion(text: row.text, reading: row.reading, score: score)
        }
        return best.values.sorted {
            $0.score != $1.score ? $0.score > $1.score : $0.text < $1.text
        }.prefix(limit).map { (text: $0.text, reading: $0.reading, score: $0.score) }
    }

    /// 聯想裡自己打過的詞的分數：比字典最常用的詞（約 -2.3）還高
    static let learnedFollowScore: Double = -1.5
    /// 聯想的字典詞，後面每多一個字扣的分
    static let longFollowPenalty: Double = 0.7

    /// 只取游標前連續中文的末三字；標點、空格、換行會中斷前文。
    private static func contextTail(_ text: String) -> String {
        String(text.suffix(3).reversed().prefix { ch in
            ch.unicodeScalars.allSatisfy {
                (0x3400...0x9FFF).contains($0.value) || (0x20000...0x323AF).contains($0.value)
            }
        }.reversed())
    }

    private func completions(after text: String) -> [Completion] {
        let tail = Self.contextTail(text)
        guard !tail.isEmpty else { return [] }
        if let cached = contextCache[tail] { return cached }
        var best: [String: Completion] = [:]
        let learned = userModel.learnedPhrases()
        for length in stride(from: tail.count, through: 1, by: -1) {
            let head = String(tail.suffix(length))
            var rows: [Completion] = []
            if let ch = head.first {
                for id in index.byFirstChar[ch] ?? [] {
                    let row = index.rows[id]
                    guard row.phrase.hasPrefix(head) else { continue }
                    rows.append(Completion(text: row.phrase, reading: row.reading, score: row.score))
                    if rows.count == 80 { break }
                }
            }
            // 自己打過的接續排最前面（分數比字典最常用的詞還高）
            rows += learned.filter { $0.phrase.hasPrefix(head) && $0.phrase.count > length }.map {
                Completion(text: $0.phrase, reading: $0.reading, score: Self.learnedFollowScore, learned: true)
            }
            for row in rows where row.text.hasPrefix(head) {
                let sounds = row.reading.split(separator: "-")
                guard sounds.count == row.text.count, sounds.count > length else { continue }
                let rest = String(row.text.dropFirst(length))
                // 字典的接續：後面只多一兩個字的常用詞優先，很長的專有名詞（淡水河、淡江大學）往後
                let longTail = row.score >= Self.learnedFollowScore ? 0 : Double(max(0, rest.count - 1)) * Self.longFollowPenalty
                let score = row.score + Double(length - 1) * 1.5 - longTail +
                    userModel.boost(reading: row.reading, phrase: row.text)
                if let old = best[rest], old.score >= score { continue }
                best[rest] = Completion(text: rest, reading: sounds.dropFirst(length).joined(separator: "-"), score: score,
                                        whole: row.text, learned: row.learned)
            }
        }
        let result = best.values.sorted { $0.score != $1.score ? $0.score > $1.score : $0.text < $1.text }
        if contextCache.count >= 64 { contextCache.removeAll() }
        contextCache[tail] = result
        return result
    }

    /// 所有音節（沒聲調）的開頭，例如 ㄋㄧㄠ → ㄋ、ㄋㄧ、ㄋㄧㄠ（給組字用，判斷注音能不能接在一起）
    func syllablePrefixes() -> Set<String> {
        index.prefixes
    }

    /// 可以自己成一個字的音節（沒聲調）
    func completeSyllables() -> Set<String> {
        index.syllables
    }

    /// 聯想整段前文的後續詞，較長的吻合與常用詞優先，也包含已學會的片語。
    func associations(after text: String, limit: Int = 30) -> [String] {
        queryLock.lock()
        defer { queryLock.unlock() }
        guard limit > 0 else { return [] }
        // 地名（淡水、淡水河、淡江大學）不推薦；自己打過的照樣推薦
        return completions(after: text).filter { ($0.learned || !PlaceNames.isPlace($0.whole)) && !userModel.isBlocked($0.text) }
            .prefix(limit).map { $0.text }
    }

    /// 使用者選了某個詞：之後這個詞會排更前面
    func learn(readings: [String], text: String, chosen: Bool = false) {
        learn(readings: readings, text: text, tier: chosen ? .picked : .auto)
    }

    func learn(readings: [String], text: String, tier: UserPhraseModel.Tier) {
        queryLock.lock()
        defer { queryLock.unlock() }
        // 簡拼拆開選到的詞（ㄎㄞ*~ 選了「可愛」、單獨的 ㄨㄢ* 選了「晚安」）記成拆開的讀音（ㄎ*-ㄞ*）；
        // 字數對不上就是沒拆（選了「開」）
        func parts(_ r: String) -> [String]? {
            // 只有單獨一個音節可額外嘗試拆開；多音節時尊重組字器的 ~，
            // 避免把 ㄋㄧ* ㄏ* ㄎㄞ*~ 的「你」也拆開，破壞「你好可愛」的學習。
            Self.splitAbbreviation(readings.count == 1 && r.hasSuffix("*") ? r + "~" : r)
        }
        let splits = readings.compactMap(parts)
        let split = !splits.isEmpty && text.count == readings.count + splits.count
        let used = readings.flatMap { r -> [String] in
            if split, let parts = parts(r) { return parts }
            return [r.hasSuffix("~") ? String(r.dropLast()) : r]
        }
        guard !used.isEmpty, used.count == text.count, used.count <= Self.maxPhraseLength else { return }
        let trims = userModel.trimmed
        userModel.record(reading: used.joined(separator: "-"), phrase: text, tier: tier)
        clearSegmentations()
        contextCache.removeAll()
        // 學一個詞只會影響一樣多字的讀音：其他的留著，很長的句子從中間選字才不用整句重查。
        // 拼音的長詞要看單字學過沒有、舊詞被擠掉時什麼都可能變，這兩種全部清掉
        if column == "plain" || userModel.trimmed != trims {
            cache.removeAll()
            fuzzyCache.removeAll()
        } else {
            func affected(_ key: String) -> Bool {
                key.contains("~") || key.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: "-") ? 1 : 0) } == used.count
            }
            cache.keep { !affected($0) }
            fuzzyCache.keep { !affected($0) }
        }
        // 「這個音有沒有字」只有學到字典沒有的音才會變
        if column == "plain" || used.count == 1 && lookup(used[0]).isEmpty { alternativeCache.removeAll() }
    }

    /// 測試用：佔住查字的鎖這麼久
    func holdForTest(_ seconds: Double) { queryLock.lock(); Thread.sleep(forTimeInterval: seconds); queryLock.unlock() }

    /// 記憶體快不夠時：丟掉查過的暫存（之後要用再重查，不會壞）
    func trimCaches() {
        queryLock.lock()
        defer { queryLock.unlock() }
        index.trimCaches()
        clearSegmentations()
        contextCache.removeAll()
        cache.removeAll()
        fuzzyCache.removeAll()
        alternativeCache.removeAll()
        lookupCache.removeAll()
        lookupEntries = 0
        predictionRows.removeAll()
        userModel.trimCaches()
    }

    /// 學習檔之前讀不到（手機鎖定中）：再讀一次，讀到就把這段時間學的補存進去
    @discardableResult
    func reloadLearningIfNeeded() -> Bool {
        queryLock.lock()
        defer { queryLock.unlock() }
        guard userModel.retryLoadIfNeeded() else { return false }
        clearSegmentations()
        contextCache.removeAll()
        cache.removeAll()
        fuzzyCache.removeAll()
        alternativeCache.removeAll()
        return true
    }

    var learningLoadState: UserPhraseModel.LoadState {
        queryLock.lock()
        defer { queryLock.unlock() }
        return userModel.loadState
    }

    /// 使用者不要的詞：不再出現在候選、句子和聯想裡，也忘掉選過的紀錄
    func block(phrase: String) {
        queryLock.lock()
        defer { queryLock.unlock() }
        userModel.block(phrase)
        clearQueryCaches()
    }

    func unblock(phrase: String) {
        queryLock.lock()
        defer { queryLock.unlock() }
        userModel.unblock(phrase)
        clearQueryCaches()
    }

    var blockedPhrases: [String] {
        queryLock.lock()
        defer { queryLock.unlock() }
        return userModel.blockedPhrases
    }

    /// 使用者以前自己選過這個字詞（這個讀音）
    func wasPicked(readings: [String], text: String) -> Bool {
        queryLock.lock()
        defer { queryLock.unlock() }
        return userModel.preference(reading: Self.learnKey(readings), phrase: text).count > 0
    }

    /// 全部備份：選字記憶整份拿出來（和選字用同一把鎖）
    func backupLearning() throws -> (data: Data, words: Int) {
        queryLock.lock()
        defer { queryLock.unlock() }
        return (try userModel.backupData(), userModel.wordCount)
    }

    /// 把備份裡的選字記憶合併進來，回傳多了幾個字詞。
    /// 等真的寫進檔案才算成功：不然剛說「還原好了」鍵盤就被系統關掉，這些詞會不見
    func mergeLearning(_ data: Data) throws -> Int {
        queryLock.lock()
        defer { queryLock.unlock() }
        let added = try userModel.mergeBackup(data)
        clearQueryCaches()
        guard userModel.flushAndCheck() else { throw BackupFailure.unreadable }
        return added
    }

    private func clearQueryCaches() {
        clearSegmentations()
        contextCache.removeAll()
        cache.removeAll()
        fuzzyCache.removeAll()
        alternativeCache.removeAll()
    }

    func resetLearning() {
        queryLock.lock()
        defer { queryLock.unlock() }
        userModel.reset()
        clearSegmentations()
        contextCache.removeAll()
        cache.removeAll()
        fuzzyCache.removeAll()
        alternativeCache.removeAll()
    }
}

/// 記住使用者選過的字詞
final class UserPhraseModel {
    struct Preference {
        var count: Int
        var recency: Int
        /// 怎麼學到的：自己點選 > 自己按送出接受 > 鍵盤自動記下
        var tier: Tier = .auto
    }

    /// 學到的方式。排名先看這個，再看次數：自動記 10 次的詞，不會蓋過自己點選 2 次的詞
    enum Tier: Int, Comparable {
        /// 沒選字、整句送出時鍵盤自動斷詞記下的
        case auto = 0
        /// 前面自己點選了幾段、剩下的按送出（整個詞）
        case accepted = 1
        /// 自己在候選列點選的
        case picked = 2
        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    private struct Snapshot: Codable {
        var counts: [String: [String: Int]]
        var recency: [String: [String: Int]]
        var clock: Int
        /// 使用者移除的詞（舊檔沒有這欄）
        var blocked: [String]?
        /// 使用者自己點選的詞（「讀音\t字」；舊檔沒有這欄）
        var chosen: [String]?
        /// 自己按送出接受的詞（「讀音\t字」；舊檔沒有這欄）
        var accepted: [String]?
    }

    /// 學習紀錄上限。超過就先丟掉「自動記下、沒自己點過」的，再丟選得少、又比較久沒選的。
    /// 以前是 2000：每次送出整句都會自動記，聊天多的人幾天就滿，自己點選過的詞也被擠掉（「記不住打過的詞」）
    static let entryCap = 6000

    /// 這個紀錄的上限（測試可以調小）
    var entryLimit = UserPhraseModel.entryCap

    /// 自己點選過的詞（讀音和字）：清理時最後才丟
    private var chosen: Set<String> = []
    /// 自己按送出接受的詞（讀音和字）：清理時比自動記的晚丟
    private var accepted: Set<String> = []
    private static func chosenKey(_ reading: String, _ phrase: String) -> String { reading + "\t" + phrase }

    private var counts: [String: [String: Int]] = [:]
    private var recency: [String: [String: Int]] = [:]
    private var clock = 0
    private var blocked: Set<String> = []
    private let fileURL: URL?
    private var prefCache: [String: [String: Preference]] = [:]
    private var readingBuckets: [String: Set<String>] = [:]
    private var wildcardBuckets: [String: Set<String>] = [:]
    private var readingParts: [String: [Substring]] = [:]
    private var learnedCache: [(reading: String, phrase: String)]?
    private let saveQueue = DispatchQueue(label: "keyboard.learning.save", qos: .utility)
    private let asynchronousWrites: Bool

    /// 學習檔讀進來的情形
    enum LoadState: Equatable {
        /// 還沒有學習檔：從空的開始
        case fresh
        /// 正常讀進來
        case loaded
        /// 主檔壞了或不見了，從備份救回來（壞檔另外留著）
        case restored
        /// 主檔壞了、也沒有可用的備份：壞檔另外留著，從空的開始
        case startedOverAfterDamage
        /// 檔案在、但這時讀不到（手機鎖定中的檔案保護、暫時的錯誤）：**不能寫**，不然會用空的蓋掉整個詞庫
        case unavailable
    }

    private(set) var loadState: LoadState = .fresh

    /// 讀不到檔那段時間做的事。讀得到以後照順序補到真正的詞庫上再存
    private enum PendingOp {
        case record(String, String, Tier)
        case block(String)
        case unblock(String)
        case reset
    }
    private var pendingOps: [PendingOp] = []
    private static let pendingLimit = 2000
    /// 補回去的時候先不要每一筆都存
    private var holdSaves = false

    init(fileURL: URL?, asynchronousWrites: Bool = false) {
        self.asynchronousWrites = asynchronousWrites
        self.fileURL = fileURL
        if let url = fileURL { loadState = load(from: url) }
        if loadState == .unavailable { note(Self.unavailableNote) }
    }

    static let unavailableNote = "學習紀錄暫時讀不到（手機可能在鎖定中），這段時間學的先記著，解鎖後會補存"

    /// 上一份讀得到的學習檔（learned.json → learned.bak.json）
    static func backupURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("bak.json")
    }

    private static func decode(_ data: Data) -> Snapshot? {
        if let snap = try? JSONDecoder().decode(Snapshot.self, from: data) { return snap }
        // 最早的格式只有次數
        if let saved = try? JSONDecoder().decode([String: [String: Int]].self, from: data) {
            return Snapshot(counts: saved, recency: [:], clock: 0, blocked: nil, chosen: nil, accepted: nil)
        }
        return nil
    }

    private func apply(_ snap: Snapshot) {
        counts = snap.counts
        recency = snap.recency
        clock = snap.clock
        blocked = Set(snap.blocked ?? [])
        chosen = Set(snap.chosen ?? [])
        accepted = Set(snap.accepted ?? [])
        readingBuckets.removeAll()
        wildcardBuckets.removeAll()
        readingParts.removeAll()
        prefCache.removeAll()
        learnedCache = nil
        for reading in counts.keys where !reading.isEmpty { index(reading) }
    }

    /// 讀學習檔。只有「檔案不存在」可以從空的開始；讀不到就鎖住寫入；壞檔先另外留著再看備份
    private func load(from url: URL) -> LoadState {
        let backup = Self.backupURL(for: url)
        let data: Data
        switch SafeFile.read(url) {
        case .data(let d): data = d
        case .unreadable: return .unavailable
        case .missing:
            // 主檔不見但備份還在：用備份。備份一時讀不到就等，不能從空的開始（之後備份會被蓋掉）
            switch SafeFile.read(backup) {
            case .unreadable: return .unavailable
            case .missing: return .fresh
            case .data(let d):
                // 備份也壞了：一樣先留著，移不走就不准寫
                guard let snap = Self.decode(d) else { return SafeFile.setAside(backup) ? .fresh : .unavailable }
                apply(snap)
                return .restored
            }
        }
        if let snap = Self.decode(data) {
            apply(snap)
            // 讀得到的這份就是「上一份好的」：留一份備份（不覆寫成空的）
            if !snap.counts.isEmpty || !(snap.blocked ?? []).isEmpty {
                refreshBackup(data, snap, at: backup)
            }
            return .loaded
        }
        // 解不開：壞檔改名留著（不刪），再試備份。移不走就先不准寫
        guard SafeFile.setAside(url) else { return .unavailable }
        switch SafeFile.read(backup) {
        case .unreadable: return .unavailable
        case .missing: break
        case .data(let d):
            if let snap = Self.decode(d) {
                apply(snap)
                note("學習紀錄檔壞掉了，已經用備份救回來（壞的那份另外留著）")
                return .restored
            }
            guard SafeFile.setAside(backup) else { return .unavailable }
        }
        note("學習紀錄檔壞掉了，也沒有備份可以用，壞的那份另外留著")
        return .startedOverAfterDamage
    }

    /// 主檔讀得到：更新備份。但「讀得到」不代表內容最完整，所以
    /// 舊備份一時讀不到就先不動它；舊備份的詞多很多、或是壞的，先另外留一份再換
    private func refreshBackup(_ data: Data, _ snap: Snapshot, at backup: URL) {
        switch SafeFile.read(backup) {
        case .unreadable: return
        case .missing: break
        case .data(let old):
            if old == data { return }
            let before = Self.decode(old)
            if before.map({ Self.words(in: $0) > Self.words(in: snap) * 2 }) ?? true {
                guard SafeFile.setAside(backup) else { return }
            }
        }
        try? Self.writeProtected(data, to: backup)
    }

    /// 裡面有幾個不同的詞（同一個讀音可以有很多個詞，不能只數讀音）
    private static func words(in snap: Snapshot) -> Int {
        snap.counts.values.reduce(into: Set<String>()) { $0.formUnion($1.keys) }.count
    }

    private static func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        // 和主檔一樣：學習紀錄只留在這支手機，不跟 iCloud 備份
        var local = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? local.setResourceValues(values)
    }

    /// 之前讀不到檔（鎖定中）：再讀一次。讀到了就把這段時間學的照順序補上去、存一次。回傳有沒有讀到
    @discardableResult
    func retryLoadIfNeeded() -> Bool {
        guard loadState == .unavailable, let url = fileURL else { return false }
        let ops = pendingOps
        let state = load(from: url)
        guard state != .unavailable else {
            // 還是讀不到：剛剛 load 沒有動到記憶體裡的資料（讀不到就直接回來了）
            return false
        }
        loadState = state
        pendingOps = []
        holdSaves = true
        for op in ops {
            switch op {
            case .record(let r, let p, let t): record(reading: r, phrase: p, tier: t)
            case .block(let p): block(p)
            case .unblock(let p): unblock(p)
            case .reset: reset()
            }
        }
        holdSaves = false
        if state == .loaded || state == .restored { note(nil) }
        save()
        return true
    }

    private func remember(_ op: PendingOp) {
        guard loadState == .unavailable else { return }
        if pendingOps.count >= Self.pendingLimit { pendingOps.removeFirst() }
        pendingOps.append(op)
    }

    private func note(_ problem: String?) {
        problemLock.lock()
        saveProblem = problem
        problemLock.unlock()
    }

    private static func bucket(_ parts: [Substring]) -> String {
        String(parts.compactMap { $0.first })
    }

    /// 讀音整個沒有紀錄了：索引一起拿掉。三個索引一定要一起拿（查的時候會直接用 readingParts[saved]!）
    private func unindex(_ reading: String) {
        guard !reading.isEmpty, let parts = readingParts.removeValue(forKey: reading) else { return }
        let key = Self.bucket(parts)
        readingBuckets[key]?.remove(reading)
        if readingBuckets[key]?.isEmpty == true { readingBuckets[key] = nil }
        wildcardBuckets[key]?.remove(reading)
        if wildcardBuckets[key]?.isEmpty == true { wildcardBuckets[key] = nil }
        prefCache.removeAll()
    }

    /// 索引裡有幾個讀音（測試用：清理之後不能一直長）
    var indexedReadings: Int { readingParts.count }

    private func index(_ reading: String) {
        guard readingParts[reading] == nil else { return }
        let parts = reading.split(separator: "-")
        readingParts[reading] = parts
        let key = Self.bucket(parts)
        readingBuckets[key, default: []].insert(reading)
        if reading.contains("*") { wildcardBuckets[key, default: []].insert(reading) }
    }

    /// 只記字、不管怎麼拼的那一欄（key 是空字串）
    private static let anyReading = ""

    /// 同樣的打法選過：每次加 0.8（log10，大約變成 6 倍常用），最多算 5 次；
    /// 不管用什麼打法，這個字詞選過就再加一點（每次 0.4，最多 5 次）
    /// 自己點選過的再加 0.8、自己按送出接受的加 0.4（整句斷詞時也偏向自己選的）
    func boost(reading: String, phrase: String) -> Double {
        let pref = preferences(for: reading)[phrase]
        let same = min(Double(pref?.count ?? 0), 5) * 0.8
        let any = min(Double(counts[Self.anyReading]?[phrase] ?? 0), 5) * 0.4
        let tier = pref?.tier == .picked ? 0.8 : pref?.tier == .accepted ? 0.4 : 0
        return same + any + tier
    }

    /// 排序用：先比學到的方式，再比次數、最近一次。回傳 nil 是兩個一樣
    static func ranks(_ a: Preference, before b: Preference) -> Bool? {
        // 只有學過的詞才比方式（沒學過的都是 auto、次數 0）
        if a.count > 0 && b.count > 0 && a.tier != b.tier { return a.tier > b.tier }
        if a.count != b.count { return a.count > b.count }
        if a.recency != b.recency { return a.recency > b.recency }
        return nil
    }

    /// 剛好照這個讀音選過（不是用比對找到的）
    func hasExact(reading: String, phrase: String) -> Bool { counts[reading]?[phrase] != nil }
    /// 這個詞用任何讀音選過（記在「任何讀音」那一格）
    func hasLearned(phrase: String) -> Bool { (counts[Self.anyReading]?[phrase] ?? 0) > 0 }

    func phrases(for reading: String) -> [String] {
        guard !reading.isEmpty else { return [] }
        let query = reading.split(separator: "-")
        // 模糊的舊記錄只能在相同或更寬的輸入下新增候選；不能用 ㄋ* 推斷 ㄋㄠ 的字。
        let eligible = (readingBuckets[Self.bucket(query)] ?? []).filter { saved in
            ZhuyinEngine.matchPenalty(query, readingParts[saved]!) != nil
        }
        return Set(eligible.flatMap { Array(counts[$0, default: [:]].keys) }).sorted()
    }

    /// 可用於詞語補全的完整讀音；不把只記了簡拼的資料當成確定的聲調。
    func learnedPhrases() -> [(reading: String, phrase: String)] {
        if let cached = learnedCache { return cached }
        var out: [(reading: String, phrase: String)] = []
        for (reading, phrases) in counts where !reading.isEmpty && !reading.contains("*") {
            for phrase in phrases.keys { out.append((reading: reading, phrase: phrase)) }
        }
        learnedCache = out
        return out
    }

    /// 學過、完整讀音以 prefix 開頭的詞（選越多次越前面），給預測用
    func learned(startingWith prefix: String) -> [(reading: String, phrase: String)] {
        var out: [(reading: String, phrase: String, count: Int)] = []
        for (saved, phrases) in counts where saved.hasPrefix(prefix) && !saved.contains("*") {
            for (phrase, count) in phrases { out.append((saved, phrase, count)) }
        }
        out.sort { $0.count != $1.count ? $0.count > $1.count : $0.phrase < $1.phrase }
        return out.map { ($0.reading, $0.phrase) }
    }

    /// 這個打法（含簡拼、省略聲調）選過幾次、最近一次是何時。沒選過是 (0, 0)。
    func preference(reading: String, phrase: String) -> Preference {
        preferences(for: reading)[phrase] ?? Preference(count: 0, recency: 0)
    }

    func pickCount(reading: String, phrase: String) -> Int {
        preference(reading: reading, phrase: phrase).count
    }

    private func preferences(for reading: String) -> [String: Preference] {
        if let cached = prefCache[reading] { return cached }
        let query = reading.split(separator: "-")
        var result: [String: Preference] = [:]
        func merge(_ saved: String) {
            let times = recency[saved] ?? [:]
            for (phrase, count) in counts[saved] ?? [:] {
                let when = times[phrase] ?? 0
                let tier = self.tier(saved, phrase)
                if let old = result[phrase] {
                    result[phrase] = Preference(count: max(old.count, count), recency: max(old.recency, when), tier: max(old.tier, tier))
                } else {
                    result[phrase] = Preference(count: count, recency: when, tier: tier)
                }
            }
        }
        merge(reading)
        let key = Self.bucket(query)
        let possible = reading.contains("*") ? readingBuckets[key] : wildcardBuckets[key]
        for saved in possible ?? [] where saved != reading {
            let parts = readingParts[saved]!
            guard parts.count == query.count else { continue }
            let matches = zip(query, parts).allSatisfy { want, have in
                want == have ||
                ZhuyinEngine.matchPenalty([want], [have]) != nil ||
                ZhuyinEngine.matchPenalty([have], [want]) != nil
            }
            if matches { merge(saved) }
        }
        if prefCache.count >= 512 { prefCache.removeAll() }
        prefCache[reading] = result
        return result
    }

    /// 每個音節只留第一個注音，讓「選過的完整讀音」在簡拼時也排前面。
    private static func abbreviation(of reading: String) -> String? {
        let parts = reading.split(separator: "-")
        guard !parts.isEmpty else { return nil }
        let abbr = parts.map { part -> String in
            let body = part.filter { $0 != "*" && $0 != "~" && !Bopomofo.tones.contains($0) }
            guard let first = body.first else { return String(part) }
            return String(first) + "*"
        }.joined(separator: "-")
        return abbr == reading ? nil : abbr
    }

    func record(reading: String, phrase: String, chosen picked: Bool = false) {
        record(reading: reading, phrase: phrase, tier: picked ? .picked : .auto)
    }

    private func tier(_ reading: String, _ phrase: String) -> Tier {
        let key = Self.chosenKey(reading, phrase)
        if chosen.contains(key) { return .picked }
        if accepted.contains(key) { return .accepted }
        return .auto
    }

    /// 記下來的方式只會往上升（自己點選過，之後自動記到也還是「點選過」）
    private func raise(_ reading: String, _ phrase: String, to tier: Tier) {
        let key = Self.chosenKey(reading, phrase)
        switch tier {
        case .picked: chosen.insert(key); accepted.remove(key)
        case .accepted: if !chosen.contains(key) { accepted.insert(key) }
        case .auto: break
        }
    }

    func record(reading: String, phrase: String, tier: Tier) {
        guard !reading.isEmpty, !phrase.isEmpty else { return }
        remember(.record(reading, phrase, tier))
        raise(reading, phrase, to: tier)
        prefCache.removeAll()
        learnedCache = nil
        index(reading)
        clock += 1
        counts[reading, default: [:]][phrase, default: 0] += 1
        recency[reading, default: [:]][phrase] = clock
        counts[Self.anyReading, default: [:]][phrase, default: 0] += 1
        if let abbr = Self.abbreviation(of: reading) {
            index(abbr)
            let count = counts[reading]![phrase]!
            counts[abbr, default: [:]][phrase] = max(counts[abbr]?[phrase] ?? 0, count)
            recency[abbr, default: [:]][phrase] = clock
            raise(abbr, phrase, to: tier)
        }
        trim()
        save()
    }

    /// 擠掉舊詞的次數：變了就表示別的詞也可能跟著變
    private(set) var trimmed = 0

    private func trim() {
        var entries: [(reading: String, phrase: String, count: Int, when: Int)] = []
        for (reading, phrases) in counts where !reading.isEmpty {
            for (phrase, count) in phrases {
                entries.append((reading, phrase, count, recency[reading]?[phrase] ?? 0))
            }
        }
        guard entries.count > entryLimit else { return }
        trimmed += 1
        func level(_ e: (reading: String, phrase: String, count: Int, when: Int)) -> Tier { tier(e.reading, e.phrase) }
        entries.sort { a, b in
            let la = level(a), lb = level(b)
            if la != lb { return la < lb }
            if a.count != b.count { return a.count < b.count }
            return a.when < b.when
        }
        // 一次清到上限的 95%：不用每記一個字就整理一次（每次整理要排序幾千筆，會讓選字慢一下）
        for item in entries.prefix(entries.count - entryLimit * 95 / 100) {
            let key = Self.chosenKey(item.reading, item.phrase)
            chosen.remove(key)
            accepted.remove(key)
            counts[item.reading]?[item.phrase] = nil
            recency[item.reading]?[item.phrase] = nil
            if counts[item.reading]?.isEmpty != false {
                counts[item.reading] = nil
                recency[item.reading] = nil
                unindex(item.reading)
            }
        }
        prefCache.removeAll()
        learnedCache = nil
        var live = Set<String>()
        for (reading, phrases) in counts where !reading.isEmpty { live.formUnion(phrases.keys) }
        if var any = counts[Self.anyReading] {
            for phrase in Array(any.keys) where !live.contains(phrase) { any[phrase] = nil }
            counts[Self.anyReading] = any.isEmpty ? nil : any
        }
    }

    var hasBlocked: Bool { !blocked.isEmpty }
    func isBlocked(_ phrase: String) -> Bool { !blocked.isEmpty && blocked.contains(phrase) }
    var blockedPhrases: [String] { blocked.sorted() }

    /// 移除不要的詞：記下來不再出現，選過的次數也一起忘掉
    func block(_ phrase: String) {
        guard !phrase.isEmpty else { return }
        remember(.block(phrase))
        blocked.insert(phrase)
        forget(phrase)
        save()
    }

    func unblock(_ phrase: String) {
        remember(.unblock(phrase))
        guard blocked.remove(phrase) != nil else { return }
        save()
    }

    private func forget(_ phrase: String) {
        prefCache.removeAll()
        learnedCache = nil
        chosen = chosen.filter { !$0.hasSuffix("\t" + phrase) }
        accepted = accepted.filter { !$0.hasSuffix("\t" + phrase) }
        for reading in Array(counts.keys) where counts[reading]?[phrase] != nil {
            counts[reading]?[phrase] = nil
            recency[reading]?[phrase] = nil
            if counts[reading]?.isEmpty == true {
                counts[reading] = nil
                recency[reading] = nil
                unindex(reading)
            }
        }
    }

    func reset() {
        // 讀不到檔時：之前記著的都不要了，之後補存時先清空
        pendingOps = loadState == .unavailable ? [.reset] : []
        counts = [:]
        recency = [:]
        chosen = []
        accepted = []
        clock = 0
        readingBuckets.removeAll()
        wildcardBuckets.removeAll()
        readingParts.removeAll()
        learnedCache = nil
        prefCache.removeAll()
        save()
    }

    /// 記憶體不夠時：丟掉算過的偏好（之後會重算），學習紀錄本身不動
    func trimCaches() {
        prefCache.removeAll()
        learnedCache = nil
    }

    // MARK: 全部備份

    private var snapshot: Snapshot {
        Snapshot(counts: counts, recency: recency, clock: clock, blocked: blocked.isEmpty ? nil : blocked.sorted(),
                 chosen: chosen.isEmpty ? nil : chosen.sorted(), accepted: accepted.isEmpty ? nil : accepted.sorted())
    }

    /// 備份檔裡的選字記憶看不看得懂、數量合不合理（正常最多 6000 個詞）
    static func canRead(_ data: Data) -> Bool {
        guard let snap = decode(data) else { return false }
        return snap.counts.values.reduce(0) { $0 + $1.count } <= 60_000 && (snap.blocked?.count ?? 0) <= 60_000
    }

    /// 記住了幾個字詞
    var wordCount: Int { counts[Self.anyReading]?.count ?? 0 }

    /// 整份選字記憶（和學習檔同樣的格式）。檔案還讀不到時不能備份：會備份到空的
    func backupData() throws -> Data {
        guard loadState != .unavailable else { throw BackupFailure.unreadable }
        return try JSONEncoder().encode(snapshot)
    }

    /// 把備份合併進來，回傳多了幾個字詞。只加不減：次數、時間取大的，方式取高的，所以同一份匯入兩次結果一樣。
    /// 現在移除的詞不會被備份叫回來；現在學過的詞也不會被備份裡的「移除」蓋掉
    @discardableResult
    func mergeBackup(_ data: Data) throws -> Int {
        guard loadState != .unavailable else { throw BackupFailure.unreadable }
        guard let snap = Self.decode(data) else { throw BackupFailure.damaged }
        let before = wordCount
        let learnedNow = Set(counts[Self.anyReading].map { Array($0.keys) } ?? [])
        // 數字先夾在合理範圍，壞掉的檔案才不會讓之後的加法溢位
        func sane(_ n: Int, _ top: Int) -> Int { min(max(n, 0), top) }
        for (reading, phrases) in snap.counts where reading.count <= 400 {
            for (phrase, raw) in phrases where !phrase.isEmpty && phrase.count <= 64 && !blocked.contains(phrase) {
                let count = sane(raw, 1_000_000)
                guard count > 0 else { continue }
                counts[reading, default: [:]][phrase] = max(counts[reading]?[phrase] ?? 0, count)
                guard !reading.isEmpty else { continue }
                index(reading)
                let when = sane(snap.recency[reading]?[phrase] ?? 0, 1_000_000_000)
                recency[reading, default: [:]][phrase] = max(recency[reading]?[phrase] ?? 0, when)
            }
        }
        for (keys, tier) in [(snap.accepted ?? [], Tier.accepted), (snap.chosen ?? [], Tier.picked)] {
            for key in keys {
                let parts = key.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, counts[parts[0]]?[parts[1]] != nil else { continue }
                raise(parts[0], parts[1], to: tier)
            }
        }
        clock = max(clock, sane(snap.clock, 1_000_000_000))
        for phrase in snap.blocked ?? [] where !phrase.isEmpty && !learnedNow.contains(phrase) {
            blocked.insert(phrase)
            forget(phrase)
        }
        prefCache.removeAll()
        learnedCache = nil
        trim()
        save()
        return max(0, wordCount - before)
    }

    /// 等排著的存檔寫完；回傳最新的內容有沒有真的存進去
    func flushAndCheck() -> Bool {
        flushPendingWrites()
        problemLock.lock()
        defer { problemLock.unlock() }
        return fileURL != nil && loadState != .unavailable && saveProblem?.hasPrefix("存不進去") != true
    }

    func flushPendingWrites() {
        if asynchronousWrites { saveQueue.sync {} }
    }

    /// 最後一次存檔失敗的原因（沒失敗是 nil）。存不進去就不會有記憶，要讓使用者看得到
    private(set) var saveProblem: String?
    private let problemLock = NSLock()

    /// 記住了幾個字詞、最近記住的幾個（給設定裡「看看記住了哪些字」）
    func summary(recent limit: Int = 6) -> (count: Int, recent: [String], problem: String?) {
        let words = counts[Self.anyReading]?.count ?? 0
        var latest: [String: Int] = [:]
        for (reading, phrases) in recency where !reading.isEmpty {
            for (phrase, when) in phrases where when > (latest[phrase] ?? -1) { latest[phrase] = when }
        }
        let recent = latest.sorted { $0.value > $1.value }.prefix(limit).map { $0.key }
        problemLock.lock()
        defer { problemLock.unlock() }
        return (words, recent, saveProblem)
    }

    private func save() {
        // 讀不到檔的時候絕對不寫：寫下去就是用「空的＋這幾個字」蓋掉整個詞庫
        guard let url = fileURL, loadState != .unavailable, !holdSaves else { return }
        let snapshot = self.snapshot
        guard asynchronousWrites else {
            writeSnapshot(snapshot, to: url)
            return
        }
        // 合併存檔：同一時間最多排一筆。還沒寫的那筆直接換成最新的，不會排一長串、也不會同時留好幾份在記憶體
        problemLock.lock()
        let alreadyQueued = queuedSnapshot != nil
        queuedSnapshot = snapshot
        problemLock.unlock()
        guard !alreadyQueued else { return }
        // 串行寫入不可亂序；鍵盤收起前會等最後一筆落盤。
        // 不用 weak：鍵盤畫面放掉模型時，排著的這筆還是要寫完
        saveQueue.async {
            self.problemLock.lock()
            let latest = self.queuedSnapshot
            self.queuedSnapshot = nil
            self.problemLock.unlock()
            if let latest { self.writeSnapshot(latest, to: url) }
        }
    }

    /// 排著還沒寫的最新一份（problemLock 保護）
    private var queuedSnapshot: Snapshot?

    private func writeSnapshot(_ snapshot: Snapshot, to url: URL) {
        var problem: String?
        do { try JSONFile.write(snapshot, to: url) } catch { problem = "存不進去：" + error.localizedDescription }
        problemLock.lock()
        // 存檔失敗、讀不到檔的說明：存成功就拿掉。救回備份的說明留到這次鍵盤關掉
        if problem != nil || saveProblem?.hasPrefix("存不進去") == true || saveProblem == Self.unavailableNote {
            saveProblem = problem
        }
        problemLock.unlock()
    }
}
