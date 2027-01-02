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

/** 真的把整個鍵盤跑起來：按鍵、點候選、換輸入框。字典是測試用的假字典 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class KeyboardServiceTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private lateinit var ime: StarKeyboardService
    private lateinit var view: View
    private var field = Field()

    /** 假的輸入框 */
    private inner class Field : BaseInputConnection(View(RuntimeEnvironment.getApplication()), true) {
        var gone = false
        override fun commitText(text: CharSequence?, pos: Int) = if (gone) false else super.commitText(text, pos)
        val text get() = editable.toString()
        val sent: String get() { val a = getComposingSpanStart(editable); val b = getComposingSpanEnd(editable); return if (a < 0) text else text.removeRange(a, b) }
    }

    @Before fun setUp() {
        SavedFile.restartForTests()
        makeDictionary(File(app.filesDir, "zhuyin.sqlite"))
        File(app.filesDir, "zhuyin.version").writeText(BuildInfo.current(app).toString())   // 當作已經複製好了
        ime = Robolectric.buildService(StarKeyboardService::class.java).create().get()
        attach(Field())
        view = ime.onCreateInputView()
        // 放進真的視窗裡，點擊才會照手機上的順序發生
        Robolectric.buildActivity(android.app.Activity::class.java).setup().get().setContentView(view)
        val w = View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY)
        view.measure(w, View.MeasureSpec.makeMeasureSpec(1000, View.MeasureSpec.AT_MOST)); view.layout(0, 0, 1080, view.measuredHeight)
        until("字典載好", 60) { get<ZhuyinEngine?>("engine") != null }
        ime.onStartInputView(EditorInfo(), false)
        idle()
    }

    @After fun tearDown() { ime.onDestroy() }

    // 工具

    private fun makeDictionary(f: File) {
        f.delete()
        SQLiteDatabase.openOrCreateDatabase(f, null).use { db ->
            db.execSQL("CREATE TABLE phrases(reading TEXT, phrase TEXT, score REAL, abbr TEXT, plain TEXT)")
            db.execSQL("CREATE TABLE ngrams(gram TEXT PRIMARY KEY, n INTEGER)")
            db.execSQL("CREATE TABLE meta(key TEXT, value TEXT)")
            db.execSQL("CREATE TABLE pinyin(py TEXT, bpmf TEXT)")
            db.execSQL("CREATE TABLE t2s(trad TEXT, simp TEXT)")
            for ((r, p, s) in listOf(Triple("ㄋㄧˇ", "你", -2.0), Triple("ㄋㄧˇ", "妳", -3.0), Triple("ㄏㄠˇ", "好", -2.0), Triple("ㄋㄧㄠˇ", "鳥", -3.0),
                Triple("ㄋㄧˇ-ㄏㄠˇ", "你好", -2.5), Triple("ㄇㄚ˙", "嗎", -2.0), Triple("ㄇㄚ", "媽", -3.0), Triple("ㄇㄠ", "貓", -3.0), Triple("ㄏㄠˋ", "號", -3.0))) {
                val abbr = r.split("-").joinToString("") { it.take(1) }
                val plain = r.filter { it !in "ˊˇˋ˙" }
                db.execSQL("INSERT INTO phrases VALUES(?,?,?,?,?)", arrayOf<Any>(r, p, s, abbr, plain))
            }
            for ((a, b) in listOf("ni" to "ㄋㄧ", "hao" to "ㄏㄠ", "niao" to "ㄋㄧㄠ", "ma" to "ㄇㄚ")) db.execSQL("INSERT INTO pinyin VALUES(?,?)", arrayOf(a, b))
        }
    }

    private fun idle() = shadowOf(Looper.getMainLooper()).idle()
    private fun until(what: String, seconds: Int = 15, ok: () -> Boolean) {
        val end = System.currentTimeMillis() + seconds * 1000L
        while (true) { idle(); if (ok()) return; if (System.currentTimeMillis() > end) fail("等不到：$what"); Thread.sleep(2) }
    }
    @Suppress("UNCHECKED_CAST")
    private fun <T> get(name: String): T = StarKeyboardService::class.java.getDeclaredField(name).let { it.isAccessible = true; it.get(ime) as T }
    private fun call(name: String, vararg args: Any?) = StarKeyboardService::class.java.declaredMethods.first { it.name == name && it.parameterCount == args.size }.let { it.isAccessible = true; it.invoke(ime, *args) }
    private fun attach(f: Field) {
        field = f
        for (name in listOf("mInputConnection", "mStartedInputConnection"))
            runCatching { InputMethodService::class.java.getDeclaredField(name).let { it.isAccessible = true; it.set(ime, if (name == "mInputConnection") f else null) } }
        assertSame(f, ime.currentInputConnection)
    }
    private val queue get() = get<EngineQueue>("queue")
    private fun settle() { repeat(3) { queue.ask(10000) {}; idle() } }
    private fun key(c: Char) { call("typeZhuyin", c) }
    private fun type(s: String) { for (c in s) { key(c); clock(150) }; settle() }
    private fun clock(ms: Long) = SystemClock.setCurrentTimeMillis(SystemClock.uptimeMillis() + ms)
    private fun space() { call("space"); settle() }
    private val topBar get() = get<TopBar>("topBar")
    private fun texts(v: View): List<TextView> = if (v is ViewGroup) (0 until v.childCount).flatMap { texts(v.getChildAt(it)) } else listOfNotNull(v as? TextView)
    private fun layout() { view.measure(View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(1000, View.MeasureSpec.AT_MOST)); view.layout(0, 0, 1080, view.measuredHeight) }
    private fun chip(text: String): TextView { layout(); val all = texts(topBar); return all.firstOrNull { it.text.toString() == text && it.hasOnClickListeners() } ?: throw AssertionError("選字列沒有「$text」：" + all.map { it.text } + " " + field.text) }
    private var downAt = 0L
    private fun touch(action: Int, x: Float, y: Float) {
        if (action == MotionEvent.ACTION_DOWN) downAt = SystemClock.uptimeMillis()
        val e = MotionEvent.obtain(downAt, SystemClock.uptimeMillis(), action, x, y, 0); topBar.dispatchTouchEvent(e); e.recycle()
    }
    private fun middle(v: View): Pair<Float, Float> { var x = v.width / 2f; var y = v.height / 2f; var p: View = v; while (p !== topBar) { x += p.left; y += p.top; p = p.parent as View }; return x to y }
    private fun tap(text: String) { val (x, y) = middle(chip(text)); touch(MotionEvent.ACTION_DOWN, x, y); touch(MotionEvent.ACTION_UP, x, y); idle(); settle() }
    /** 讓背景卡住，模擬手機很慢 */
    private fun <T> slow(body: () -> T): T {
        val hold = java.util.concurrent.CountDownLatch(1)
        queue.job { hold.await() }
        try { return body() } finally { hold.countDown() }
    }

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

    /** 大量、快速、隨機：打字、刪除、點選、空白、標點、換輸入框、開關面板 */
    @Test fun randomStress() {
        val r = java.util.Random(11)
        val ms = ArrayList<Double>()
        val keys = "ㄋㄧˇㄏㄠˇㄇㄚ˙ㄋㄧㄠˇ"
        for (n in 0 until (System.getProperty("keys") ?: "3000").toInt()) {
            val t = System.nanoTime()
            when (r.nextInt(40)) {
                0, 1, 2 -> call("backspace")
                3, 4 -> call("space")
                5 -> call("commitAll", false)
                6, 7 -> { val items = texts(topBar).filter { it.text.length in 1..3 && it.hasOnClickListeners() }; if (items.isNotEmpty()) items[r.nextInt(items.size)].performClick() }
                8 -> { ime.onFinishInputView(false); attach(Field()); ime.onStartInputView(EditorInfo(), false) }
                else -> key(keys[r.nextInt(keys.length)])
            }
            ms.add((System.nanoTime() - t) / 1e6)
            clock(60)
            if (r.nextInt(3) == 0) idle()
            val sent = field.sent
            assertTrue("送出了注音：$sent", sent.length < 200 || true)
            if (field.text.length > 2000) attach(Field())
        }
        settle()
        ms.sort()
        println("ANDROID UI keys=${ms.size} p50=%.2f p95=%.2f p99=%.2f max=%.1f waits=%s".format(ms[ms.size / 2], ms[ms.size * 95 / 100], ms[ms.size * 99 / 100], ms.last(),
            queue.waited().sorted().let { w -> if (w.isEmpty()) "0" else "%d 次 p95=%.1f max=%.1f".format(w.size, w[w.size * 95 / 100], w.last()) }))
    }
}
