package com.startown.starkeyboard

import com.startown.starkeyboard.core.CatWalk
import org.junit.Assert.*
import org.junit.Test

/** 小動物的步數和姿勢。和 iPhone 的 CatWalkTests 檢查一樣的事 */
class CatWalkTest {
    private fun CatWalk.run(seconds: Double) { repeat((seconds * 60).toInt()) { advance(1.0 / 60) } }
    private fun CatWalk.finish() { var n = 0; while (isMoving && n++ < 600) advance(1.0 / 60); assertFalse("走不完", isMoving) }

    @Test fun oneStepPerCharacter() {
        val c = CatWalk()
        for (s in listOf("早", "早安", "早安😀")) { c.update(s, false); assertFalse(c.facesLeft); c.finish() }
        assertEquals(3 * CatWalk.STRIDE, c.x, 0.0)
        c.update("早安", false)
        assertTrue("刪字要回頭", c.facesLeft)
        c.finish()
        assertEquals(2 * CatWalk.STRIDE, c.x, 0.0)
        c.update("早安啊", false)
        assertFalse("又打字就轉回來", c.facesLeft)
        c.update("", false); c.finish()
        assertEquals(0.0, c.position(40.0), 0.0)
        assertFalse("清空了就面向右邊準備出發", c.facesLeft)
    }

    @Test fun composingMarchesInPlace() {
        val c = CatWalk()
        c.update("", true)
        val frames = HashSet<Int>()
        repeat(70) { c.advance(1.0 / 60); frames.add(c.frame(12)) }
        assertEquals("還沒送出，位置不動", 0.0, c.x, 0.0)
        assertEquals("整輪踏步都有播到", 12, frames.size)
        c.run(CatWalk.MARCH_LIMIT + 4)
        assertEquals("打到一半放著也會坐下", 1.0, c.sit, 0.0)
        assertFalse(c.isLively)
    }

    @Test fun sitsAfterAPauseAndStandsUpFirst() {
        val c = CatWalk()
        c.update("早", false)
        c.advance(1.0 / 60)
        assertEquals("先站起來再走", 0.0, c.x, 0.0)
        c.finish()
        assertFalse("站著等的時候不用一直重畫", c.isLively)
        val frames = ArrayList<Int>()
        repeat(150) { c.advance(1.0 / 60); if (c.sit > 0 && c.sit < 1) frames.add(c.sitFrame(4)) }
        assertEquals(listOf(0, 1, 2, 3), frames.distinct())
        assertEquals(1.0, c.sit, 0.0)
    }

    @Test fun aLongPasteDoesNotTakeForever() {
        val c = CatWalk()
        c.update("字".repeat(5000), false)
        c.run(3.0)
        assertFalse(c.isMoving)
        assertEquals(5000, c.steps)
    }

    @Test fun foodStaysInTheLane() {
        for (lap in listOf(360.0, 400.0, 760.0)) {
            val c = CatWalk(); c.hangs = true; c.lap = lap; c.mouth = 32.7
            c.jump()
            val r = java.util.Random(1)
            var text = ""
            repeat(300) {
                text = if (r.nextInt(3) == 0) text.dropLast(1) else text + "字"
                c.update(text, r.nextBoolean())
                repeat(r.nextInt(20)) {
                    c.advance(1.0 / 30)
                    assertTrue(c.lure.x.isFinite() && c.lure.x >= -40 && c.lure.x <= lap)
                    assertTrue("線不能拉得太斜", kotlin.math.abs(c.lure.top - c.lure.x) <= 12.0001)
                }
            }
            c.run(8.0)
            assertFalse(c.isLively)
        }
    }

    @Test fun wheelFollowsTheFeetAndStops() {
        val c = CatWalk(); c.onWheel = true; c.jump()
        c.update("你好早安大家", false); c.run(5.0)
        assertTrue(c.rolled > 20)
        assertTrue("往右跑，輪子順時針", c.wheelAngle(1e9) > 0)
        assertEquals("和別隻一樣往前走", 6 * CatWalk.STRIDE, c.position(40.0), 0.01)
        assertFalse("停了就不用再重畫", c.isLively)
        val stopped = c.rolled
        c.run(1.0); assertEquals(stopped, c.rolled, 0.0)
        c.update("你好早安大", false); c.run(0.5)
        assertTrue("刪字反著滾", c.rolled < stopped)
    }
}
