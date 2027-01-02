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

    @Test fun tenThousandKeys() {
        val r = java.util.Random(5)
        report("REAL", stress(5, (System.getProperty("keys") ?: "10000").toInt(), {
            val line = lines[r.nextInt(lines.size)].split(" ")
            // 一半照聲調打，一半不打聲調
            if (r.nextBoolean()) line.joinToString("") else line.joinToString("") { s -> s.filter { Bopomofo.TONES.indexOf(it) < 0 } }
        }, longest = 30))
    }
}
