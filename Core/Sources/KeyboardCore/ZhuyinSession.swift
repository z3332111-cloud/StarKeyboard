import Foundation

/// 注音符號與聲調。這些只能留在組字區，不能進文章，除非使用者在符號鍵上自己選。
enum PhoneticText {
    static func isPhonetic(_ c: Character) -> Bool {
        Bopomofo.kind(of: c) != nil
    }

    static func containsPhonetic(_ s: String) -> Bool {
        s.contains(where: isPhonetic)
    }

    /// 注音路徑要送出的字。聲調與注音一律拿掉。
    static func commit(_ s: String) -> String {
        String(s.filter { !isPhonetic($0) })
    }
}

/// 注音組字到送出的規則。鍵盤與測試走同一條，避免聲調從某條捷徑漏進文章。
final class ZhuyinSession {
    var composer = ZhuyinComposer() {
        didSet { if let c = cursor, c >= composer.keys.count { cursor = nil } }
    }
    /// 游標在注音中間時是第幾個鍵的前面；nil = 在最後面（平常的打法）
    private(set) var cursor: Int?
    /// 候選字。換的時候記下是照哪些注音查的：又打了新的鍵之後，舊的候選不能套到新的注音上
    var candidates: [Candidate] = [] {
        didSet { candidateReadings = composer.readings; candidateKeys = composer.keys; candidateContext = Self.tail(lastContext) }
    }
    private var candidateReadings: [String] = []
    private var candidateKeys: [Character] = []
    private var candidateContext = ""
    /// 前文只看最後幾個字（引擎也只用到這麼多）。系統給的前文長度會變，不能整段比
    static func tail(_ context: String) -> String { String(context.suffix(3)) }
    /// 候選是照現在打的注音查的（查完之後沒有再打字或刪字）
    /// 長句選字後會先清空、在背景重算：空的也算還沒查好
    var isFresh: Bool { candidateKeys == composer.keys && !(candidates.isEmpty && composer.isComposing) }
    /// 前文也沒有變（App 自己插了字、換了輸入框，同樣的注音選的字會不一樣）
    func isFresh(after context: String) -> Bool { isFresh && candidateContext == Self.tail(context) }
    var engine: ZhuyinEngine?

    /// 第 index 個候選現在還能不能選：它用掉的那幾個音，從查的時候到現在都沒有變
    func isCurrent(_ index: Int) -> Bool {
        guard candidates.indices.contains(index) else { return false }
        let span = candidates[index].span, now = composer.readings
        guard span <= now.count, span <= candidateReadings.count else { return false }
        return now.prefix(span) == candidateReadings.prefix(span)
    }
    /// 第 index 個候選用掉的是哪幾個音（查的時候的）
    func sounds(_ index: Int) -> [String] { candidates.indices.contains(index) ? Array(candidateReadings.prefix(candidates[index].span)) : [] }
    private var picks: [(readings: [String], text: String)] = []
    /// 這次組字有沒有點過不是第一個的候選（使用者自己挑的字），以及是不是每個字都是用點的
    private var pickedOffTop = false
    private var explicitOnly = true
    /// 上一次用點的選完的字：下一個字緊接著打、又是自己挑的，就把兩個合成一個詞記住
    /// （打「夏」送出、再打「夏」送出，兩次之後「夏夏」就會出現）
    private var lastWord: (readings: [String], text: String, offTop: Bool)?
    private var lastContext = ""
    /// 最近的按鍵紀錄（注音被拆開時，使用者可以複製給開發的人看）：時間差、按了什麼、之後組字區長怎樣
    private(set) var log: [String] = []
    private var lastLogTime: Double = 0

    func note(_ what: String) {
        let now = clock()
        let gap = lastLogTime == 0 ? 0 : Int((now - lastLogTime) * 1000)
        lastLogTime = now
        let parts = composer.readings.joined(separator: " ")
        log.append("+\(gap)ms \(what) → [\(parts)]")
        if log.count > 80 { log.removeFirst(log.count - 80) }
    }

