import Foundation
import Darwin
import os

/// 當掉紀錄：鍵盤被 iOS 關掉（通常是記憶體超過）時沒有機會留下訊息，所以平常就記幾個小足跡
/// （做了什麼、當時用了多少記憶體），下次打開時發現上次沒有正常收起來，就把那串足跡留著給使用者複製。
/// 只記動作名稱和記憶體，不記打的字。
enum CrashTrail {
    private static let trailKey = "crashTrail"
    private static let lastKey = "crashTrailLast"
    private static let historyKey = "crashTrailHistory"
    private static let d = UserDefaults.standard

    /// 離系統把鍵盤關掉還剩多少記憶體（MB）。每支手機、每個 App 裡都不一樣（紀錄看過 100MB 就被關、也看過 170MB 還活著；
    /// iPhone16,2 的系統紀錄是 177MB 被關）
    /// 系統沒給這個數字時是 0：當成不知道
    static func remainingMB() -> Double { remainingForTest ?? systemRemainingMB() }
    /// 測試用：假裝還剩這麼多
    static var remainingForTest: Double?
    private static func systemRemainingMB() -> Double {
        Double(os_proc_available_memory()) / 1_048_576
    }

    /// 離被關掉剩不到 mb（不知道剩多少時算「還夠」，免得每次收起來都重新開始）
    static func remainingBelow(_ mb: Double) -> Bool {
        let left = remainingMB()
        return left > 0 && left < mb
    }

    /// 程式已經不用、但還沒還給系統的記憶體：現在就還
    static func giveBackFreed() { malloc_zone_pressure_relief(nil, 0) }

    /// 記憶體用在哪：程式資料（正在用／向系統拿了多少）、圖片畫面、被壓縮的。看得出是哪一種一直變多
    static func breakdown() -> String {
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        let mb = 1_048_576.0
        var text = "資料 \(Int(Double(heap.size_in_use) / mb))／\(Int(Double(heap.size_allocated) / mb))"
        if let info = vmInfo() {
            text += "、圖 \(Int(Double(info.ledger_tag_graphics_footprint) / mb))、壓縮 \(Int(Double(info.compressed) / mb))"
        }
        return text
    }

