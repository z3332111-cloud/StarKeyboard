package com.startown.starkeyboard.core

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

data class ClipItem(val id: String, val text: String, var pinned: Boolean, var date: Long, var category: String? = null)

/** 剪貼簿紀錄：新的在前面，釘選的不會被自動刪掉 */
class ClipboardStore(file: File?, limit: Int = 200) : SavedFile(file) {
    companion object {
        const val MAX_TEXT = 20000
    }

    val items = ArrayList<ClipItem>()
    val categories = ArrayList<String>()
    var limit = limit
        set(value) {
            if (field == value) return
            field = value
            change { if (trim()) save() }
        }

    init {
        load()
    }

    override fun startEmpty(damaged: Boolean) { items.clear(); categories.clear() }

    override fun parse(text: String): () -> Unit {
        val raw = text.trim()
        val doc = if (raw.startsWith("[")) null else JSONObject(raw)
        val arr = doc?.getJSONArray("items") ?: JSONArray(raw)
        val names = doc?.optJSONArray("categories")?.let { n -> ClipboardArchive.validateCategories((0 until n.length()).map { n.getString(it) }) } ?: emptyList()
        val found = (0 until arr.length()).map { i ->
            val o = arr.getJSONObject(i)
            ClipItem(o.getString("id"), o.getString("text"), o.optBoolean("pinned"), o.optLong("date"), if (o.isNull("category")) null else o.getString("category"))
        }
        return {
            items.clear(); items.addAll(found)
            categories.clear(); categories.addAll(names)
        }
    }

    /** 釘選的在最上面，其餘照時間 */
    val ordered get() = items.filter { it.pinned } + items.filter { !it.pinned }

    fun add(text: String, date: Long = System.currentTimeMillis()): Boolean = change {
        if (text.isBlank()) return@change false
        val stored = if (text.length > MAX_TEXT) text.substring(0, MAX_TEXT) else text
        val i = items.indexOfFirst { it.text == stored }
        if (i >= 0) {
            val item = items.removeAt(i)
            item.date = date
            items.add(0, item)
        } else {
            items.add(0, ClipItem(UUID.randomUUID().toString(), stored, false, date))
        }
        trim()
        save()
        true
    }

    data class ImportResult(val added: Int, val duplicates: Int, val skipped: Int)

    fun importEntries(entries: List<ClipboardArchive.Entry>, incomingCategories: List<String> = emptyList()): ImportResult = changeNow {
        val names = ClipboardArchive.validateCategories(categories + incomingCategories + entries.mapNotNull { it.category })
        require(entries.size <= ClipboardArchive.MAX_ENTRIES) { "最多一次匯入 1,000 筆。" }
        require(entries.all { it.text.codePointCount(0, it.text.length) <= MAX_TEXT }) { "單筆文字太長。" }
        val existing = items.map { it.copy() }
        val unique = LinkedHashMap<String, ClipboardArchive.Entry>()
        var duplicates = 0
        for (entry in entries.filter { it.text.isNotBlank() }) {
            val old = existing.find { it.text == entry.text }
            val pending = unique[entry.text]
            if (old != null) {
                old.pinned = old.pinned || entry.pinned
                if (old.category == null) old.category = entry.category
                duplicates++
            } else if (pending != null) {
                unique[entry.text] = pending.copy(pinned = pending.pinned || entry.pinned, category = pending.category ?: entry.category)
                duplicates++
            } else unique[entry.text] = entry
        }
        var capacity = maxOf(0, limit - existing.count { !it.pinned && it.category == null })
        var skipped = 0
        val added = ArrayList<ClipItem>()
        for (entry in unique.values) {
            if (!entry.pinned && entry.category == null && capacity <= 0) { skipped++; continue }
            if (!entry.pinned && entry.category == null) capacity--
            added.add(ClipItem(UUID.randomUUID().toString(), entry.text, entry.pinned, System.currentTimeMillis(), entry.category))
        }
        val merged = added + existing
        commitFolders(merged, names)
        ImportResult(added.size, duplicates, skipped)
    }

    /** 改已存的文字。取消編輯時不要呼叫。空白不會覆蓋原本的內容。 */
    fun updateText(id: String, text: String): Boolean = change {
        val stored = if (text.length > MAX_TEXT) text.substring(0, MAX_TEXT) else text
        if (stored.isBlank()) return@change false
        val i = items.indexOfFirst { it.id == id }
        if (i < 0) return@change false
        items[i] = items[i].copy(text = stored)
        save()
        true
    }

    fun togglePin(id: String) = change {
        items.find { it.id == id }?.let { it.pinned = !it.pinned }
        save()
    }

