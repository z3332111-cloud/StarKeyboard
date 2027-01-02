import UIKit

/// 問系統剪貼簿要跨程式等回答：內容在別台裝置上、或系統正忙時可能等很久。
/// 以前在主執行緒每 0.4 秒問一次，一卡住整個鍵盤就沒反應。現在自動做的都在背景問，好了才回主執行緒用。
/// 使用者自己按「貼上」的不算在內
enum Boards {
    private static let general = DispatchQueue(label: "nuonuo.board.general", qos: .userInitiated)
    private static let named = DispatchQueue(label: "nuonuo.board.named", qos: .userInitiated)
    /// 還在等回答的：同一種不要再問，不會越排越長
    private static var waiting = Set<String>()
    /// 測試用：假裝系統要這麼多秒才回答
    static var testDelay = 0.0

    /// 在主執行緒叫。shared：一般剪貼簿（別的 App 也看得到的）
    static func ask<T>(_ kind: String, shared: Bool = false, _ work: @escaping () -> T, then: @escaping (T) -> Void) {
        guard waiting.insert(kind).inserted else { return }
        let delay = testDelay
        (shared ? general : named).async {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let value = autoreleasepool(invoking: work)
            DispatchQueue.main.async {
                waiting.remove(kind)
                then(value)
            }
        }
    }
}
