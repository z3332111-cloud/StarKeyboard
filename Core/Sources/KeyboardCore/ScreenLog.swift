import Foundation

/// 每個鍵盤畫面什麼時候載入、出現、收起、放掉，是不是同一個程式。
/// iOS 會同時留著好幾個鍵盤畫面，以前大家共用一個「還開著」的記號：
/// 新畫面先出現、舊畫面後收起時會誤報，舊畫面晚收起又會把新畫面的記號清掉變成漏報。
/// 只記編號、時間和動作種類，不記打的字。卡住時是從別的執行緒寫，所以每一項都有鎖
final class ScreenLog {
    /// 上一次是怎麼結束的。沒有證據就說不知道，不要猜成當掉
    enum Ending: Equatable {
        /// 程式出錯（有留下錯誤位置）
        case error
        /// 結束前幾秒記憶體快滿了（推測）
        case lowMemory
        /// 結束前主畫面正卡住
        case stuck(String)
        /// 切到別的 App 之後才結束：多半是系統正常收掉
        case background
        case unknown
        /// 程式沒有結束，但舊畫面沒說收起就換成新的：畫面可能被系統換掉
        case replaced

        var text: String {
            switch self {
            case .error: return "鍵盤程式出錯了"
            case .lowMemory: return "結束前記憶體快滿了，可能是系統把鍵盤關掉（推測）"
            case .stuck(let what): return "結束前主畫面沒有反應：\(what)"
            case .background: return "切到別的 App 之後被系統收掉，多半是正常的"
            case .unknown: return "沒有正常收起來，原因不明"
            case .replaced: return "鍵盤程式沒有結束，但畫面沒說收起就被換掉了"
            }
        }
        /// 要不要主動跟使用者說
        var worthTelling: Bool { self != .background && self != .replaced }
    }

    private static let stateKey = "screenLogState", eventsKey = "screenLogEvents"
    static let maxEvents = 60
    private let d: UserDefaults
    private let lock = NSRecursiveLock()
    private let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); return f }()
    /// 這次啟動的編號：同一個程式裡的畫面都一樣
    let run: String
    private(set) var showing: [Int] = []
    /// 每個畫面出現時，有哪些舊畫面還沒說收起（記是第幾次出現，之後又重新打開的不算）
    private var handoff: [Int: [Int: Int]] = [:]
    private var times: [Int: Int] = [:]
    private var isFirst = true
    private var background = false
    private var left = 0.0
    private var stuck: String?

    init(defaults: UserDefaults, run: String = String(UUID().uuidString.prefix(4))) {
        d = defaults
        self.run = run
    }

    /// 記一行（哪一條執行緒都可以）
    func note(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        var list = d.stringArray(forKey: Self.eventsKey) ?? []
        list.append("\(clock.string(from: Date())) 程式\(run) \(text)")
        if list.count > Self.maxEvents { list.removeFirst(list.count - Self.maxEvents) }
        d.set(list, forKey: Self.eventsKey)
    }

    var events: [String] { d.stringArray(forKey: Self.eventsKey) ?? [] }

    private func save() {
        var state: [String: Any] = ["run": run, "showing": !showing.isEmpty, "background": background, "left": left]
        if let stuck { state["stuck"] = stuck }
        d.set(state, forKey: Self.stateKey)
    }

    /// 畫面出現。回傳上一個「程式」是怎麼結束的（正常收起、或是同一個程式裡換畫面：nil）
    func appear(_ id: Int, hadError: Bool = false) -> Ending? {
        lock.lock(); defer { lock.unlock() }
        var ending: Ending?
        if isFirst {
            isFirst = false
            let old = d.dictionary(forKey: Self.stateKey) ?? [:]
            if hadError { ending = .error }
            else if old["showing"] as? Bool == true, old["run"] as? String != run {
                let mb = old["left"] as? Double ?? 0
                if let what = old["stuck"] as? String { ending = .stuck(what) }
                else if mb > 0, mb < 30 { ending = .lowMemory }
                else if old["background"] as? Bool == true { ending = .background }
                else { ending = .unknown }
            }
            if let ending { note("上一個程式 \(old["run"] as? String ?? "?")：\(ending.text)") }
        }
        // 舊畫面可能只是晚一點才說收起，先記著，過幾秒再看
        let others = showing.filter { $0 != id }
        handoff[id] = Dictionary(uniqueKeysWithValues: others.map { ($0, times[$0, default: 0]) })
        times[id, default: 0] += 1
        background = false
        stuck = nil
        showing.removeAll { $0 == id }
        showing.append(id)
        note("畫面\(id) 出現" + (others.isEmpty ? "" : "（畫面\(others.map(String.init).joined(separator: "、")) 還沒說收起）"))
        save()
        return ending
    }

    /// 出現幾秒後再看：舊畫面到現在都沒說收起、也真的看不到了，就是被系統換掉了。
    /// 只有最新的畫面可以判斷；visible：那個畫面現在是不是還真的在用
    func settle(_ id: Int, visible: (Int) -> Bool = { _ in false }) -> Ending? {
        lock.lock(); defer { lock.unlock() }
        let before = handoff.removeValue(forKey: id) ?? [:]
        guard showing.last == id else { return nil }
        let lost = before.filter { showing.contains($0.key) && times[$0.key] == $0.value && !visible($0.key) }.keys.sorted()
        guard !lost.isEmpty else { return nil }
        showing.removeAll { lost.contains($0) }
        note("畫面\(lost.map(String.init).joined(separator: "、")) 沒說收起就換成畫面\(id)，程式還在")
        save()
        return .replaced
    }

    func disappear(_ id: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let i = showing.firstIndex(of: id) else { note("畫面\(id) 收起（晚到）"); return }
        showing.remove(at: i)   // 只收自己的：別的畫面還開著，記號要留著
        note("畫面\(id) 收起")
        save()
    }

    /// 畫面真的被放掉
    func released(_ id: Int) {
        lock.lock(); defer { lock.unlock() }
        let wasShowing = showing.contains(id)
        showing.removeAll { $0 == id }
        note("畫面\(id) 放掉" + (wasShowing ? "（沒說收起）" : ""))
        if wasShowing { save() }
    }

    func host(inBackground: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard background != inBackground else { return }
        background = inBackground
        note(inBackground ? "App 到背景" : "App 回到前面")
        save()
    }

    /// 每隔幾秒記一次還剩多少記憶體（只在變很多、或快滿時才寫）
    func remaining(_ mb: Double) {
        lock.lock(); defer { lock.unlock() }
        guard mb > 0, abs(mb - left) >= 10 || (mb < 40 && abs(mb - left) >= 3) else { return }
        left = mb
        save()
    }

    /// 主畫面卡住：正在做什麼。又動了就傳 nil
    func stuck(_ what: String?) {
        lock.lock(); defer { lock.unlock() }
        stuck = what
        save()
    }

    /// 自己要結束程式（不是當掉）
    func willExit(_ why: String) {
        lock.lock(); defer { lock.unlock() }
        showing = []
        note(why)
        save()
    }
}

