package com.startown.starkeyboard.core

import java.io.File

/** 寫檔案：先寫到旁邊的新檔，寫完整了才換上去。寫到一半被系統關掉，原本那份還在 */
object SafeFile {
    fun write(target: File, text: String) = write(target, text.toByteArray(Charsets.UTF_8))

    fun write(target: File, bytes: ByteArray) {
        val dir = target.absoluteFile.parentFile
        dir?.mkdirs()
        // 目標是資料夾之類的怪東西：不要動它
        if (target.exists() && !target.isFile) throw java.io.IOException("存不進去：${target.name}")
        val temp = File.createTempFile(target.name + "-", ".tmp", dir)
        try {
            java.io.FileOutputStream(temp).use { out ->
                out.write(bytes)
                out.fd.sync()   // 真的寫到儲存空間才換，突然沒電也不會換到空的
            }
            java.nio.file.Files.move(temp.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE,
                java.nio.file.StandardCopyOption.REPLACE_EXISTING)
        } finally { temp.delete() }
    }

    /** 壞掉或可疑的檔案改名留著，不刪（只留最近一份） */
    fun setAside(file: File): Boolean = runCatching {
        java.nio.file.Files.move(file.toPath(), old(file).toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
        true
    }.getOrDefault(false)

    fun old(file: File) = File(file.absoluteFile.parentFile, file.name + ".old")
    /** learned.txt → learned.bak.txt */
    fun backup(file: File) = File(file.absoluteFile.parentFile, file.nameWithoutExtension + ".bak." + file.extension)
}

/**
 * 一份存成檔案的清單（剪貼簿、表情貼圖、快捷片語）。
 * 「檔案不存在」可以從空的開始；「讀不到」不能動檔案；「壞了」先改名留著、再用上一份好的。
 * App 和鍵盤各開一份時，改之前先看檔案有沒有被另一邊改過。
 */
abstract class SavedFile(private val target: File?) {
    private var seen: Pair<Long, Long>? = null
    /** 讀不到：不能寫，不然會用空的蓋掉 */
    private var unreadable = false

    /** 看懂內容就回傳「換上去」的動作，看不懂就丟出錯誤。在那之前不能動到現在的內容 */
    protected abstract fun parse(text: String): () -> Unit
    /** 沒有檔案（或壞了又沒有備份）時的內容 */
    protected abstract fun startEmpty(damaged: Boolean)
    protected abstract fun text(): String

    private fun stamp(f: File) = f.lastModified() to f.length()

    /** 讀檔。檔案沒變就不用再讀 */
    fun load() = synchronized(lock) {
        val f = target
        if (f == null) { if (seen == null) { startEmpty(false); seen = 0L to 0L }; return@synchronized }
        if (!f.exists()) {
            if (seen != null && seen == NONE) return@synchronized
            unreadable = false
            // 主檔不見但上一份還在：用上一份
            if (!restore(SafeFile.backup(f))) startEmpty(false)
            seen = NONE
            return@synchronized
        }
        val now = stamp(f)
        if (now == seen && !unreadable) return@synchronized
        val raw = try { f.readText() } catch (_: java.io.IOException) { unreadable = true; return@synchronized }
        unreadable = false
        val use = runCatching { parse(raw) }.getOrNull()
        if (use != null) {
            use()
            seen = now
            // 讀得到的這份就是「上一份好的」
            runCatching { SafeFile.write(SafeFile.backup(f), raw) }
            return@synchronized
        }
        // 壞了：移不走就先不准寫
        if (!SafeFile.setAside(f)) { unreadable = true; return@synchronized }
        if (!restore(SafeFile.backup(f))) startEmpty(true)
        seen = NONE
    }

    private fun restore(backup: File): Boolean {
        val use = runCatching { if (backup.isFile) parse(backup.readText()) else null }.getOrNull() ?: return false
        use()
        save()
        return true
    }

    /** 改之前先拿到最新的內容，改完存好。另一邊（App／鍵盤）剛存的不會被蓋掉 */
    protected fun <T> change(body: () -> T): T = synchronized(lock) {
        load()
        body()
    }

    /** 平常的存檔（最近用過、複製的文字）。存不進去（沒空間）不能讓鍵盤當掉：這次還記得，下次再存 */
    protected fun save() { runCatching { saveOrThrow() } }

    /** 使用者特地做的事（匯入、改分類）：存不進去要讓他知道 */
    protected fun saveOrThrow() = synchronized(lock) {
        val f = target ?: return@synchronized
        if (unreadable) throw java.io.IOException("這份資料暫時讀不到，先不動它")
        SafeFile.write(f, text())
        seen = stamp(f)
    }

    /** 使用者自己清空：備份和壞掉的那份也不要留 */
    protected fun forgetOldCopies() {
        val f = target ?: return
        SafeFile.backup(f).delete()
        SafeFile.old(f).delete()
    }

    private companion object {
        val lock = Any()
        val NONE = -1L to -1L
    }
}
