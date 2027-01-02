package com.startown.starkeyboard.core

import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.util.concurrent.TimeUnit

/** 寫檔案：先寫到旁邊的新檔，寫完整了才換上去。寫到一半被系統關掉，原本那份還在 */
object SafeFile {
    /** 測試用：裝成儲存空間滿了 */
    @Volatile var failForTests = false

    fun write(target: File, text: String) = write(target, text.toByteArray(Charsets.UTF_8))

    /** sync：真的寫到儲存空間才換，突然沒電也不會換到空的（備份不用，主檔還在） */
    fun write(target: File, bytes: ByteArray, sync: Boolean = true) {
        if (failForTests) throw IOException("儲存空間滿了")
        val dir = target.absoluteFile.parentFile
        dir?.mkdirs()
        // 目標是資料夾之類的怪東西：不要動它
        if (target.exists() && !target.isFile) throw IOException("存不進去：${target.name}")
        val temp = File.createTempFile(target.name + "-", ".tmp", dir)
        try {
            java.io.FileOutputStream(temp).use { out ->
                out.write(bytes)
                if (sync) out.fd.sync()
            }
            Files.move(temp.toPath(), target.toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
        } finally { temp.delete() }
    }

    /** 檔案不存在回傳 null；檔案在、但讀不到會丟出錯誤 */
    fun read(file: File): String? = try { String(Files.readAllBytes(file.toPath()), Charsets.UTF_8) } catch (_: NoSuchFileException) { null }

    /** 把現在好的這份複製成備份 */
    fun keepBackup(file: File): Boolean = runCatching { if (file.isFile) write(backup(file), file.readBytes(), sync = false); true }.getOrDefault(false)

    /** 壞掉或可疑的檔案改名留著（最近三份） */
    fun setAside(file: File): Boolean = runCatching {
        var to = File(file.absoluteFile.parentFile, file.name + ".old" + System.currentTimeMillis())
        while (to.exists()) to = File(to.path + "x")
        Files.move(file.toPath(), to.toPath())
        olds(file).dropLast(3).forEach { it.delete() }
        true
    }.getOrDefault(false)

    private fun olds(file: File) = (file.absoluteFile.parentFile?.listFiles() ?: emptyArray()).filter { it.name.startsWith(file.name + ".old") }.sortedBy { it.name }

    /** learned.txt → learned.bak.txt */
    fun backup(file: File) = File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".bak." + file.extension)

    /** 使用者自己清掉的：備份和壞掉的那些也不要留。主檔確定存好了才能叫 */
    fun forgetCopies(file: File): Boolean = (listOf(backup(file)) + olds(file)).map { it.delete() || !it.exists() }.all { it }

    /** 上次寫到一半被關掉留下來的 */
    fun cleanUp(file: File) {
        file.absoluteFile.parentFile?.listFiles()?.filter { it.isFile && it.name.startsWith(file.name + "-") && it.name.endsWith(".tmp") }?.forEach { it.delete() }
    }
}

/**
 * 一份存成檔案的清單（剪貼簿、表情貼圖、快捷片語）。
 * 「檔案不存在」可以從空的開始；「讀不到」不能動檔案；「壞了」先改名留著、再用上一份好的。
 * App 和鍵盤各開一份時，兩邊看的是同一個 Doc：改之前一定先拿到最新的內容。
 * 平常的存檔在背景寫，不讓打字等；刪除、匯入這種要當場確定寫好。
 */
abstract class SavedFile(target: File?) {
    private val doc = target?.let { Doc.of(it) }
    /** 手上的內容是第幾版。-1：還沒讀過 */
    private var mine = -1L

    /** 看懂內容就回傳「換上去」的動作，看不懂就丟出錯誤。在那之前不能動到現在的內容 */
    protected abstract fun parse(text: String): () -> Unit
    /** 沒有檔案（或壞了又沒有備份）時的內容 */
    protected abstract fun startEmpty(damaged: Boolean)
    /** 先把現在的內容抄一份（很快），真正整理成文字的工作可以之後在背景做 */
    protected abstract fun snapshot(): () -> String

    /** 拿到最新的內容，並且看一次檔案 */
    fun load() {
        val d = doc ?: run { if (mine < 0) { startEmpty(false); mine = 0 }; return }
        synchronized(d) { refresh(d, look = true) }
    }

    /** 平常的改動（最近用過、複製的文字）。存不進去不能讓鍵盤當掉：這次還記得，下次再存 */
    protected fun <T> change(body: () -> T): T {
        val d = doc ?: return body()
        return synchronized(d) { refresh(d, look = false); body() }
    }

    /** 放在 change 裡面：排一次背景存檔 */
    protected fun save() {
        val d = doc ?: return
        if (d.state == State.UNREADABLE) {
            if (!d.complained) { d.complained = true; onProblem?.invoke("這份資料暫時讀不到，新加的先不存") }
            return
        }
        val text = snapshot()
        d.pending = lazy { text() }
        mine = ++d.revision
        d.state = State.GOOD
        worker.execute { write(d) }
    }

    /**
     * 使用者特地做的事（刪除、清除、匯入、改分類）：當場寫好才算數。
     * 存不進去就把畫面上的內容也換回原本的，再把錯誤丟出去。forget：舊的內容連備份裡也不要留
     */
    protected fun <T> changeNow(forget: Boolean = false, body: () -> T): T {
        val d = doc ?: return body()
        return synchronized(d.io) { synchronized(d) {
            refresh(d, look = true)
            val before = snapshot()
            try {
                if (d.state == State.UNREADABLE) throw IOException("這份資料暫時讀不到，先不動它")
                val result = body()
                val text = snapshot()()
                put(d, text)
                mine = ++d.revision
                d.pending = null
                if (forget) { SafeFile.forgetCopies(d.file); SafeFile.keepBackup(d.file) }   // 舊的那幾份裡還有使用者刪掉的東西
                result
            } catch (e: Exception) { parse(before())(); throw e }
        } }
    }

