package com.startown.starkeyboard

import com.startown.starkeyboard.core.*
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File

/** 存檔不能弄丟資料：壞檔、讀不到、寫到一半、App 和鍵盤同時開著。全部用暫時資料夾裡的假資料 */
class SavedDataTest {
    private lateinit var dir: File
    private fun f(name: String) = File(dir, name)
    @Before fun setUp() { dir = File.createTempFile("saved", "").also { it.delete(); it.mkdirs() } }
    @After fun tearDown() { dir.deleteRecursively() }
    /** 檔案在、但打不開（權限、暫時的錯誤）：用資料夾代替，不管誰跑測試都讀不到 */
    private fun makeUnreadable(name: String): File = f(name).also { it.delete(); it.mkdirs(); File(it, "x").writeText("x") }
    /** 像 App 整個關掉再開：寫完、忘掉記憶體裡的 */
    private fun restart() = SavedFile.restartForTests()
    private val kept get() = dir.walkTopDown().filter { it.isFile }.joinToString("\n") { it.readText() }

    // 剪貼簿

    @Test fun damagedClipboardIsNotOverwrittenByAnEmptyOne() {
        f("clipboard.json").writeText("""{"items":[{"id":"1","text":"很重要的地址","pinned":true,"date":1},{"id":"2","te""")
        val store = ClipboardStore(f("clipboard.json"))
        store.add("新複製的")
        assertTrue("壞掉的那份要留著", kept.contains("很重要的地址"))
        assertTrue(ClipboardStore(f("clipboard.json")).items.any { it.text == "新複製的" })
    }

    @Test fun clipboardComesBackFromTheLastGoodCopy() {
        ClipboardStore(f("clipboard.json")).apply { add("甲"); add("乙"); togglePin(items[1].id); addCategory("工作") }
        ClipboardStore(f("clipboard.json"))   // 重新打開一次：這份是好的
        f("clipboard.json").writeText("")     // 舊版寫到一半被關掉
        val again = ClipboardStore(f("clipboard.json"))
        assertEquals(setOf("甲", "乙"), again.items.map { it.text }.toSet())
        assertTrue(again.items.first { it.text == "甲" }.pinned)
        assertEquals(listOf("工作"), again.categories)
    }

    @Test fun reloadingAnUnreadableFileKeepsWhatIsInMemory() {
        val store = ClipboardStore(f("clipboard.json"))
        store.add("甲")
        makeUnreadable("clipboard.json")
        store.load()
        assertEquals(listOf("甲"), store.items.map { it.text })
        runCatching { store.add("乙") }   // 不能存，但也不能當掉
        assertTrue(f("clipboard.json").isDirectory)
    }

    @Test fun clearingOnPurposeDoesNotComeBack() {
        val store = ClipboardStore(f("clipboard.json"))
        store.add("甲")
        ClipboardStore(f("clipboard.json"))
        store.clearUnpinned()
        assertEquals(0, ClipboardStore(f("clipboard.json")).items.size)
        assertEquals(0, ClipboardStore(f("clipboard.json")).items.size)
    }

    // 表情、貼圖、快捷片語

    @Test fun appAndKeyboardDoNotOverwriteEachOther() {
        val keyboard = EmoticonStore(dir)
        val app = EmoticonStore(dir)
        val name = app.addSticker(byteArrayOf(1, 2, 3))!!
        keyboard.pushRecent("😀", "EMOJI")
        val again = EmoticonStore(dir)
        assertTrue("鍵盤存檔時不能把 App 剛加的貼圖蓋掉", name in again.stickers)
        assertEquals(listOf("😀"), again.recents("EMOJI"))

        val a = ClipboardStore(f("clipboard.json"))
        val b = ClipboardStore(f("clipboard.json"))
        a.add("從 App")
        b.add("從鍵盤")
        assertEquals(setOf("從 App", "從鍵盤"), ClipboardStore(f("clipboard.json")).items.map { it.text }.toSet())

        val s1 = ShortcutStore(f("shortcuts.json"))
        val s2 = ShortcutStore(f("shortcuts.json"))
        s1.add("dz", "地址")
        s2.add("dh", "電話")
        assertEquals(2, ShortcutStore(f("shortcuts.json")).items.size)
    }

