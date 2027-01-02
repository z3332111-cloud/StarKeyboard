import Foundation
import Darwin

/// 主畫面超過 1 秒沒反應時，把「當下」停在哪裡記下來。
/// 不靠 Mac 的工具（要排隊、等它來時早就不卡了）：自己的執行緒盯著，卡到 0.4 秒就開始每 0.1 秒看一次，又動了才整理、印出來。
/// 只有測試用：看的那一瞬間會把主執行緒暫停，這段時間不能配置記憶體，不然會鎖死
final class StallSampler {
    private final class Flag {
        private let lock = NSLock()
        private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }
    private static let depth = 128
    private let label: String
    private let main: thread_act_t
    private let stopped = Flag()
    private let buffer = UnsafeMutablePointer<UInt>.allocate(capacity: StallSampler.depth)
    private let pair = UnsafeMutablePointer<UInt>.allocate(capacity: 2)

    /// 要在主執行緒叫
    init(_ label: String) {
        self.label = label
        main = mach_thread_self()
        Thread.detachNewThread { [self] in loop() }
    }
    func stop() { stopped.set() }
    deinit { buffer.deallocate(); pair.deallocate() }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    private func loop() {
        while !stopped.isSet {
            let sent = Self.now(), at = Date(), back = Flag()
            var shots: [[UInt]] = [], failed = 0
            DispatchQueue.main.async { back.set() }
            while !back.isSet {
                usleep(Self.now() - sent > 0.4 ? 100_000 : 20_000)
                guard !back.isSet, Self.now() - sent > 0.4, shots.count < 200 else { continue }
                let shot = capture()
                if shot.isEmpty { failed += 1 } else { shots.append(shot) }
            }
            let took = Self.now() - sent
            if took >= 1 { report(shots, failed, took, at) }
            usleep(50_000)
        }
    }

    private func capture() -> [UInt] {
        guard thread_suspend(main) == KERN_SUCCESS else { return [] }
        let n = walk()
        thread_resume(main)
        return Array(UnsafeBufferPointer(start: buffer, count: n))
    }

    private func walk() -> Int {
        var frame: UInt = 0
        #if arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / 4)
        let size = Int(count)
        let ok = withUnsafeMutablePointer(to: &state) { p in p.withMemoryRebound(to: natural_t.self, capacity: size) { thread_get_state(main, 4, $0, &count) } }
        guard ok == KERN_SUCCESS else { return 0 }
        buffer[0] = UInt(state.__rip); frame = UInt(state.__rbp)
        #else
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / 4)
        let size = Int(count)
        let ok = withUnsafeMutablePointer(to: &state) { p in p.withMemoryRebound(to: natural_t.self, capacity: size) { thread_get_state(main, 6, $0, &count) } }
        guard ok == KERN_SUCCESS else { return 0 }
        buffer[0] = UInt(state.__pc); frame = UInt(state.__fp)
        #endif
        var n = 1
        while n < Self.depth, frame != 0, frame % 8 == 0 {
            var got: vm_size_t = 0
            guard vm_read_overwrite(mach_task_self_, vm_address_t(frame), 16, vm_address_t(UInt(bitPattern: pair)), &got) == KERN_SUCCESS, got == 16, pair[1] > 4096 else { break }
            buffer[n] = pair[1]
            n += 1
            guard pair[0] > frame else { break }
            frame = pair[0]
        }
        return n
    }

    private func report(_ shots: [[UInt]], _ failed: Int, _ took: Double, _ at: Date) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        print(String(format: "REAL 卡住 \(label) %@ 開始，停了 %.1f 秒，看到 %d 次、沒看到 %d 次", f.string(from: at), took, shots.count, failed))
        var names: [UInt: String] = [:]
        func name(_ a: UInt) -> String {
            if let n = names[a] { return n }
            var info = Dl_info()
            var s = "0x" + String(a, radix: 16)
            if dladdr(UnsafeRawPointer(bitPattern: a), &info) != 0 {
                let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
                s = (info.dli_sname.map { String(cString: $0) } ?? s) + "  (" + image + ")"
            }
            names[a] = s
            return s
        }
        // 從最裡面往外，到測試框架為止
        let stacks = shots.map { shot in Array(shot.map(name).prefix { !$0.hasSuffix("(XCTestCore)") }.prefix(60)) }
        // 測試自己在等 Mac 的工具，不是鍵盤卡住
        if let first = stacks.first, first.contains(where: { $0.contains("HostTools") }) { print("REAL 卡住 \(label) 是測試自己在等工具，不算"); return }
        let groups = Dictionary(grouping: stacks) { $0 }.mapValues { $0.count }.sorted { $0.value > $1.value }
        for (stack, n) in groups.prefix(4) {
            print("REAL 堆疊 \(label) 這樣的有 \(n)／\(stacks.count) 次：")
            for line in stack { print("REAL 堆疊   " + line.prefix(220)) }
        }
    }
}