    /** 只在乎有沒有成功的寫法 */
    protected fun done(forget: Boolean = false, body: () -> Unit): Boolean = try { changeNow(forget, body); true } catch (_: IOException) { false }

    private fun refresh(d: Doc, look: Boolean) {
        val waiting = d.pending
        if (waiting != null) {   // 有還沒寫完的，那就是最新的
            if (mine != d.revision) { parse(waiting.value)(); mine = d.revision }
            return
        }
        // 平常改之前看修改時間和長度就好（同一個 App 裡的改動都有版本號，不靠這個）；打開面板時整份比對
        if (!look && mine == d.revision && d.state != State.UNREADABLE && d.stamp == d.look()) return
        val raw = try { SafeFile.read(d.file) } catch (_: IOException) {
            d.state = State.UNREADABLE
            if (mine < 0) startEmpty(false)   // 先有東西可以用；mine 還是 -1，讀得到時會再讀
            return
        }
        d.stamp = d.look()
        if (raw == null) {
            if (d.state == State.MISSING && mine == d.revision) return
            if (!restore(d)) { startEmpty(false); d.state = State.MISSING; mine = if (mine == d.revision) ++d.revision else d.revision }
            return
        }
        val same = d.state == State.GOOD && d.mark == mark(raw)
        if (same && mine == d.revision) return
        val use = runCatching { parse(raw) }.getOrNull()
        if (use != null) {
            use()
            if (!same) { d.revision++; d.mark = mark(raw); d.state = State.GOOD; SafeFile.keepBackup(d.file) }
            mine = d.revision
            return
        }
        // 壞了：移不走就先不准寫
        if (!SafeFile.setAside(d.file)) { d.state = State.UNREADABLE; if (mine < 0) startEmpty(true); return }
        d.stamp = null
        if (!restore(d)) { startEmpty(true); mine = ++d.revision; d.state = State.MISSING }
    }

    /** 用備份。回傳 false：真的沒有能用的備份，可以從空的開始 */
    private fun restore(d: Doc): Boolean {
        val raw = try { SafeFile.read(SafeFile.backup(d.file)) } catch (_: IOException) {
            // 備份在、只是現在讀不到：不能當成沒有，從空的開始寫會把它蓋掉
            d.state = State.UNREADABLE
            if (mine < 0) startEmpty(false)
            return true
        } ?: return false
        val use = runCatching { parse(raw) }.getOrNull() ?: return false
        use()
        d.state = State.GOOD
        d.pending = lazyOf(raw)
        mine = ++d.revision
        worker.execute { write(d) }
        return true
    }

    private enum class State { UNKNOWN, MISSING, GOOD, UNREADABLE }

    /** 一個檔案只有一個，所有人共用。改內容鎖 Doc；寫檔案先鎖 io（寫的時候不擋別人改內容） */
    private class Doc(val file: File) {
        val io = Any()
        var revision = 0L
        var state = State.UNKNOWN
        /** 還沒寫進檔案的最新內容 */
        var pending: Lazy<String>? = null
        var stamp: Pair<Long, Long>? = null
        var mark: String? = null
        /** 已經說過存不進去了 */
        var complained = false

        fun look() = file.lastModified() to file.length()

        companion object {
            private val all = HashMap<String, Doc>()
            fun of(file: File): Doc = synchronized(all) { all.getOrPut(runCatching { file.canonicalPath }.getOrDefault(file.absolutePath)) { SafeFile.cleanUp(file); Doc(file) } }
            fun clear() = synchronized(all) { all.clear() }
        }
    }

    companion object {
        private val worker = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "saved-files").also { it.isDaemon = true } }
        /** 背景存檔失敗：同一次問題只說一次 */
        @Volatile var onProblem: ((String) -> Unit)? = null

        private fun mark(s: String) = java.security.MessageDigest.getInstance("SHA-256").digest(s.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

        /** 先換主檔，成功了再把同一份存成備份。中間被關掉，至少有一份是好的 */
        private fun put(d: Doc, text: String) {
            SafeFile.write(d.file, text)
            SafeFile.keepBackup(d.file)
            d.mark = mark(text)
            d.stamp = d.look()
            d.complained = false
        }

        private fun write(d: Doc) {
            synchronized(d.io) {
                val p = synchronized(d) { d.pending } ?: return
                try {
                    val text = p.value
                    SafeFile.write(d.file, text)
                    SafeFile.keepBackup(d.file)
                    synchronized(d) {
                        d.mark = mark(text)
                        d.stamp = d.look()
                        d.complained = false
                        if (d.pending === p) d.pending = null
                    }
                } catch (e: Exception) {
                    // 留在 pending 裡，下次存檔再試
                    if (!d.complained) { d.complained = true; onProblem?.invoke(e.localizedMessage ?: e.toString()) }
                }
            }
        }

        /** 等排著的存檔寫完（測試用） */
        fun flush() { runCatching { worker.submit {}.get(10, TimeUnit.SECONDS) } }
        /** 像 App 整個關掉再開 */
        fun restartForTests() { flush(); Doc.clear() }
    }
}
