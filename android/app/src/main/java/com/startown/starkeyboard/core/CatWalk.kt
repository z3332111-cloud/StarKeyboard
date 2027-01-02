package com.startown.starkeyboard.core

import kotlin.math.*

/**
 * 選字列上面的小動物：送出一個字往前一步，刪掉就回頭走；注音還在打時原地踏步，停下來就坐下。
 * 這裡只算步數、位置和姿勢，不碰畫面。和 iPhone 的 CatWalk.swift 一樣，改的時候兩邊一起改
 */
class CatWalk {
    var steps = 0; private set
    /** 沒有折返的總距離（dp）；畫的時候再換算成走道上的位置 */
    var x = 0.0; private set
    /** 累積走了多遠（決定播到哪一張） */
    var walked = 0.0; private set
    var facesLeft = false; private set
    /** 走出右邊要多遠才會從左邊再出來（走道寬＋角色寬） */
    var lap = 400.0
    /** 0 是站著、1 是坐好了，中間是正在坐下或站起來 */
    var sit = 1.0; private set

    /** 食物吊在線上、一直在角色面前 */
    var hangs = false
    /** 面向右邊時，食物的左邊離身體左邊剩這麼遠就是碰到嘴。每個角色不一樣 */
    var mouth = 36.0
    var lureWidth = 24.0
    private var swung = SWING_TIME
    private var swingFrom = 0.0
    private var lureLeft = false
    private var lureIndex = 0
    private var lureRel = 0.0
    /** 新的食物垂下來多少（1 是垂好了） */
    var drop = 1.0; private set
    val isSwinging: Boolean get() = hangs && swung < SWING_TIME

    /** 在滾輪裡跑（倉鼠）：人不移動，輪子跟著腳轉；腳停了輪子再慢慢停 */
    var onWheel = false
    var rolled = 0.0; private set
    private var rollSpeed = 0.0
    /** 輪子轉了多少（弧度，正的是順時針）：往右跑，輪子也往右滾 */
    fun wheelAngle(radius: Double) = if (radius > 0) (rolled / radius) % (2 * PI) else 0.0

    private var composing = false
    private var sinceKey = 0.0
    private var still = 0.0
    private var committed = 0
    private var lastContext = ""

    val target: Double get() = steps * STRIDE
    val isMoving: Boolean get() = x != target
    val isMarching: Boolean get() = composing && sinceKey < MARCH_LIMIT
    private val feetAreDown: Boolean get() = (walked / STRIDE).let { abs(it - it.roundToLong()) < 1e-6 }
    private val usesFeet: Boolean get() = isMoving || isMarching || !feetAreDown
    /** 要一格一格播；不用的時候畫面就不必一直重畫 */
    val isLively: Boolean get() = usesFeet || (onWheel && rollSpeed != 0.0) || isSwinging || (hangs && drop < 1) || (sit < 1 && still >= SIT_DELAY)

    /** context：已經送出的字；typing：還有沒送出的（只決定要不要原地踏步，不會往前走） */
    fun update(context: String, typing: Boolean) {
        committed = count(committed, lastContext, context)
        lastContext = context
        steps = max(0, committed)
        composing = typing
        sinceKey = 0.0
        if (usesFeet || target != x) still = 0.0
        if (target != x) facesLeft = target < x
        // 差超過一圈（貼一大段、整段刪掉）：多的圈數不用真的走完
        val gap = target - x
        if (abs(gap) >= lap && lap > 0) x += truncate(gap / lap) * lap
        if (x == target) settle()
        followLure()
    }

    /** 直接到定點坐好（剛打開鍵盤、使用者關掉動畫） */
    fun jump() {
        x = target
        rollSpeed = 0.0
        walked = (walked / STRIDE).roundToLong() * STRIDE
        composing = false
        still = 0.0
        sit = 1.0
        settle()
        followLure()
        swung = SWING_TIME
        drop = 1.0
        lureRel = lureTarget
    }

    /** 過了 seconds 秒；回傳是不是還要一格一格播 */
    fun advance(seconds: Double): Boolean {
        val dt = max(0.0, seconds)
        val before = walked
        sinceKey += dt
        if (sit == 0.0 || !usesFeet) {   // 先站起來，線才開始盪
            swung = min(SWING_TIME, swung + dt)
            drop = min(1.0, drop + dt / DROP_TIME)
        }
        if (usesFeet) {
            still = 0.0
            if (sit > 0) sit = max(0.0, sit - dt / RISE_TIME)   // 坐著：先站起來再走
            else if (isMoving) move(dt)
            else if (isMarching) { facesLeft = false; walked += MARCH_SPEED * dt }
            else walked = min(ceil(walked / STRIDE) * STRIDE, walked + MARCH_SPEED * dt)   // 最後一步踩完再停
        } else {
            still += dt
            if (sit < 1 && still >= SIT_DELAY) sit = min(1.0, sit + dt / SIT_TIME)
        }
        followLure()
        roll(walked - before, dt)
        return isLively
    }

