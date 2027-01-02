package com.startown.starkeyboard.ime

import android.animation.ValueAnimator
import android.app.ActivityManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.View
import com.startown.starkeyboard.core.CatWalk
import java.util.concurrent.Executors
import kotlin.math.atan2
import kotlin.math.hypot

/** 輸入中的小動物。圖和 iPhone 共用（Keyboard/Resources/Walker），位置都是 3 倍圖上的像素 */
enum class WalkerKind(val id: String, val title: String, val colors: List<Pair<String, String>>,
                      val mouthX: Float = 0f, val mouthY: Float = 0f, val biteX: Float = 0f, val biteY: Float = 0f,
                      val hookX: Float = 0f, val hookY: Float = 0f, val itemW: Float = 0f, val itemH: Float = 0f) {
    CAT("cat", "小貓追小魚", emptyList(), 101f, 59f, 3f, 40f, 32f, 27f, 24f, 18f),
    HAMSTER("hamster", "倉鼠跑滾輪", listOf("A" to "銀灰", "B" to "蜜金", "C" to "奶茶")),
    RABBIT("rabbit", "兔子追胡蘿蔔", listOf("A" to "燕麥", "B" to "銀灰", "C" to "花咖"), 98f, 53f, 4f, 40f, 36f, 25f, 18f, 18f);

    val onWheel get() = this == HAMSTER
    companion object { fun named(id: String?) = entries.firstOrNull { it.id == id } ?: CAT }
}

/** 選中的那一隻和花色；不認得的花色就用第一種 */
class Walker(val kind: WalkerKind, color: String?) {
    val color = kind.colors.firstOrNull { it.first == color }?.first ?: kind.colors.firstOrNull()?.first ?: ""
    /** 圖檔開頭，例如 cat、hamster-B */
    val name = if (this.color.isEmpty()) kind.id else kind.id + "-" + this.color
    override fun equals(other: Any?) = other is Walker && other.name == name
    override fun hashCode() = name.hashCode()
}

class WalkerArt(val walker: Walker, val walk: Bitmap, val sit: Bitmap?, val idle: Bitmap?, val item: Bitmap?, val wheel: Bitmap?, val stand: Bitmap?) {
    companion object {
        /** 只讀選中的那一隻、那一色 */
        fun load(context: Context, walker: Walker): WalkerArt? {
            fun image(name: String): Bitmap? = try { context.assets.open("$name.png").use { BitmapFactory.decodeStream(it) } } catch (e: java.io.IOException) { null }
            val k = walker.kind
            return WalkerArt(walker, image(walker.name + "-walk") ?: return null, image(walker.name + "-sit"), image(walker.name + "-idle"),
                if (k.onWheel) null else image(k.id + "-item"), if (k.onWheel) image(k.id + "-wheel") else null, if (k.onWheel) image(k.id + "-wheel-stand") else null)
        }
    }
}

/**
 * 選字列上面的走道。點不到、也不攔觸控。圖在背景讀；動畫慢一點、掉幾格都沒關係，打字不等它。
 * 走路、踏步、坐下時才重畫；坐著只偶爾動一下，半分鐘沒打字就完全不動
 */
class WalkerView(context: Context) : View(context) {
    val walk = CatWalk()
    var art: WalkerArt? = null; private set
    private var wanted: Walker? = null
    private val main = Handler(Looper.getMainLooper())
    private var lastTime = 0L
    private var idleTick = 0
    private var running = false
    private val u = resources.displayMetrics.density
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
    private val linePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val src = Rect()
    private val dst = RectF()
    /** 已經送出的字，只拿來算步數：不去問 App */
    private var text = ""

    init {
        isClickable = false
        isFocusable = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
    }

    override fun onTouchEvent(event: android.view.MotionEvent?) = false
    val isAnimating get() = running

    /** null：關掉，圖放掉、計時停掉 */
    fun show(walker: Walker?) {
        if (walker == wanted) return
        wanted = walker
        release()
        if (walker == null) return
        val app = context.applicationContext
        loader.execute {
            val memory = ActivityManager.MemoryInfo()
            (app.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager)?.getMemoryInfo(memory)
            val made = if (memory.lowMemory) null else try { WalkerArt.load(app, walker) } catch (e: OutOfMemoryError) { null }
            main.post { if (wanted == walker) put(made) }   // 讀好時已經關掉、換了別隻：不要了
        }
    }

    fun put(a: WalkerArt?) {
        art = a
        walk.onWheel = a?.wheel != null
        walk.hangs = a?.item != null
        a?.walker?.kind?.let { walk.mouth = ((it.mouthX - it.biteX) / 3).toDouble(); walk.lureWidth = it.itemW.toDouble() }
        walk.update(text, false)
        walk.jump()
        if (a != null) schedule()
        invalidate()
    }

    private fun release() {
        stop()
        art = null
        invalidate()
    }

    /** 收起來、記憶體不夠：圖放掉、計時停掉；下次打開再讀 */
    fun drop() { wanted = null; release() }

    fun typed(s: String) { if (wanted != null) text = (text + s).let { if (it.length > 2000) it.takeLast(1500).dropWhile(Char::isLowSurrogate) else it } }
    fun deleted() { if (text.isNotEmpty()) text = text.substring(0, text.offsetByCodePoints(text.length, -1)) }
    fun cleared() { text = "" }

