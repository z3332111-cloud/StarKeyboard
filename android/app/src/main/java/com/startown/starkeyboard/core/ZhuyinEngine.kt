package com.startown.starkeyboard.core

import java.io.File

/** guessed：照打的音查不到，是猜按錯鍵才有的 */
data class Candidate(val text: String, val span: Int, val kind: Kind, val guessed: Boolean = false, val typed: String? = null) {
    /** 整句裡有的音查不到字，text 少了那幾個；typed 是補上注音的樣子，顯示在輸入框裡，看得到是哪一個 */
    val gaps get() = typed != null

    /** RAW：使用者要直接送出注音本身（ㄓㄜㄧㄤㄇ） */
    enum class Kind { SENTENCE, PHRASE, LITERAL, RAW }
}

/** span：整句斷詞時，這一段用掉幾個音 */
data class Scored(val text: String, val score: Double, val corrections: Int = 0, val span: Int = 0)

/** 字典：讀音 → 字詞（SQLite 或測試用的記憶體版本） */
interface PhraseSource {
    /** 一個讀音（例如「ㄋㄧˇ-ㄏㄠˇ」）的所有字詞，分數高的在前面 */
    fun lookup(reading: String): List<Scored>

    /** 以某個字開頭的詞（聯想詞用），分數高的在前面 */
    fun startingWith(head: String, limit: Int): List<String>

    /** 每個音節第一個注音接起來是 abbr 的所有字詞（讀音、字詞、分數），例如「ㄋㄏ」→ ㄋㄧˇ-ㄏㄠˇ 你好 */
    fun byAbbreviation(abbr: String, pattern: String? = null): List<Triple<String, String, Double>>

    /** 字典裡所有單字的讀音（沒聲調），例如 ㄋㄧ、ㄏㄠ */
    fun syllables(): List<String>

    /** 前後文。沒有語料時是空的，選字就只看詞頻。 */
    fun contextModel(): ContextModel = ContextModel.EMPTY
}

/**
 * 候選詞接在前面兩個字後面，像不像真的句子：用開放語料算的字串次數（tools/train_lm.py，存在字典的 ngrams 表）。
 * count 是查某個字串出現幾次（查 SQLite），n、v 是語料的總字數和不同的字有幾個。
 * 和 iPhone 版 Core/Sources/KeyboardCore/PhraseIndex.swift 的 contextBonus 同一個算法。
 */
class ContextModel(private val count: (String) -> Int, private val n: Double, private val v: Double) {
    private var cache = HashMap<String, Int>()
    private var old = HashMap<String, Int>()
    private val enabled = n > 0 && v > 0

    private fun c(gram: String): Int = synchronized(this) {
        cache[gram]?.let { return it }
        old[gram]?.let { cache[gram] = it; return it }
        // 滿了只丟比較久沒用的那一半，不要全部重查
        if (cache.size > 6000) { old = cache; cache = HashMap() }
        // 查的時候出錯：這次當作沒有，但不要記成「真的沒有」
        val found = runCatching { count(gram) }.getOrElse { return 0 }
        cache[gram] = found
        found
    }

    private fun unigram(x: String) = (c(x) + 0.5) / (n + 0.5 * v)
    private fun bigram(x: String, b: String) = (c(b + x) + 3 * unigram(x)) / (c(b) + 3.0)
    private fun trigram(x: String, a: String, b: String) =
        if (a.isEmpty()) bigram(x, b) else (c(a + b + x) + 3 * bigram(x, b)) / (c(a + b) + 3.0)

    /** 正的是加分、負的是扣分（以 10 為底的對數機率差） */
    fun bonus(tail: String, phrase: String): Double {
        if (!enabled || tail.isEmpty() || phrase.isEmpty()) return 0.0
        val t = tail.takeLast(2)
        val a = if (t.length == 2) t.substring(0, 1) else ""
        val b = t.takeLast(1)
        val x = phrase.substring(0, 1)
        var s = kotlin.math.log10(trigram(x, a, b)) - kotlin.math.log10(unigram(x))
        if (phrase.length > 1) {
            val y = phrase.substring(1, 2)
            s += kotlin.math.log10(trigram(y, b, x)) - kotlin.math.log10(bigram(y, x))
        }
        return s
    }

    companion object {
        val EMPTY = ContextModel({ 0 }, 0.0, 0.0)
    }
}

class MemoryPhraseSource(private val rows: List<Triple<String, String, Double>>) : PhraseSource {
    private val byReading = rows.groupBy({ it.first }, { Scored(it.second, it.third) })
        .mapValues { (_, v) -> v.sortedByDescending { it.score } }
    private val all = rows.map { Scored(it.second, it.third) }
    private val byAbbr = rows.groupBy { r -> r.first.split('-').joinToString("") { it.take(1) } }

    override fun lookup(reading: String) = byReading[reading] ?: emptyList()

    override fun byAbbreviation(abbr: String, pattern: String?) = byAbbr[abbr] ?: emptyList()

    override fun syllables() = rows.filter { '-' !in it.first }
        .map { r -> r.first.filter { Bopomofo.TONES.indexOf(it) < 0 } }.distinct()

    override fun startingWith(head: String, limit: Int): List<String> =
        all.filter { it.text.length > head.length && it.text.startsWith(head) }
            .groupBy { it.text }.map { (k, v) -> Scored(k, v.maxOf { it.score }) }
            .sortedByDescending { it.score }.take(limit).map { it.text }

}

/** 注音選字：整串用動態規劃找分數最高的斷詞，也會猜打錯的字 */
/** toneless：字典用沒聲調的讀音查（拼音用） */
class ZhuyinEngine(private val source: PhraseSource, val userModel: UserPhraseModel, private val toneless: Boolean = false) {
    /** 容錯：打錯鍵、聲調錯、ㄣㄥ這類模糊音也猜得到 */
    data class FuzzyOptions(
        val keyNeighbors: Boolean = true,   // 打出來的音不存在時，試試旁邊的鍵
        val tones: Boolean = true,          // 聲調打錯或忘了打
        val phonetic: Boolean = false,      // ㄣㄥ、ㄓㄗ、ㄔㄘ、ㄕㄙ 分不清
    )

    var fuzzy = FuzzyOptions()
        set(value) {
            if (value != field) {
                field = value
                fuzzyCache.clear()
                alternativeCache.clear()
                recentRuns.clear()
            }
        }

    private val cache = TwoBatches<List<Scored>>(512)
    private val fuzzyCache = TwoBatches<List<Scored>>(512)
    private val alternativeCache = HashMap<String, List<Pair<String, Double>>>()

