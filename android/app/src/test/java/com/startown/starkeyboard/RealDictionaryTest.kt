package com.startown.starkeyboard

import com.startown.starkeyboard.core.Bopomofo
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

    /** 四個種子，每個一萬鍵。要跑更久：-Dkeys=50000 */
    private fun run(seed: Long) {
        val r = java.util.Random(seed)
        report("REAL 種子 $seed", stress(seed, (System.getProperty("keys") ?: "10000").toInt(), {
            val line = lines[r.nextInt(lines.size)].split(" ")
            // 一半照聲調打，一半不打聲調
            if (r.nextBoolean()) line.joinToString("") else line.joinToString("") { s -> s.filter { Bopomofo.TONES.indexOf(it) < 0 } }
        }, longest = 30))
    }

    @Test fun tenThousandKeysSeed5() = run(5)
    @Test fun tenThousandKeysSeed6() = run(6)
    @Test fun tenThousandKeysSeed7() = run(7)
    @Test fun tenThousandKeysSeed8() = run(8)
}