    /// 很長的句子仍整段留著。超過這個音節數才把前面已經能決定的部分送出，新按的鍵不會被丟掉。
    static let overflowSyllables = 180
    static let keepTail = 8

    /// 現在的時間（秒）；測試時換成固定的打字節奏
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func refresh(context: String) {
        lastContext = context
        guard !composer.readings.isEmpty else {
            candidates = []
            return
        }
        guard let engine = engine else {
            candidates = []
            return
        }
        apply(Self.lookup(composer, cursor: cursor, engine: engine, context: context))
    }

    struct Lookup {
        let composer: ZhuyinComposer
        let candidates: [Candidate]
        /// 查的時候打了哪些鍵、游標在哪、前文是什麼
        var asked: [Character] = []
        var cursor: Int?
        var context = ""
    }

    /// 查候選字：先看黏在一起的字要不要拆，再查。不動到這個組字區，所以可以在背景算，
    /// 算完再用 apply 放上去（鍵盤打字時和測試走的是同一套規則）
    static func lookup(_ composer: ZhuyinComposer, cursor: Int?, engine: ZhuyinEngine, context: String) -> Lookup {
        guard !composer.readings.isEmpty else { return Lookup(composer: composer, candidates: [], asked: composer.keys, cursor: cursor, context: context) }
        let c = cursor == nil ? resolveGlued(composer, engine: engine, context: context) : composer
        return Lookup(composer: c, candidates: engine.candidates(for: c.readings, before: context).compactMap { candidate in
            let text = PhoneticText.commit(candidate.text)
            guard !text.isEmpty else { return nil }
            return Candidate(text: text, span: candidate.span, kind: candidate.kind, reading: candidate.reading)
        }, asked: composer.keys, cursor: cursor, context: context)
    }

    /// 只放「照現在的組字區查到的」結果。查的期間又打了字、刪了字、移動了游標就不放（回傳 false），
    /// 不然過期的拆音會改掉正在打的注音
    @discardableResult
    func apply(_ found: Lookup) -> Bool {
        guard found.asked == composer.keys, found.cursor == cursor else { return false }
        if found.composer.keys != composer.keys { composer = found.composer }
        lastContext = found.context
        candidates = found.candidates
        return true
    }

    /// 拆開兩個字要多好才拆（log10 分數；大約要通順 10 倍以上）。
    /// 太小的話「看書」會變成「看是無」，太大的話「真的是無可奈何」還是「真的書可奈何」
    static let gluedSplitCost = 1.0
    /// 連續幾個字都有聲調，才算是「每個字都打聲調」的人
    static let tonedSyllables = 3
    /// 一次最多試幾個黏在一起的字
    static let gluedLimit = 4

    /// 沒打聲調時，「是」＋「無」的注音會黏成一個字 ㄕㄨ（書）。每次更新候選前，
    /// 照「使用者真的按的鍵」重新看：哪些黏在一起的字拆開之後整句明顯比較通順，就拆開
    /// （「真的是無可奈何」「井底之蛙」「是啊」）；不通順就照原本的（「看書」）。
    private static func resolveGlued(_ original: ZhuyinComposer, engine: ZhuyinEngine, context: String) -> ZhuyinComposer {
        var composer = original
        let hasBreaks = composer.keys.contains(ZhuyinComposer.openBreak)
        guard hasBreaks || !composer.gluedIndices.isEmpty else { return composer }
        var base = composer
        base.replay(composer.keys.filter { $0 != ZhuyinComposer.openBreak })
        // 整串只有一個字（ㄕㄨ、ㄔㄨㄢ）：照打的就是那個字。不然選過「食物」之後，打 ㄕㄨ 會變成 ㄕ ㄨ，「書」就選不到了
        guard base.syllables.count > 1 else { return base }
        // 每個字都打了聲調（或按了空白）的人，「吃完」會打成 ㄔ＋空白＋ㄨㄢˊ；沒按空白的 ㄔㄨㄢˊ 就是「傳」，不用猜
        let tonesEverywhere = base.syllables.count >= Self.tonedSyllables && base.syllables.allSatisfy { !$0.open }
        var chosen = Set<Int>()
        var best = engine.sentenceFit(base.readings, before: context)
        for g in tonesEverywhere ? [] : Array(base.gluedIndices.prefix(Self.gluedLimit)) {
            var trial = chosen
            trial.insert(g)
            var c = base
            c.replay(base.keys(splitting: trial))
            // 每拆一個，後面的字就往後挪一格
            let breaks = Set(trial.sorted().enumerated().map { $0.element + $0.offset + 1 })
            let fit = engine.sentenceFit(c.readings, before: context, breaks: breaks)
            if fit.errors < best.errors || (fit.errors == best.errors && fit.score > best.score + Self.gluedSplitCost) {
                chosen = trial
                best = fit
            }
        }
        let target = base.keys(splitting: chosen)
        if target != composer.keys { composer.replay(target) }
        return composer
    }