    @Test fun damagedStickerListIsKeptAndStickersAreFoundAgain() {
        val store = EmoticonStore(dir)
        val name = store.addSticker(byteArrayOf(1, 2, 3))!!
        store.addCustom("(自己加的)")
        f("emoticons.json").writeText("""{"custom":["(自己加的)"],"sti""")
        f("emoticons.bak.json").delete()
        val again = EmoticonStore(dir)
        again.pushRecent("😀", "EMOJI")
        assertTrue(kept.contains("(自己加的)"))
        assertTrue("貼圖檔還在，要重新列出來", name in EmoticonStore(dir).stickers)
    }

    @Test fun damagedShortcutsComeBack() {
        ShortcutStore(f("shortcuts.json")).add("dz", "台北市")
        ShortcutStore(f("shortcuts.json"))
        f("shortcuts.json").writeText("[{\"code\":\"dz\"")
        assertEquals(listOf("台北市"), ShortcutStore(f("shortcuts.json")).matching("DZ"))
    }

    @Test fun savingNeverLeavesAHalfWrittenFile() {
        val emo = EmoticonStore(dir)
        emo.addCustomBatch((0 until 3000).map { "(表符$it)" })
        var broken = 0
        var stop = false
        val watcher = Thread {
            while (!stop) {
                val t = runCatching { f("emoticons.json").readText() }.getOrNull() ?: continue
                if (!t.endsWith("}")) broken++
            }
        }.also { it.start() }
        repeat(200) { emo.pushRecent("字$it", "EMOJI") }
        stop = true
        watcher.join()
        assertEquals("存檔的任何一刻被關掉，檔案都要是完整的", 0, broken)
    }

    // 選字記憶

    private val nihao = "ㄋㄧˇ-ㄏㄠˇ"

    @Test fun oldLearnedFileIsStillRead() {
        // 以前版本的格式：沒有「怎麼學到的」、沒有最後一行
        f("learned.txt").writeText("$nihao\t妳好\t3\t7\n\t妳好\t3\t0\nㄋ*-ㄏ*\t妳好\t3\t7\nㄏㄨㄟˋ\t會\t2\t5\n\t會\t2\t0\n")
        f("learned-blocked.txt").writeText("怪詞\n")
        val m = UserPhraseModel(f("learned.txt"))
        assertEquals(3, m.pickCount(nihao, "妳好"))
        assertEquals(7, m.recency(nihao, "妳好"))
        assertTrue(m.isBlocked("怪詞"))
        m.record(nihao, "妳好")
        m.flush()
        val again = UserPhraseModel(f("learned.txt"))
        assertEquals(4, again.pickCount(nihao, "妳好"))
        assertEquals(LearnTier.PICKED, again.tier(nihao, "妳好"))
        assertEquals(2, again.pickCount("ㄏㄨㄟˋ", "會"))
        // 新檔舊版也讀得懂：前四欄不變，最後一行會被略過
        val lines = f("learned.txt").readLines()
        assertTrue(lines.dropLast(1).all { it.split('\t').size == 5 })
        assertTrue(lines.last().split('\t').size < 3)
    }

    @Test fun learnedWordsSurviveAnInterruptedSave() {
        val m = UserPhraseModel(f("learned.txt"))
        for (i in 0 until 800) m.record(nihao, "詞$i")
        m.flush()
        val whole = f("learned.txt").length()
        var shortest = Long.MAX_VALUE
        var stop = false
        val watcher = Thread { while (!stop) { val n = f("learned.txt").length(); if (n < shortest) shortest = n } }.also { it.start() }
        for (i in 0 until 300) m.record(nihao, "詞$i")
        m.flush()
        stop = true
        watcher.join()
        assertTrue("存檔時檔案變短過：$shortest／$whole", shortest >= whole)
    }

    @Test fun emptyLearnedFileFromTheOldVersionUsesTheBackup() {
        UserPhraseModel(f("learned.txt")).apply { record(nihao, "妳好"); flush() }
        UserPhraseModel(f("learned.txt")).flush()
        for (broken in listOf<(File) -> Unit>({ it.writeText("") }, { it.delete() })) {
            broken(f("learned.txt"))
            val m = UserPhraseModel(f("learned.txt"))
            assertEquals(1, m.pickCount(nihao, "妳好"))
            m.flush()
            assertTrue(f("learned.txt").readText().contains("妳好"))
        }
    }

