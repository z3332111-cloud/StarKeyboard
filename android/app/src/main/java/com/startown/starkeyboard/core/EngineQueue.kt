package com.startown.starkeyboard.core

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** 算到一半發現已經不需要了（使用者又打了別的鍵） */
class Obsolete : RuntimeException() {
    override fun fillInStackTrace(): Throwable = this
}

/**
 * 字典和選字學習只在這一條隊伍裡用，一件一件照順序做，所以不用上鎖，打字的畫面也不用等。
 * 學習、換前文這種一定要做的用 job；查候選用 latest（還沒輪到、又有新的要查，舊的就直接不做）。
 */
class EngineQueue(name: String = "engine", private val onError: (Throwable) -> Unit = {}) {
    private class Task(val latest: Boolean, val body: () -> Unit)
    private val tasks = ArrayDeque<Task>()
    private var closed = false
    private val thread = Thread({ loop() }, name).also { it.isDaemon = true; it.start() }

    /** 畫面等結果等了多久（毫秒），只留最近 2000 次。檢查用 */
    private val waits = ArrayDeque<Double>()
    fun waited(): List<Double> = synchronized(waits) { waits.toList() }
    val waiting: Int get() = synchronized(tasks) { tasks.size }

    fun job(body: () -> Unit) = add(Task(false, body))

    fun latest(body: () -> Unit) = add(Task(true, body))

    private fun add(t: Task) {
        synchronized(tasks) {
            if (closed) return
            if (t.latest) tasks.removeAll { it.latest }
            tasks.addLast(t)
            (tasks as Object).notify()
        }
    }

    /** 一定要當場知道答案（送出）才用。超過時間、出錯都回傳 null */
    fun <T> ask(ms: Long, body: () -> T): T? {
        if (Thread.currentThread() === thread) return body()
        var answer: T? = null
        val done = CountDownLatch(1)
        job { try { answer = body() } finally { done.countDown() } }
        return if (wait(done, ms)) answer else null
    }

    fun wait(done: CountDownLatch, ms: Long): Boolean {
        val start = System.nanoTime()
        val ok = !synchronized(tasks) { closed } && done.await(ms, TimeUnit.MILLISECONDS)
        synchronized(waits) { waits.addLast((System.nanoTime() - start) / 1e6); if (waits.size > 2000) waits.removeFirst() }
        return ok
    }

    /** 排著的學習做完就結束，之後再來的都不收 */
    fun close() = synchronized(tasks) { closed = true; tasks.removeAll { it.latest }; (tasks as Object).notify() }

    private fun loop() {
        while (true) {
            val t = synchronized(tasks) {
                while (tasks.isEmpty()) { if (closed) return; (tasks as Object).wait() }
                tasks.removeFirst()
            }
            try { t.body() } catch (_: Obsolete) {} catch (e: Throwable) { runCatching { onError(e) } }
        }
    }
}
