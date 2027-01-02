import Foundation

/// 「貼上」按鈕要貼在哪裡。鍵盤剛打出一組空的符號（「」、``、||||），手指卻不小心把游標點到符號外面、
/// 或切去別的 App 複製再回來時，還是要貼進符號裡。只認鍵盤自己剛打的那一組：
/// 同一個輸入框、前後的字也都一樣才算；有一點不確定就照游標的位置貼
struct PairPaste: Equatable {
    /// 切去別的 App 找東西複製再回來，要留夠時間
    static let keepFor: TimeInterval = 600
    /// 前後各比對幾個字。只放在記憶體裡，不存檔、不記錄
    static let window = 20
    /// 切 App 回來系統可能給輸入框新的編號：這時前後至少要有這麼多字一樣，才認定是同一個地方
    static let enoughText = 6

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
        guard abs(time.timeIntervalSince(at)) < Self.keepFor, (selected ?? "").isEmpty else { return 0 }
        let empty = open + close
        guard before.hasSuffix(empty),
              String(before.dropLast(empty.count).suffix(Self.window)) == prefix,
              String(after.prefix(Self.window)) == suffix else { return 0 }
        guard now == document || prefix.count + suffix.count >= Self.enoughText else { return 0 }
        return close.utf16.count
    }
}