    private fun roll(stepped: Double, dt: Double) {
        if (!onWheel || dt <= 0) return
        if (stepped > 0) rollSpeed = (if (facesLeft) -stepped else stepped) / dt
        else {
            rollSpeed *= exp(-dt / COAST_TIME)
            if (abs(rollSpeed) < 2) rollSpeed = 0.0
        }
        rolled += rollSpeed * dt
    }

    private val nextItem: Int get() = ceil((x - LURE_GAP) / STRIDE).toInt()
    private val lureTarget: Double
        get() = if (facesLeft) BODY_WIDTH - mouth - LURE_GAP - lureWidth else nextItem * STRIDE + mouth + LURE_GAP - x

    /** 轉身就開始盪；往前走碰到嘴就換一條新的垂下來。往回走時食物只是跟著 */
    private fun followLure() {
        val n = nextItem
        if (facesLeft != lureLeft) {
            lureLeft = facesLeft
            swingFrom = lureRel
            swung = 0.0
        } else if (!facesLeft && n > lureIndex) {
            drop = 0.0
            swung = SWING_TIME
        }
        lureIndex = n
        lureRel = lureTarget + (swingFrom - lureTarget) * swing
    }

    private val swing: Double
        get() = if (swung >= SWING_TIME) 0.0 else exp(-5 * swung) * cos(9 * swung) * (1 - swung / SWING_TIME)

    /** x：食物的左邊，top：線的上端（對應食物的左邊），mirrored：食物在左邊，要左右反過來 */
    class Lure(val x: Double, val top: Double, val mirrored: Boolean)
    val lure: Lure get() {
        val mirrored = lureRel + lureWidth / 2 < BODY_WIDTH / 2
        if (!facesLeft && !isSwinging) return position(BODY_WIDTH, lureRel).let { Lure(it, it, mirrored) }
        val p = position(BODY_WIDTH)
        fun place(rel: Double) = if (rel < 0) max(0.0, p + rel) else p + rel   // 太靠左邊就貼著邊邊
        val food = place(lureRel)
        // 線的上端先到，食物跟在後面甩過去
        val t = min(1.0, swung / 0.25)
        val ease = t * t * (3 - 2 * t)
        val top = place(lureTarget + if (isSwinging) (swingFrom - lureTarget) * (1 - ease) else 0.0)
        return Lure(food, top.coerceIn(food - 12, food + 12), mirrored)
    }

    private fun move(dt: Double) {
        val gap = target - x
        // 平常一步約 0.2 秒；離得遠就小跑步跟上，打得快也不會越差越遠
        val step = min(abs(gap), max(70.0, abs(gap) / 0.35) * dt)
        walked += step
        if (step >= abs(gap) - 0.01) { x = target; settle() } else x += if (gap > 0) step else -step
    }

    /** 回到起點就轉回來面向右邊，準備出發 */
    private fun settle() { if (steps == 0) facesLeft = false }

    /** 角色的左邊在走道上的位置：從左邊出發，走出右邊後從左邊進來。ahead：在角色前面多遠 */
    fun position(width: Double, ahead: Double = 0.0): Double {
        if (lap <= 0) return 0.0
        var p = (x + ahead + width) % lap
        if (p < 0) p += lap
        return p - width
    }

    fun frame(count: Int): Int = if (count <= 0) 0 else (walked / CYCLE * count + 1e-6).toInt() % count
    /** 從站到坐的第幾張；站起來時倒著播 */
    fun sitFrame(count: Int): Int = (sit * count).toInt().coerceIn(0, max(0, count - 1))

    companion object {
        /** 一個字走多遠（dp）；走路的圖一輪是兩步 */
        const val STRIDE = 14.0
        const val CYCLE = STRIDE * 2
        const val SIT_DELAY = 1.5
        const val SIT_TIME = 0.32
        const val RISE_TIME = 0.16
        const val MARCH_SPEED = STRIDE / 0.4
        const val MARCH_LIMIT = 5.0
        const val BODY_WIDTH = 40.0
        const val LURE_GAP = 11.0
        const val SWING_TIME = 0.9
        const val DROP_TIME = 0.15
        const val COAST_TIME = 0.3

        private fun length(s: String) = s.codePointCount(0, s.length)
        /** 多了幾個字、少了幾個字；開頭可能被切掉，不能直接數 */
        fun count(n: Int, old: String, new: String): Int = when {
            new.isEmpty() -> 0
            new == old -> n
            new.startsWith(old) -> n + length(new) - length(old)
            old.startsWith(new) -> max(length(new), n - (length(old) - length(new)))
            else -> length(new)
        }
    }
}