    companion object {
        const val MAX_PHRASE = 6
        const val UNKNOWN_PENALTY = -30.0
        /** 前後文的分量：0.6 倍的對數機率差，單一接法最多加減 2.5（用 everyday 測試句調出來的） */
        /** 分數低到這裡的單字是語料裡沒出現過的罕用字（小麥注音最低一級是 -7.9 左右） */
        const val RARE_CHAR_SCORE = -7.75
        const val CONTEXT_WEIGHT = 0.6
        /** 學過的詞（兩個字以上）整句斷詞時每多一個字多加多少 */
        const val LEARNED_PHRASE_BONUS = 2.0
        /**
         * 句尾的語氣詞（太厲害了「吧」、對不起「啦」）：字典和語料多半是新聞和百科，很少有語氣詞，
         * 不補一點的話句尾會變成「了八」「起拉」。只在整串的最後一個字加分
         */
        const val ENDING_PARTICLE_BONUS = 0.5
        private val ENDING_PARTICLES = setOf("吧", "啦", "耶", "喔", "囉", "嗎", "呢", "啊", "嘛")

        fun isEndingParticle(text: String, tail: String, reading: String): Boolean {
            if (text !in ENDING_PARTICLES || tail.isEmpty() || tail.last() in "零一二三四五六七八九十百千萬兩第") return false
            // 把門拉、往外拉、向外拉：前面是這些字時，後面多半是動詞
            if (text == "啦" && tail.any { it in "把往向" }) return false
            // 只打了聲母（ㄅ）：還看不出是不是語氣詞
            return reading.any { c -> Bopomofo.kind(c).let { it != null && it != BopomofoKind.INITIAL && it != BopomofoKind.TONE } }
        }
        const val CONTEXT_CLIP = 2.5
        /** 每個位置留幾種「最後兩個字」的走法 */
        const val BEAM_WIDTH = 6
        const val USER_PHRASE_BASE = -6.0
        /** 學過的單字最多比同音字的第一名高多少（整句斷詞用） */
        const val LEARNED_SINGLE_LEAD = 0.3
        const val TONE_PENALTY = -2.5
        const val PHONETIC_PENALTY = -1.2
        const val NEIGHBOR_PENALTY = -2.5
        const val PREFIX_PENALTY = -1.0      // 只打了開頭（ㄋ 當 ㄋㄧ），比打完整的排後面一點
        const val INITIALS_RARE_SCORE = -6.2

        /** 畫面上顯示的注音（拿掉查字典用的 *） */
        fun display(reading: String) = reading.replace("*", "")

        fun commit(text: String) = text.filter { Bopomofo.kind(it) == null }.toString()

        /**
         * 讀音合不合 pattern：有 * 的音節只要開頭一樣（聲調不限），其他要完全一樣。
         * 合的話回傳要扣的分數，不合回傳 null
         */
        /** 「ㄙ|ㄕ*-ㄇ*」→「ㄙ*-ㄇ*」「ㄕ*-ㄇ*」 */
        fun expandAlternatives(key: String): List<String> {
            var out = listOf("")
            for ((i, part) in key.split('-').withIndex()) {
                val options = if ('|' in part) part.removeSuffix("*").split('|').map { "$it*" } else listOf(part)
                out = out.flatMap { pre -> options.map { if (i == 0) it else "$pre-$it" } }
            }
            return out
        }

        fun matchPenalty(pattern: List<String>, reading: List<String>, ignoreTones: Boolean = false): Double? {
            if (pattern.size != reading.size) return null
            var penalty = 0.0
            for (i in pattern.indices) {
                val want = pattern[i]
                val have = reading[i]
                if (!want.endsWith('*')) {
                    val h = if (ignoreTones) have.filter { Bopomofo.TONES.indexOf(it) < 0 } else have
                    if (want != h) return null
                    continue
                }
                val head = want.dropLast(1)
                val plain = have.filter { Bopomofo.TONES.indexOf(it) < 0 }
                if (!plain.startsWith(head)) return null
                // 拼音（ignoreTones）只打聲母時，剛好只有聲母的音（shi＝ㄕ）不該比其他音（suo）優先：不扣分
                if (plain != head && !ignoreTones) penalty += PREFIX_PENALTY
            }
            return penalty
        }
    }

    /** 查字典：讀音裡有沒打完的音節（*）就用開頭注音查，再一個一個比 */
    private fun lookup(key: String): List<Scored> {
        if ('*' !in key) return source.lookup(key).take(80)
        if ('|' in key) {
            // 拼音簡拼 s 可能是 ㄙ 或 ㄕ（寫成「ㄙ|ㄕ*」）：每種組合都查
            val merged = HashMap<String, Double>()
            for (variant in expandAlternatives(key)) for (p in lookup(variant)) {
                val old = merged[p.text]
                if (old == null || p.score > old) merged[p.text] = p.score
            }
            return merged.entries.map { Scored(it.key, it.value) }.sortedByDescending { it.score }.take(80)
        }
        val pattern = key.split('-')
        val best = HashMap<String, Double>()
        for ((reading, text, score) in source.byAbbreviation(pattern.joinToString("") { it.take(1) }, key)) {
            val penalty = matchPenalty(pattern, reading.split('-'), toneless) ?: continue
            val s = score + penalty
            val old = best[text]
            if (old == null || s > old) best[text] = s
        }
        return best.entries.map { Scored(it.key, it.value) }.sortedByDescending { it.score }.take(80)
    }

    /** 每個音都打了聲調：要照打的音找，只看聲母記下來的詞（選過「是我」）不能跑進 ㄕˊㄨˋ */
    private fun isComplete(readings: List<String>) = readings.all { it.isNotEmpty() && Bopomofo.TONES.indexOf(it.last()) >= 0 }

    /** 拼音、和聲調都打了的注音用。
     *  選過的詞放進這個讀音的候選：照這個讀音選過的就算；用簡拼（只打 h）選過的，
     *  要每個字都真的念這個音（ㄋㄏ 選過「妳好」→ 打 ㄋㄧˇㄏㄠˇ 有；h 選過「會」→ 打 hao 沒有） */
    private fun fits(phrase: String, readings: List<String>, key: String): Boolean {
        if (userModel.hasExact(key, phrase)) return true
        if (phrase.length != readings.size) return false
        return readings.indices.all { i ->
            val one = phrase[i].toString()
            lookup(readings[i]).any { it.text == one } || userModel.hasExact(readings[i], one)
        }
    }

    fun phrases(readings: List<String>): List<Scored> {
        val key = readings.joinToString("-")
        cache[key]?.let { return it }
        val best = LinkedHashMap<String, Double>()
        for (p in lookup(key)) {
            if (p.text !in best && !userModel.isBlocked(p.text)) best[p.text] = p.score
        }
        for (p in userModel.phrases(key)) {
            if (p !in best && !userModel.isBlocked(p) && (!(toneless || isComplete(readings)) || fits(p, readings, key))) best[p] = USER_PHRASE_BASE
        }
        // 學過的單字只在同音字裡勝出：最多比字典最常用的同音字高一點。
        // 不然常選的字（ㄏ 選「會」）每個字都加很多分，一長串就把「哈哈哈」這種詞拆成「會會會」
        val dictionary = lookup(key)
        val topSingle = dictionary.filter { it.text.length == 1 }.maxOfOrNull { it.score }
        val result = best.entries.map {
            var score = it.value + userModel.boost(key, it.key)
            if (it.key.length == 1 && topSingle != null) score = minOf(score, maxOf(it.value, topSingle + LEARNED_SINGLE_LEAD))
            Scored(it.key, score)
        }
            .sortedWith(Comparator<Scored> { a, b -> userModel.compare(key, a.text, key, b.text) }.thenByDescending { it.score })
        // 快取要有上限：打字打久了會越存越多
        cache[key] = result
        return result
    }

    /** 和 phrases 一樣，但也算進打錯的可能（每個詞最多猜錯一個音節，分數扣一點） */
    fun fuzzyPhrases(readings: List<String>): List<Scored> {
        val key = readings.joinToString("-")
        fuzzyCache[key]?.let { return it }
        val best = LinkedHashMap<String, Double>()
        val errors = HashMap<String, Int>()
        fun merge(list: List<Scored>, penalty: Double, corrected: Boolean = false) {
            val e = if (corrected) 1 else 0
            for (p in list) {
                val s = p.score + penalty
                val old = best[p.text]
                val oldE = errors[p.text]
                if (old == null || e < oldE!! || (e == oldE && s > old)) {
                    best[p.text] = s
                    errors[p.text] = e
                }
            }
        }
        merge(phrases(readings), 0.0)
        // 很長的一串不每個音節都猜錯字（太慢）；詞最多 4 個字時才猜
        for (j in readings.indices) {
            if (readings.size > 4) break
            for ((alt, penalty) in alternatives(readings[j])) {
                val variant = readings.toMutableList()
                variant[j] = alt
                merge(phrases(variant), penalty, corrected = true)
            }
        }
        // 照打的音查到的排在猜錯字的前面
        val result = best.entries.map { Scored(it.key, it.value, errors[it.key]!!) }
            .sortedWith(compareBy<Scored> { it.corrections }.thenByDescending { it.score })
        fuzzyCache[key] = result
        return result
    }

