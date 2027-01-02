package com.startown.starkeyboard

import com.startown.starkeyboard.core.Bopomofo
import com.startown.starkeyboard.ime.*
import com.startown.starkeyboard.core.*
import android.view.inputmethod.EditorInfo
import com.startown.starkeyboard.core.ZhuyinEngine
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/** 用真的字典（打包時放進 App 的那一份）亂打。電腦上沒有字典時略過，雲端打包一定有 */
class RealDictionaryTest : KeyboardHarness() {
    private val real = File("src/main/assets/zhuyin.sqlite")

    override fun makeDictionary(f: File) {
        assumeTrue("沒有 ${real.absolutePath}", real.exists())
        real.copyTo(f, true)
    }

    private val lines = """
        ㄘㄨㄥˊ ㄋㄚˋ ㄍㄜ˙ ㄌㄨˋ ㄎㄡˇ ㄧㄡˋ ㄓㄨㄢˇ
        ㄕㄨㄟˋ ㄅㄨˋ ㄓㄠˊ ㄚ
        ㄓㄠˇ ㄅㄨˊ ㄉㄠˋ ㄊㄧㄥˊ ㄔㄜ ㄨㄟˋ
        ㄎㄨㄞˋ ㄉㄧㄢˇ ㄑㄩˋ ㄕㄨㄟˋ ㄐㄩㄝˊ
        ㄨㄛˇ ㄗㄞˋ ㄇㄣˊ ㄎㄡˇ
        ㄗㄠˇ ㄢ ㄐㄧㄣ ㄊㄧㄢ ㄏㄠˇ ㄌㄥˇ
        ㄓㄜˋ ㄐㄧㄢˋ ㄧ ㄈㄨˊ ㄏㄠˇ ㄎㄢˋ ㄇㄚ˙
        ㄨㄞˋ ㄇㄧㄢˋ ㄒㄧㄚˋ ㄩˇ ㄌㄜ˙
        ㄏㄨㄢˋ ㄒㄧㄠˇ ㄧ ㄏㄠˋ ㄕˋ ㄕˋ ㄎㄢˋ
        ㄨㄛˇ ㄨㄤˋ ㄐㄧˋ ㄉㄞˋ ㄧㄠˋ ㄕˇ ㄌㄜ˙
        ㄕㄥˋ ㄒㄧㄚˋ ㄗㄨㄟˋ ㄏㄡˋ ㄧ ㄐㄧㄢˋ
        ㄒㄧㄝˋ ㄒㄧㄝˋ ㄋㄧˇ ㄓㄣ ㄏㄠˇ
        ㄋㄚˋ ㄐㄧㄚ ㄉㄧㄢˋ ㄍㄨㄢ ㄇㄣˊ ㄌㄜ˙
        ㄋㄧˇ ㄗㄞˋ ㄋㄚˇ ㄌㄧˇ
        ㄓㄜˋ ㄐㄧㄢ ㄘㄢ ㄊㄧㄥ ㄧㄠˋ ㄆㄞˊ ㄉㄨㄟˋ
        ㄗㄞˋ ㄌㄧㄤˇ ㄓㄢˋ ㄐㄧㄡˋ ㄉㄠˋ ㄌㄜ˙
        ㄏㄠˇ ㄔ ㄉㄠˋ ㄅㄨˋ ㄒㄧㄥˊ
        ㄏㄠˇ ㄐㄧˇ ㄛ
        ㄏㄨㄟˋ ㄅㄨˊ ㄏㄨㄟˋ ㄊㄞˋ ㄒㄧㄢˊ
        ㄅㄤ ㄨㄛˇ ㄇㄞˇ ㄧ ㄅㄟ ㄌㄩˋ ㄔㄚˊ
        ㄈㄨˊ ㄨˋ ㄊㄞˋ ㄉㄨˋ ㄏㄣˇ ㄔㄚ
        ㄉㄨㄛ ㄕㄠˇ ㄑㄧㄢˊ ㄨㄛˇ ㄓㄨㄢˇ ㄍㄟˇ ㄋㄧˇ
        ㄋㄧˇ ㄧㄡˇ ㄎㄨㄥ ㄉㄜ˙ ㄕˊ ㄏㄡˋ ㄉㄚˇ ㄍㄟˇ ㄨㄛˇ
        ㄒㄧㄚˋ ㄘˋ ㄏㄨㄢˋ ㄨㄛˇ ㄑㄧㄥˇ ㄋㄧˇ
    """.trim().lines().map { it.trim() }

