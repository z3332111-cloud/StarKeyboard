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

/** 在電腦上把整個鍵盤跑起來：按鍵、點候選、換輸入框都走真的程式，只有輸入框是假的 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
abstract class KeyboardHarness {
    protected val app get() = RuntimeEnvironment.getApplication()
    protected lateinit var ime: StarKeyboardService
    protected lateinit var view: View
    protected var field = Field()

    /** 假的輸入框 */
    protected inner class Field : BaseInputConnection(View(RuntimeEnvironment.getApplication()), true) {
        /** App 不收字了（輸入框關掉、換頁） */
        var gone = false
        /** 再收幾次就不收了 */
        var accepts = Int.MAX_VALUE
        /** 只不收組字、其他都收 */
        var refusesComposing = false
        /** 讀不到整段內容（有的 App 不給） */
        var hidden = false
        /** 像網頁輸入框：只給文字，不說哪一段在組字 */
        var plain = false
        override fun setComposingText(text: CharSequence?, pos: Int) = if (gone || refusesComposing) false else super.setComposingText(text, pos)
        override fun commitText(text: CharSequence?, pos: Int) = if (gone || accepts-- <= 0) false else super.commitText(text, pos)
        override fun getExtractedText(request: android.view.inputmethod.ExtractedTextRequest?, flags: Int) = if (hidden) null else android.view.inputmethod.ExtractedText().also {
            // 和手機上的輸入框一樣：說要看樣式時，正在組的那段帶著「組字中」的底線
            val e = editable!!; val a = getComposingSpanStart(e); val b = getComposingSpanEnd(e)
            it.text = if (request!!.flags and android.view.inputmethod.InputConnection.GET_TEXT_WITH_STYLES == 0 || plain) text
                else android.text.SpannableString(text).also { s -> if (a in 0 until b) s.setSpan(android.text.style.UnderlineSpan(), a, b, android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE or android.text.Spanned.SPAN_COMPOSING) }
            it.selectionStart = android.text.Selection.getSelectionStart(editable); it.selectionEnd = cursor
        }
        /** 輸入框裡全部的字，包括還在組的 */
        val text: String get() = editable?.toString() ?: ""
        /** 已經送出的字 */
        val sent: String get() {
            val e = editable ?: return ""
            val a = getComposingSpanStart(e)
            val b = getComposingSpanEnd(e)
            return if (a < 0 || b < a) e.toString() else e.toString().removeRange(a, b)
        }
        val cursor: Int get() = editable?.let { android.text.Selection.getSelectionEnd(it) } ?: 0
    }

    @Before fun setUp() {
        SavedFile.restartForTests()
        makeDictionary(File(app.filesDir, "zhuyin.sqlite"))
        File(app.filesDir, "zhuyin.version").writeText(BuildInfo.current(app).toString())   // 當作已經複製好了
        ime = Robolectric.buildService(StarKeyboardService::class.java).create().get()
        attach(Field())
        view = ime.onCreateInputView()
        // 放進真的視窗裡，點擊才會照手機上的順序發生
        window = Robolectric.buildActivity(android.app.Activity::class.java).setup()
        window.get().setContentView(view)
        val w = View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY)
        view.measure(w, View.MeasureSpec.makeMeasureSpec(1000, View.MeasureSpec.AT_MOST)); view.layout(0, 0, 1080, view.measuredHeight)
        until("字典載好", 60) { get<ZhuyinEngine?>("engine") != null && !get<Boolean>("dictionaryLoading") }
        ime.onStartInputView(EditorInfo(), false)
        idle()
    }

    private lateinit var window: org.robolectric.android.controller.ActivityController<android.app.Activity>
    @After fun tearDown() { ime.onDestroy(); window.pause().stop().destroy(); idle() }

    // 工具

    /** 放哪一份字典 */
    protected open fun makeDictionary(f: File) {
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

    protected fun idle() = shadowOf(Looper.getMainLooper()).idle()
    protected fun until(what: String, seconds: Int = 15, ok: () -> Boolean) {
        val end = System.currentTimeMillis() + seconds * 1000L
        while (true) { idle(); if (ok()) return; if (System.currentTimeMillis() > end) fail("等不到：$what"); Thread.sleep(2) }
    }
    @Suppress("UNCHECKED_CAST")
    protected fun <T> get(name: String): T = StarKeyboardService::class.java.getDeclaredField(name).let { it.isAccessible = true; it.get(ime) as T }
    protected fun set(name: String, value: Any?) = StarKeyboardService::class.java.getDeclaredField(name).let { it.isAccessible = true; it.set(ime, value) }
    protected fun call(name: String, vararg args: Any?) = StarKeyboardService::class.java.declaredMethods.first { it.name == name && it.parameterCount == args.size }.let { it.isAccessible = true; it.invoke(ime, *args) }
    protected fun attach(f: Field) {
        field = f
        for (name in listOf("mInputConnection", "mStartedInputConnection"))
            runCatching { InputMethodService::class.java.getDeclaredField(name).let { it.isAccessible = true; it.set(ime, if (name == "mInputConnection") f else null) } }
        assertSame(f, ime.currentInputConnection)
    }
    protected val queue get() = get<EngineQueue>("queue")
    protected fun settle() { repeat(3) { queue.ask(10000) {}; idle() } }
    /** 走真的按鍵那條路（會排隊、不會停下來等），回傳畫面被佔住幾毫秒 */
    protected fun press(a: KeyAction): Double { val t = System.nanoTime(); call("handle", KeySpec("", a)); return (System.nanoTime() - t) / 1e6 }
    protected fun press(s: String) = s.maxOf { press(KeyAction.Zhuyin(it)) }
    protected fun box(id: Int, type: Int = android.text.InputType.TYPE_CLASS_TEXT) = EditorInfo().apply { fieldId = id; packageName = "app.test"; inputType = type }
    /** 收起來、之後可以放回來的那幾段打的是哪些音，舊的在前面 */
    protected fun drafts(): List<List<String>> = get<ArrayDeque<Any>>("drafts").map { d ->
        @Suppress("UNCHECKED_CAST") val keys = d.javaClass.getDeclaredField("keys").let { it.isAccessible = true; it.get(d) as List<Char> }
        ZhuyinComposer().also { it.validPrefixes = composer.validPrefixes; it.validSyllables = composer.validSyllables; it.replay(keys) }.readings.toList()
    }
    protected fun key(c: Char) { call("typeZhuyin", c) }
    protected fun type(s: String) { for (c in s) { key(c); clock(150) }; settle() }
    protected fun clock(ms: Long) = SystemClock.setCurrentTimeMillis(SystemClock.uptimeMillis() + ms)
    protected fun space() { call("space"); settle() }
    protected val topBar get() = get<TopBar>("topBar")
    protected fun texts(v: View): List<TextView> = if (v is ViewGroup) (0 until v.childCount).flatMap { texts(v.getChildAt(it)) } else listOfNotNull(v as? TextView)
    protected fun layout() { view.measure(View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(1000, View.MeasureSpec.AT_MOST)); view.layout(0, 0, 1080, view.measuredHeight) }
    protected fun chip(text: String): TextView { layout(); val all = texts(topBar); return all.firstOrNull { it.text.toString() == text && it.hasOnClickListeners() } ?: throw AssertionError("選字列沒有「$text」：" + all.map { it.text } + " " + field.text) }
    protected var downAt = 0L
    protected fun touch(action: Int, x: Float, y: Float) {
        if (action == MotionEvent.ACTION_DOWN) downAt = SystemClock.uptimeMillis()
        val e = MotionEvent.obtain(downAt, SystemClock.uptimeMillis(), action, x, y, 0); topBar.dispatchTouchEvent(e); e.recycle()
    }
    protected fun middle(v: View): Pair<Float, Float> { var x = v.width / 2f; var y = v.height / 2f; var p: View = v; while (p !== topBar) { x += p.left; y += p.top; p = p.parent as View }; return x to y }
    protected fun tap(text: String) { val (x, y) = middle(chip(text)); touch(MotionEvent.ACTION_DOWN, x, y); touch(MotionEvent.ACTION_UP, x, y); idle(); settle() }
    /** 讓背景卡住，模擬手機很慢 */
    protected fun <T> slow(body: () -> T): T {
        val hold = java.util.concurrent.CountDownLatch(1)
        queue.job { hold.await() }
        try { return body() } finally { hold.countDown() }
    }

    protected val composer get() = get<ZhuyinComposer>("composer")
    protected fun codePoints(s: String) = s.codePointCount(0, s.length)

    /**
     * 對帳：打的音 [typed] 送出 [added] 之後還剩 [left]，對不上就說哪裡不對。
     * 送出去的音一個一個要對得到字典裡的字詞；查不到字的音只能原樣送出注音，不能悄悄不見
     */
    protected fun mismatch(typed: List<String>, left: List<String>, added: String): String? {
        if (left != typed.takeLast(left.size)) return "剩下的不是最後那幾個音：$left"
        val used = typed.dropLast(left.size)
        val e = get<ZhuyinEngine>("engine")
        val fits = queue.ask(20000) {
            val memo = HashMap<Pair<Int, Int>, Boolean>()
            // 第 i 個音之後、added 的第 at 個字之後，對不對得起來
            fun ok(i: Int, at: Int): Boolean = memo.getOrPut(i to at) {
                if (i == used.size) return@getOrPut at == added.length
                for (k in 1..minOf(ZhuyinEngine.MAX_PHRASE, used.size - i)) {
                    for (p in e.fuzzyPhrases(used.subList(i, i + k))) if (p.text.isNotEmpty() && ZhuyinEngine.commit(p.text) == p.text && added.startsWith(p.text, at) && ok(i + k, at + p.text.length)) return@getOrPut true
                }
                // 有字的音不能送成注音
                if (e.fuzzyPhrases(listOf(used[i])).any { it.text.isNotEmpty() && ZhuyinEngine.commit(it.text) == it.text }) return@getOrPut false
                val raw = ZhuyinEngine.display(used[i])
                added.startsWith(raw, at) && ok(i + 1, at + raw.length)
            }
            ok(0, 0)
        }
        return if (fits == true) null else "送出的「$added」和打的 $used 對不起來"
    }

    /**
     * 亂打很多鍵，每一步都檢查：
     * 1. 對帳：送出的字對得到打的音，剩下的音一個不少；打字時已送出的字不能變
     * 2. 有字的音不會送出注音
     * 3. 換輸入框前，舊的那欄內容要完整；之後每一個舊的都不能再變，新的從空白開始
     */
    protected fun stress(seed: Long, keys: Int, syllables: () -> String, longest: Int = 20, slowAt: Set<Int> = emptySet()): List<Double> {
        val r = java.util.Random(seed)
        ime.onStartInputView(box(100), false)
        val ms = ArrayList<Double>()
        val closed = ArrayList<Pair<Field, String>>()
        var left = ""
        var limit = longest
        val log = ArrayDeque<String>()
        for (n in 0 until keys) {
            val sent = field.sent
            val typed = composer.readings.toList()
            val roll = r.nextInt(60)
            val f = field
            f.gone = roll != 59 && r.nextInt(25) == 0   // 有時候 App 剛好不收字
            val items = if (roll in 3..5 && typed.isNotEmpty()) { layout(); texts(topBar).filter { it.hasOnClickListeners() && it.text.any { c -> c.code > 0x3200 } && it.text.none { c -> Bopomofo.kind(c) != null } } } else emptyList()
            val tapped = if (items.isEmpty()) null else items[r.nextInt(minOf(items.size, 10))]
            val chip = tapped?.text?.toString().orEmpty()
            val what = when {
                roll < 3 && typed.isNotEmpty() -> "刪除"
                tapped != null -> "點「${tapped.text}」"
                roll == 6 && typed.isNotEmpty() || typed.size >= limit -> "送出"
                roll == 59 -> "換輸入框"
                else -> { if (left.isEmpty()) left = syllables(); "打${left[0]}" }
            }
            log.addLast(what); if (log.size > 12) log.removeFirst()
            // 這一步開始前字典就卡住，最後一批打的都還沒查好
            val hold = if (n in slowAt) java.util.concurrent.CountDownLatch(1).also { h -> queue.job { h.await() }; composer.readings.size.let { if (it > 0) { key('ㄅ'); call("backspace") } } } else null
            val before = drafts().size
            val t = System.nanoTime()
            when {
                what == "刪除" -> press(KeyAction.Backspace)
                tapped != null -> tapped.performClick()
                what == "送出" -> { press(KeyAction.Return); limit = 4 + r.nextInt(longest) }
                what == "換輸入框" -> { ime.onFinishInputView(false); closed.add(field to field.text); attach(Field()); openings++; ime.onStartInputView(box(openings + 100), false); left = "" }
                else -> { press(KeyAction.Zhuyin(left[0])); left = left.drop(1) }
            }
            ms.add((System.nanoTime() - t) / 1e6)
            hold?.countDown()
            if (get("holding")) until("排著的做完") { !get<Boolean>("holding") }   // 點的字要等新的結果：查好才送，畫面沒有停住
            clock(60)
            if (r.nextInt(3) == 0) idle()
            f.gone = false
            val now = composer.readings.toList()
            val why = "種子 $seed 第 $n 步 $log，原本「$sent」＋$typed，現在「${f.sent}」＋$now"
            if (what == "換輸入框") {
                assertEquals("新的輸入框要是空的：$why", "", field.text)
                // 沒查好的不能把注音留在文章裡：放進去的＋收起來的，要剛好是打過的全部，不多不少
                val kept = if (drafts().size > before) drafts().last() else emptyList()
                if (kept.isNotEmpty()) parkedTimes++
                assertEquals("收起來的不是最後那幾個音：$why", typed.takeLast(kept.size), kept)
                mismatch(typed, kept, f.text.removePrefix(sent))?.let { fail("換輸入框時舊的那欄不完整：$it，收著 $kept，$why「${f.text}」") }
                get<ArrayDeque<Any>>("drafts").clear()
            } else {
                assertTrue("已經送出的字被改了：$why", f.sent.startsWith(sent))
                val added = f.sent.drop(sent.length)
                // 點的是哪個就送哪個；整句裡有音沒有字時只送前面那一段
                if (tapped != null) assertTrue("點「$chip」卻送出「$added」：$why", added.isEmpty() || added == chip || codePoints(chip) < typed.size && chip.startsWith(added))
                if (tapped != null || what == "送出") mismatch(typed, now, added)?.let { fail("$it：$why") }
                else assertEquals("還沒要送就送出去了：$why", "", added)
                if (what.startsWith("打")) {
                    // 多一個鍵：前面打完的音都要還在，最多把最後兩個重新接起來
                    val keep = maxOf(0, typed.size - 2)
                    assertEquals("打字時前面的音變了：$why", typed.take(keep), now.take(keep))
                    assertTrue("打字時少了音：$why", now.size >= typed.size - 1)
                }
                if (added.any { Bopomofo.kind(it) != null }) rawSent++
            }
            for ((o, text) in closed) assertEquals("以前的輸入框又被改了：$why", text, o.text)
            if (f.sent.length > 1500 && composer.readings.isEmpty()) { settle(); call("resetComposition"); closed.add(f to f.text); attach(Field()); left = "" }
        }
        settle()
        // 最後還在打的那一欄也要對得起來
        val typed = composer.readings.toList()
        val sent = field.sent
        mismatch(typed, emptyList(), field.text.removePrefix(sent))?.let { fail("最後那一欄不完整：$it") }
        get<ArrayDeque<Any>>("drafts").clear()
        ime.onFinishInputView(false)
        mismatch(typed, drafts().lastOrNull().orEmpty(), field.text.removePrefix(sent))?.let { fail("收起鍵盤後不完整：$it") }
        for ((o, text) in closed) assertEquals("以前的輸入框又被改了", text, o.text)
        return ms.sorted()
    }

    private var rawSent = 0
    private var openings = 0
    /** 換欄時來不及查好、收起來的次數 */
    protected var parkedTimes = 0
    protected fun report(name: String, ms: List<Double>) = println("ANDROID $name keys=${ms.size} p50=%.2f p95=%.2f p99=%.2f max=%.1f 照打的送出注音=$rawSent 次 換欄時收起來=$parkedTimes 次 waits=%s".format(ms[ms.size / 2], ms[ms.size * 95 / 100], ms[ms.size * 99 / 100], ms.last(),
        queue.waited().sorted().let { w -> if (w.isEmpty()) "0" else "%d 次 p95=%.1f max=%.1f".format(w.size, w[w.size * 95 / 100], w.last()) }))
}