    /** 一個音節可能是哪些音打錯了（只留字典裡真的有的） */
    fun alternatives(reading: String): List<Pair<String, Double>> {
        alternativeCache[reading]?.let { return it }
        // 沒打聲調的音節（ㄎㄜ*）聲調本來就不限，只猜「按到旁邊的鍵」；只打一個注音的簡拼範圍已經很大，不猜
        val open = reading.endsWith('*')
        val body = if (open) reading.dropLast(1) else reading
        if (open && body.length < 2) return emptyList()
        val syllable = Syllable.parse(body)
        val out = ArrayList<Pair<String, Double>>()
        val seen = hashSetOf(body)
        fun add(s: Syllable, penalty: Double) {
            val r = s.reading
            if (!s.hasSound || !seen.add(r)) return
            val key = if (open) "$r*" else r
            if (phrases(listOf(key)).isNotEmpty()) out.add(key to penalty)
        }
        if (fuzzy.tones && !open) {
            for (tone in listOf(null, 'ˊ', 'ˇ', 'ˋ', '˙')) {
                if (tone != syllable.tone) add(syllable.copy(tone = tone), TONE_PENALTY)
            }
        }
        if (fuzzy.phonetic) {
            syllable.initial?.let { i -> Bopomofo.similar[i]?.let { add(syllable.copy(initial = it), PHONETIC_PENALTY) } }
            syllable.rhyme?.let { f -> Bopomofo.similar[f]?.let { add(syllable.copy(rhyme = it), PHONETIC_PENALTY) } }
        }
        // 按到旁邊的鍵（上下左右）：打出來的音根本不存在時多半是按錯；存在的話也試，但扣多一點分
        if (fuzzy.keyNeighbors) {
            val penalty = if (phrases(listOf(reading)).isEmpty()) NEIGHBOR_PENALTY else NEIGHBOR_PENALTY - 1.5
            for (c in body) {
                for (n in Bopomofo.neighbors[c] ?: emptyList()) {
                    val s = syllable.copy()
                    when (Bopomofo.kind(c)) {
                        BopomofoKind.INITIAL -> s.initial = null
                        BopomofoKind.MEDIAL -> s.medial = null
                        BopomofoKind.RHYME -> s.rhyme = null
                        BopomofoKind.TONE -> s.tone = null
                        null -> continue
                    }
                    s.put(n)
                    add(s, penalty)
                }
            }
        }
        if (alternativeCache.size >= 256) alternativeCache.clear()
        alternativeCache[reading] = out
        return out
    }

    /** 算長句時每走一步問一次：已經不需要了就停。查好的詞都留在快取，不會白做 */
    var stop: () -> Boolean = { false }

    private class BeamState(val score: Double, val errors: Int, val start: Int, val fromTail: String, val text: String, val partScore: Double)

    private fun better(e: Int, s: Double, old: BeamState?) = old == null || e < old.errors || (e == old.errors && s > old.score)

    /**
     * 整串注音分數最高的斷法。contextual：每個位置照「最後兩個字」留幾條走法，候選詞看接在前文後面像不像真的句子，
     * 後面的字可以回頭改前面的選擇（例如「再看一次」的「再」）。錯字修正少的永遠優先。和 iPhone 版一樣。
     */
    fun bestSegments(readings: List<String>, contextual: Boolean = true): List<Scored> {
        val n = readings.size
        if (n == 0) return emptyList()
        val first = if (contextual) contextTail else ""
        if (contextual) recentRuns.lastOrNull { it.context == first && it.states.size == n + 1 && it.readings == readings }?.let { return trace(it.states, n) }
        val context = if (contextual) source.contextModel() else ContextModel.EMPTY
        val states = ArrayList<Map<String, BeamState>>(n + 1)
        states.add(mapOf(first to BeamState(0.0, 0, 0, "", "", 0.0)))
        // 上次算過、前面一樣的部分直接拿來用。最後一個位置有句尾加分，不能共用
        if (contextual) {
            var same = 0
            var from: Run? = null
            for (run in recentRuns) {
                if (run.context != first) continue
                val limit = minOf(run.states.size - 1, run.readings.size - 1, n - 1)
                var k = 0
                while (k < limit && run.readings[k] == readings[k]) k++
                if (k > same) { same = k; from = run }
            }
            from?.let { states.addAll(it.states.subList(1, same + 1)) }
        }
        try {
            for (i in states.size..n) {
                if (stop()) throw Obsolete()
                states.add(step(readings, i, states, contextual, context))
            }
        } finally {
            // 算到一半被打斷，算好的部分也留著，下一個鍵接著算
            if (contextual && states.size > 1) {
                if (recentRuns.size >= 8) recentRuns.removeAt(0)
                recentRuns.add(Run(first, readings.toList(), states))
            }
        }
        return trace(states, n)
    }

    /** 最近幾次整句斷詞每個位置的走法。學到新詞就清掉 */
    private class Run(val context: String, val readings: List<String>, val states: List<Map<String, BeamState>>)
    private val recentRuns = ArrayList<Run>()

    private fun clearCaches() {
        cache.clear()
        fuzzyCache.clear()
        recentRuns.clear()
    }

    private fun step(readings: List<String>, i: Int, states: List<Map<String, BeamState>>, contextual: Boolean, context: ContextModel): Map<String, BeamState> {
        val next = HashMap<String, BeamState>()
        for (k in 1..minOf(MAX_PHRASE, i)) {
            val start = i - k
            if (states[start].isEmpty()) continue
            val pool = fuzzyPhrases(readings.subList(start, i)).filter { commit(it.text) == it.text && it.text.isNotEmpty() }
            // 照固定順序走：分數一樣時才不會這次「我好開心」、下次「我好可惜」
            val before = states[start].entries.sortedBy { it.key }
            if (pool.isNotEmpty()) {
                // 整句先求猜錯字最少，再比分數：每個音都打對時不會被猜按錯鍵的詞換掉
                val floor = pool[0].corrections
                val options = if (contextual) pool.take(6).filter { it.corrections == floor } else pool.take(1)
                val spanKey = readings.subList(start, i).joinToString("-")
                for ((tail, prev) in before) {
                    for (opt in options) {
                        val extra = when {
                            !contextual -> 0.0
                            // 自己選過的詞：前後文不能把它擠掉（給前後文能給的最高分），兩個字以上再多加一點，
                            // 不然「夏」+「下去」會把學過的「夏夏」拆掉
                            userModel.pickCount(spanKey, opt.text) > 0 -> CONTEXT_WEIGHT * CONTEXT_CLIP + LEARNED_PHRASE_BONUS * (opt.text.length - 1)
                            else -> CONTEXT_WEIGHT * context.bonus(tail, opt.text).coerceIn(-CONTEXT_CLIP, CONTEXT_CLIP) +
                                (if (i == readings.size && k == 1 && start > 0 && isEndingParticle(opt.text, tail, readings[start])) ENDING_PARTICLE_BONUS else 0.0)
                        }
                        val s = prev.score + opt.score + extra
                        val e = prev.errors + opt.corrections
                        val key = if (contextual) (tail + opt.text).takeLast(2) else ""
                        if (better(e, s, next[key])) next[key] = BeamState(s, e, start, tail, opt.text, opt.score + extra)
                    }
                }
            } else if (k == 1) {
                for ((tail, prev) in before) {
                    val s = prev.score + UNKNOWN_PENALTY
                    val e = prev.errors + 1
                    if (better(e, s, next[tail])) next[tail] = BeamState(s, e, start, tail, "", UNKNOWN_PENALTY)
                }
            }
        }
        return if (next.size > BEAM_WIDTH) next.entries.sortedWith(ranking).take(BEAM_WIDTH).associate { it.key to it.value } else next
    }

    /** 誰比較好：錯得少、分數高；都一樣時用最後兩個字決定（每次都一樣） */
    private val ranking = compareBy<Map.Entry<String, BeamState>>({ it.value.errors }, { -it.value.score }, { it.key })

    private fun trace(states: List<Map<String, BeamState>>, n: Int): List<Scored> {
        var key = states[n].entries.minWithOrNull(ranking)?.key ?: return emptyList()
        val segments = ArrayList<Scored>()
        var i = n
        while (i > 0) {
            val st = states[i][key] ?: break
            segments.add(Scored(st.text, st.partScore, span = i - st.start))
            if (st.start >= i) break
            i = st.start
            key = st.fromTail
        }
        return segments.reversed()
    }

    /** 候選字：和打進去一樣長的詞在最前面。學過的優先，然後詞頻。更長的詞不能排在前面。 */
    /** 游標前面已經打好的最後兩個漢字：整句選字從這裡接下去 */
    @Volatile var contextTail = ""

