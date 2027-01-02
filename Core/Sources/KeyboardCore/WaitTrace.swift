import Foundation

/// 測試用：主執行緒卡住時，分得出是在等選字佇列、等引擎的鎖、還是自己在算。
/// 平常 on 是 false，什麼都不記；只記次數和時間，不記打了什麼字
enum WaitTrace {
    struct Totals {
        /// 等選字佇列輪到自己、輪到之後在裡面算（毫秒，只算主執行緒）
        var queueWait = 0.0, queueWork = 0.0
        /// 等引擎或字典的鎖（毫秒，只算主執行緒）
        var lockWait = 0.0
        /// 查了幾次字典（所有執行緒）
        var queries = 0

        static func - (a: Totals, b: Totals) -> Totals {
            Totals(queueWait: a.queueWait - b.queueWait, queueWork: a.queueWork - b.queueWork, lockWait: a.lockWait - b.lockWait, queries: a.queries - b.queries)
        }
    }

    static var on = false
    private static let lock = NSLock()
    private static var sums = Totals()

    static var totals: Totals { lock.lock(); defer { lock.unlock() }; return sums }
    static func add(_ change: (inout Totals) -> Void) { lock.lock(); change(&sums); lock.unlock() }
    private static var longest: [String: (ms: Double, n: Int)] = [:]
    /// 量某一段花多久，只留每一段最久的那次
    static func part<T>(_ name: String, _ body: () -> T) -> T {
        guard on else { return body() }
        let from = now()
        defer {
            let ms = now() - from
            lock.lock()
            let old = longest[name] ?? (0, 0)
            longest[name] = (max(old.ms, ms), old.n + 1)
            lock.unlock()
        }
        return body()
    }
    /// 每一段最久的那次，從久到短；讀完歸零
    static func takeParts() -> [(name: String, ms: Double, n: Int)] {
        lock.lock(); defer { longest = [:]; lock.unlock() }
        return longest.map { ($0.key, $0.value.ms, $0.value.n) }.sorted { $0.1 > $1.1 }
    }

    static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
}

/// 一般的遞迴鎖；量的時候多記主執行緒等了多久
final class TracedLock {
    private let inner = NSRecursiveLock()

    func lock() {
        guard WaitTrace.on, Thread.isMainThread else { inner.lock(); return }
        if inner.try() { return }
        let from = WaitTrace.now()
        inner.lock()
        let waited = WaitTrace.now() - from
        WaitTrace.add { $0.lockWait += waited }
    }

    func unlock() { inner.unlock() }
}
