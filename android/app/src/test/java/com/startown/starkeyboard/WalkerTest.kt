package com.startown.starkeyboard

import android.graphics.Bitmap
import android.view.MotionEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import com.startown.starkeyboard.core.*
import com.startown.starkeyboard.ime.*
import org.junit.Assert.*
import org.junit.Test
import java.io.File

/** 輸入中的小動物：開著和關著，打字的結果要一模一樣 */
class WalkerTest : KeyboardHarness() {
    private val lane get() = get<WalkerView?>("walkerView")!!
    private val settings get() = get<KeyboardSettings>("settings")
    private fun image(w: Int, h: Int) = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
    private fun art(kind: WalkerKind) = WalkerArt(Walker(kind, null), image(1440, 96), image(480, 96), image(720, 96),
        if (kind.onWheel) null else image(72, 54), if (kind.onWheel) image(96, 96) else null, if (kind.onWheel) image(96, 96) else null)
    /** 打開小動物；真的圖在別的地方測，這裡放一張假的 */
    private fun turnOn(kind: WalkerKind = WalkerKind.CAT) {
        settings.walkerOn = true; settings.walkerKind = kind
        call("settingsChanged"); idle()
        lane.show(settings.walker); putArt(kind); layout()
    }
    /** 等背景讀完（電腦上可能讀不到圖），再放假的，才不會被蓋掉 */
    private fun putArt(kind: WalkerKind) {
        WalkerView.loader.submit {}.get(); idle()
        lane.put(art(kind))
    }

    @Test fun offByDefaultAndLoadsNothing() {
        assertFalse(settings.walkerOn)
        type("ㄋㄧˇ"); space()
        assertEquals(View.GONE, lane.visibility)
        assertNull(lane.art)
        assertFalse(lane.isAnimating)
    }

    /** 同樣的按鍵、同樣從零開始學：候選字、順序、送出的字、學到的次數、選字列的高度和每個字的位置都要一樣 */
    @Test fun typingIsTheSameWithOrWithoutTheAnimal() {
        fun run(on: Boolean): Pair<List<String>, List<Double>> {
            call("resetComposition"); get<ArrayDeque<Any>>("drafts").clear()
            assertNull(get<ZhuyinEngine>("engine").resetLearning())
            if (on) turnOn() else { settings.walkerOn = false; call("settingsChanged") }
            attach(Field()); ime.onStartInputView(box(1), false); idle()
            if (on) putArt(WalkerKind.CAT)
            val r = java.util.Random(4)
            val seen = ArrayList<String>(); val ms = ArrayList<Double>()
            val words = listOf("ㄋㄧˇ", "ㄏㄠˇ", "ㄋㄧㄠˇ", "ㄇㄚ˙", "ㄇㄠ", "ㄏㄠˋ")
            repeat(600) { n ->
                when (r.nextInt(8)) {
                    0 -> ms.add(press(KeyAction.Backspace))
                    1 -> ms.add(press(KeyAction.Space))
                    2 -> if (composer.isComposing) { settle(); layout(); texts(topBar).filter { it.hasOnClickListeners() && it.text.any { c -> c.code > 0x3200 } }.let { if (it.isNotEmpty()) it[r.nextInt(it.size)].performClick() } }
                    else -> for (c in words[r.nextInt(words.size)]) ms.add(press(KeyAction.Zhuyin(c)))
                }
                settle(); clock(40); layout()
                if (on) assertEquals("打字中走道不能跳來跳去", View.VISIBLE, lane.visibility)
                seen.add("$n " + field.text + "|" + texts(topBar).filter { it.isShown }.joinToString(",") { v -> val (x, y) = middle(v); "${v.text}@$x,$y,${v.width}x${v.height}" } + "|" + topBar.height)
            }
            if (on) { assertNotNull("跑完圖還在，真的有在動", lane.art); assertTrue(lane.walk.walked > 0) } else assertNull(lane.art)
            val model = get<ZhuyinEngine>("engine").userModel
            seen.add(queue.ask(5000) { model.javaClass.getDeclaredMethod("serialized").let { it.isAccessible = true; it.invoke(model) as String } }!!)
            return seen to ms.sorted()
        }
        run(false)   // 先暖機，第一次一定比較慢
        val (off, slowOff) = run(false)
        val (on, slowOn) = run(true)
        for (i in off.indices) assertEquals(off[i], on[i])
        val a = slowOff[slowOff.size * 95 / 100]; val b = slowOn[slowOn.size * 95 / 100]
        println("ANDROID REAL 小動物 關 p95=%.2f max=%.1f｜開 p95=%.2f max=%.1f".format(a, slowOff.last(), b, slowOn.last()))
        assertTrue("開著慢了 ${b - a} 毫秒", b - a <= 5)
    }