    /** 設定游標前面的文字（只留最後連在一起的兩個漢字；最後是標點、空白就是新的一句） */
    fun setContext(before: String) {
        val out = StringBuilder()
        var i = before.length
        while (i > 0 && out.length < 2) {
            val cp = before.codePointBefore(i)
            if (!(cp in 0x3400..0x9FFF || cp in 0x20000..0x2FFFF)) break
            out.insert(0, String(Character.toChars(cp)))
            i -= Character.charCount(cp)
        }
        contextTail = out.toString()
    }

    fun candidates(readings: List<String>): List<Candidate> {
        if (readings.isEmpty()) return emptyList()
        val n = readings.size
        val initials = isInitialsQuery(readings)
        class Item(val text: String, val span: Int, val score: Double, val typed: Boolean)
        val exact = ArrayList<Item>()
        val shorter = ArrayList<Item>()
        val seen = HashSet<String>()
        for (k in 1..minOf(MAX_PHRASE, n)) {
            val typedHere = phrases(readings.subList(0, k)).map { it.text }.toHashSet()
            for (p in fuzzyPhrases(readings.subList(0, k))) {
                if (p.text.isEmpty() || commit(p.text) != p.text || !seen.add(p.text)) continue
                val item = Item(p.text, k, p.score, p.text in typedHere)
                if (k == n) exact.add(item) else shorter.add(item)
            }
        }
        val order = Comparator<Item> { a, b ->
            val fitA = if (a.text.length == a.span) 1 else 0
            val fitB = if (b.text.length == b.span) 1 else 0
            if (fitA != fitB) return@Comparator fitB - fitA
            val spanKeyA = readings.take(a.span).joinToString("-")
            val spanKeyB = readings.take(b.span).joinToString("-")
            val learned = userModel.compare(spanKeyA, a.text, spanKeyB, b.text)
            if (learned != 0) return@Comparator learned
            if (initials) {
                val rareA = userModel.pickCount(spanKeyA, a.text) == 0 && a.score < INITIALS_RARE_SCORE
                val rareB = userModel.pickCount(spanKeyB, b.text) == 0 && b.score < INITIALS_RARE_SCORE
                if (rareA != rareB) return@Comparator if (rareA) 1 else -1
            }
            b.score.compareTo(a.score)
        }
        exact.sortWith(order)
        shorter.sortWith(order)
        // 照打的音查到的詞排在「猜按錯鍵」的詞前面
        val typed = phrases(readings).map { it.text }.toHashSet()
        exact.sortBy { if (it.text in typed) 0 else 1 }
        val allTyped = readings.all { phrases(listOf(it.removeSuffix("~"))).isNotEmpty() }
        val out = ArrayList<Candidate>()
        val listed = HashSet<String>()
        if (n > 1) {
            // 每個打出來的音都查得到字：照打的音湊句子，不用猜按錯鍵的詞（ㄨㄛˇㄐㄧㄤˋ 是「我降」不是「以降」）
            val cover = exact.firstOrNull { it.text.length == n && it.text in typed }
                ?: if (allTyped) null else exact.firstOrNull { it.text.length == n }
            val learnedCover = exact.firstOrNull { it.text.length == n && it.typed && userModel.pickCount(readings.joinToString("-"), it.text) > 0 }
            val repeated = if (learnedCover == null) repeatedChar(readings) else null
            // 整串都是同一個音（ㄏㄏㄏㄏ）：哈哈哈哈，不是剛好同聲母的成語（恍恍惚惚）
            val sentence = repeated?.toString()?.repeat(n) ?: cover?.text ?: composedSentence(readings)
            if (sentence.isNotEmpty() && commit(sentence) == sentence) {
                val parts = if (repeated == null && cover == null) bestSegments(readings) else emptyList()
                var at = 0
                val typedText = if (parts.none { it.text.isEmpty() }) null
                    else parts.joinToString("") { p -> val from = at; at += p.span; p.text.ifEmpty { readings.subList(from, at).joinToString("") { display(it) } } }
                out.add(Candidate(sentence, n, Candidate.Kind.SENTENCE, typed = typedText))
                listed.add(sentence)
            }
        }
        // 第二個開始先放自己選過的字詞（單字、雙字詞），完整符合的詞（成語）還是第一個
        fun picked(it: Item) = it.typed && userModel.pickCount(readings.take(it.span).joinToString("-"), it.text) > 0
        if (n > 1 && out.isEmpty()) exact.firstOrNull { it.typed && it.text.length == n }?.let { out.add(Candidate(it.text, it.span, Candidate.Kind.PHRASE)); listed.add(it.text) }
        if (n > 1) for (item in exact.filter(::picked) + shorter.filter(::picked)) if (listed.add(item.text)) out.add(Candidate(item.text, item.span, Candidate.Kind.PHRASE))
        // 音都打得對時，照打的音查到的詞和單字都排在猜錯字的詞前面
        val ordered = if (allTyped)
            exact.filter { it.typed } + shorter.filter { it.typed } + exact.filter { !it.typed } + shorter.filter { !it.typed }
        else exact + shorter
        for (item in ordered) if (listed.add(item.text)) out.add(Candidate(item.text, item.span, Candidate.Kind.PHRASE, guessed = !item.typed))
        if (out.none { it.span == 1 && it.kind == Candidate.Kind.PHRASE }) {
            val literal = commit(display(readings[0]))
            if (literal.isNotEmpty()) out.add(Candidate(literal, 1, Candidate.Kind.LITERAL))
        }
        // 語料裡幾乎沒出現過的罕用字（㝵、䙷 這種，分數在最低那一級）：沒選過的話放到最後面，不要擠在常用字前面
        val rare = (exact + shorter).filter {
            it.text.length == 1 && it.score <= RARE_CHAR_SCORE && userModel.pickCount(readings.take(it.span).joinToString("-"), it.text) == 0
        }.map { it.text }.toSet()
        if (out.size > 2 && rare.isNotEmpty()) {
            val head = out[0]
            val rest = out.drop(1)
            out.clear()
            out.add(head)
            out.addAll(rest.filter { it.text !in rare })
            out.addAll(rest.filter { it.text in rare })
        }
        return out.filter {
            it.text.isNotEmpty() && commit(it.text) == it.text &&
                (it.kind == Candidate.Kind.LITERAL || it.kind == Candidate.Kind.RAW || !userModel.isBlocked(it.text))
        }
    }

    /** 多字詞後面又接了同一個字時，改成下一個同音字，避免「就是是」這種句子。 */
    /** 同一個音連打（三次以上）時要重複的字：字典裡有這個音的疊字（哈哈、安安）才算 */
    private fun repeatedChar(readings: List<String>): Char? {
        if (readings.size < 3) return null
        val key = readings[0].removeSuffix("~")
        if (readings.any { it.removeSuffix("~") != key }) return null
        val twin = fuzzyPhrases(readings.subList(0, 2)).firstOrNull { it.corrections == 0 && it.text.length == 2 && it.text[0] == it.text[1] }
        return twin?.text?.get(0)
    }

    /** 整句裡從頭開始查得到字的那一段：文字、用掉幾個音。count 是 0 的話，unknown 是最前面連續幾個音沒有字 */
    class Front(val text: String, val count: Int, val unknown: Int)

    fun front(readings: List<String>): Front {
        val parts = bestSegments(readings)
        check(parts.sumOf { it.span } == readings.size) { "斷詞結果不完整" }
        val known = parts.takeWhile { it.text.isNotEmpty() }
        val count = known.sumOf { it.span }
        if (count == 0) return Front("", 0, parts.takeWhile { it.text.isEmpty() }.sumOf { it.span })
        // 前半段自己再湊一次（連打的字、學過的詞）；萬一湊出來又少了，就用整句裡的那幾段
        val some = if (count == readings.size) readings else readings.take(count)
        val text = if (bestSegments(some).any { it.text.isEmpty() }) known.joinToString("") { it.text } else composedSentence(some)
        return Front(text, count, 0)
    }