    /// 注音鍵。回傳這次要送進文章的字（通常是空的；緩衝區太長時是前面那段中文）。
    func type(_ c: Character) -> String {
        guard Bopomofo.kind(of: c) != nil else { return "" }
        defer { note(String(c) + (cursor != nil ? "（游標）" : "")) }
        if let i = cursor { editKeys(insert: c, at: i); return "" }
        if !composer.isComposing { startComposition() }
        _ = composer.input(c, at: clock())
        if composer.syllables.count > Self.overflowSyllables {
            return commitOverflow()
        }
        return ""
    }

    /// 組字區或還沒用到的聲調處理掉了就回傳 true。
    func backspace() -> Bool {
        defer { note("刪除") }
        if let i = cursor {
            if i > 0 { editKeys(removeAt: i - 1) }
            return true
        }
        if composer.isComposing {
            composer.backspace()
            if !composer.isComposing { picks = [] }
            return true
        }
        return composer.consumeStrayTone()
    }

    enum Space {
        /// 沒有注音組字，呼叫端自己決定要不要送空白。
        case passthrough
        /// 組字區有變，但這次不送出文字。
        case stay
        case commit(String)
    }

    func space() -> Space {
        defer { note("空白") }
        if let i = cursor { editKeys(insert: ZhuyinComposer.firstTone, at: i); return .stay }
        if composer.hasPendingSyllable {
            composer.confirmSyllable(at: clock())
            return .stay
        }
        missing = nil
        if composer.isComposing {
            if !isFresh, engine != nil { refresh(context: lastContext) }
            let unfinished = composer.syllables.contains { $0.open }
            let top = candidates.first
            let covers = top.map {
                $0.span == composer.readings.count && $0.kind != .literal && !PhoneticText.containsPhonetic($0.text)
            } ?? false
            if unfinished || !covers { return .stay }
            missing = top.flatMap(soundWithoutCharacter)
            if missing != nil { return .stay }
            return .commit(pick(0, learn: false))
        }
        _ = composer.consumeStrayTone()
        return .passthrough
    }

    func enter() -> String { commitAll() }