    /** 存不進去回傳 false，那筆也還在 */
    fun remove(id: String): Boolean = done(forget = true) { items.removeAll { it.id == id } }

    /** 使用者要清掉的，備份裡也不留。存不進去回傳 false，東西都還在 */
    fun clearUnpinned(): Boolean = done(forget = true) { items.removeAll { !it.pinned && it.category == null } }

    private fun trim(): Boolean {
        var unpinned = 0
        return items.retainAll { it.pinned || it.category != null || ++unpinned <= limit }
    }

    fun addCategory(raw: String) = changeNow {
        val name = raw.trim()
        require(name !in categories) { "已有同名分類，請換個名稱。" }
        commitFolders(items, ClipboardArchive.validateCategories(categories + name))
    }
    fun renameCategory(old: String, raw: String) = changeNow {
        val name = raw.trim()
        require(old in categories && (name == old || name !in categories)) { "分類不存在或名稱重複。" }
        commitFolders(items.map { if (it.category == old) it.copy(category = name) else it },
            ClipboardArchive.validateCategories(categories.map { if (it == old) name else it }))
    }
    fun deleteCategory(name: String) = changeNow {
        commitFolders(items.map { if (it.category == name) it.copy(category = null) else it }, categories.filter { it != name })
    }
    fun assign(id: String, category: String?) = changeNow {
        require(category == null || category in categories) { "分類不存在。" }
        commitFolders(items.map { if (it.id == id) it.copy(category = category) else it }, categories)
    }
    private fun commitFolders(changed: List<ClipItem>, names: List<String>) {
        // Copy before clearing: callers may pass the live lists.
        val next = changed.toList(); val folders = names.toList()
        items.clear(); items.addAll(next)
        categories.clear(); categories.addAll(folders)
    }
    override fun snapshot(): () -> String {
        val now = items.map { it.copy() }; val names = categories.toList()
        return { encode(now, names) }
    }
    private fun encode(changed: List<ClipItem>, names: List<String>): String {
        val arr = JSONArray()
        changed.forEach { arr.put(JSONObject().put("id", it.id).put("text", it.text).put("pinned", it.pinned)
            .put("date", it.date).put("category", it.category ?: JSONObject.NULL)) }
        return JSONObject().put("items", arr).put("categories", JSONArray(names)).toString()
    }
}

/** 我的表符、自製貼圖、最近使用 */
class EmoticonStore(private val directory: File?) : SavedFile(directory?.let { File(it, "emoticons.json") }) {
    companion object {
        val DEFAULT_CUSTOM = listOf("(๑•̀ㅂ•́)و✧", "ʕ•ᴥ•ʔ", "✿♡✿", "(｡･ω･｡)ﾉ♡")
    }

    val custom = ArrayList<String>()
    val stickers = ArrayList<String>()   // stickers 資料夾裡的檔名
    /** 「※ 符號」裡自己加的符號 */
    val symbols = ArrayList<String>()
    private val recents = HashMap<String, MutableList<String>>()
    val stickerDirectory get() = directory?.let { File(it, "stickers") }

    init {
        load()
    }

    override fun startEmpty(damaged: Boolean) {
        custom.clear(); stickers.clear(); symbols.clear(); recents.clear()
        custom.addAll(DEFAULT_CUSTOM)
        // 清單壞了，但貼圖的圖檔還在：重新列出來
        if (damaged) stickerDirectory?.listFiles()?.filter { it.isFile && it.name.endsWith(".png") }
            ?.sortedByDescending { it.lastModified() }?.forEach { stickers.add(it.name) }
    }

    override fun parse(text: String): () -> Unit {
        val o = JSONObject(text)
        fun list(key: String) = o.optJSONArray(key)?.let { a -> List(a.length()) { a.getString(it) } } ?: emptyList()
        val c = list("custom"); val st = list("stickers"); val sy = list("symbols")
        val re = HashMap<String, MutableList<String>>()
        o.optJSONObject("recents")?.let { r ->
            for (key in r.keys()) {
                val a = r.getJSONArray(key)
                re[key] = MutableList(a.length()) { a.getString(it) }
            }
        }
        return {
            custom.clear(); custom.addAll(c)
            stickers.clear(); stickers.addAll(st)
            symbols.clear(); symbols.addAll(sy)
            recents.clear(); recents.putAll(re)
        }
    }

    fun addCustom(text: String): Unit = change {
        val t = text.trim()
        if (t.isEmpty()) return@change
        custom.remove(t)
        custom.add(0, t)
        save()
    }

    /** 一次加很多個表符（只存一次檔）：照原本的順序放在最前面，重複的不再加。回傳拿到幾個 */
    fun addCustomBatch(items: List<String>): Int = change {
        val list = items.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (list.isEmpty()) return@change 0
        custom.removeAll(list.toSet())
        custom.addAll(0, list)
        save()
        list.size
    }