    @Test fun resettingLearningStaysReset() {
        UserPhraseModel(f("learned.txt")).apply { record(nihao, "妳好"); flush() }
        UserPhraseModel(f("learned.txt")).apply { flush(); reset(); flush() }
        val m = UserPhraseModel(f("learned.txt"))
        assertEquals(0, m.pickCount(nihao, "妳好"))
        assertFalse(kept.contains("妳好"))
    }

    @Test fun unreadableLearnedFileIsNeverReplaced() {
        makeUnreadable("learned.txt")
        makeUnreadable("learned-blocked.txt")
        val m = UserPhraseModel(f("learned.txt"))
        m.record(nihao, "妳好")
        m.block("怪詞")
        m.flush()
        assertEquals("這次打字還是記得", 1, m.pickCount(nihao, "妳好"))
        assertNotNull(m.saveProblem)
        assertTrue(f("learned.txt").isDirectory && f("learned-blocked.txt").isDirectory)
    }

    @Test fun strangePhrasesCannotBreakTheFile() {
        val m = UserPhraseModel(f("learned.txt"))
        m.record(nihao, "有\t分隔")
        m.record(nihao, "有\n換行")
        m.record(nihao, "妳好")
        m.flush()
        assertEquals(listOf("妳好"), UserPhraseModel(f("learned.txt")).phrases(nihao))
    }

    // 上限

    private fun reading(i: Int): String {
        val a = "ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏ"
        val b = "ㄚㄛㄜㄞㄟㄠㄡㄢㄣㄤㄥ"
        return "${a[i % 11]}${b[i / 11 % 11]}ˋ-${a[i / 121 % 11]}${b[i / 1331 % 11]}ˋ"
    }

    @Test fun manyWordsAreKeptAndPickedOnesStayLongest() {
        val m = UserPhraseModel(f("learned.txt"))
        for (i in 0 until 300) m.record(reading(i), "選$i", LearnTier.PICKED)
        for (i in 300 until 9000) m.record(reading(i), "動$i", LearnTier.AUTO)
        assertEquals("自己選過的一個都不能少", 300, (0 until 300).count { m.hasExact(reading(it), "選$it") })
        val kept = (300 until 9000).count { m.hasExact(reading(it), "動$it") }
        assertTrue("$kept", kept in 5000..5700)
        assertTrue("最近的要留著", m.hasExact(reading(8999), "動8999"))
        assertEquals("全域次數不能一直累積", 300 + kept, m.summary().first)
        m.flush()
        val again = UserPhraseModel(f("learned.txt"))
        assertEquals(300, (0 until 300).count { again.pickCount(reading(it), "選$it") == 1 && again.tier(reading(it), "選$it") == LearnTier.PICKED })
        assertEquals(300 + kept, again.summary().first)
    }

    // 晏澈複查（2251115）找到的漏洞

    /** 讓目標檔寫不進去（空間滿、權限），但原本的內容還在：把它換成資料夾再換回來太假，所以用寫入的開關 */
    private fun <T> diskFull(body: () -> T): T { SafeFile.failForTests = true; try { return body() } finally { SafeFile.failForTests = false } }

    @Test fun sameLengthSameTimeChangeIsNotMissed() {
        val a = ShortcutStore(f("shortcuts.json")); a.add("aa", "甲甲")
        restart()
        val one = ShortcutStore(f("shortcuts.json")); val two = ShortcutStore(f("shortcuts.json"))
        val time = f("shortcuts.json").lastModified()
        one.remove(one.items[0]); one.add("bb", "乙乙")   // 一樣長
        SavedFile.flush()
        f("shortcuts.json").setLastModified(time)
        two.add("cc", "丙丙")
        restart()
        assertEquals(setOf("bb", "cc"), ShortcutStore(f("shortcuts.json")).items.map { it.code }.toSet())
    }

    @Test fun backupFollowsEverySave() {
        val store = ClipboardStore(f("clipboard.json"))
        for (i in 1..100) { store.add("第$i"); SavedFile.flush() }
        restart()
        f("clipboard.json").writeText("{壞")
        val again = ClipboardStore(f("clipboard.json"))
        assertTrue("備份最多只能差一次：${again.items.size}", again.items.size >= 99)

        val m = UserPhraseModel(f("learned.txt"))
        for (i in 1..100) { m.record(nihao, "詞$i"); m.flush() }
        f("learned.txt").writeText("")
        val n = UserPhraseModel(f("learned.txt")).phrases(nihao).size
        assertTrue("選字記憶的備份：$n", n >= 75)
    }