    private fun composedSentence(readings: List<String>): String {
        val parts = bestSegments(readings)
        var joined = parts.joinToString("") { it.text }
        if (joined.length != readings.size) return joined
        val chars = joined.toCharArray()
        // 同一個音連打三次以上（ㄏㄏㄏㄏ、ㄢㄢㄢ）整段用同一個字：哈哈哈哈，不要斷成「哈哈哈會」
        var run = 0
        while (run < readings.size) {
            var end = run + 1
            while (end < readings.size && readings[end].removeSuffix("~") == readings[run].removeSuffix("~")) end++
            repeatedChar(readings.subList(run, end))?.let { c -> for (k in run until end) chars[k] = c }
            run = end
        }
        joined = String(chars)
        val singleton = HashSet<Int>()
        var cursor = 0
        for (part in parts) {
            if (part.text.length == 1) singleton.add(cursor)
            cursor += part.text.length
        }
        val n = readings.size
        for (k in minOf(MAX_PHRASE, n - 1) downTo 2) {
            val word = fuzzyPhrases(readings.subList(0, k)).firstOrNull { it.corrections == 0 && it.text.length == k } ?: continue
            if (word.text.length != k || !joined.startsWith(word.text)) continue
            if (chars[k] != word.text.last() || k !in singleton) continue
            // 同一個音連打三次以上（晚安安安安、哈哈哈）是故意重複，不換字
            if (k + 1 < n && readings[k + 1].removeSuffix("~") == readings[k].removeSuffix("~")) continue
            val banned = word.text.last().toString()
            val alt = phrases(listOf(readings[k])).firstOrNull { it.text.length == 1 && it.text != banned } ?: continue
            chars[k] = alt.text[0]
            return String(chars)
        }
        return joined
    }

    fun isInitialsQuery(readings: List<String>): Boolean =
        readings.isNotEmpty() && readings.all { reading ->
            reading.substringBefore('|').count { it != '*' && it != '~' && Bopomofo.TONES.indexOf(it) < 0 } <= 1
        }

    /** 所有音節的開頭（給組字用，判斷注音能不能接在一起） */
    fun syllablePrefixes(): Set<String> = Bopomofo.prefixes(source.syllables())

    /** 聯想詞：打完一個字後，接在它後面的字詞。自己打過的最前面；字典裡很長的專有名詞（淡水河、淡江大學）往後 */
    fun associations(after: String, limit: Int = 30): List<String> {
        if (after.isEmpty()) return emptyList()
        val head = after.substring(after.offsetByCodePoints(after.length, -1))
        val learned = userModel.learnedStartingWith(head).map { it.substring(head.length) }
        // 地名（淡水、淡水河、淡江大學）不推薦；自己打過的照樣推薦
        val dictionary = source.startingWith(head, limit * 2).filter { !PlaceNames.isPlace(it) }.map { it.substring(head.length) }
            .withIndex().sortedBy { it.index + maxOf(0, it.value.length - 1) * 4 }.map { it.value }
        return (learned + dictionary).filter { it.isNotEmpty() && !userModel.isBlocked(head + it) }.distinct().take(limit)
    }

    fun learn(readings: List<String>, text: String, tier: LearnTier = LearnTier.PICKED) {
        if (readings.isEmpty() || readings.size > MAX_PHRASE) return
        userModel.record(readings.joinToString("-"), text, tier)
        clearCaches()
        alternativeCache.clear()
    }

    /** 空白鍵送出整句時，只記住斷詞真的選出來的字。 */
    fun learnableSentence(readings: List<String>, text: String): Boolean {
        val raw = commit(bestSegments(readings).joinToString("") { it.text })
        if (raw == text) return true
        return fuzzyPhrases(readings).any { it.text == text && it.text.length == readings.size }
    }

    /** 照這個讀音（不用猜錯鍵）查得到、或學過這個詞 */
    private fun knows(readings: List<String>, text: String) =
        userModel.pickCount(readings.joinToString("-"), text) > 0 || fuzzyPhrases(readings).any { it.corrections == 0 && commit(it.text) == text }

    /**
     * 送出整句。短句整段記；比較長就分段記。只記「真正送出的字」：斷詞只用來決定在哪裡切，
     * 切出來的字一律從送出的文字裡拿，而且那一段要是字典或學過的詞才記。對不上就跳過，不猜。
     */
    fun learnCommitted(readings: List<String>, text: String) {
        if (readings.size != text.length || text.isEmpty()) return
        // 只打聲母送出的：整串剛好是個詞才記，硬湊的句子不拆開記（不然亂按也會學到「去冰」「孔子」）
        if (isInitialsQuery(readings)) {
            if (readings.size <= MAX_PHRASE && knows(readings, text)) learn(readings, text, LearnTier.AUTO)
            return
        }
        val parts = bestSegments(readings)
        val same = commit(parts.joinToString("") { it.text }) == text
        if (same && readings.size <= MAX_PHRASE) {
            learn(readings, text, LearnTier.AUTO)
            return
        }
        // 有查不到的音（空的一段）就對不準位置，不記
        if (parts.any { it.text.isEmpty() } || parts.sumOf { it.text.length } != text.length) return
        var at = 0
        for (part in parts) {
            val end = at + part.text.length
            val piece = text.substring(at, end)
            val used = readings.subList(at, end)
            if (used.size <= MAX_PHRASE && (same || knows(used, piece))) learn(used, piece, LearnTier.AUTO)
            at = end
        }
    }

    /** 使用者不要的詞：不再出現在候選、句子和聯想裡，也忘掉選過的紀錄 */
    fun block(phrase: String) {
        userModel.block(phrase)
        clearCaches()
        alternativeCache.clear()
    }

    fun unblock(phrase: String) {
        userModel.unblock(phrase)
        clearCaches()
        alternativeCache.clear()
    }

    /** 清除學習紀錄。清不掉就回傳原因，什麼都不變 */
    fun resetLearning(): String? {
        userModel.reset()?.let { return it }
        clearCaches()
        alternativeCache.clear()
        return null
    }
}

/** 怎麼學到的。排名先看這個，再看次數：自動記 10 次的詞，不會蓋過自己點選 2 次的詞 */
enum class LearnTier {
    /** 沒選字、整句送出時鍵盤自動斷詞記下的 */
    AUTO,
    /** 前面自己點選了幾段、剩下的按送出（整個詞） */
    ACCEPTED,
    /** 自己在候選列點選的 */
    PICKED,
}

/**
 * 查過的暫存：新的一批放滿就變成舊的，更舊的才丟；舊的被用到會搬回新的。
 * 不能滿了就整個清空：很長的句子還沒送出時，那一下要把整句重查一遍
 */
private class TwoBatches<V>(private val limit: Int) {
    private var new = HashMap<String, V>()
    private var old = HashMap<String, V>()
    operator fun get(key: String): V? = new[key] ?: old.remove(key)?.also { set(key, it) }
    operator fun set(key: String, value: V) {
        if (new.size >= limit && key !in new) { old = new; new = HashMap() }
        new[key] = value
    }
    inline fun getOrPut(key: String, make: () -> V): V = get(key) ?: make().also { set(key, it) }
    fun clear() { new.clear(); old.clear() }
}

/**
 * 記住使用者選過的字詞。每行：讀音 TAB 字詞 TAB 次數 TAB 最近一次 TAB 怎麼學到的（0～2，舊檔沒有這欄）。
 * 最後一行是 #end，看得到就表示整份都寫完了。舊版看得懂新檔（多的會略過）。
 * 存檔在背景做，連續記好幾個詞只存最後的樣子。
 */
class UserPhraseModel(private val file: File?) {
    private val counts = HashMap<String, HashMap<String, Int>>()
    private val recency = HashMap<String, HashMap<String, Int>>()
    private val tiers = HashMap<String, LearnTier>()
    private val matchingCache = TwoBatches<Map<String, Int>>(512)
    private val recencyCache = TwoBatches<Map<String, Int>>(512)
    private val tierCache = HashMap<String, Map<String, LearnTier>>()
    private var clock = 0
    private val blocked = HashSet<String>()
    private val blockedFile = file?.let { File(it.parentFile, it.nameWithoutExtension + "-blocked.txt") }
    /** 檔案在、但這次讀不到：不能寫，不然會用空的蓋掉整個詞庫 */
    private var unreadable = false
    private var blockedUnreadable = false
    /** 已經排了一次存檔、還沒寫：再有改變不用再排，寫的時候拿最新的 */
    private val waiting = java.util.concurrent.atomic.AtomicBoolean(false)

