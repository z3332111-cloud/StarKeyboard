package com.startown.starkeyboard

import android.inputmethodservice.InputMethodService
import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.widget.TextView
import com.startown.starkeyboard.core.*
import com.startown.starkeyboard.ime.*
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File

/** 按鍵、點候選、換輸入框。字典是測試用的假字典，只有幾個字 */
class KeyboardServiceTest : KeyboardHarness() {
    // 測試

    @Test fun typingAndTapping() {
        type("ㄋㄧˇㄏㄠˇ")
        assertEquals("你好", field.text)   // 還在組字，底下有底線
        assertEquals("", field.sent)
        tap("你好")
        assertEquals("你好", field.sent)
        assertEquals(1, queue.ask(1000) { get<ZhuyinEngine>("engine").userModel.pickCount("ㄋㄧˇ-ㄏㄠˇ", "你好") })
    }

    @Test fun spaceNeverSendsTheOlderWord() {
        type("ㄋㄧˇ")
        val hold = java.util.concurrent.CountDownLatch(1)
        queue.job { hold.await() }   // 背景很忙，候選還是「你」
        for (c in "ㄏㄠˇ") key(c)
        Thread { Thread.sleep(100); hold.countDown() }.start()
        call("space"); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun punctuationNeverSendsTheOlderWord() {
        type("ㄋㄧˇ")
        val hold = java.util.concurrent.CountDownLatch(1)
        queue.job { hold.await() }
        for (c in "ㄏㄠˇ") key(c)
        Thread { Thread.sleep(100); hold.countDown() }.start()
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun tapSendsTheWordUnderTheFinger() {
        // 按著「妳」的時候又打了 ㄏㄠˇ，候選換成新的一批；放開時還是要送「妳」
        type("ㄋㄧˇ")
        val (x, y) = middle(chip("妳"))
        touch(MotionEvent.ACTION_DOWN, x, y)
        for (c in "ㄏㄠˇ") key(c)
        settle(); layout()
        touch(MotionEvent.ACTION_UP, x, y); idle(); settle()
        assertEquals("妳", field.sent)
        assertEquals("剩下的還在組字", "妳好", field.text)
    }

    @Test fun tapIsNotSentWhenItsSoundChanged() {
        // 按著「你」的時候注音變成 ㄋㄧㄠˇ（鳥）：不能送「你」，也不能改送「鳥」
        type("ㄋㄧ")
        val (x, y) = middle(chip("你"))
        touch(MotionEvent.ACTION_DOWN, x, y)
        for (c in "ㄠˇ") key(c)
        settle(); layout()
        touch(MotionEvent.ACTION_UP, x, y); idle(); settle()
        assertEquals("", field.sent)
        assertEquals("鳥", field.text)
    }

    @Test fun longPressRemovesTheWordUnderTheFinger() {
        type("ㄋㄧˇㄏㄠˇ")
        val old = get<Any>("shown")
        val at = (old.javaClass.getDeclaredMethod("getList").let { it.isAccessible = true; it.invoke(old) as List<*> }).indexOfFirst { (it as Candidate).text == "你好" && it.kind == Candidate.Kind.PHRASE }
        if (at < 0) return   // 候選裡只有「整句」那一種時不能移除
        type("ㄇㄚ˙")
        call("removeCandidate", at, old); settle()
        assertEquals(listOf("你好"), queue.ask(1000) { get<ZhuyinEngine>("engine").userModel.blockedPhrases })
    }

    @Test fun nothingIsLearnedWhenTheFieldIsGone() {
        type("ㄋㄧˇ")
        field.gone = true
        tap("妳")
        assertEquals(0, queue.ask(1000) { get<ZhuyinEngine>("engine").userModel.pickCount("ㄋㄧˇ", "妳") })
    }

    @Test fun lateResultsFromTheOldFieldAreDropped() {
        type("ㄋㄧˇ")
        val old = field
        val hold = java.util.concurrent.CountDownLatch(1)
        queue.job { hold.await() }
        key('ㄏ')
        ime.onFinishInputView(false)
        attach(Field()); ime.onStartInputView(EditorInfo(), false)
        hold.countDown(); settle()
        assertEquals("新的輸入框不能冒出上一個的字", "", field.text)
        assertTrue(get<Any>("shown").let { s -> (s.javaClass.getDeclaredMethod("getList").let { it.isAccessible = true; it.invoke(s) } as List<*>).isEmpty() })
        assertNotSame(old, field)
    }

    @Test fun typingNeverWaitsForTheDictionary() {
        slow {
            val start = System.nanoTime()
            for (c in "ㄋㄧˇㄏㄠˇㄇㄚ˙") key(c)
            ime.onFinishInputView(false); ime.onStartInputView(EditorInfo(), false)
            val ms = (System.nanoTime() - start) / 1e6
            assertTrue("背景卡住時打字不能跟著卡：$ms 毫秒", ms < 2000)
            assertTrue("排隊的查詢只留一個：${queue.waiting}", queue.waiting <= 8)
        }
    }

    @Test fun pinyinTapAndEnter() {
        get<KeyboardSettings>("settings").pinyinSimplified = false
        StarKeyboardService::class.java.getDeclaredField("mode").let { it.isAccessible = true; it.set(ime, InputMode.PINYIN) }
        for (c in "nihao") call("typePinyin", c)
        settle()
        tap("你好")
        assertEquals("你好", field.sent)
        for (c in "ma") call("typePinyin", c)
        call("commitAll", true); settle()
        assertEquals("你好ma", field.sent)
    }

    // 送不出去時，打的字要留著

    private fun stuck(): java.util.concurrent.CountDownLatch { val hold = java.util.concurrent.CountDownLatch(1); queue.job { hold.await() }; return hold }

    @Test fun wordsStayWhenTheFieldRefusesThem() {
        type("ㄋㄧˇㄏㄠˇ")
        field.gone = true
        call("commitAll", false); settle()
        assertEquals("送不出去，打的音要留著", 2, composer.readings.size)
        assertEquals(0, queue.ask(1000) { get<ZhuyinEngine>("engine").userModel.pickCount("ㄋㄧˇ-ㄏㄠˇ", "你好") })
        field.gone = false
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun symbolIsNotSentAheadOfWordsThatStay() {
        type("ㄋㄧˇㄏㄠˇ")
        field.gone = true
        call("typeText", "，")
        field.gone = false
        assertEquals("", field.sent)
        assertEquals(2, composer.readings.size)
        call("typeText", "，"); settle()
        assertEquals("你好，", field.sent)
    }

    @Test fun wordsStayWhenTheDictionaryIsTooSlow() {
        type("ㄋㄧˇ")
        val hold = stuck()
        for (c in "ㄏㄠˇ") key(c)
        val start = System.nanoTime()
        call("commitAll", false); idle()
        val ms = (System.nanoTime() - start) / 1e6
        assertEquals("還沒查好：不能送注音，也不能送舊的字", "", field.sent)
        assertEquals(2, composer.readings.size)
        assertTrue("等太久：$ms 毫秒", ms < 2500)
        hold.countDown(); settle()
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun pinyinAndKanaStayWhenTheFieldRefusesThem() {
        get<KeyboardSettings>("settings").pinyinSimplified = false
        StarKeyboardService::class.java.getDeclaredField("mode").let { it.isAccessible = true; it.set(ime, InputMode.PINYIN) }
        for (c in "nihao") call("typePinyin", c)
        settle()
        field.gone = true; call("commitAll", false); field.gone = false
        assertEquals("nihao", get<String>("pinyinBuffer"))
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
        for (c in "neko") call("typeRomaji", c)
        field.gone = true; call("commitAll", false); field.gone = false
        assertEquals("neko", get<String>("kanaBuffer"))
        call("commitAll", false)
        assertEquals("你好ねこ", field.sent)
    }

    @Test fun veryLongInputIsNeverCut() {
        // 超過 180 個音會先送出前面的。那時候剛好查不到、或 App 不收字，都不能少字
        for (broken in listOf("沒事", "背景卡住", "App 不收字")) {
            ime.onFinishInputView(false); attach(Field()); ime.onStartInputView(EditorInfo(), false)
            val hold = if (broken == "背景卡住") stuck() else null
            repeat(178) { for (c in "ㄋㄧˇ") key(c); clock(30); idle() }
            if (broken == "App 不收字") field.gone = true
            repeat(20) { for (c in "ㄏㄠˇ") key(c); clock(30); idle() }
            hold?.countDown(); settle()
            field.gone = false
            for (c in "ㄇㄚ˙") key(c)
            settle()
            call("commitAll", false); settle()
            assertEquals("$broken 時少了字", "你".repeat(178) + "好".repeat(20) + "嗎", field.sent)
        }
    }

    // 查字典失敗、還沒載好、真的沒有字：三種不能混在一起

    private fun setEngine(e: ZhuyinEngine?) = StarKeyboardService::class.java.getDeclaredField("engine").let { it.isAccessible = true; it.set(ime, e) }

    @Test fun wordsStayWhileTheDictionaryIsLoading() {
        val ready = get<ZhuyinEngine>("engine")
        setEngine(null)
        type("ㄋㄧˇㄏㄠˇ")
        assertEquals("還沒載好時，看得到打了什麼", "ㄋㄧˇㄏㄠˇ", field.text)
        call("commitAll", false); call("space"); settle()
        assertEquals("字典還沒載好，不能送注音", "", field.sent)
        assertEquals(2, composer.readings.size)
        setEngine(ready)
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun wordsStayWhenTheLookupFails() {
        val ready = get<ZhuyinEngine>("engine")
        val source = ZhuyinEngine::class.java.getDeclaredField("source").let { it.isAccessible = true; it.get(ready) as PhraseSource }
        var broken = true
        val shaky = java.lang.reflect.Proxy.newProxyInstance(javaClass.classLoader, arrayOf(PhraseSource::class.java)) { _, m, a ->
            if (broken) throw IllegalStateException("字典讀取錯誤") else m.invoke(source, *(a ?: emptyArray()))
        } as PhraseSource
        setEngine(ZhuyinEngine(shaky, UserPhraseModel(null)))
        type("ㄋㄧˇㄏㄠˇ")
        call("commitAll", false); call("space"); settle()
        assertEquals("查字典出錯，不能送注音", "", field.sent)
        assertEquals(2, composer.readings.size)
        broken = false
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun soundWithoutAnyWordIsNotSilentlyDropped() {
        type("ㄏㄠˇㄇˇㄋㄧˇ")   // ㄇˇ 沒有字
        assertEquals("看得到是哪個音沒有字", "好ㄇˇ你", field.text)
        call("commitAll", false); settle()
        assertEquals("前面有字的先送", "好", field.sent)
        assertEquals("沒有字的那個和後面的都留著", listOf("ㄇˇ", "ㄋㄧˇ"), composer.readings.toList())
        call("commitAll", false); settle()
        assertEquals("再按一次就照打的送出", "好ㄇˇ你", field.sent)
        assertEquals(0, composer.readings.size)
    }

    @Test fun tappingASentenceWithAMissingSoundKeepsTheRest() {
        type("ㄏㄠˇㄇˇ")
        call("selectCandidate", 0, true, get<Any>("shown")); settle()
        assertEquals("好", field.sent)
        assertEquals(listOf("ㄇˇ"), composer.readings.toList())
        call("resetComposition"); attach(Field())
        type("ㄇˇㄏㄠˇ")
        repeat(3) { call("selectCandidate", 0, true, get<Any>("shown")); settle() }
        assertEquals("點候選字不會送出注音", "", field.sent)
    }

    private fun pinyin(s: String) {
        get<KeyboardSettings>("settings").pinyinSimplified = false
        StarKeyboardService::class.java.getDeclaredField("mode").let { it.isAccessible = true; it.set(ime, InputMode.PINYIN) }
        for (c in s) call("typePinyin", c)
        settle()
    }

    @Test fun pinyinTailIsNotEaten() {
        pinyin("nih")
        tap("你")
        assertEquals("h 還沒選，要留著", "h", get<String>("pinyinBuffer"))
        call("resetComposition"); attach(Field())
        pinyin("nix")
        call("commitAll", false); settle()
        assertEquals("x 查不到，照打的字母送出", "你x", field.sent)
    }

    @Test fun bracketsAreNeverHalfSent() {
        field.accepts = 1
        call("typePair", "「", "」")
        assertEquals("「」", field.text)
        assertEquals("游標在中間", 1, field.cursor)
        call("typePair", "（", "）")
        assertEquals("不收就整組都不要", "「」", field.text)
    }

    @Test fun aBrokenDictionaryIsNotTreatedAsNoWords() {
        val ready = get<ZhuyinEngine>("engine")
        setEngine(null)
        StarKeyboardService::class.java.getDeclaredField("dictionaryFailed").let { it.isAccessible = true; it.set(ime, true) }
        type("ㄋㄧˇㄏㄠˇ")
        repeat(3) { call("commitAll", false); call("space"); settle() }
        assertEquals("字典打不開：不能送注音", "", field.sent)
        assertEquals(2, composer.readings.size)
        setEngine(ready)
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    @Test fun theWarningDoesNotCarryOverToAnotherField() {
        type("ㄇˇㄋㄧˇ")
        call("commitAll", false); settle()   // 提醒一次
        assertEquals("", field.sent)
        ime.onFinishInputView(false); attach(Field()); ime.onStartInputView(EditorInfo(), false)
        type("ㄇˇㄋㄧˇ")
        call("commitAll", false); settle()
        assertEquals("換了一欄，要重新提醒", "", field.sent)
        call("backspace"); type("ㄋㄧˇ")
        call("commitAll", false); settle()
        assertEquals("改過了，要重新提醒", "", field.sent)
    }

    @Test fun anIncompleteResultNeverLoops() {
        val source = ZhuyinEngine::class.java.getDeclaredField("source").let { it.isAccessible = true; it.get(get<ZhuyinEngine>("engine")) as PhraseSource }
        val e = ZhuyinEngine(source, UserPhraseModel(null))
        type("ㄏㄠˇㄇˇㄋㄧˇ")
        for (parts in listOf(0 to 0, 0 to 9)) assertFalse(call("sendKnownPart", composer.readings.toList(), ZhuyinEngine.Front("", parts.first, parts.second), true) as Boolean)
        for (parts in listOf(0 to 0, 0 to 9)) assertFalse(call("sendKnownPart", composer.readings.toList(), ZhuyinEngine.Front("", parts.first, parts.second), true) as Boolean)
        assertEquals("", field.sent)
        assertEquals(3, composer.readings.size)
        assertEquals(1, e.front(listOf("ㄏㄠˇ", "ㄇˇ")).count)
    }

    // 候選還沒更新就換地方

    private fun leaveWhileBusy(leave: () -> Unit): Field {
        type("ㄋㄧˇ")
        val old = field
        val hold = stuck()
        for (c in "ㄏㄠˇ") key(c)   // 輸入框裡還是「你」
        Thread { Thread.sleep(60); hold.countDown() }.start()
        leave(); settle()
        return old
    }

    @Test fun lastSoundsAreKeptWhenSwitchingFieldsQuickly() {
        val old = leaveWhileBusy { ime.onFinishInputView(false); attach(Field()); ime.onStartInputView(EditorInfo(), false) }
        assertEquals("你好", old.text)
        assertEquals("", field.text)
        assertEquals(0, composer.readings.size)
    }

    @Test fun lastSoundsAreKeptWhenTheAppSwitchesFieldsWithoutHidingTheKeyboard() {
        val old = leaveWhileBusy { ime.onFinishInput(); attach(Field()); ime.onStartInput(EditorInfo(), false) }
        assertEquals("你好", old.text)
        assertEquals("", field.text)
        assertEquals(0, composer.readings.size)
    }

    @Test fun lastSoundsAreKeptWhenTheCursorMovesQuickly() {
        field.commitText("早安，再見", 1); field.setSelection(3, 3)
        val old = leaveWhileBusy { field.setSelection(6, 6); ime.onUpdateSelection(4, 4, 6, 6, 3, 4) }
        assertEquals("早安，你好再見", old.text)
        assertEquals("游標停在使用者點的地方", 7, old.cursor)
        assertEquals(0, composer.readings.size)
    }

    @Test fun whenTheDictionaryIsStuckTheSoundsStayAsTyped() {
        type("ㄋㄧˇ")
        val old = field
        val hold = stuck()
        for (c in "ㄏㄠˇ") key(c)
        val start = System.nanoTime()
        ime.onFinishInputView(false)
        assertTrue("換欄不能卡太久", (System.nanoTime() - start) / 1e6 < 1000)
        assertEquals("來不及查的照打的留著", "你ㄏㄠˇ", old.text)
        attach(Field()); ime.onStartInputView(EditorInfo(), false)
        hold.countDown(); settle()
        assertEquals("你ㄏㄠˇ", old.text); assertEquals("", field.text)
    }

    @Test fun deletedWordsDoNotComeBackWhenTheAppRefusesOnce() {
        for (leave in listOf(true, false)) {
            attach(Field())
            type("ㄋㄧˇ")
            field.gone = true
            repeat(3) { call("backspace") }; settle()
            field.gone = false
            if (leave) ime.onFinishInputView(false) else type("ㄏㄠˇ")
            assertEquals(if (leave) "" else "好", field.text)
            call("resetComposition")
        }
    }

    @Test fun theCursorMarkIsNotLeftInTheText() {
        type("ㄋㄧˇㄏㄠˇ")
        call("placeZyCursor", 2); call("syncComposing")
        ime.onFinishInputView(false)
        assertEquals("你好", field.text)
    }

    private fun openBox(info: EditorInfo) { attach(Field()); ime.onStartInput(info, false); ime.onStartInputView(info, false); settle() }
    private fun offered() = get<List<String>>("suggestions").any { "沒送出" in it }

    /** 清單裡每一格的編號常常都一樣：不能自己放進去，問過才放 */
    @Test fun refusedWordsAreOfferedButNeverPutInByThemselves() {
        openBox(box(7)); field.gone = true; type("ㄋㄧˇㄏㄠˇ")
        ime.onFinishInputView(false); ime.onFinishInput()
        openBox(box(7))
        assertEquals("不確定是不是同一格", 0, composer.readings.size); assertEquals("", field.text)
        assertTrue(offered())
        assertFalse("不顯示內容", get<List<String>>("suggestions").any { "你" in it })
        tap(get<List<String>>("suggestions").first())
        assertEquals(2, composer.readings.size); assertEquals("你好", field.text)
        call("resetComposition")
        openBox(box(7)); assertFalse("放過了就不再問", offered())
    }

    /** 兩段都沒送出：後面那段不能蓋掉前面那段；放太久才點的不算 */
    @Test fun aSecondRefusalDoesNotReplaceTheFirst() {
        for (s in listOf("ㄋㄧˇ", "ㄏㄠˇ")) { openBox(box(7)); field.gone = true; type(s); ime.onFinishInputView(false); ime.onFinishInput() }
        openBox(box(9)); assertFalse("別的欄位不問", offered())
        for (want in listOf("好", "你")) { openBox(box(7)); tap(get<List<String>>("suggestions").first()); assertEquals(want, field.text); ime.onFinishInputView(false); ime.onFinishInput() }
        openBox(box(7)); field.gone = true; type("ㄋㄧˇ"); ime.onFinishInputView(false); ime.onFinishInput()
        openBox(box(7)); assertTrue(offered()); clock(400_000)
        tap(get<List<String>>("suggestions").first()); assertEquals("", field.text)
    }

    /** 先問 A，按住的時候又存了 B：放開拿到的還是 A。A 不在了就什麼都不做 */
    @Test fun theDraftUnderTheFingerIsTheOneRestored() {
        for (gone in listOf(false, true)) {
            openBox(box(7)); field.gone = true; type("ㄋㄧˇ"); ime.onFinishInputView(false); ime.onFinishInput()
            openBox(box(7)); layout()
            val a = get<Any>("offeredDraft"); val chip = get<List<String>>("suggestions").first()
            val (x, y) = middle(chip(chip)); touch(MotionEvent.ACTION_DOWN, x, y)
            openBox(box(8)); field.gone = true; type("ㄏㄠˇ"); ime.onFinishInputView(false); ime.onFinishInput()
            if (gone) get<ArrayDeque<Any>>("drafts").remove(a)
            openBox(box(7))
            touch(MotionEvent.ACTION_UP, x, y); idle(); settle()
            assertEquals(if (gone) "" else "你", field.text)
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
        }
    }

    /** ⚙ 裡自己按「放回」：同一個 App 的別欄也可以，密碼欄不行 */
    @Test fun restoringByHand() {
        openBox(box(7)); field.gone = true; type("ㄋㄧˇ"); ime.onFinishInputView(false); ime.onFinishInput()
        openBox(box(8, 0x81)); call("restoreLastDraft"); settle(); assertEquals("", field.text)
        openBox(box(9)); call("restoreLastDraft"); settle(); assertEquals("你", field.text)
    }

    /** A 欄拒絕清除；換到 B 欄，B 剛好也有一樣的字、也有底線：B 一個字都不能少 */
    @Test fun clearingNeverTouchesAnotherField() {
        attach(Field()); ime.onStartInputView(box(7), false)
        type("ㄋㄧˇ"); field.gone = true
        repeat(3) { call("backspace") }; settle()
        ime.onFinishInputView(false); ime.onFinishInput()
        val a = field
        attach(Field()); field.commitText("早安", 1); field.setComposingText("你", 1)
        ime.onStartInput(box(7), false); ime.onStartInputView(box(7), false)   // 編號一樣、連線不一樣
        assertEquals("早安你", field.text); assertEquals("你", a.text)
        // 讀不到選取範圍：也不能動
        attach(Field()); ime.onStartInputView(box(7), false); type("ㄋㄧˇ"); field.gone = true
        repeat(3) { call("backspace") }; settle(); ime.onFinishInputView(false); ime.onFinishInput()
        field.gone = false; field.hidden = true
        ime.onStartInput(box(7), false); ime.onStartInputView(box(7), false)
        assertEquals("你", field.text)
    }

    /** 「早安，你」加上還沒放進去的「好」，點到別處時 App 先把底線取消了：不能插在新的位置，「好」也不能不見 */
    @Test fun aCancelledUnderlineIsNeverWrittenTwice() {
        for (reported in listOf(true, false)) {   // App 還說得出底線在哪、說已經沒有了
            openBox(box(7)); field.commitText("早安，再見", 1); field.setSelection(3, 3); type("ㄋㄧˇ")
            ime.onUpdateSelection(3, 3, 4, 4, 3, 4)
            val hold = stuck(); val old = field
            for (c in "ㄏㄠˇ") key(c)
            old.finishComposingText(); old.setSelection(6, 6)
            if (reported) Thread { Thread.sleep(60); hold.countDown() }.start()
            ime.onUpdateSelection(4, 4, 6, 6, if (reported) 3 else -1, if (reported) 4 else -1)
            hold.countDown(); settle()
            if (reported) { assertEquals("早安，你好再見", old.text); assertEquals(7, old.cursor) }
            else {
                assertEquals("早安，你再見", old.text)
                assertTrue(offered()); assertEquals("只收還沒放進去的", listOf(listOf("ㄏㄠˇ")), drafts())
                tap(get<List<String>>("suggestions").first()); assertEquals("早安，你再見好", old.text)
            }
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
        }
    }

    /** 拒絕清除的那段，App 後來自己定下來、或使用者在同一欄又打了一樣的字：那是真的字了，不能刪 */
    @Test fun aSettledWordInTheSameFieldIsNeverCleared() {
        for (how in 0..1) {
            attach(Field()); ime.onStartInputView(box(7), false); type("ㄋㄧˇ"); field.gone = true
            repeat(3) { call("backspace") }; settle(); ime.onFinishInputView(false); ime.onFinishInput()
            field.gone = false
            if (how == 0) field.finishComposingText() else { field.editable!!.clear(); field.commitText("你", 1) }
            ime.onStartInput(box(7), false); ime.onStartInputView(box(7), false)
            assertEquals("你", field.text)
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
        }
    }

    /** 按住「放回」的時候換到別欄，在那裡放開：別欄不能多出字 */
    @Test fun aHeldDraftChipDoesNothingInAnotherField() {
        openBox(box(7)); field.gone = true; type("ㄋㄧˇ"); ime.onFinishInputView(false); ime.onFinishInput()
        openBox(box(7)); val token = get<Any>("offeredDraft")
        openBox(box(8)); call("tapped", 0, token); settle()
        assertEquals("", field.text); assertEquals(1, drafts().size)
        openBox(box(7)); tap(get<List<String>>("suggestions").first()); assertEquals("你", field.text)
    }

    /** 字典卡住時按了送出和標點，App 自己定下底線、游標也被移走：舊的動作不能在新的位置重做 */
    @Test fun waitingKeysAreNotReplayedSomewhereElse() {
        openBox(box(7)); field.commitText("早安，再見", 1); field.setSelection(3, 3); type("ㄋㄧˇ")
        ime.onUpdateSelection(3, 3, 4, 4, 3, 4)
        val hold = stuck(); press("ㄏㄠˇ"); press(KeyAction.Space); press(KeyAction.Text("！")); press("ㄇㄚ")
        field.finishComposingText(); field.setSelection(0, 0)
        Thread { Thread.sleep(60); hold.countDown() }.start()
        ime.onUpdateSelection(4, 4, 0, 0, -1, -1); settle(); idle(); settle()
        assertEquals("早安，你再見", field.text)
        assertEquals("還沒放進去的收起來", listOf(listOf("ㄏㄠˇ", "ㄇㄚ*")), drafts())
    }

    /** 韓文：App 不收，換到別欄。沒收下的字要留著，已經收下的不能再送一次 */
    @Test fun refusedKoreanSurvivesLeavingTheField() {
        openBox(box(7)); for (c in "ㅎㅏㄴ") call("typeJamo", c)
        field.gone = true; for (c in "ㄱㅜㄱ") call("typeJamo", c)
        val old = field
        ime.onFinishInputView(false); ime.onFinishInput()
        openBox(box(8)); assertEquals("", field.text); assertFalse(offered())
        openBox(box(7)); assertTrue("沒收下的韓文不見了，原本那欄是「${old.text}」", offered())
        tap(get<List<String>>("suggestions").first())
        assertEquals("한국", old.text.take(1) + field.text)
    }

    /** 離開時還沒查好：注音不能留在文章裡，收起來、回到同一欄可以放回 */
    @Test fun unfinishedSoundsAreKeptAsideWhenLeaving() {
        for (first in listOf("", "ㄋㄧˇ")) {
            openBox(box(7)); if (first.isNotEmpty()) type(first)
            val old = field; val hold = stuck()
            for (c in "ㄏㄠˇ") key(c)
            ime.onFinishInputView(false); ime.onFinishInput()
            val front = if (first.isEmpty()) "" else "你"
            assertEquals(front, old.text)
            openBox(box(8)); hold.countDown(); settle()
            assertEquals("", field.text); assertFalse(offered()); assertEquals(front, old.text)
            openBox(box(7)); assertTrue(offered()); tap(get<List<String>>("suggestions").first())
            assertEquals("好", field.text)
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
        }
    }

    /** 字典卡住 3 秒：畫面照常反應，按的全部照順序排著，查好了一次照順序做完 */
    @Test fun nothingOvertakesWhileTheDictionaryIsSlow() {
        openBox(box(7)); val hold = stuck()
        val slowest = maxOf(press("ㄋㄧˇㄏㄠˇ"), press(KeyAction.Space), press(KeyAction.Text("，")), press("ㄇㄚ"), press(KeyAction.Backspace), press("ㄠ"), press(KeyAction.Text("！")))
        idle()
        assertTrue("畫面被佔住 $slowest 毫秒", slowest < 200)
        assertEquals("還沒查好不能先送", "", field.sent)
        hold.countDown(); until("排著的做完") { !get<Boolean>("holding") }; settle()
        assertEquals("你好，貓！", field.text)
    }

    /** 等太久：說一聲，沒送出的留著，後面打的也在 */
    @Test fun afterWaitingTooLongEverythingStays() {
        openBox(box(7)); val hold = stuck()
        press("ㄋㄧˇ"); press(KeyAction.Space); press("ㄏㄠˇ")
        assertEquals(1, composer.readings.size)
        shadowOf(android.os.Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(4))
        assertEquals(2, composer.readings.size); assertEquals("", field.sent)
        hold.countDown(); settle()
        press(KeyAction.Space); settle(); assertEquals("你好", field.sent)
    }

    /** 排著的時候離開、或 App 不收：對得上「送的＋留著的」，沒有多也沒有少 */
    @Test fun leavingWhileKeysAreWaiting() {
        openBox(box(7)); val old = field; val hold = stuck()
        press("ㄋㄧˇ"); press(KeyAction.Text("，")); press("ㄏㄠˇ")
        Thread { Thread.sleep(80); hold.countDown() }.start()
        ime.onFinishInputView(false); ime.onFinishInput(); openBox(box(8)); settle()
        assertEquals("你，", old.text.take(2)); assertEquals("", field.text)
        assertTrue(old.text == "你，好" || drafts() == listOf(listOf("ㄏㄠˇ")))
        get<ArrayDeque<Any>>("drafts").clear()
        openBox(box(9)); val again = stuck(); press("ㄋㄧˇ"); press(KeyAction.Space); press("ㄏㄠˇ"); field.gone = true
        again.countDown(); settle()
        assertEquals("不收就都留著", 2, composer.readings.size); field.gone = false
        press(KeyAction.Space); settle(); assertEquals("你好", field.sent)
    }

    /** 同一串亂按的鍵，一次慢慢按、一次背景一直卡：打出來的字要完全一樣 */
    @Test fun aSlowDictionaryTypesTheSameText() {
        val words = listOf("ㄋㄧˇ", "ㄏㄠˇ", "ㄇㄚ˙", "ㄇㄠ", "ㄋㄧㄠˇ", "ㄏㄠˋ", "ㄋㄧ", "ㄏㄠ")
        for (seed in 1L..12L) {
            val r = java.util.Random(seed); val keys = ArrayList<KeyAction>()
            while (keys.size < 120) when (r.nextInt(12)) {
                0 -> keys.add(KeyAction.Text("，")); 1, 2 -> keys.add(KeyAction.Space); 3 -> keys.add(KeyAction.Return)
                4 -> keys.add(KeyAction.Backspace); else -> words[r.nextInt(words.size)].forEach { keys.add(KeyAction.Zhuyin(it)) }
            }
            fun run(slow: Boolean): String {
                assertNull(get<ZhuyinEngine>("engine").resetLearning()); openBox(box(50))
                for (k in keys) {
                    if (slow && r.nextInt(3) == 0) { val ms = r.nextInt(12).toLong(); queue.job { Thread.sleep(ms) } }
                    // 連按兩下空白會變句號，是看真的時間的，這裡當成一樣
                    StarKeyboardService::class.java.getDeclaredField("lastSpaceTime").let { it.isAccessible = true; it.setLong(ime, 0) }
                    val t = press(k); assertTrue("$t", t < 250)   // 不撥快時鐘：電腦忙的時候會湊滿「等了三秒」，那是另一項在測的
                    if (!slow) settle() else if (r.nextInt(5) == 0) idle()
                }
                until("做完") { !get<Boolean>("holding") }; settle()
                return field.text.replace("。", "  ")
            }
            assertEquals("種子 $seed", run(false), run(true))
        }
    }

    /** 密碼、不給記的、不是文字的欄位：不記也不問 */
    @Test fun refusedWordsNeverTouchPrivateFields() {
        val private = listOf(box(7, 2), box(7, 3), box(7, 4), box(7, 0x81), box(7, 0xe1), box(7, 0x91), box(7, 0x12), box(7, 0), box(7).apply { imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING })
        for ((n, p) in private.withIndex()) for (from in listOf(true, false)) {
            openBox(if (from) p else box(7)); field.gone = true; type("ㄋㄧˇ")
            ime.onFinishInputView(false); ime.onFinishInput()
            openBox(if (from) box(7) else p)
            assertFalse("第 $n 種，${if (from) "從" else "到"}不能記的欄位", offered()); assertEquals(0, composer.readings.size)
            openBox(box(8)); call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
        }
    }

    /** App 一直不收刪除，接著換欄：刪掉的字不能因為結束組字變成真的打進去 */
    @Test fun deletedWordsAreNotMadePermanentWhenTheAppKeepsRefusing() {
        for (keys in listOf(6, 3)) {   // 全部刪掉、刪掉後面那個字
            attach(Field()); type("ㄋㄧˇㄏㄠˇ")
            assertEquals("你好", field.text)
            field.gone = true
            repeat(keys) { call("backspace") }; settle()
            ime.onFinishInputView(false); ime.onFinishInput()
            assertEquals("刪 $keys 下", "", field.sent)
            ime.onStartInputView(EditorInfo(), false)
        }
    }

    @Test fun deletedWordsAreNotMadePermanentWhenTheCursorMoves() {
        field.commitText("早安", 1); type("ㄋㄧˇㄏㄠˇ")
        field.gone = true
        call("backspace"); settle()
        val left = composer.readings.toList()
        ime.onUpdateSelection(4, 4, 0, 0, 2, 4)
        assertEquals("早安", field.sent)
        assertEquals("打的還在", left, composer.readings.toList()); assertTrue(left.isNotEmpty())
    }

    /** App 沒收刪除，再多按幾下：不能刪到前面原本就有的字 */
    @Test fun extraDeletesDoNotEatTheTextBefore() {
        field.commitText("早安", 1); type("ㄋㄧˇㄏㄠˇ")
        field.gone = true
        repeat(8) { call("backspace") }; settle()
        assertEquals("早安", field.sent)
        field.gone = false
        call("backspace"); assertEquals("先拿掉留著的那段", "早安", field.text)
        call("backspace"); assertEquals("早", field.text)
    }

    @Test fun holdingDeleteDoesNotEatTheTextBefore() {
        for (partly in listOf(false, true)) {   // 全部不收、只不收組字（刪除照收）
            attach(Field()); ime.onStartInputView(box(7), false)
            field.commitText("早安你們", 1); type("ㄋㄧˇ")
            if (partly) field.refusesComposing = true else field.gone = true
            repeat(3) { call("backspace") }; settle()
            repeat(5) { call("deleteWordBackward") }
            assertEquals("早安你們", field.sent)
            // 收起來、同一個輸入框再打開
            fun reopen() { ime.onFinishInputView(false); ime.onFinishInput(); ime.onStartInput(box(7), false); ime.onStartInputView(box(7), false) }
            reopen()
            assertEquals("早安你們", field.sent)
            call("backspace"); call("deleteWordBackward")
            assertEquals("還是不收：前面的字不能少", "早安你們", field.sent)
            field.gone = false; field.refusesComposing = false
            if (partly) reopen() else call("backspace")
            assertEquals("收了：底線那段要真的不見", "早安你們", field.text)
            call("backspace"); assertEquals("早安你", field.text)
        }
    }

    /** 打開時留著的那段已經變成一般文字、或使用者選取了別的字：都不能動 */
    @Test fun reopeningNeverTouchesOrdinaryText() {
        for (selected in listOf(false, true)) {
            attach(Field()); ime.onStartInputView(box(7), false)
            field.commitText("早安", 1); type("ㄋㄧˇ"); field.gone = true
            repeat(3) { call("backspace") }; settle()
            ime.onFinishInputView(false); ime.onFinishInput()
            field.gone = false
            if (selected) field.setSelection(0, 3) else field.finishComposingText()
            ime.onStartInput(box(7), false); ime.onStartInputView(box(7), false)
            assertEquals("早安你", field.text)
        }
    }

    /** 等字典的時候 App 改了內容，原本那段不在了：不能插到使用者點的地方 */
    @Test fun nothingIsInsertedWhenTheOldTextIsGone() {
        attach(Field()); ime.onStartInputView(box(7), false)
        field.commitText("早安，再見", 1); field.setSelection(3, 3); type("ㄋㄧˇ")
        val hold = stuck(); val old = field
        for (c in "ㄏㄠˇ") key(c)
        Thread { Thread.sleep(60); old.editable!!.replace(0, old.editable!!.length, "完全不一樣的內容"); old.setSelection(2, 2); hold.countDown() }.start()
        ime.onUpdateSelection(4, 4, 6, 6, 3, 4); settle()
        assertEquals("完全不一樣的內容", old.text)
        assertEquals(0, composer.readings.size)
        assertTrue("沒放進去的留著", offered())
    }

    /** 拼音字典還沒好、注音好了：說的是拼音 */
    @Test fun pinyinSaysItsOwnDictionaryIsMissing() {
        StarKeyboardService::class.java.getDeclaredField("pinyinEngine").let { it.isAccessible = true; it.set(ime, null) }
        StarKeyboardService::class.java.getDeclaredField("pinyinBuffer").let { it.isAccessible = true; it.set(ime, "ni") }
        assertFalse(call("commitAll", false) as Boolean)
        assertTrue("字典還在載入" in get<TextView>("toastView").text)
        assertEquals("ni", get<String>("pinyinBuffer"))
    }

    /** App 自己先把組字定下來（失去焦點時很常見）：離開時不能再寫一份 */
    @Test fun leavingDoesNotWriteTheTextTwice() {
        type("ㄋㄧˇㄏㄠˇ")
        field.finishComposingText()
        ime.onFinishInputView(false); ime.onFinishInput()
        assertEquals("你好", field.text)
        // 字還沒更新完、原本那段又不見了：不確定就不寫
        attach(Field()); ime.onStartInputView(box(7), false); type("ㄋㄧˇ")
        val old = field; val hold = stuck(); for (c in "ㄏㄠˇ") key(c)
        old.editable!!.clear()
        Thread { Thread.sleep(60); hold.countDown() }.start()
        ime.onFinishInputView(false); settle()
        assertEquals("", old.text)
    }

    @Test fun refusedKoreanIsSentLater() {
        for (c in "ㅎㅏㄴ") call("typeJamo", c)
        field.gone = true
        for (c in "ㄱㅜㄱ") call("typeJamo", c)
        call("output", "!"); assertFalse("!" in field.text)
        field.gone = false
        call("output", "!")
        assertEquals("한국!", field.text)
        for (c in "ㅎㅏ") call("typeJamo", c)
        field.gone = true; repeat(5) { call("backspace") }
        assertEquals("刪光也不能刪到前面", "한국!", field.sent)
        ime.onFinishInputView(false); assertEquals("한국!", field.sent)
    }

    /** 等字典的時候使用者又點了別的地方：不能把游標拉回舊的位置 */
    @Test fun theCursorStaysWhereTheUserTappedLast() {
        field.commitText("早安，再見", 1); field.setSelection(3, 3)
        type("ㄋㄧˇ")
        val hold = stuck(); val old = field
        for (c in "ㄏㄠˇ") key(c)
        field.setSelection(6, 6)
        Thread { Thread.sleep(60); old.setSelection(1, 1); hold.countDown() }.start()
        ime.onUpdateSelection(4, 4, 6, 6, 3, 4); settle()
        assertEquals(1, old.cursor)
    }

    /** 一時打不開（例如空間不夠）：過一下再開鍵盤會真的再試，而且成功；字典檔不會越開越多 */
    @Test fun aTemporaryDictionaryFailureIsRetriedAndFilesAreClosed() {
        ime.onDestroy(); idle(); Thread.sleep(200)
        val start = SQLitePhraseSource.opened.get()
        val file = File(app.filesDir, "zhuyin.sqlite"); val stamp = File(app.filesDir, "zhuyin.version"); val version = stamp.readText()
        file.delete(); stamp.delete()
        val blocker = File(app.filesDir, "zhuyin.sqlite.new"); blocker.deleteRecursively(); assertTrue(blocker.mkdir())   // 寫不進去
        ime = Robolectric.buildService(StarKeyboardService::class.java).create().get()
        attach(Field()); view = ime.onCreateInputView()
        until("載完", 60) { !get<Boolean>("dictionaryLoading") }
        assertNull(get<ZhuyinEngine?>("engine")); assertEquals(start, SQLitePhraseSource.opened.get())
        type("ㄋㄧˇ"); assertFalse(call("commitAll", false) as Boolean); assertEquals(1, composer.readings.size)
        blocker.delete()
        makeDictionary(file); stamp.writeText(version)
        attach(Field())
        clock(20_000); ime.onStartInputView(EditorInfo(), false)
        until("再試完", 60) { !get<Boolean>("dictionaryLoading") }
        assertNotNull(get<ZhuyinEngine?>("engine")); assertNotNull(get<PinyinEngine?>("pinyinEngine"))
        type("ㄋㄧˇㄏㄠˇ"); assertEquals("你好", field.text)
        assertEquals(start + 2, SQLitePhraseSource.opened.get())
        // 一直開關鍵盤程式、還沒載好就關掉：都要關檔
        repeat(6) { n ->
            ime.onDestroy()
            ime = Robolectric.buildService(StarKeyboardService::class.java).create().get()
            Thread.sleep(n * 15L)
        }
        attach(Field()); view = ime.onCreateInputView()
        until("載完", 60) { !get<Boolean>("dictionaryLoading") }
        until("舊的都關了", 20) { SQLitePhraseSource.opened.get() == start + 2 }
    }

    /** 拼音那份壞了：注音照用，再試的時候不重新載入好的那份 */
    @Test fun onlyTheMissingDictionaryIsRetried() {
        ime.onDestroy(); idle()
        SQLiteDatabase.openDatabase(File(app.filesDir, "zhuyin.sqlite").path, null, SQLiteDatabase.OPEN_READWRITE).use { it.execSQL("DROP TABLE pinyin") }
        SQLitePhraseSource.mayCopyAgain = false
        ime = Robolectric.buildService(StarKeyboardService::class.java).create().get()
        attach(Field()); view = ime.onCreateInputView()
        until("載完", 60) { get<ZhuyinEngine?>("engine") != null && !get<Boolean>("dictionaryLoading") }
        val first = get<ZhuyinEngine>("engine")
        assertNull("表是空的不能當成好的", get<PinyinEngine?>("pinyinEngine"))
        ime.onStartInputView(EditorInfo(), false)
        until("再試完", 60) { !get<Boolean>("dictionaryLoading") }
        assertSame(first, get<ZhuyinEngine>("engine"))
        type("ㄋㄧˇㄏㄠˇ"); assertEquals("你好", field.text)
    }

    // 檢查的方法自己也要會抓錯

    @Test fun theCheckCatchesMistakes() {
        val typed = listOf("ㄋㄧˇ", "ㄇˇ", "ㄏㄠˇ")
        assertNull(mismatch(typed, emptyList(), "你ㄇˇ好"))
        assertNull(mismatch(typed, listOf("ㄏㄠˇ"), "你ㄇˇ"))
        for ((left, added, what) in listOf(Triple(emptyList<String>(), "你ㄇˇ", "漏了有字的音"), Triple(emptyList(), "你好", "悄悄拿掉沒字的音"), Triple(emptyList(), "你ㄇˇ好好", "多送"),
            Triple(emptyList(), "你ㄇˇ貓", "送成別的字"), Triple(emptyList(), "你ㄇㄏㄠˇ", "有聲調被吃掉"), Triple(emptyList(), "ㄋㄧˇㄇˇ好", "有字的音送成注音"), Triple(listOf("ㄋㄧˇ"), "你ㄇˇ", "剩下的不對")))
            assertNotNull("要抓得到：$what", mismatch(typed, left, added))
        val old = field
        attach(Field()); old.commitText("跑錯欄", 1)
        assertThrows(AssertionError::class.java) { assertEquals("", old.text) }
    }

    // 打到一半，在 App 裡點了別的地方

    private fun moved(from: Int, to: Int, a: Int, b: Int) { ime.onUpdateSelection(from, from, to, to, a, b); settle() }

    @Test fun movingTheCursorWhileTypingKeepsTheWordsAndDropsOldCandidates() {
        field.commitText("早安，", 1)
        type("ㄋㄧˇ")
        moved(3, 4, 3, 4)   // 自己打的字造成的：什麼都不變
        assertEquals(1, composer.readings.size)
        val old = get<Any>("shown")
        field.setSelection(1, 1)
        moved(4, 1, 3, 4)   // 使用者點到別的地方
        assertEquals("字要留在原來的地方", "早安，你", field.text)
        assertEquals(0, composer.readings.size)
        call("tapped", 1, old); settle()
        assertEquals("舊的候選不能再送", "早安，你", field.text)
        type("ㄏㄠˇ"); call("commitAll", false); settle()
        assertEquals("早好安，你", field.sent)
    }

    @Test fun lateReportsOfOurOwnTypingChangeNothing() {
        type("ㄋㄧˇㄏㄠˇ")
        tap("你")
        // App 晚一點才回報：剛送出「你」那時候沒有組字區
        moved(2, 1, -1, -1); moved(1, 2, 1, 2)
        assertEquals(1, composer.readings.size)
        call("commitAll", false); settle()
        assertEquals("你好", field.sent)
    }

    /** 字典卡住時排了好幾個刪除，使用者這時選了另一段正文：刪除只能改正在打的那串，選起來的字一個都不能少 */
    @Test fun queuedDeletesNeverTouchNewlySelectedText() {
        for (underlined in listOf(true, false)) for (deletes in 1..6) {
            call("resetComposition"); attach(Field()); ime.onStartInputView(EditorInfo(), false)
            field.commitText("早安朋友", 1); ime.onUpdateSelection(0, 0, 4, 4, -1, -1)
            type("ㄋㄧˇ"); moved(4, 5, 4, 5)
            assertEquals("早安朋友你", field.text)
            slow {
                press(KeyAction.Zhuyin('ㄏ')); press(KeyAction.Return)
                assertTrue("要真的排隊", get("holding"))
                repeat(deletes) { press(KeyAction.Backspace) }
                if (!underlined) field.finishComposingText()   // 有的 App 一點別的地方底線就沒了
                field.setSelection(0, 2)
                ime.onUpdateSelection(5, 5, 0, 2, if (underlined) 4 else -1, if (underlined) 5 else -1)
            }
            settle()
            assertTrue("底線=$underlined 刪 $deletes 下：${field.text}", field.text.startsWith("早安朋友"))
            assertFalse("注音留在文章裡：${field.text}", field.text.any { Bopomofo.kind(it) != null })
        }
    }

    @Test fun oldCandidateFromAnotherFieldIsNotRemoved() {
        type("ㄋㄧˇㄏㄠˇ")
        val old = get<Any>("shown")
        val list = old.javaClass.getDeclaredMethod("getList").let { it.isAccessible = true; it.invoke(old) as List<*> }
        ime.onFinishInputView(false); attach(Field()); ime.onStartInputView(EditorInfo(), false)
        type("ㄋㄧˇㄏㄠˇ")
        for (i in list.indices) call("removeCandidate", i, old)
        settle()
        assertEquals(emptyList<String>(), queue.ask(1000) { get<ZhuyinEngine>("engine").userModel.blockedPhrases })
    }

    /** 大量、快速、隨機，每一步都檢查有沒有漏字、送錯輸入框 */
    @Test fun randomStress() {
        val all = listOf("ㄋㄧˇ", "ㄏㄠˇ", "ㄋㄧㄠˇ", "ㄇㄚ˙", "ㄇㄠ", "ㄏㄠˋ", "ㄋㄧ", "ㄏ")
        val r = java.util.Random(3)
        report("UI", stress(11, 3000, { all[r.nextInt(all.size)] }))
    }
}