    @Test fun halfALearnedFileIsNotTreatedAsGood() {
        for (how in listOf("切一半", "中間壞一行", "結尾後面有垃圾", "少了幾行")) {
            dir.listFiles()!!.forEach { it.deleteRecursively() }
            UserPhraseModel(f("learned.txt")).apply { for (i in 0 until 1000) record(nihao, "詞$i"); flush() }
            UserPhraseModel(f("learned.txt")).flush()
            val text = f("learned.txt").readText(); val lines = text.trimEnd().lines()
            f("learned.txt").writeText(when (how) {
                "切一半" -> text.substring(0, text.length / 2)
                "中間壞一行" -> (lines.take(500) + "ㄋㄧˇ\t壞" + lines.drop(501)).joinToString("\n", postfix = "\n")
                "少了幾行" -> (lines.take(100) + lines.last()).joinToString("\n", postfix = "\n")
                else -> text + "ㄋㄧˇ\t亂\tx\n"
            })
            val m = UserPhraseModel(f("learned.txt"))
            assertEquals(how, 1000, m.phrases(nihao).size)
            m.record(nihao, "新詞"); m.flush()
            assertEquals(how, 1001, UserPhraseModel(f("learned.txt")).phrases(nihao).size)
        }
    }

    @Test fun damagedLearnedFileWithoutBackupKeepsWhatIsReadable() {
        f("learned.txt").writeText("$nihao\t妳好\t3\t7\t2\nㄏㄨㄟˋ\t會")
        val m = UserPhraseModel(f("learned.txt"))
        assertEquals(3, m.pickCount(nihao, "妳好"))
        m.record(nihao, "你好"); m.flush()
        assertTrue("原本那份要留著", dir.listFiles()!!.any { ".old" in it.name && "ㄏㄨㄟˋ" in it.readText() })
    }

    @Test fun nothingIsDeletedWhenTheSaveFails() {
        val emo = EmoticonStore(dir); val name = emo.addSticker(byteArrayOf(1, 2, 3))!!
        val clip = ClipboardStore(f("clipboard.json")); clip.add("甲"); clip.add("乙")
        val m = UserPhraseModel(f("learned.txt")); m.record(nihao, "妳好"); m.flush()
        restart()
        diskFull {
            assertFalse("要知道沒刪成功", emo.removeSticker(name))
            assertFalse(clip.clearUnpinned())
            assertFalse(clip.remove(clip.items[0].id))
            assertNotNull(m.reset())
            assertNull("沒存成功不能說加好了", emo.addSticker(byteArrayOf(4)))
        }
        assertTrue(name in emo.stickers && emo.stickerFile(name)!!.exists())
        assertEquals(1, File(dir, "stickers").listFiles()!!.size)
        assertEquals(2, clip.items.size)
        assertEquals(1, m.pickCount(nihao, "妳好"))
        restart()
        assertEquals(2, ClipboardStore(f("clipboard.json")).items.size)
        assertTrue(name in EmoticonStore(dir).stickers)
        assertEquals(1, UserPhraseModel(f("learned.txt")).pickCount(nihao, "妳好"))
    }

    @Test fun quietSaveIsRetriedAndReported() {
        val said = java.util.concurrent.atomic.AtomicInteger()
        SavedFile.onProblem = { said.incrementAndGet() }
        val clip = ClipboardStore(f("clipboard.json"))
        diskFull { clip.add("甲"); SavedFile.flush(); clip.add("乙"); SavedFile.flush() }
        SavedFile.onProblem = null
        assertEquals("同一次問題只說一次", 1, said.get())
        clip.add("丙")
        restart()
        assertEquals(3, ClipboardStore(f("clipboard.json")).items.size)
    }

    @Test fun deletedThingsAreNotInTheBackup() {
        val clip = ClipboardStore(f("clipboard.json")); clip.add("密碼一二三"); clip.add("乙")
        SavedFile.flush()
        assertTrue(clip.remove(clip.items.first { it.text == "密碼一二三" }.id))
        SavedFile.flush()
        assertFalse(kept.contains("密碼一二三"))
    }