    /** 最後一次存檔失敗的原因（沒失敗是 null）。存不進去就不會有記憶，要讓使用者看得到 */
    @Volatile var saveProblem: String? = null
        private set

    /** 讀音照「每個音的開頭」分組：查的時候只比同一組，詞多了也不會變慢 */
    private val buckets = HashMap<String, HashSet<String>>()
    private val parts = HashMap<String, List<String>>()
    private fun bucket(p: List<String>) = buildString { p.forEach { s -> s.firstOrNull()?.let { append(it) } } }
    private fun index(reading: String) {
        if (reading.isEmpty() || reading in parts) return
        val p = reading.split('-')
        parts[reading] = p
        buckets.getOrPut(bucket(p)) { HashSet() }.add(reading)
    }
    private fun unindex(reading: String) {
        val p = parts.remove(reading) ?: return
        val key = bucket(p)
        buckets[key]?.let { it.remove(reading); if (it.isEmpty()) buckets.remove(key) }
    }

    private val path = file?.let { runCatching { it.canonicalPath }.getOrDefault(it.absolutePath) }
    /** 鍵盤重開後，舊的那份還有排著的學習：交給新的那份記，不然會不見。新的那份在自己的執行緒拿 */
    private val inbox = java.util.concurrent.ConcurrentLinkedQueue<UserPhraseModel.() -> Unit>()
    /** 這個檔案已經換別人管了：交給它，回傳 true */
    private fun handedOver(what: UserPhraseModel.() -> Unit): Boolean {
        synchronized(owners) {
            val owner = owners[path ?: return false]?.get()
            if (owner == null || owner === this) return false
            owner.inbox.add(what)
            return true
        }
    }
    /** 已經記了、還沒寫進檔案的：存不進去時鍵盤重開，整串交給新的那份 */
    private val unsaved = ArrayList<UserPhraseModel.() -> Unit>()
    private fun note(what: UserPhraseModel.() -> Unit) { if (path != null) synchronized(unsaved) { unsaved.add(what); if (unsaved.size > 5000) unsaved.removeAt(0) } }
    private fun takeUnsaved() = synchronized(unsaved) { ArrayList(unsaved).also { unsaved.clear() } }
    private var taking = false
    private fun takeInbox() {
        if (taking) return   // 記的時候又會進來這裡：一個做完再做下一個，不要一層疊一層
        taking = true
        try { while (true) (inbox.poll() ?: break)(this) } finally { taking = false }
    }

    init {
        // 上一個鍵盤畫面可能還有沒寫完的：先讓它寫完，之後這個檔案只有這一份可以寫
        file?.let { f ->
            runCatching { saver.submit {
                val old = synchronized(owners) { owners[path!!]?.get() }
                old?.writeWaiting(again = true)
                synchronized(owners) {
                    // 舊的沒存成的、別人交給它還沒記的，都接過來（它的內容只有它自己的執行緒能動）
                    old?.let { inbox.addAll(it.takeUnsaved()); while (true) inbox.add(it.inbox.poll() ?: break) }
                    owners[path!!] = java.lang.ref.WeakReference(this)
                }
                SafeFile.cleanUp(f)
            }.get() }
        }
        readBlocked()
        file?.let { load(it) }
        for (reading in counts.keys) index(reading)
    }

    /** good：整份都完整。rows：看得懂的那幾行 */
    private class Parsed(val rows: List<Array<String>>, val good: Boolean, val finished: Boolean)

    /**
     * 新格式（五欄）最後一行一定是「#end TAB 行數」，前面每一行都要看得懂，才算完整。
     * 舊格式（四欄）沒有結尾，只要每一行都看得懂就算。
     */
    private fun parse(text: String): Parsed {
        val rows = ArrayList<Array<String>>()
        var bad = 0; var new = false; var end: Int? = null; var ended = false
        text.lineSequence().forEach { line ->
            if (line.isEmpty()) return@forEach
            if (ended) bad++   // 結尾後面還有東西
            if (line.startsWith(END)) { ended = true; end = if (line == END) rows.size else line.substringAfter('\t', "").toIntOrNull(); return@forEach }
            val parts = line.split('\t')
            if (parts.size == 5) new = true
            if (parts.size in 3..5 && parts[1].isNotEmpty() && (parts[2].toIntOrNull() ?: 0) > 0 && (parts.getOrNull(3)?.toIntOrNull() ?: 0) < Int.MAX_VALUE / 2) rows.add(parts.toTypedArray()) else bad++
        }
        val finished = ended && end == rows.size
        return Parsed(rows, bad == 0 && (finished || (!ended && !new)), finished)
    }

    private fun readBlocked() {
        blockedUnreadable = false
        try { blockedFile?.let { SafeFile.read(it) }?.lineSequence()?.forEach { if (it.isNotBlank()) blocked.add(it.trim()) } }
        catch (_: java.io.IOException) { blockedUnreadable = true }
    }

    /** 暫時讀不到：先不准寫，過一下再試 */
    private fun cannotRead() { unreadable = true; triedAt = System.nanoTime(); saveProblem = "選字記憶暫時讀不到，先不存，等一下會再試" }
    private var triedAt = 0L

    /** 之前讀不到：隔一陣子再讀一次，讀到就和這段時間新記的合在一起，再存 */
    private fun retryRead() {
        if (!unreadable && !blockedUnreadable || System.nanoTime() - triedAt < retryAfterMs * 1_000_000) return
        triedAt = System.nanoTime()
        if (blockedUnreadable) { readBlocked(); if (!blockedUnreadable) saveBlocked() }
        val f = file ?: return
        if (!unreadable) return
        unreadable = false
        val mine = synchronized(this) { parse(serialized()).rows.also { forgetAll() } }
        load(f)
        merge(mine)
        for (phrase in blocked) for (reading in counts.keys.toList()) if (counts[reading]?.containsKey(phrase) == true) remove(reading, phrase)
        for (reading in counts.keys) index(reading)
        clearCaches()
        if (!unreadable) { saveProblem = null; save() }
    }

    /** 加上這幾筆：次數相加，這幾筆比較新 */
    private fun merge(rows: List<Array<String>>) {
        val start = clock
        for (parts in rows) {
            val (reading, phrase) = parts
            val m = counts.getOrPut(reading) { HashMap() }
            m[phrase] = (m[phrase] ?: 0) + parts[2].toInt()
            val seen = parts[3].toInt()
            if (seen > 0) { recency.getOrPut(reading) { HashMap() }[phrase] = start + seen; clock = maxOf(clock, start + seen) }
            raise(reading, phrase, LearnTier.values()[parts[4].toInt()])
        }
    }

    private fun load(f: File) {
        // 檔案在、但打不開，和檔案不存在是兩回事
        val text = try { SafeFile.read(f) } catch (_: java.io.IOException) { cannotRead(); return }
        val main = text?.let { parse(it) }
        // 主檔不能用、備份又是「在但是讀不到」：不能當成沒有備份，從空的開始
        val backup = try { SafeFile.read(SafeFile.backup(f)) } catch (_: java.io.IOException) {
            // 空的主檔（以前的事故留下的）也不算能用
            if (main == null || !main.good || main.rows.isEmpty() && !main.finished) { cannotRead(); return }
            null
        }
        val saved = backup?.let { parse(it) }?.takeIf { it.good && it.rows.isNotEmpty() }
        // 空的又沒有結尾：以前的版本寫到一半被關掉。有結尾的空檔是使用者自己清除的
        if (main != null && main.good && (main.rows.isNotEmpty() || main.finished)) {
            apply(main)
            // 舊格式看不出來是不是只剩一半：備份的詞多很多的話，兩份都留著
            if (saved != null && !main.finished && saved.rows.size > main.rows.size * 2) SafeFile.setAside(SafeFile.backup(f))
            if (main.rows.isNotEmpty()) SafeFile.keepBackup(f) else SafeFile.forgetCopies(f)   // 空的是使用者清掉的：上次沒刪乾淨的備份再刪一次
            return
        }
        if (main == null && saved == null) return
        // 主檔壞了或不見了：壞的先留著，用備份，再加上主檔裡還看得懂的（那是比較新的）
        if (main != null && text.isNotEmpty() && !SafeFile.setAside(f)) { unreadable = true; saveProblem = "選字記憶的檔案壞了，而且移不開" }
        saved?.let { apply(it) }
        main?.let { apply(it) }
        if (counts.isNotEmpty()) save()
    }