    /// 換鍵盤、或必須先把組字區清掉時。整句送出也記進學習。
    /// context：游標前面的字。最後一個鍵打完還沒查過候選、或前文變了，會照它重查一次再送：
    /// 不能送上一拍的字（打 ㄋㄧ 看到「你」，馬上補 ㄠ 再按標點，要送「鳥」不是「你」）
    /// 字典還沒載好：查不到字不代表沒有字，打的注音要留著（以前會整串清掉）。
    /// 有的音查不到字也一樣：整串留著、missing 是哪個音，不能把它拿掉只送其他的
    func commitAll(context: String? = nil) -> String {
        missing = nil
        if engine == nil, composer.isComposing { return "" }
        if composer.isComposing, !isFresh(after: context ?? lastContext), engine != nil { refresh(context: context ?? lastContext) }
        let readings = composer.readings
        let text = committedSentence()
        if missing == nil, !readings.isEmpty, text.isEmpty { missing = readings.joined() }   // 什麼都查不到：也留著
        guard missing == nil else { return "" }
        if !readings.isEmpty, !text.isEmpty, !PhoneticText.containsPhonetic(text) {
            learnCommitted(readings: readings, text: text)
            // 前面一個一個選過字、最後按送出剩下的：前面選的加上剩下的，整個詞記成「自己接受的」
            // （前面點的那幾段在點的時候已經記成「自己點選的」；單獨按送出、沒點過字的不算接受）
            if !picks.isEmpty, readings.count == text.count {
                if picks.count > 1 {
                    engine?.learn(readings: picks.flatMap { $0.readings }, text: picks.map { $0.text }.joined(), tier: .accepted)
                }
                engine?.learn(readings: picks.flatMap { $0.readings } + readings, text: picks.map { $0.text }.joined() + text, tier: .accepted)
            }
        }
        composer.clear()
        picks = []
        lastWord = nil
        candidates = []
        return text
    }

    private func startComposition() {
        picks = []
        pickedOffTop = false
        explicitOnly = true
    }

    /// 一個字一個字分開打、每次都自己挑字：和前一個字合成一個詞記住（最多三個字，其中一段是單字）
    private func joinWithPrevious(readings: [String], text: String) {
        let offTop = pickedOffTop
        if let prev = lastWord, lastContext.hasSuffix(prev.text), prev.offTop || offTop,
           prev.text.count + text.count <= 3, min(prev.text.count, text.count) == 1 {
            let joined = (prev.readings + readings, prev.text + text)
            engine?.learn(readings: joined.0, text: joined.1, chosen: true)
            lastWord = (joined.0, joined.1, true)
        } else {
            lastWord = (readings, text, offTop)
        }
    }

    // MARK: 游標在注音中間

    /// 按住空白鍵左右滑：在注音裡移動游標。沒有在打注音就回傳 false
    @discardableResult
    func moveCursor(_ steps: Int) -> Bool {
        guard composer.isComposing else { return false }
        let n = composer.keys.count
        let c = max(0, min(n, (cursor ?? n) + steps))
        cursor = c == n ? nil : c
        return true
    }

    /// 上排顯示的注音；游標在中間時用 ▏ 標出位置
    var displayText: String {
        guard let c = cursor else { return composer.displayText }
        let keys = composer.keys
        return ZhuyinComposer.display(keys[..<c]) + "▏" + ZhuyinComposer.display(keys[c...])
    }

    private func editKeys(insert c: Character, at i: Int) {
        var keys = composer.keys
        let at = min(i, keys.count)
        keys.insert(c, at: at)
        composer.replay(keys)
        placeCursor(at + 1)
    }

    private func editKeys(removeAt i: Int) {
        var keys = composer.keys
        guard i < keys.count else { return }
        keys.remove(at: i)
        composer.replay(keys)
        if !composer.isComposing { picks = [] }
        placeCursor(i)
    }

    private func placeCursor(_ c: Int) {
        let n = composer.keys.count
        cursor = c >= n ? nil : max(0, c)
    }

    /// 選字前：前文可能在查完之後變了。elsewhere：換到別的輸入框，前面選過的字不能和這裡的接成一個詞
    /// before：游標前面真正的字（看不到就是 nil）。前面選的那段已經不在游標前面（移走游標、App 清掉了文字），也不能接
    func contextMoved(to context: String, elsewhere: Bool, before: String? = nil) {
        lastContext = context
        if elsewhere || goneFrom(before) { breakWord() }
        beforeSending = before
        seen = false
    }