    fun update(typing: Boolean) {
        if (art == null) return
        walk.update(text, typing)
        // 關掉動畫的人：不走路、不踏步，只換位置
        if (!ValueAnimator.areAnimatorsEnabled()) walk.jump()
        if (walk.isLively && running && idleTick > 0) { main.removeCallbacks(frame); running = false }
        schedule()
        invalidate()
    }

    private fun schedule() {
        if (running || !isAttachedToWindow || !ValueAnimator.areAnimatorsEnabled()) return
        running = true
        idleTick = 0
        lastTime = SystemClock.uptimeMillis()
        main.postDelayed(frame, FRAME)
    }

    private fun stop() { main.removeCallbacks(frame); running = false; idleTick = 0 }

    private val frame = object : Runnable {
        override fun run() {
            if (!running) return
            val now = SystemClock.uptimeMillis()
            val lively = walk.advance(minOf(0.25, (now - lastTime) / 1000.0))
            lastTime = now
            // 還站著：等時間到了坐下；坐好了：偶爾動一下，半分鐘就停
            if (!lively && walk.sit >= 1) { if (++idleTick * REST > 30_000) { stop(); invalidate(); return } } else idleTick = 0
            invalidate()
            main.postDelayed(this, if (lively) FRAME else REST)
        }
    }

    override fun onDetachedFromWindow() { stop(); super.onDetachedFromWindow() }
    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) { walk.lap = w / u + CatWalk.BODY_WIDTH }

    private fun part(c: Canvas, image: Bitmap, index: Int, count: Int, left: Float, top: Float, w: Float, h: Float, mirrored: Boolean = false) {
        val cell = image.width / count
        src.set(cell * index, 0, cell * (index + 1), image.height)
        dst.set(left, top, left + w, top + h)
        if (mirrored) { c.save(); c.scale(-1f, 1f, left + w / 2, 0f) }
        c.drawBitmap(image, src, dst, paint)
        if (mirrored) c.restore()
    }

    override fun onDraw(c: Canvas) {
        val a = art ?: return
        c.save()
        c.clipRect(0, 0, width, height)
        c.scale(u, u)
        val lane = width / u
        val left = if (a.wheel == null) walk.position(CatWalk.BODY_WIDTH).toFloat() else lane - WHEEL_MARGIN - WHEEL - WHEEL_INSET
        a.stand?.let { part(c, it, 0, 1, left + WHEEL_INSET, 0f, WHEEL, WHEEL) }
        a.item?.let { drawLure(c, a.walker.kind, it) }
        val strip: Bitmap
        val count: Int
        val i: Int
        if (walk.sit >= 1 && a.idle != null) { strip = a.idle; count = 6; i = (idleTick % (HOLD + count) - HOLD).coerceAtLeast(0) }
        else if (walk.sit > 0 && a.sit != null) { strip = a.sit; count = 4; i = walk.sitFrame(count) }
        else { strip = a.walk; count = 12; i = walk.frame(count) }
        part(c, strip, i, count, left, 0f, 40f, 32f, walk.facesLeft)
        a.wheel?.let {
            val x = left + WHEEL_INSET + WHEEL / 2
            c.save()
            c.rotate(Math.toDegrees(walk.wheelAngle(WHEEL_RADIUS)).toFloat(), x, WHEEL / 2)
            // 輪圈外面有一點光暈，縮一點點轉的時候才不會被切到
            part(c, it, 0, 1, x - RIM / 2, (WHEEL - RIM) / 2, RIM, RIM)
            c.restore()
        }
        c.restore()
    }

    private fun drawLure(c: Canvas, k: WalkerKind, image: Bitmap) {
        val lure = walk.lure
        val top = (k.mouthY - k.biteY) / 3
        val y = top - (1 - walk.drop).toFloat() * (top + k.itemH)   // 新的從上緣外面垂下來
        val hook = if (lure.mirrored) k.itemW - k.hookX / 3 else k.hookX / 3
        val endX = lure.x.toFloat() + hook
        val endY = y + k.hookY / 3
        if (endY > 0) {
            val startX = lure.top.toFloat() + hook
            c.save()
            c.rotate(-Math.toDegrees(atan2((endX - startX).toDouble(), endY.toDouble())).toFloat(), startX, 0f)
            val length = hypot(endX - startX, endY)
            // 深色細線鑲白邊：淺色、深色、照片背景上都看得到
            linePaint.color = 0xE6FFFFFF.toInt()
            c.drawRect(startX - 0.83f, 0f, startX + 0.83f, length, linePaint)
            linePaint.color = 0xFF404040.toInt()
            c.drawRect(startX - 0.5f, 0f, startX + 0.5f, length, linePaint)
            c.restore()
        }
        part(c, image, 0, 1, lure.x.toFloat(), y, k.itemW, k.itemH, lure.mirrored)
    }

    companion object {
        const val HEIGHT = 32f
        private const val FRAME = 33L
        private const val REST = 125L
        private const val HOLD = 14
        private const val WHEEL = 32f
        private const val RIM = 95f / 3
        private const val WHEEL_MARGIN = 8f
        private const val WHEEL_INSET = 4f
        private const val WHEEL_RADIUS = 42.71 / 3
        internal val loader = Executors.newSingleThreadExecutor { Thread(it, "walker-art").apply { isDaemon = true; priority = Thread.MIN_PRIORITY } }
    }
}
