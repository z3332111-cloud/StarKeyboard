package com.startown.starkeyboard

import com.startown.starkeyboard.core.*
import org.junit.Assert.*
import org.junit.Test

/** 選字學習：該合成一個詞的要合，換輸入框、移游標、刪字之後不能亂合 */
class PickMemoryTest {
    private val guo = "ㄍㄨㄛˊ"
    private val jia = "ㄐㄧㄚ"
    private fun engine() = ZhuyinEngine(MemoryPhraseSource(listOf(
        Triple(guo, "國", -3.0), Triple(jia, "家", -3.0), Triple(jia, "加", -3.2), Triple("ㄒㄧㄚˋ", "夏", -4.0), Triple("ㄒㄧㄚˋ", "下", -3.0),
    )), UserPhraseModel(null))
    private fun one(text: String) = Candidate(text, 1, Candidate.Kind.PHRASE)

    @Test fun joiningAcrossWhatHappensInTheApp() {
        class Case(val name: String, val before: String?, val joined: Boolean, val happens: (PickMemory) -> Unit)
        for (c in listOf(
            Case("App 還沒更新", "", true) {},
            Case("更新了", "國", true) { it.noticed("國") },
            Case("看到之後整欄清空", "", false) { it.noticed("國"); it.noticed("") },
            Case("看到之後游標移到別處", "別的字", false) { it.noticed("國") },
            Case("沒看到更新就移走", "別的字", false) {},
            Case("從來看不到前文", null, true) { it.noticed(null) },
            Case("換輸入框、刪字、移游標", null, false) { it.breakWord() },
        )) {
            val e = engine()
            val m = PickMemory { e }
            val first = if (c.before == null) null else ""
            m.start()
            m.beforePick(first)
            m.pick(1, one("國"), listOf(guo, jia), "國", learn = true, rest = true, before = first)
            c.happens(m)
            m.beforePick(c.before)
            m.pick(1, one("家"), listOf(jia), "家", learn = true, rest = false, before = c.before)
            assertEquals(c.name, c.joined, e.userModel.hasExact("$guo-$jia", "國家"))
            assertTrue(c.name + "：單一個字照常學", e.userModel.hasExact(jia, "家"))
        }
    }

    @Test fun separatelyTypedCharactersJoinOnlyWhenAdjacent() {
        for ((before, joined) in listOf("夏" to true, "夏天" to false)) {
            val e = engine()
            val m = PickMemory { e }
            for (b in listOf("", before)) {
                m.start()
                m.beforePick(b)
                m.pick(1, one("夏"), listOf("ㄒㄧㄚˋ"), "夏", learn = true, rest = false, before = b)
            }
            assertEquals(before, joined, e.userModel.hasExact("ㄒㄧㄚˋ-ㄒㄧㄚˋ", "夏夏"))
        }
    }

    @Test fun wordsSentWithoutPickingNeverBeatPickedOnes() {
        val e = engine()
        val m = PickMemory { e }
        m.start(); m.beforePick(""); m.pick(1, one("加"), listOf(jia), "加", learn = true, rest = false, before = "")
        repeat(10) { m.start(); m.commit(listOf(jia), "家") }
        assertEquals("自己點過一次的，不會被自動記的蓋過", "加", e.candidates(listOf(jia)).first { it.text.length == 1 }.text)
    }

    @Test fun pickingSomeAndSendingTheRestLearnsTheWholeWord() {
        val e = engine()
        val m = PickMemory { e }
        m.start(); m.beforePick("")
        m.pick(0, one("國"), listOf(guo, jia), "國", learn = true, rest = true, before = "")
        m.beforePick("國")
        m.commit(listOf(jia), "家")
        assertEquals(LearnTier.ACCEPTED, e.userModel.tier("$guo-$jia", "國家"))
    }
}
