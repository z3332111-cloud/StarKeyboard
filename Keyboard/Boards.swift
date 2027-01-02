import UIKit

/// 問系統剪貼簿要跨程式等回答：內容在別台裝置上、或系統正忙時可能等很久。
/// 以前在主執行緒每 0.4 秒問一次，一卡住整個鍵盤就沒反應。現在自動做的都在背景問，好了才回主執行緒用。
/// 使用者自己按「貼上」的不算在內
enum Boards {
    private static let general = DispatchQueue(label: "nuonuo.board.general", qos: .userInitiated)
    private static let named = DispatchQueue(label: "nuonuo.board.named", qos: .userInitiated)
    /// 還在等回答的：同一種不要再問，不會越排越長
    private static var waiting = Set<String>()
    /// 鍵盤打開、收起都換一號。自動讀一般剪貼簿的，輪到時鍵盤已經收起來就不讀（使用者可能已經去做別的事）
    private static let lock = NSLock()
    private static var number = 0
    static func newSession() { lock.lock(); number += 1; places += 1; lock.unlock() }
    private static var session: Int { lock.lock(); defer { lock.unlock() }; return number }
    /// 換了一欄、換了畫面就加一：自動讀剪貼簿的，問到一半換了欄就不讀
    private static var places = 0
    static func moved() { lock.lock(); places += 1; lock.unlock() }
    static var place: Int { lock.lock(); defer { lock.unlock() }; return places }
    /// 正在背景問的那一次是在哪一號問的。一般剪貼簿的都排在同一條佇列，一次只有一個
    private static var asking = 0
    /// 在 work 裡面用：從開始問到現在，鍵盤沒有收起來過
    static var stillOpen: Bool { lock.lock(); defer { lock.unlock() }; return number == asking }
    /// 測試用：快要讀內容之前
    static var beforeReading: (() -> Void)?
    /// 測試用：假裝系統要這麼多秒才回答
    static var testDelay = 0.0
    /// 測試用：自動紀錄真的讀了幾次內容
    static var contentReads = 0

    /// 在主執行緒叫。work 在背景做，then 回主執行緒。shared：一般剪貼簿（別的 App 也看得到的）
    static func ask<T>(_ kind: String, shared: Bool = false, _ work: @escaping () -> T, then: @escaping (T) -> Void) {
        let mine = session
        guard waiting.insert(kind).inserted else { return }
        let delay = testDelay
        (shared ? general : named).async {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            if shared { lock.lock(); asking = mine; lock.unlock() }
            let value: T? = shared && session != mine ? nil : autoreleasepool(invoking: work)
            DispatchQueue.main.async {
                waiting.remove(kind)
                guard let value, !shared || session == mine else { return }
                then(value)
            }
        }
    }
}
