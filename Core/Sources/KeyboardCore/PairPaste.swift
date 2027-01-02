import Foundation

/// 「貼上」按鈕要貼在哪裡。鍵盤剛打出一組空的符號（「」、``、||||），手指卻不小心把游標點到符號外面、
/// 或切去別的 App 複製再回來時，還是要貼進符號裡。只認鍵盤自己剛打的那一組；其他情況都照游標的位置貼
struct PairPaste: Equatable {
    /// 切去別的 App 找東西複製再回來，要留夠時間
    static let keepFor: TimeInterval = 600

    let open: String
    let close: String
    let at: Date

    /// 要先往回退幾格（UTF-16）才在符號裡面；0 = 照游標現在的位置貼。只移動游標，不刪任何字
    func stepsBack(before: String, after: String, selected: String?, now: Date = Date()) -> Int {
        guard abs(now.timeIntervalSince(at)) < Self.keepFor, (selected ?? "").isEmpty else { return 0 }
        // 已經在符號裡面了
        if before.hasSuffix(open) && after.hasPrefix(close) { return 0 }
        let empty = open + close
        guard before.hasSuffix(empty) else { return 0 }
        if open == close {
            // 左右一樣的符號：前面還有同一種，就分不出這是空的一組、還是別段文字的結尾
            let rest = before.dropLast(empty.count)
            if rest.last == open.first || rest.contains(empty) { return 0 }
        }
        return close.utf16.count
    }
}
