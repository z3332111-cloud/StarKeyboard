import Foundation

/// 「貼上」按鈕要貼在哪裡：剛打好一組空的符號（「」、``、||||），手指卻不小心把游標點到符號外面時，還是要貼進符號裡
enum PairPaste {
    /// 游標在一組空符號的正後面：回傳後半個符號（要貼在它前面）。其他情況是 nil，照平常貼在游標的位置
    static func closing(before: String, after: String, pairs: [(open: String, close: String)]) -> String? {
        // 已經在符號裡面了
        if pairs.contains(where: { before.hasSuffix($0.open) && after.hasPrefix($0.close) }) { return nil }
        for p in pairs.sorted(by: { $0.open.count + $0.close.count > $1.open.count + $1.close.count }) {
            guard before.hasSuffix(p.open + p.close) else { continue }
            // 前面還連著一樣的符號（例如只打了 ```）：不是一組空的 ``
            let rest = before.dropLast(p.open.count + p.close.count)
            if p.open == p.close, let c = rest.last, p.open.first == c { return nil }
            return p.close
        }
        return nil
    }
}