    /** 鍵盤被系統關掉又重開：舊的那份不能再把新的蓋掉 */
    @Test fun anOldKeyboardInstanceCannotOverwriteTheNewOne() {
        val old = UserPhraseModel(f("learned.txt")); old.record(nihao, "妳好")
        val new = UserPhraseModel(f("learned.txt"))
        assertEquals("還沒寫完的也要帶過來", 1, new.pickCount(nihao, "妳好"))
        new.record(nihao, "你好"); new.flush()
        old.record(nihao, "擬好"); old.flush(); new.flush()
        // 舊的那份後來才記的也是使用者選的字：由新的那份存，三個都在
        assertEquals(listOf("你好", "妳好", "擬好").sorted(), UserPhraseModel(f("learned.txt")).phrases(nihao).sorted())
    }

    private fun <T> quickRetry(body: () -> T): T { UserPhraseModel.retryAfterMs = 0; try { return body() } finally { UserPhraseModel.retryAfterMs = 10_000 } }
    /** 裝成「檔案在，但是讀不到」：換成同名的資料夾。回傳「解開」 */
    private fun lock(file: java.io.File): () -> Unit {
        val away = java.io.File(file.path + ".away"); assertTrue(file.renameTo(away)); assertTrue(java.io.File(file, "x").mkdirs())
        return { file.deleteRecursively(); assertTrue(away.renameTo(file)) }
    }

    /** 開的時候讀不到，這段時間又記了新的：讀得到之後兩邊都在，原本的檔案中間一個字都沒變 */
    @Test fun learnedWordsAreMergedAfterTheFileComesBack() = quickRetry {
        val file = f("learned.txt")
        UserPhraseModel(file).apply { repeat(3) { record(nihao, "妳好") }; flush() }
        val before = file.readText(); val unlock = lock(file)
        val m = UserPhraseModel(file)
        m.record(nihao, "你號"); m.record(nihao, "妳好"); m.flush()
        assertNotNull(m.saveProblem)
        unlock(); assertEquals(before, file.readText())
        m.record(nihao, "你號"); m.flush()
        assertNull(m.saveProblem)
        val again = UserPhraseModel(file)
        assertEquals(4, again.pickCount(nihao, "妳好")); assertEquals(2, again.pickCount(nihao, "你號"))
        assertTrue("後來記的比較新", again.recency(nihao, "你號") > again.recency(nihao, "妳好"))
    }

    /** 主檔不見、備份在但讀不到：不能從空的開始把它蓋掉 */
    @Test fun anUnreadableBackupIsNotTreatedAsMissing() = quickRetry {
        val file = f("learned.txt"); val bak = SafeFile.backup(file)
        UserPhraseModel(file).apply { record(nihao, "妳好"); flush() }
        UserPhraseModel(file).flush()
        assertTrue(bak.isFile && file.delete())
        val unlock = lock(bak)
        val m = UserPhraseModel(file); m.record(nihao, "你號"); m.flush()
        assertFalse(file.exists()); unlock()
        m.record(nihao, "你號"); m.flush()
        assertEquals(1, UserPhraseModel(file).pickCount(nihao, "妳好")); assertEquals(2, UserPhraseModel(file).pickCount(nihao, "你號"))
    }

    /** 整份看不懂：改名留著，不能直接蓋掉 */
    @Test fun aCompletelyBrokenFileIsSetAside() {
        val file = f("learned.txt"); file.writeText("這不是學習紀錄")
        UserPhraseModel(file).apply { record(nihao, "妳好"); flush() }
        assertTrue(file.parentFile!!.listFiles()!!.any { it.name.startsWith("learned.txt.old") && it.readText() == "這不是學習紀錄" })
        assertEquals(1, UserPhraseModel(file).pickCount(nihao, "妳好"))
    }

    /** 移除過的詞：主檔壞了改用舊備份時也不能跑回來 */
    @Test fun aRemovedWordDoesNotComeBackFromTheBackup() {
        val file = f("learned.txt")
        UserPhraseModel(file).apply { record(nihao, "妳好"); record(nihao, "你號"); flush() }
        UserPhraseModel(file).apply { block("妳好"); flush() }
        SafeFile.backup(file).writeText(file.readText().substringBefore("#end") + "$nihao\t妳好\t5\t9\t2\n" + "#end\t" + (file.readText().lines().count { it.contains('\t') }))
        file.writeText("壞掉\n")
        val m = UserPhraseModel(file)
        assertEquals(0, m.pickCount(nihao, "妳好")); assertTrue(m.isBlocked("妳好")); assertEquals(1, m.pickCount(nihao, "你號"))
    }

