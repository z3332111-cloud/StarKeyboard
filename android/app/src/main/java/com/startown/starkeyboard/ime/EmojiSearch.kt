package com.startown.starkeyboard.ime

/**
 * 用中文找表情符號：打「蛋糕」「珍奶」「台灣」就找得到 🍰🧋🇹🇼。
 * 關鍵字來自 Unicode CLDR 的繁體中文表符註解（tools/build_emoji_keywords.py 產生 res/raw/emoji_zh.txt），
 * 再加上 EmojiSuggestions 手寫的常用說法。和 iOS EmojiSearch.swift 同一套規則。
 */
class EmojiSearch(text: String) {
    class Entry(val emoji: String, val words: List<String>)

    val entries: List<Entry>
    private val index = HashMap<String, MutableList<Int>>()
    private val byEmoji = HashMap<String, Int>()

    init {
        val list = ArrayList<Entry>()
        for (line in text.split('\n')) {
            val tab = line.indexOf('\t')
            if (tab <= 0) continue
            val emoji = line.substring(0, tab)
            if (byEmoji.containsKey(emoji)) continue
            val words = line.substring(tab + 1).split('|').filter { it.isNotEmpty() }
            if (words.isEmpty()) continue
            byEmoji[emoji] = list.size
            list.add(Entry(emoji, words))
        }
        // 名稱剛好是這個詞的排前面（「台灣」先 🇹🇼 再 🧋），再來是關鍵字有這個詞的
        list.forEachIndexed { i, e -> index.getOrPut(e.words[0]) { ArrayList() }.add(i) }
        list.forEachIndexed { i, e ->
            for (w in e.words.drop(1).toSet()) if (w != e.words[0]) index.getOrPut(w) { ArrayList() }.add(i)
        }
        for ((word, emojis) in EmojiSuggestions.table) {
            for (e in emojis) {
                val i = byEmoji[e] ?: byEmoji[e.replace("\uFE0F", "")] ?: continue
                val l = index.getOrPut(word) { ArrayList() }
                if (i !in l) l.add(0, i)
            }
        }
        entries = list
    }

    /** 打字找：名稱完全一樣最前面，再來關鍵字一樣、開頭一樣、包含這幾個字 */
    fun search(raw: String, limit: Int = 80): List<String> {
        val q = raw.trim()
        if (q.isEmpty()) return emptyList()
        val best = HashMap<Int, Int>()
        fun note(i: Int, score: Int) {
            val old = best[i]
            if (old == null || score < old) best[i] = score
        }
        EmojiSuggestions.table.firstOrNull { it.first == q }?.second?.forEach { e -> byEmoji[e]?.let { note(it, 0) } }
        entries.forEachIndexed { i, entry ->
            entry.words.forEachIndexed { k, w ->
                val score = when {
                    w == q -> if (k == 0) 1 else 2
                    w.startsWith(q) -> if (k == 0) 3 else 4
                    w.contains(q) -> 5
                    q.length >= 2 && w.length >= 2 && q.contains(w) -> 6
                    else -> -1
                }
                if (score >= 0) note(i, score)
            }
        }
        return best.entries.sortedWith(compareBy({ it.value }, { it.key })).take(limit).map { entries[it.key].emoji }
    }

    /** 打字時推薦：前面的字結尾剛好是某個關鍵字（越長越優先），最多 limit 個 */
    fun suggest(text: String, limit: Int = 3): List<String> {
        var chars = text.trim()
        var dropped = 0
        while (chars.length > 1 && chars.last() in PARTICLES && dropped < 2) { chars = chars.dropLast(1); dropped++ }
        val out = EmojiSuggestions.after(chars).toMutableList()
        if (chars.isEmpty()) return out.take(limit)
        // Java 字串一個表情可能佔兩格，這裡只看中文字，用 code point 切
        val cps = chars.codePoints().toArray()
        for (n in minOf(6, cps.size) downTo 1) {
            if (out.size >= limit) break
            val tail = String(cps, cps.size - n, n)
            val hits = index[tail] ?: continue
            if (hits.size > BROAD_LIMIT) continue
            // 一個字（「好」「火」）：只有名稱就是這個字的才算
            val picked = if (n == 1) hits.filter { entries[it].words[0] == tail } else hits
            if (picked.isEmpty()) continue
            for (i in picked) {
                val e = entries[i].emoji
                if (e !in out) out.add(e)
                if (out.size >= limit) break
            }
            break
        }
        return out.take(limit)
    }

    companion object {
        const val BROAD_LIMIT = 10
        private val PARTICLES = setOf('了', '啦', '喔', '哦', '耶', '呢', '吧', '啊', '呀', '欸', '囉', '嗎', '唷', '齁', '捏')
    }
}