    @Test fun onlyRealCharactersCount() {
        turnOn()
        type("ㄋㄧˇㄏㄠˇ")
        assertEquals("還沒送出不算", 0, lane.walk.steps)
        assertTrue(lane.walk.isMarching)
        space()
        assertEquals("你好", field.sent)
        assertEquals(2, lane.walk.steps)
        repeat(60) { lane.walk.advance(0.05) }   // 先走到了再刪，才看得出回頭
        press(KeyAction.Backspace); settle()
        assertEquals("你", field.sent)
        assertEquals(1, lane.walk.steps)
        assertTrue(lane.walk.facesLeft)
        // App 沒收下：不算
        type("ㄋㄧˇ"); field.gone = true; space()
        assertEquals(1, lane.walk.steps)
        field.gone = false
    }

    @Test fun laneNeverTakesTouches() {
        turnOn()
        for (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP)) {
            val e = MotionEvent.obtain(0, 0, action, 500f, 20f, 0)
            assertFalse(lane.dispatchTouchEvent(e)); e.recycle()
        }
        assertFalse(lane.isClickable || lane.isLongClickable || lane.isFocusable)
        val at = IntArray(2); lane.getLocationInWindow(at)
        val bar = IntArray(2); topBar.getLocationInWindow(bar)
        assertEquals("走道在選字列正上方，不重疊", at[1] + lane.height, bar[1])
    }

    @Test fun laneHidesInsteadOfSqueezing() {
        val height = { layout(); topBar.height }
        val before = height()
        turnOn()
        assertEquals(before, height())
        call("startSizeAdjust"); assertEquals(View.GONE, lane.visibility)
        call("finishSizeAdjust"); assertEquals(View.VISIBLE, lane.visibility)
        org.robolectric.RuntimeEnvironment.setQualifiers("+w800dp-h360dp-land")
        ime.onConfigurationChanged(ime.resources.configuration); call("refreshTopBar")
        assertEquals(View.GONE, lane.visibility)
        org.robolectric.RuntimeEnvironment.setQualifiers("+w360dp-h800dp-port")
        call("refreshTopBar")
        assertEquals(View.VISIBLE, lane.visibility)
        assertEquals(before, height())
    }

    @Test fun lowMemoryStopsButKeepsTheLane() {
        turnOn(WalkerKind.HAMSTER)
        type("ㄋㄧˇ")
        assertTrue(lane.isAnimating)
        ime.onTrimMemory(android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW)
        assertNull(lane.art); assertFalse(lane.isAnimating)
        assertEquals("打字中鍵盤不能突然變矮", View.VISIBLE, lane.visibility)
        space(); assertEquals("你", field.sent)
        assertNull("同一次打字中不會又讀回來", lane.art)
        ime.onFinishInputView(false)
        assertFalse(lane.isAnimating)
    }

    /** 每一種都畫得出來，不會出錯；換一隻時舊的圖要放掉 */
    @Test fun everyAnimalDraws() {
        for (kind in WalkerKind.entries) {
            turnOn(kind)
            val old = lane.art
            val canvas = android.graphics.Canvas(image(1080, 96))
            type("ㄋㄧˇ"); space()
            repeat(30) { lane.walk.advance(0.05); lane.draw(canvas) }
            press(KeyAction.Backspace); settle()
            repeat(30) { lane.walk.advance(0.05); lane.draw(canvas) }
            lane.show(null)
            assertNull(lane.art); assertFalse(lane.isAnimating); assertNotNull(old)
        }
        assertEquals("rabbit-A", Walker(WalkerKind.RABBIT, "壞掉的").name)
    }

    /** 真的圖每隻每色都在、大小對 */
    @Test fun realArtForEveryColour() {
        val folder = File("../../Keyboard/Resources/Walker").let { if (it.exists()) it else File("/home/user/StarKeyboard/Keyboard/Resources/Walker") }
        assertTrue("找不到圖：${folder.absolutePath}", folder.exists())
        fun size(name: String, w: Int, h: Int) { java.io.DataInputStream(File(folder, "$name.png").inputStream()).use { it.skipBytes(16); assertEquals(name, w to h, it.readInt() to it.readInt()) } }   // PNG 開頭就寫著寬和高
        for (kind in WalkerKind.entries) {
            for (color in kind.colors.map { it.first }.ifEmpty { listOf("") }) {
                val name = Walker(kind, color).name
                size("$name-walk", 1440, 96); size("$name-sit", 480, 96); size("$name-idle", 720, 96)
            }
            if (kind.onWheel) { size("hamster-wheel", 96, 96); size("hamster-wheel-stand", 96, 96) }
            else size("${kind.id}-item", (kind.itemW * 3).toInt(), (kind.itemH * 3).toInt())
        }
    }
}