    /** 鍵盤重開，舊的那份還有排著沒記的：新的那份要收到，而且新的已經記的也都在 */
    @Test fun wordsFromTheOldKeyboardAreNotLost() {
        val file = f("learned.txt")
        val old = UserPhraseModel(file); old.record(nihao, "妳好"); old.flush()
        val new = UserPhraseModel(file)
        val a = Thread { repeat(200) { old.record(nihao, "你號") } }; val b = Thread { repeat(200) { new.record(nihao, "擬好") } }
        a.start(); b.start(); a.join(); b.join()
        assertNotNull("舊的不能清掉新的", old.reset())
        assertEquals(1, new.pickCount(nihao, "妳好")); assertEquals(200, new.pickCount(nihao, "你號")); assertEquals(200, new.pickCount(nihao, "擬好"))
        new.flush()
        assertEquals(200, UserPhraseModel(file).pickCount(nihao, "你號"))
    }

    /** 備份刪不掉：清除要說沒有清乾淨，不能說好了 */
    @Test fun resetSaysSoWhenTheBackupCannotBeRemoved() {
        val file = f("learned.txt"); val bak = SafeFile.backup(file)
        val m = UserPhraseModel(file); m.record(nihao, "妳好"); m.flush()
        bak.delete(); java.io.File(bak, "x").mkdirs()
        assertNotNull(m.reset())
        bak.deleteRecursively()
        assertNull(m.reset()); m.flush(); assertEquals(0, UserPhraseModel(file).pickCount(nihao, "妳好"))
    }

    /** 鍵盤連續重開兩次，中間那個一個字都沒打：舊的交過來的也要在 */
    @Test fun wordsSurviveTwoReopensInARow() {
        val file = f("learned.txt")
        val old = UserPhraseModel(file)
        val middle = UserPhraseModel(file)
        old.record(nihao, "妳好")
        val last = UserPhraseModel(file)
        assertEquals(1, last.pickCount(nihao, "妳好")); last.flush()
        assertEquals(1, UserPhraseModel(file).pickCount(nihao, "妳好")); assertNotNull(middle)
    }

    /** 收起來之後就沒再打開：舊的交過來、還沒記的也要存進檔案 */
    @Test fun wordsHandedToAnIdleKeyboardAreSaved() {
        val file = f("learned.txt")
        val old = UserPhraseModel(file); val idle = UserPhraseModel(file)
        old.record(nihao, "妳好"); idle.keepSafe(); idle.flush()
        assertTrue(file.exists() && file.readText().contains("妳好"))
    }

    /** 存不進去的時候鍵盤重開，之後又存得進去了：那段時間記的要在 */
    @Test fun wordsLearnedWhileTheDiskWasFullMoveToTheNextKeyboard() {
        val file = f("learned.txt")
        val old = UserPhraseModel(file); old.record(nihao, "妳好"); old.flush()
        val new = diskFull { repeat(3) { old.record(nihao, "你號") }; old.flush(); UserPhraseModel(file) }
        new.record(nihao, "妳好"); new.flush()
        val m = UserPhraseModel(file)
        assertEquals(3, m.pickCount(nihao, "你號")); assertEquals(2, m.pickCount(nihao, "妳好"))
    }

    /** 主檔是空的（以前的事故留下的）、備份在但暫時讀不到：不能當成「沒有學過」從空的寫 */
    @Test fun anEmptyMainWithAnUnreadableBackupWaits() = quickRetry {
        val file = f("learned.txt"); val bak = SafeFile.backup(file)
        UserPhraseModel(file).apply { repeat(4) { record(nihao, "妳好") }; flush() }
        UserPhraseModel(file).flush(); assertTrue(bak.isFile)
        file.writeText("")
        val unlock = lock(bak)
        val m = UserPhraseModel(file); m.record(nihao, "你號"); m.flush()
        assertEquals("還不知道備份裡有什麼，不能寫", "", file.readText())
        unlock(); m.record(nihao, "你號"); m.flush()
        val again = UserPhraseModel(file)
        assertEquals(4, again.pickCount(nihao, "妳好")); assertEquals(2, again.pickCount(nihao, "你號"))
    }
}
