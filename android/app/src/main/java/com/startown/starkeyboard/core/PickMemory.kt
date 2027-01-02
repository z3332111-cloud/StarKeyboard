package com.startown.starkeyboard.core

/**
 * 選字時要學什麼：一個一個選出來的字合成一個詞、分開打的字接成一個詞。
 * 和 iPhone 版 ZhuyinSession 同一套規則。自己不加鎖，呼叫的人要先鎖好字典。
 */
class PickMemory(private val engine: () -> ZhuyinEngine?) {
    /** 這一串注音裡一個一個選過的字（讀音、字），整串打完把整個詞記起來 */
    private val picks = ArrayList<Pair<List<String>, String>>()
    /** 這次組字有沒有點過不是第一個的候選（自己挑的字）、是不是每個字都是用點的 */
    private var offTop = false
    private var explicit = true
    /** 上一次用點的選完的字：下一個字緊接著打又是自己挑的，就合成一個詞記住（分開打「夏」「夏」→ 學會「夏夏」） */
    private var lastWord: Pair<List<String>, String>? = null
    private var lastOffTop = false
    /** 送上一段之前游標前面的字，和送出去之後看到它了沒 */
    private var beforeSending: String? = null
    private var seen = false

    private val said get() = if (picks.isEmpty()) lastWord?.second.orEmpty() else picks.joinToString("") { it.second }

    /** 新的一串注音開始 */
    fun start() {
        picks.clear()
        offTop = false
        explicit = true
    }

    /** 換了輸入框、在 App 裡刪了字或移了游標：前後兩段不再接成一個詞（單一個詞照常學） */
    fun breakWord() {
        start()
        lastWord = null
    }

    /** App 回報文字變了：看到剛送出去的字了沒 */
    fun noticed(before: String?) {
        if (before != null && before.endsWith(said)) seen = true
    }

    /** 送字之前：前面那段還在不在游標前面。剛送出去、App 還沒更新時看起來也像不在，那不算。before 是 null 代表看不到 */
    fun beforePick(before: String?) {
        if (before != null && !before.endsWith(said) && (seen || before != beforeSending)) breakWord()
        beforeSending = before
        seen = false
    }

    /** 選了一個候選。rest：選完之後還有沒有沒選的注音。before：選之前游標前面的字 */
    fun pick(index: Int, c: Candidate, readings: List<String>, text: String, learn: Boolean, rest: Boolean, before: String?) {
        val e = engine() ?: return
        val used = readings.take(c.span)
        // 只打聲母湊出來的句子（去冰孔子）不記：使用者沒確認過每個字
        val sentenceOk = c.kind == Candidate.Kind.SENTENCE && !e.isInitialsQuery(used) && e.learnableSentence(used, text)
        // 自己挑的字：不是第一個候選，或是以前就自己選過（已經學會排到第一個了）
        if (index > 0 || (learn && c.kind == Candidate.Kind.PHRASE && e.userModel.pickCount(used.joinToString("-"), text) > 0)) offTop = true
        if (!learn) explicit = false
        if (c.kind != Candidate.Kind.LITERAL && c.kind != Candidate.Kind.RAW && text.isNotEmpty()) {
            if (learn || c.kind == Candidate.Kind.PHRASE || sentenceOk) e.learn(used, text, if (learn) LearnTier.PICKED else LearnTier.AUTO)
            picks.add(used to text)
        } else {
            picks.clear()
            explicit = false
        }
        if (rest) return
        val r = picks.flatMap { it.first }
        val t = picks.joinToString("") { it.second }
        // 每一段都自己點的：整個詞算自己點選；有幾段是按空白接受第一個的：算自己接受
        if (picks.size > 1 && r.size == t.length) e.learn(r, t, if (explicit) LearnTier.PICKED else LearnTier.ACCEPTED)
        if (explicit && picks.isNotEmpty() && r.size == t.length) join(r, t, before.orEmpty()) else lastWord = null
        picks.clear()
    }

    /** 一個字一個字分開打、每次都自己挑字：和前一個字合成一個詞記住（最多三個字，其中一段是單字） */
    private fun join(r: List<String>, t: String, before: String) {
        val prev = lastWord
        if (prev != null && before.endsWith(prev.second) && (lastOffTop || offTop) && prev.second.length + t.length <= 3 &&
            minOf(prev.second.length, t.length) == 1) {
            val joined = (prev.first + r) to (prev.second + t)
            engine()?.learn(joined.first, joined.second, LearnTier.PICKED)
            lastWord = joined
            lastOffTop = true
        } else {
            lastWord = r to t
            lastOffTop = offTop
        }
    }

    /** 整句送出 */
    fun commit(readings: List<String>, text: String) {
        val e = engine()
        if (e != null && text.isNotEmpty()) {
            e.learnCommitted(readings, text)
            // 前面一個一個選過字、最後按空白送出剩下的：前面選的加上剩下的，整個詞記成「自己接受的」
            val r = picks.flatMap { it.first }
            val t = picks.joinToString("") { it.second }
            if (picks.isNotEmpty() && r.size == t.length && readings.size == text.length) {
                if (picks.size > 1) e.learn(r, t, LearnTier.ACCEPTED)
                e.learn(r + readings, t + text, LearnTier.ACCEPTED)
            }
        }
        picks.clear()
        lastWord = null
    }
}