    static func footprintMB() -> Double { vmInfo().map { Double($0.phys_footprint) / 1_048_576 } ?? -1 }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info : nil
    }

    /// 記一個足跡（最多留 40 筆）
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func mark(_ event: String) {
        let line = "\(clock.string(from: Date())) \(String(format: "%.1f", footprintMB()))MB \(event)"
        var list = d.stringArray(forKey: trailKey) ?? []
        list.append(line)
        if list.count > 40 { list.removeFirst(list.count - 40) }
        d.set(list, forKey: trailKey)
    }

    /// 每個畫面什麼時候出現、收起，是不是同一個程式
    static let screens = ScreenLog(defaults: d)
    private static let watch = MainWatch()

    /// 鍵盤畫面出現。上一個程式沒有正常結束，就把它的足跡存下來，回傳是哪一種結束
    static func start(_ screen: Int) -> ScreenLog.Ending? {
        let error = pendingError
        pendingError = nil
        let ending = screens.appear(screen, hadError: error != nil)
        let crashed = ending != nil
        var list = crashed ? (d.stringArray(forKey: trailKey) ?? []) : []
        if let ending { list.append("（\(ending.text)）") }
        if let error {
            list.append("—— 出錯的地方 ——")
            list.append(contentsOf: error.split(separator: "\n").prefix(40).map(String.init))
        }
        // 之前每次收起來時用了多少記憶體：看得出是慢慢變多，還是突然變多
        if crashed, let history = d.stringArray(forKey: historyKey), !history.isEmpty {
            list.append("—— 之前收起來時的記憶體 ——")
            list.append(history.joined(separator: "、"))
        }
        if crashed, !list.isEmpty {
            d.set(list, forKey: lastKey)
        }
        d.set([String](), forKey: trailKey)
        screens.remaining(remainingMB())
        mark("開啟（還剩 \(Int(remainingMB()))MB 可以用）")
        watch.onStuck = { what in
            screens.stuck(what)
            screens.note("主畫面超過 1 秒沒反應：\(what)")
            stuckForTest?(what)
        }
        watch.onBack = { seconds in
            screens.stuck(nil)
            guard seconds > 0 else { return }
            screens.note(String(format: "主畫面又動了，這次停了 %.1f 秒", seconds))
        }
        watch.start()
        return ending
    }

    /// 測試用：卡住時通知
    static var stuckForTest: ((String) -> Void)?

    /// 鍵盤正常收起來
    static func finish(_ screen: Int) {
        mark("收起")
        screens.disappear(screen)
        if screens.showing.isEmpty { watch.stop() }
        remember("\(Int(footprintMB()))（\(breakdown())）")
    }

    /// 記到「之前收起來時的記憶體」（最多 12 筆），例如「21:03 85」或「21:05 重新開始」
    static func remember(_ note: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        var history = d.stringArray(forKey: historyKey) ?? []
        history.append("\(f.string(from: Date())) \(note)")
        if history.count > 12 { history.removeFirst(history.count - 12) }
        d.set(history, forKey: historyKey)
    }

    // MARK: - 程式出錯時留下位置

    /// 上次程式出錯留下的內容（install 時讀出來，start 時接到當掉紀錄）
    private static var pendingError: String?
    private static var errorFD: Int32 = -1
    private static var frames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?

    private static var errorFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("crash-error.txt")
    }

    /// 鍵盤一載入就裝好：閃退時把「哪一種錯、在哪一段程式」寫進小檔案，下次打開再接到當掉紀錄。
    /// 寫完照常讓系統結束（系統自己的閃退報告也照樣會有）
    static func install() {
        guard errorFD < 0 else { return }
        let path = errorFile.path
        if let data = FileManager.default.contents(atPath: path), !data.isEmpty {
            pendingError = String(decoding: data.prefix(16_000), as: UTF8.self)
        }
        errorFD = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard errorFD >= 0 else { return }
        frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 48)
        NSSetUncaughtExceptionHandler { e in
            let text = "例外：\(e.name.rawValue) \(e.reason ?? "")\n" + e.callStackSymbols.prefix(30).joined(separator: "\n") + "\n"
            CrashTrail.writeError(text)
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGTRAP, SIGILL, SIGFPE] {
            signal(sig) { s in
                let fd = CrashTrail.errorFD
                if fd >= 0 {
                    let head: StaticString
                    switch s {
                    case SIGTRAP: head = "程式檢查失敗（SIGTRAP）\n"
                    case SIGSEGV: head = "讀到不能讀的記憶體（SIGSEGV）\n"
                    case SIGBUS: head = "讀到不能讀的記憶體（SIGBUS）\n"
                    case SIGABRT: head = "程式自己中止（SIGABRT）\n"
                    case SIGILL: head = "不認得的指令（SIGILL）\n"
                    default: head = "計算錯誤（SIGFPE）\n"
                    }
                    _ = write(fd, head.utf8Start, head.utf8CodeUnitCount)
                    if let buf = CrashTrail.frames {
                        let n = backtrace(buf, 48)
                        backtrace_symbols_fd(buf, n, fd)
                    }
                }
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    private static func writeError(_ text: String) {
        guard errorFD >= 0 else { return }
        var bytes = Array(text.utf8)
        _ = write(errorFD, &bytes, bytes.count)
    }

    /// 給使用者複製的當掉紀錄（沒有就是 nil）
    static var lastReport: String? {
        let list = d.stringArray(forKey: lastKey) ?? [], events = screens.events
        guard !list.isEmpty || !events.isEmpty else { return nil }
        return ((list.isEmpty ? ["（沒有看到不正常的結束）"] : list) + ["—— 最近的鍵盤畫面 ——"] + events).joined(separator: "\n")
    }
}