    private fun apply(p: Parsed) {
        for (parts in p.rows) {
            val (reading, phrase) = parts
            if (phrase in blocked) continue   // 備份可能比「移除這個詞」還舊
            counts.getOrPut(reading) { HashMap() }[phrase] = parts[2].toInt()
            val whenSeen = parts.getOrNull(3)?.toIntOrNull() ?: 0
            if (whenSeen > 0) recency.getOrPut(reading) { HashMap() }[phrase] = whenSeen
            if (whenSeen > clock) clock = whenSeen
            val tier = parts.getOrNull(4)?.toIntOrNull()?.let { LearnTier.values().getOrNull(it) }
            if (tier != null && tier != LearnTier.AUTO) tiers[tierKey(reading, phrase)] = tier
        }
    }

    private fun tierKey(reading: String, phrase: String) = reading + "\t" + phrase

    /**
     * 同樣的打法選過：每次加 0.8（log10，大約變成 6 倍常用），最多算 5 次；
     * 不管用什麼打法，這個字詞選過就再加一點（每次 0.4，最多 5 次）。只記字的那一欄 key 是空字串。
     * 自己點選過的再加 0.8、自己按送出接受的加 0.4。
     */
    fun boost(reading: String, phrase: String): Double {
        val same = minOf(matchingCounts(reading)[phrase] ?: 0, 5) * 0.8
        val any = minOf(counts[""]?.get(phrase) ?: 0, 5) * 0.4
        val tier = if (same == 0.0) 0.0 else when (tier(reading, phrase)) { LearnTier.PICKED -> 0.8; LearnTier.ACCEPTED -> 0.4; LearnTier.AUTO -> 0.0 }
        return same + any + tier
    }

    fun pickCount(reading: String, phrase: String) = matchingCounts(reading)[phrase] ?: 0

    fun tier(reading: String, phrase: String): LearnTier = tierCache.getOrPut(reading) {
        matched(reading).mapValues { it.value.tier }
    }[phrase] ?: LearnTier.AUTO

    /** 排序用：先比學到的方式，再比次數、最近一次。a 在前面是負的，0 是兩個一樣 */
    fun compare(readingA: String, a: String, readingB: String, b: String): Int {
        val countA = pickCount(readingA, a)
        val countB = pickCount(readingB, b)
        // 只有學過的詞才比方式
        if (countA > 0 && countB > 0) {
            val byTier = tier(readingB, b).compareTo(tier(readingA, a))
            if (byTier != 0) return byTier
        }
        if (countA != countB) return countB.compareTo(countA)
        return recency(readingB, b).compareTo(recency(readingA, a))
    }

    /** 選過、以 head 開頭的較長字詞（選越多次越前面），給聯想用 */
    fun learnedStartingWith(head: String): List<String> =
        (counts[""] ?: emptyMap<String, Int>()).filter { it.key.length > head.length && it.key.startsWith(head) }
            .entries.sortedByDescending { it.value }.map { it.key }

    /** 剛好照這個讀音選過（不是用比對找到的） */
    fun hasExact(reading: String, phrase: String) = counts[reading]?.containsKey(phrase) == true

    fun recency(reading: String, phrase: String) = matchingRecency(reading)[phrase] ?: 0

    fun phrases(reading: String): List<String> =
        if (reading.isEmpty()) emptyList() else matchingCounts(reading).keys.sorted()

    private fun matchingCounts(reading: String): Map<String, Int> {
        if (inbox.isNotEmpty()) takeInbox()
        return matchingCache.getOrPut(reading) { matched(reading).mapValues { it.value.count } }
    }

    private fun matchingRecency(reading: String): Map<String, Int> {
        return recencyCache.getOrPut(reading) { matched(reading).mapValues { it.value.recency } }
    }

    private class Seen(val count: Int, val recency: Int, val tier: LearnTier)

    private fun matched(reading: String): Map<String, Seen> {
        val query = reading.split('-')
        val result = HashMap<String, Seen>()
        // 「ㄙ|ㄕ*」兩種開頭都算
        val keys = if ('|' in reading) ZhuyinEngine.expandAlternatives(reading).map { bucket(it.split('-')) }.distinct() else listOf(bucket(query))
        for (saved in keys.flatMap { buckets[it] ?: emptySet<String>() }) {
            val have = parts[saved] ?: continue
            if (have.size != query.size) continue
            val fits = saved == reading || query.indices.all { i ->
                query[i] == have[i] || ZhuyinEngine.matchPenalty(listOf(query[i]), listOf(have[i])) != null ||
                    ZhuyinEngine.matchPenalty(listOf(have[i]), listOf(query[i])) != null
            }
            if (!fits) continue
            val times = recency[saved]
            for ((phrase, count) in counts[saved] ?: continue) {
                val seen = Seen(count, times?.get(phrase) ?: 0, tiers[tierKey(saved, phrase)] ?: LearnTier.AUTO)
                val old = result[phrase]
                result[phrase] = if (old == null) seen else
                    Seen(maxOf(old.count, seen.count), maxOf(old.recency, seen.recency), maxOf(old.tier, seen.tier))
            }
        }
        return result
    }

    private fun clearCaches() {
        matchingCache.clear()
        recencyCache.clear()
        tierCache.clear()
    }

    private fun abbreviation(reading: String): String? {
        val parts = reading.split('-')
        if (parts.isEmpty()) return null
        val abbr = parts.joinToString("-") { part ->
            val body = part.filter { it != '*' && it != '~' && Bopomofo.TONES.indexOf(it) < 0 }
            if (body.isEmpty()) part else body.first() + "*"
        }
        return if (abbr == reading) null else abbr
    }

    /** 學到的方式只會往上升（自己點選過，之後自動記到也還是「點選過」） */
    private fun raise(reading: String, phrase: String, tier: LearnTier) {
        if (tier == LearnTier.AUTO) return
        val key = tierKey(reading, phrase)
        if (tier > (tiers[key] ?: LearnTier.AUTO)) tiers[key] = tier
    }

    @Synchronized fun record(reading: String, phrase: String, tier: LearnTier = LearnTier.PICKED) {
        // 分隔、換行會讓檔案對不起來
        if (reading.isEmpty() || phrase.isEmpty() || phrase.any { it == '\t' || it == '\n' || it == '\r' }) return
        if (handedOver { record(reading, phrase, tier) }) return
        takeInbox()
        retryRead()
        clearCaches()
        clock += 1
        index(reading)
        val count = (counts.getOrPut(reading) { HashMap() }[phrase] ?: 0) + 1
        counts.getOrPut(reading) { HashMap() }[phrase] = count
        recency.getOrPut(reading) { HashMap() }[phrase] = clock
        counts.getOrPut("") { HashMap() }[phrase] = (counts[""]?.get(phrase) ?: 0) + 1
        raise(reading, phrase, tier)
        note { record(reading, phrase, tier) }
        abbreviation(reading)?.let { abbr ->
            index(abbr)
            val previous = counts.getOrPut(abbr) { HashMap() }[phrase] ?: 0
            counts.getOrPut(abbr) { HashMap() }[phrase] = maxOf(previous, count)
            recency.getOrPut(abbr) { HashMap() }[phrase] = clock
            raise(abbr, phrase, tier)
        }
        trim()
        save()
    }

    private class Entry(val reading: String, val phrase: String, val count: Int, val seen: Int, val tier: LearnTier)

    /** 簡拼（ㄋ*-ㄏ*）是從完整讀音另外記的，和使用者真的學到的詞分開算，不佔名額 */
    private fun isShort(reading: String) = reading.split('-').all { it.endsWith('*') && it.length <= 2 }