    /** 選過「動物、食物、是我」之後，打 ㄉㄨ、ㄕㄨ、ㄕㄨㄛ 還是一個字（iPhone 回報過；安卓不拆，留著防以後改壞） */
    @Test fun learnedWordsDoNotBreakASyllableApart() {
        attach(Field())
        val e = get<ZhuyinEngine>("engine")
        for (w in listOf(listOf("ㄉㄨㄥˋ", "ㄨˋ") to "動物", listOf("ㄕˊ", "ㄨˋ") to "食物", listOf("ㄕˋ", "ㄨㄛˇ") to "是我")) repeat(3) { e.learn(w.first, w.second) }
        for ((keys, want) in listOf("ㄕㄨ" to "書", "ㄕㄨㄛ" to "說", "ㄨㄛㄑㄩㄎㄢㄕㄨ" to "我去看書", "ㄕˊㄨˋ" to "食物", "ㄕˋㄨㄛˇ" to "是我")) {
            for (c in keys) press(KeyAction.Zhuyin(c)); settle()
            val list = e.candidates(get<ZhuyinComposer>("composer").readings).map { it.text }
            assertEquals(keys, want, list.first())
            repeat(8) { press(KeyAction.Backspace) }; settle()
        }
    }

    /** 四個種子，每個一萬鍵。要跑更久：-Dkeys=50000 */
    private fun run(seed: Long, keys: Int = (System.getProperty("keys") ?: "10000").toInt(), slowAt: Set<Int> = emptySet()) {
        val r = java.util.Random(seed)
        report("REAL 種子 $seed", stress(seed, keys, {
            val line = lines[r.nextInt(lines.size)].split(" ")
            // 一半照聲調打，一半不打聲調
            if (r.nextBoolean()) line.joinToString("") else line.joinToString("") { s -> s.filter { Bopomofo.TONES.indexOf(it) < 0 } }
        }, longest = 30, slowAt = slowAt))
    }

    /** 拼音、假名一直打不送出：滿 60 個字母會先送前面，不能把一個音切成兩半，送出的加剩下的一個字都不能少 */
    @Test fun sixtyLettersNeverCutASoundInHalf() {
        for ((word, n) in listOf("zhongguo" to 2, "hao" to 1, "xian" to 1, "nihao" to 2)) for (lead in listOf("", "hen")) {
            attach(Field()); set("mode", InputMode.PINYIN)
            val count = 130 / word.length
            for (c in lead + word.repeat(count)) { press(KeyAction.Pinyin(c)); settle(); assertTrue("一直沒送出", get<String>("pinyinBuffer").length < 70) }
            assertTrue(field.sent.isNotEmpty())
            press(KeyAction.Text("，")); settle(); settle()
            assertFalse("${lead}…$word → ${field.text}", field.text.any { it in 'a'..'z' })
            assertEquals("${lead}…$word → ${field.text}", count * n + (if (lead.isEmpty()) 0 else 1) + 1, field.text.length)
        }
        attach(Field()); set("mode", InputMode.ENGLISH)
        for (c in "konnichiha".repeat(3) + "kya" + "konnichiha".repeat(20)) press(KeyAction.Romaji(c))
        assertTrue(get<String>("kanaBuffer").length < 60)
        press(KeyAction.Return); settle()
        assertEquals("こんにちは".repeat(3) + "きゃ" + "こんにちは".repeat(20), field.text)
    }

    /** 種子 5 第 20 步剛好是「換輸入框」，雲端慢的時候字典還沒查好：注音曾經留在文章裡。這裡讓它一定卡住 */
    @Test fun seed5LeavesBeforeTheLookupIsDone() {
        for (n in 1..3) {
            // 每輪都從一樣的樣子開始：前一輪學到的字會讓後面按到的東西不同，第 20 步就不一定還有字
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear(); assertNull(get<ZhuyinEngine>("engine").resetLearning()); attach(Field())
            run(5, keys = 21, slowAt = setOf(20))
            assertTrue("第 20 步要真的有收起來", parkedTimes > 0); parkedTimes = 0
        }
    }

    @Test fun tenThousandKeysSeed5() = run(5)
    @Test fun tenThousandKeysSeed6() = run(6)
    @Test fun tenThousandKeysSeed7() = run(7)
    @Test fun tenThousandKeysSeed8() = run(8)