    fun removeCustom(text: String) = change {
        custom.remove(text)
        save()
    }

    /** 加自己的符號；用空白隔開可以一次加好幾個。回傳加了幾個 */
    fun addSymbols(text: String): Int = change {
        val parts = text.split(Regex("\\s+")).filter { it.isNotEmpty() }
        for (p in parts.reversed()) {
            symbols.remove(p)
            symbols.add(0, p)
        }
        if (parts.isNotEmpty()) save()
        parts.size
    }

    fun removeSymbol(text: String) = change {
        symbols.remove(text)
        save()
    }

    /** 存一張貼圖，回傳檔名 */
    fun addSticker(png: ByteArray): String? {
        val dir = stickerDirectory ?: return null
        dir.mkdirs()
        val name = UUID.randomUUID().toString() + ".png"
        val saved = runCatching { SafeFile.write(File(dir, name), png) }.isSuccess && done { stickers.add(0, name) }
        if (!saved) File(dir, name).delete()
        return name.takeIf { saved }
    }

    fun stickerFile(name: String) = stickerDirectory?.let { File(it, name) }

    /** 清單存好了才刪圖。存不進去回傳 false，貼圖還在 */
    fun removeSticker(name: String): Boolean = done(forget = true) { stickers.remove(name) }.also { if (it) stickerFile(name)?.delete() }

    fun recents(kind: String): List<String> = recents[kind] ?: emptyList()

    fun pushRecent(text: String, kind: String, limit: Int = 40) = change {
        val list = recents.getOrPut(kind) { ArrayList() }
        list.remove(text)
        list.add(0, text)
        while (list.size > limit) list.removeAt(list.size - 1)
        save()
    }

    override fun snapshot(): () -> String {
        val c = custom.toList(); val st = stickers.toList(); val sy = symbols.toList(); val re = recents.mapValues { it.value.toList() }
        return {
            val r = JSONObject()
            for ((k, v) in re) r.put(k, JSONArray(v))
            JSONObject().put("custom", JSONArray(c)).put("stickers", JSONArray(st)).put("symbols", JSONArray(sy)).put("recents", r).toString()
        }
    }
}

/** GitHub 上的 Android 版（標籤 android-12） */
data class ReleaseInfo(val build: Int, val title: String, val notes: String, val apkUrl: String?, val pageUrl: String)

object ReleaseChecker {
    const val API = "https://api.github.com/repos/z3332111-cloud/nuonuo-keyboard/releases?per_page=30"
    /** 給人看的下載頁：安裝網站（不是 GitHub 的網頁） */
    const val PAGE = "https://z3332111-cloud.github.io/nuonuo-keyboard/#install"

    fun buildNumber(tag: String): Int? = if (tag.startsWith("android-")) tag.removePrefix("android-").toIntOrNull() else null

    /** 從發佈清單裡找最新的 Android 版 */
    fun parseLatest(json: String): ReleaseInfo? {
        val arr = runCatching { JSONArray(json) }.getOrNull() ?: return null
        var best: ReleaseInfo? = null
        for (i in 0 until arr.length()) {
            val o = arr.getJSONObject(i)
            val build = buildNumber(o.optString("tag_name")) ?: continue
            if (best != null && best.build >= build) continue
            var apk: String? = null
            o.optJSONArray("assets")?.let { a ->
                for (j in 0 until a.length()) {
                    val asset = a.getJSONObject(j)
                    if (asset.optString("name").endsWith(".apk")) apk = asset.optString("browser_download_url")
                }
            }
            best = ReleaseInfo(build, o.optString("name", "糯糯鍵盤 Android 更新"), o.optString("body"), apk, PAGE)
        }
        return best
    }
}

/** 剪貼簿貼來的一大串顏文字拆成一個一個：一行一個；同一行用 Tab 或兩個以上的空白隔開也算（顏文字裡常常有一個空白，所以單一空白不拆） */
fun splitEmoticons(text: String): List<String> {
    val out = ArrayList<String>()
    for (line in text.lines()) {
        val piece = StringBuilder()
        var spaces = 0
        fun flush() {
            val t = piece.toString().trim(' ')
            if (t.isNotEmpty()) out.add(t)
            piece.setLength(0)
        }
        for (ch in line) {
            when {
                ch == '\t' -> { flush(); spaces = 0 }
                ch == ' ' -> { spaces++; if (spaces >= 2) flush() else piece.append(ch) }
                else -> { spaces = 0; piece.append(ch) }
            }
        }
        flush()
    }
    return out
}
