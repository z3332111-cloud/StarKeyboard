import Foundation

/// 「貼上」按鈕要貼在哪裡。鍵盤剛打出一組空的符號（「」、``、||||），手指卻不小心把游標點到符號外面時，
/// 還是要貼進符號裡。只認鍵盤自己剛打的那一組：
/// 同一個輸入框、前後的字也都一樣才算；有一點不確定就照游標的位置貼
struct PairPaste: Equatable {
    /// 切去別的 App 找東西複製再回來，要留夠時間（回來時系統要是給了新的編號，就當成別的輸入框）
    static let keepFor: TimeInterval = 600
    /// 前後各比對幾個字。只放在記憶體裡，不存檔、不記錄
    static let window = 20

    let open: String
    let close: String
    let at: Date
    /// 打符號時的輸入框（UITextDocumentProxy.documentIdentifier）
    let document: UUID
    /// 打符號前，游標前後的字
    let prefix: String
    let suffix: String

    init(open: String, close: String, at: Date = Date(), document: UUID, before: String, after: String) {
        self.open = open
        self.close = close
        self.at = at
        self.document = document
        prefix = String(before.suffix(Self.window))
        suffix = String(after.prefix(Self.window))
    }

    /// 要先往回退幾格（UTF-16）才在符號裡面；0 = 照游標現在的位置貼。只移動游標，不刪任何字
    func stepsBack(document now: UUID, before: String, after: String, selected: String?, at time: Date = Date()) -> Int {
        guard now == document, abs(time.timeIntervalSince(at)) < Self.keepFor, (selected ?? "").isEmpty else { return 0 }
        let empty = open + close
        guard before.hasSuffix(empty),
              String(before.dropLast(empty.count).suffix(Self.window)) == prefix,
              String(after.prefix(Self.window)) == suffix else { return 0 }
        return close.utf16.count
    }

    /// 移完游標之後再確認一次：真的在那組空符號裡面（同一個輸入框、沒有選取、左右剛好是這組符號、再往外的字也對）
    func isInside(document now: UUID, before: String?, after: String?, selected: String?) -> Bool {
        guard now == document, (selected ?? "").isEmpty, let before, let after,
              before.hasSuffix(open), after.hasPrefix(close) else { return false }
        return String(before.dropLast(open.count).suffix(Self.window)) == prefix
            && String(after.dropFirst(close.count).prefix(Self.window)) == suffix
    }
}