    /** 一句一句打進輸入框、按送出，和答案比。格式：句子<Tab>每個字的注音<Tab>分類。回傳每一題的對錯和錯幾個字，不含內容 */
    private fun sentences(name: String, file: File, tones: Boolean): List<String> {
        val rows = file.readLines().filter { it.isNotBlank() }.map { it.trimEnd('\r').split("\t") }
        val groups = java.util.TreeMap<String, IntArray>()
        var chars = 0; var wrong = 0; var right = 0
        val result = rows.mapIndexed { n, row ->
            val sentence = row[0]; val readings = row[1].trim().split(" ")
            assertEquals("第 ${n + 1} 行的字數和注音數不一樣", sentence.codePointCount(0, sentence.length), readings.size)
            assertNull(get<ZhuyinEngine>("engine").resetLearning())   // 前一句不能影響這一句
            attach(Field())
            ime.onStartInputView(EditorInfo(), false)
            for (r in readings) {
                for (c in r) if (tones || Bopomofo.TONES.indexOf(c) < 0) { key(c); clock(150) }
                if (tones && r.none { Bopomofo.TONES.indexOf(it) >= 0 }) { call("space"); clock(150) }
            }
            settle()
            call("commitAll", false); settle()
            val off = distance(field.sent, sentence)
            chars += sentence.length; wrong += off; if (off == 0) right++
            if (row.size > 2) groups.getOrPut(row[2]) { IntArray(2) }.let { it[1]++; if (off == 0) it[0]++ }
            (if (off == 0) "OK" else "BAD") + "\t" + off
        }
        val label = "ANDROID blind $name tones=${if (tones) "yes" else "no"}"
        println("$label sentences=${rows.size} commit_exact=%.3f commit_chars=%.3f".format(right.toDouble() / rows.size, 1 - wrong.toDouble() / chars))
        for ((g, n) in groups) println("$label $g ${n[0]}/${n[1]}")
        return result
    }

    private fun distance(a: String, b: String): Int {
        var row = IntArray(b.length + 1) { it }
        for (i in a.indices) {
            val next = IntArray(b.length + 1); next[0] = i + 1
            for (j in b.indices) next[j + 1] = minOf(if (a[i] == b[j]) row[j] else row[j] + 1, row[j + 1] + 1, next[j] + 1)
            row = next
        }
        return row[b.length]
    }

    /** 別人封存的驗收句，用 tools/blind_check.sh 跑。只印總分，不印哪一句、不印內容 */
    @Test fun sentenceFile() {
        val env = System.getenv()
        val file = env["SWEEP_FILE"]
        assumeTrue("沒有指定外部句子檔", file != null)
        // 題數、分類數要剛好：少一題或空檔都不能算過
        val rows = File(file!!).readLines().filter { it.isNotBlank() }
        val kinds = rows.mapNotNull { it.trimEnd('\r').split("\t").getOrNull(2) }.toSet().size
        if (rows.isEmpty() || env["SWEEP_COUNT"]?.let { it.toInt() != rows.size } == true || env["SWEEP_GROUPS"]?.let { it.toInt() != kinds } == true)
            fail("題數或分類數不對：${rows.size} 句、$kinds 類")
        for (tones in listOf(true, false)) {
            val now = sentences("external", File(file), tones)
            val name = "android-${if (tones) "tones" else "plain"}.tsv"
            env["SWEEP_BASE"]?.let { File(it, name) }?.takeIf { it.exists() }?.let { old ->
                fun rank(s: String) = s.split("\t").let { (if (it[0] == "OK") 0 else 1000) + it[1].toInt() }
                val pairs = old.readLines().zip(now).map { (a, b) -> rank(b) - rank(a) }
                println("ANDROID blind external tones=$tones 和另一版比 better=${pairs.count { it < 0 }} worse=${pairs.count { it > 0 }} same=${pairs.count { it == 0 }}")
            }
            env["SWEEP_OUT"]?.let { File(it, name).writeText(now.joinToString("\n")) }
        }
    }

    /** 工具自己的檢查：成績裡不能有句子 */
    @Test fun sentenceReportHasNoContent() {
        val f = File.createTempFile("sentences", ".txt")
        f.writeText("你好嗎\tㄋㄧˇ ㄏㄠˇ ㄇㄚ˙\t聊天\r\n今天天氣很好\tㄐㄧㄣ ㄊㄧㄢ ㄊㄧㄢ ㄑㄧˋ ㄏㄣˇ ㄏㄠˇ\t聊天\n")
        val out = sentences("self", f, true)
        assertEquals(listOf("OK\t0", "OK\t0"), out)
    }
}