    private var sinceTrim = 0
    /** 超過上限：先丟自動記下的，再丟選得少、又比較久沒選的。一次清到 95%，不用每記一個就整理 */
    private fun trim() {
        // 每次最多多兩筆，不用每次都數
        if (++sinceTrim < 50) return
        sinceTrim = 0
        val a = trim(short = false)
        val b = trim(short = true)
        if (!a && !b) return
        // 每個讀音都不記得的詞，「任何讀音」那一格也一起拿掉，不然檔案會一直長
        val live = HashSet<String>()
        for ((reading, phrases) in counts) if (reading.isNotEmpty()) live.addAll(phrases.keys)
        counts[""]?.keys?.retainAll(live)
    }

    private fun trim(short: Boolean): Boolean {
        if (counts.entries.sumOf { if (it.key.isEmpty() || isShort(it.key) != short) 0 else it.value.size } <= ENTRY_CAP) return false
        val entries = ArrayList<Entry>()
        for ((reading, phrases) in counts) {
            if (reading.isEmpty() || isShort(reading) != short) continue
            for ((phrase, count) in phrases) {
                entries.add(Entry(reading, phrase, count, recency[reading]?.get(phrase) ?: 0, tiers[tierKey(reading, phrase)] ?: LearnTier.AUTO))
            }
        }
        entries.sortWith(compareBy<Entry> { it.tier }.thenBy { it.count }.thenBy { it.seen })
        for (item in entries.take(entries.size - ENTRY_CAP * 95 / 100)) remove(item.reading, item.phrase)
        return true
    }

    private fun remove(reading: String, phrase: String) {
        tiers.remove(tierKey(reading, phrase))
        recency[reading]?.remove(phrase)
        counts[reading]?.remove(phrase)
        if (counts[reading].isNullOrEmpty()) {
            counts.remove(reading)
            recency.remove(reading)
            unindex(reading)
        }
    }

    fun isBlocked(phrase: String) = blocked.isNotEmpty() && phrase in blocked
    val blockedPhrases: List<String> get() = blocked.sorted()

    /** 移除不要的詞：記下來不再出現，選過的次數也一起忘掉 */
    @Synchronized fun block(phrase: String) {
        if (phrase.isEmpty() || handedOver { block(phrase) }) return
        retryRead()
        blocked.add(phrase)
        note { block(phrase) }
        clearCaches()
        for (reading in counts.keys.toList()) if (counts[reading]?.containsKey(phrase) == true) remove(reading, phrase)
        saveBlocked()   // 先存這個：就算接著被關掉，下次讀到舊的紀錄也會跳過它
        save()
    }

    fun unblock(phrase: String) {
        if (handedOver { unblock(phrase) }) return
        retryRead()
        if (blocked.remove(phrase)) { note { unblock(phrase) }; saveBlocked() }
    }

    private fun saveBlocked() {
        val f = blockedFile ?: return
        if (blockedUnreadable) return
        val text = blocked.sorted().joinToString("\n")
        saver.execute { runCatching { SafeFile.write(f, text); SafeFile.keepBackup(f) }.onFailure { saveProblem = it.localizedMessage ?: it.toString() } }
    }

    /**
     * 清除全部學習紀錄（備份也清掉，不會之後又跑回來）。要等檔案確定清好，才清記憶體裡的；
     * 存不進去就什麼都不動，回傳原因。會等寫檔，不要在畫面的執行緒叫
     */
    fun reset(): String? {
        val f = file
        if (f != null) {
            val owner = owners[path!!]?.get()
            if (owner != null && owner !== this) return "鍵盤剛剛重新打開過，請再按一次"
            inbox.clear()
            triedAt = 0; retryRead()
            if (unreadable) return saveProblem ?: "選字記憶暫時讀不到"
            val problem = runCatching { saver.submit {
                SafeFile.write(f, "$END\t0\n")
                // 備份刪不掉就蓋成空的。兩樣都不行就要說：之後主檔萬一壞了，舊的會跑回來
                if (!SafeFile.forgetCopies(f) && !SafeFile.keepBackup(f)) throw java.io.IOException("主要的已經清空，但備份刪不掉，請再按一次")
            }.get() }.exceptionOrNull()
            if (problem != null) return (problem.cause ?: problem).let { it.localizedMessage ?: it.toString() }
        }
        takeUnsaved()
        synchronized(this) {
            forgetAll()
        }
        save()   // 清除的時候如果剛好又記了一個，排著的舊內容不能寫回去
        return null
    }

    private fun forgetAll() {
        counts.clear()
        recency.clear()
        tiers.clear()
        parts.clear()
        buckets.clear()
        clearCaches()
        clock = 0
    }

    /** 記住了幾個字詞、最近記住的幾個（給設定裡「看看記住了哪些字」） */
    fun summary(limit: Int = 6): Pair<Int, List<String>> {
        val words = counts[""]?.size ?: 0
        val latest = HashMap<String, Int>()
        for ((r, m) in recency) if (r.isNotEmpty()) for ((p, w) in m) if (w > (latest[p] ?: -1)) latest[p] = w
        return words to latest.entries.sortedByDescending { it.value }.take(limit).map { it.key }
    }

    private fun serialized() = buildString {
        var rows = 0
        for ((r, m) in counts) for ((p, c) in m) {
            append(r).append('\t').append(p).append('\t').append(c)
                .append('\t').append(recency[r]?.get(p) ?: 0)
                .append('\t').append((tiers[tierKey(r, p)] ?: LearnTier.AUTO).ordinal).append('\n')
            rows++
        }
        append(END).append('\t').append(rows).append('\n')
    }

    private fun save() {
        if (file == null || unreadable) return
        if (waiting.getAndSet(true)) return
        saver.execute { writeWaiting() }
    }

    private var writes = 0
    /** 只在存檔的執行緒叫 */
    private fun writeWaiting(again: Boolean = false) {
        val f = file ?: return
        if (!waiting.getAndSet(false) && !(again && !unreadable && synchronized(unsaved) { unsaved.isNotEmpty() })) return
        synchronized(owners) {
            val owner = owners[path!!]?.get()
            if (owner !== this) { owner?.inbox?.addAll(takeUnsaved()); return }   // 鍵盤已經重開，換新的那份在管了
        }
        try {
            var noted = 0
            val text = synchronized(this) { noted = synchronized(unsaved) { unsaved.size }; serialized() }   // 整理幾千行也在背景做，不佔打字的時間
            // 備份跟著走，最多落後 20 次（每次都寫兩份太傷儲存空間）
            SafeFile.write(f, text)
            synchronized(unsaved) { unsaved.subList(0, minOf(noted, unsaved.size)).clear() }
            behind = true
            if (writes % 20 != 0 || SafeFile.keepBackup(f)) { if (writes % 20 == 0) backedUp(); writes++ }   // 備份沒寫成，下一次再寫
            saveProblem = null
        } catch (e: Exception) {
            saveProblem = e.localizedMessage ?: e.toString()   // 內容都還在記憶體裡，下次記住新的詞時會再存一次
        }
    }

    /** 備份比主檔舊 */
    private var behind = false
    private var backupAt = System.nanoTime()
    private fun backedUp() { behind = false; backupAt = System.nanoTime() }
    /** 收起鍵盤時叫：超過五分鐘沒備份、又有新的，就備份一次 */
    fun keepSafe() {
        val f = file ?: return
        takeInbox()
        if (unreadable) return
        saver.execute { writeWaiting(again = true); if (behind && System.nanoTime() - backupAt > 300_000_000_000L && owners[path!!]?.get() === this && SafeFile.keepBackup(f)) backedUp() }
    }

    /** 等排著的存檔寫完（測試用；畫面的執行緒不要等） */
    fun flush() {
        takeInbox()
        runCatching { saver.submit {}.get(10, java.util.concurrent.TimeUnit.SECONDS) }
    }

    companion object {
        const val ENTRY_CAP = 6000
        private const val END = "#end"
        /** 讀不到之後隔多久再試（測試時縮短） */
        @Volatile var retryAfterMs = 10_000L
        /** 每個檔案現在由誰寫。只在存檔的執行緒改 */
        private val owners = java.util.concurrent.ConcurrentHashMap<String, java.lang.ref.WeakReference<UserPhraseModel>>()
        private val saver = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "learned-save").also { it.isDaemon = true } }
    }
}
