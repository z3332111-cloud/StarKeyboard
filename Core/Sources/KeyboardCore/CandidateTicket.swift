import Foundation

/// 背景算候選用的號碼牌。主執行緒每換新一拍就發一張新的，舊的全部作廢；
/// 背景執行緒開始算之前先問「這張還有效嗎」，過期的直接跳過。號碼放在鎖裡，跨執行緒讀寫都安全。
final class CandidateTicket {
    private let lock = NSLock()
    private var latest = 0

    /// 發新號碼（舊號碼從此作廢）
    func issue() -> Int {
        lock.lock()
        defer { lock.unlock() }
        latest &+= 1
        return latest
    }

    /// 這張號碼牌還是最新的嗎
    func isCurrent(_ number: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return number == latest
    }
}