    /// 在 App 裡刪了字、移了游標：前後兩段不再接成一個詞（單一個詞照常學）。看不到前文的 App 只能靠這個
    func breakWord() {
        picks = []
        lastWord = nil
        pickedOffTop = false
        explicitOnly = true   // 從這裡重新算
    }

    /// App 回報文字變了：看到剛送出去的字了沒
    func noticed(_ before: String?) {
        if !seen, let before = before, before.hasSuffix(said) { seen = true }
    }

    private var said: String { picks.isEmpty ? lastWord?.text ?? "" : picks.map { $0.text }.joined() }
    /// 送上一段之前游標前面的字，和送出去之後看到它了沒
    private var beforeSending: String?
    private var seen = false
    /// 前面那段真的不在游標前面了。剛送出去、App 還沒更新時看起來也像不在，那不算
    private func goneFrom(_ before: String?) -> Bool {
        guard let before = before, !before.hasSuffix(said) else { return false }
        return seen || before != beforeSending
    }

    func pick(_ index: Int, learn: Bool) -> String {
        missing = nil
        guard composer.isComposing, isCurrent(index) else { return "" }
        let c = candidates[index]
        missing = soundWithoutCharacter(c)
        guard missing == nil else { return "" }   // 少一個音的不送，整串留著
        defer { note("選「\(c.text)」") }
        // 只有「直接送出注音」那一個候選會留下注音符號，其他一律拿掉
        let text = c.kind == .raw ? c.text : PhoneticText.commit(c.text)
        let used = c.reading.map { $0.components(separatedBy: "-") } ?? Array(composer.readings.prefix(c.span))
        // 只打聲母湊出來的句子（去冰孔子）不記：使用者沒確認過每個字
        let sentenceOK = c.kind == .sentence && !ZhuyinEngine.isInitialsQuery(used) && learnableSentence(readings: used, text: text)
        // 自己挑的字：不是第一個候選，或是以前就自己選過（已經學會排到第一個了）
        if index > 0 || (learn && c.kind == .phrase && engine?.wasPicked(readings: used, text: text) == true) {
            pickedOffTop = true
        }
        if !learn { explicitOnly = false }
        if c.kind != .literal && c.kind != .raw && !text.isEmpty {
            if learn || c.kind == .phrase || sentenceOK { engine?.learn(readings: used, text: text, chosen: learn) }
            // 一個一個字選出來的詞：先記著，整串打完再把整個詞記起來（下次直接出現）
            picks.append((used, text))
        } else {
            picks = []
            explicitOnly = false
        }
        cursor = nil
        composer.removeFirst(c.span)
        if !composer.isComposing {
            let all = picks.flatMap { $0.readings }
            let word = picks.map { $0.text }.joined()
            if picks.count > 1 {
                // 每一段都自己點的：整個詞算自己點選；有幾段是按空白接受第一個的：算自己接受
                engine?.learn(readings: all, text: word, tier: explicitOnly ? .picked : .accepted)
            }
            if explicitOnly && !picks.isEmpty && all.count == word.count {
                joinWithPrevious(readings: all, text: word)
            } else {
                lastWord = nil
            }
            picks = []
            candidates = []
        }
        return text
    }

    /// 符號鍵盤上使用者自己點的字，可以是聲調。
    func insertSymbol(_ s: String) -> String { s }