/// 看主執行緒有沒有回應。每半秒丟一個小工作過去，超過 1 秒沒做完，就先記下正在做哪一段（之後被系統關掉也留得住）
final class MainWatch {
    private let queue = DispatchQueue(label: "nuonuo.main-watch", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var asked: Double?, reported = false, lastTick = 0.0, longest = 0.0
    private let limit: Double
    private let post: (@escaping () -> Void) -> Void
    var onStuck: ((String) -> Void)?
    var onBack: ((Double) -> Void)?

    init(limit: Double = 1, post: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        self.limit = limit
        self.post = post
    }

    func start() {
        guard timer == nil else { return }
        forget()
        lock.lock(); lastTick = 0; lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + limit / 2, repeating: limit / 2, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick(now: ProcessInfo.processInfo.systemUptime) }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil; forget() }
    /// 不再等了：記過「卡住」的要說一聲已經結束，不然下次會被當成上次的死因
    private func forget() {
        lock.lock()
        let was = reported
        asked = nil; reported = false
        lock.unlock()
        if was { onBack?(0) }
    }
    deinit { timer?.cancel() }

    /// 這段時間最久卡了幾秒；讀完歸零
    func takeLongest() -> Double { lock.lock(); defer { longest = 0; lock.unlock() }; return longest }

    func tick(now: Double) {
        lock.lock()
        // 這個計時器自己也停了：是整個程式被系統暫停，不是主執行緒卡住
        let paused = lastTick > 0 && now - lastTick > limit * 1.5
        lastTick = now
        if paused { lock.unlock(); forget(); lock.lock() }
        if let from = asked {
            let late = now - from > limit && !reported
            if late { reported = true }
            lock.unlock()
            if late { onStuck?(WaitTrace.doing) }
            return
        }
        asked = now
        lock.unlock()
        post { [weak self] in self?.answered(asked: now, now: ProcessInfo.processInfo.systemUptime) }
    }

    func answered(asked from: Double, now: Double) {
        lock.lock()
        guard asked == from else { lock.unlock(); return }
        asked = nil
        longest = max(longest, now - from)
        let was = reported
        reported = false
        lock.unlock()
        if was { onBack?(now - from) }
    }
}
