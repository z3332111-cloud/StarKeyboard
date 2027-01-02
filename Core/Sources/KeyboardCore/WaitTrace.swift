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
    private static var parts: [String: Double] = [:]
    /// 量某一段花多久（同一個動作裡做好幾次就加起來）。一段可以包著另一段
    static func part<T>(_ name: String, _ body: () -> T) -> T {
        guard Thread.isMainThread else { return body() }
        lock.lock(); stages.append(name); lock.unlock()
        let from = on ? now() : 0
        defer {
            lock.lock()
            if on { parts[name, default: 0] += now() - from }
            stages.removeLast()
            lastStage = name
            lock.unlock()
        }
        return body()
    }
    private static var stages: [String] = [], lastStage = ""
    /// 主執行緒現在在做哪一段（從外到裡）；不在任何一段裡就說剛做完的是哪一段
    static var doing: String {
        lock.lock(); defer { lock.unlock() }
        return stages.isEmpty ? (lastStage.isEmpty ? "不知道" : "「\(lastStage)」之後") : stages.joined(separator: " → ")
    }
    /// 這個動作裡每一段花多久，從久到短；讀完歸零，所以每個動作分開算
    static func takeParts() -> [(name: String, ms: Double)] {
        lock.lock(); defer { parts = [:]; lock.unlock() }
        return parts.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }

    private static var marks: [(name: String, at: Double)] = []
    /// 記下某件事發生的時間（哪一條執行緒都可以），用來比誰先誰後
    static func mark(_ name: String) {
        guard on else { return }
        lock.lock(); marks.append((name, now())); lock.unlock()
    }
    static func takeMarks() -> [(name: String, at: Double)] { lock.lock(); defer { marks = []; lock.unlock() }; return marks }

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