    /// 使用者送出的句子。和斷詞結果一樣、或不超過詞長上限時，整段記下來；更長就分段記。
    ///
    /// 只記「真正送出的字」：斷詞只用來決定在哪裡切，切出來的字一律從送出的文字裡拿，
    /// 而且那一段要是字典或學過的詞（照這個讀音、不用猜錯鍵）才記。對不上就跳過，不猜。
    /// 以前送出的和斷詞不一樣時會記斷詞的結果：送出「哈哈哈哈」卻記成「恍恍惚惚」
    private func learnCommitted(readings: [String], text: String) {
        guard let engine, readings.count == text.count else { return }
        // 只打聲母送出的：整串剛好是個詞才記，硬湊的句子不拆開記（不然亂按也會學到「去冰」「孔子」）
        if ZhuyinEngine.isInitialsQuery(readings) {
            if readings.count <= ZhuyinEngine.maxPhraseLength, engine.knows(readings: readings, text: text) {
                engine.learn(readings: readings, text: text)
            }
            return
        }
        let spans = engine.segmentSpans(readings)
        let raw = spans.map { $0.text }.joined()
        let same = PhoneticText.commit(raw) == text
        if same && readings.count <= ZhuyinEngine.maxPhraseLength {
            engine.learn(readings: readings, text: text)
            return
        }
        // 切出來的音一定要剛好一個音一個字，才能照位置從送出的文字裡拿
        let chars = Array(text)
        guard spans.reduce(0, { $0 + $1.readings.count }) == chars.count else { return }
        var at = 0
        for part in spans {
            let n = part.readings.count
            defer { at += n }
            guard n > 0, n <= ZhuyinEngine.maxPhraseLength else { continue }
            let piece = String(chars[at..<at + n])
            guard same || engine.knows(readings: part.readings, text: piece) else { continue }
            engine.learn(readings: part.readings, text: piece)
        }
    }

    /// 空白鍵送出整句時，只記住斷詞真的選出來的字，不記住為了避開重複字而替換的結果。
    private func learnableSentence(readings: [String], text: String) -> Bool {
        guard let engine else { return false }
        let raw = engine.bestSegments(readings).map { $0.text }.joined()
        if PhoneticText.commit(raw) == text { return true }
        return engine.fuzzyPhrases(readings[...]).contains { $0.corrections == 0 && $0.text == text }
    }

    /// 上次要送出時，哪個音沒有字（送不出去，整串留著）
    private(set) var missing: String?

    /// 這個候選少了哪個音：查不到字的音在候選裡是空的，直接送出去那個音就不見了
    func soundWithoutCharacter(_ c: Candidate) -> String? {
        guard c.kind == .sentence || c.kind == .literal, c.text.count < c.span, let engine else { return nil }
        return Self.firstGap(engine.segmentSpans(Array(composer.readings.prefix(c.span))))
    }
    private static func isGap(_ text: String) -> Bool { text.isEmpty || PhoneticText.containsPhonetic(text) }
    private static func firstGap(_ spans: [(readings: [String], text: String)]) -> String? {
        spans.first { isGap($0.text) }.map { $0.readings.joined() }
    }

    private func committedSentence() -> String {
        guard !composer.readings.isEmpty else { return "" }
        if let first = candidates.first, first.span == composer.readings.count, !PhoneticText.containsPhonetic(first.text) {
            missing = soundWithoutCharacter(first)
            return first.text
        }
        let spans = engine?.segmentSpans(composer.readings) ?? []
        missing = Self.firstGap(spans)
        return spans.map { $0.text }.joined()
    }

    private func commitOverflow() -> String {
        let count = composer.syllables.count - Self.keepTail
        guard count > 0, let engine else { return "" }   // 字典還沒好：先全部留著
        let readings = Array(composer.readings.prefix(count))
        // 只送到第一個查不到字的音前面，從那個音開始都留著
        let front = engine.segmentSpans(readings).prefix { !Self.isGap($0.text) }
        let sent = front.reduce(0) { $0 + $1.readings.count }, text = front.map { $0.text }.joined()
        guard sent > 0 else { return "" }
        composer.removeFirst(sent)
        picks = []
        lastWord = nil
        return text
    }
}

/// 選字列高度。拖曳和設定滑桿都用同一組上下限。
enum CandidateBarMetrics {
    static let minHeight: Double = 44
    static let maxHeight: Double = 96
    static let defaultHeight: Double = 64

    static func clamp(_ height: Double) -> Double {
        min(maxHeight, max(minHeight, height))
    }

    static func fontSize(barHeight: Double) -> Double {
        24 * (clamp(barHeight) / defaultHeight)
    }
}
