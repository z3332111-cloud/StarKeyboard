import Foundation

/// 請模擬器外面的 Mac 工具看這個程式的記憶體（tools/trace_memory.sh 在旁邊等；沒有在跑就跳過）。
/// heap、vmmap：現在有什麼；leaks：誰還抓著這個物件
enum HostTools {
    private static let dir = URL(fileURLWithPath: "/tmp/nuonuo-trace")

    /// 只送出要求，不等結果。主執行緒卡住時從別的執行緒叫
    static func askNow(_ tool: String, _ name: String) {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) else { return }
        try? "\(tool) \(name) \(ProcessInfo.processInfo.processIdentifier) -\n".write(to: dir.appendingPathComponent(name + ".job"), atomically: true, encoding: .utf8)
    }

    static func ask(_ tool: String, _ name: String, _ address: String = "-") {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("ready").path) else { return }
        let done = dir.appendingPathComponent(name + ".done")
        let job = "\(tool) \(name) \(ProcessInfo.processInfo.processIdentifier) \(address)\n"
        do { try job.write(to: dir.appendingPathComponent(name + ".job"), atomically: true, encoding: .utf8) } catch { return }
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: done.path) { usleep(100_000) }   // 最多 30 秒
    }
}
