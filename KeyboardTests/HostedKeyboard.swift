import UIKit

/// 假的輸入框：測試程式沒有真正的 App 接著鍵盤，讀寫文字改成只動記憶體。
/// lag：移動游標後過多久才回報新的位置（真的系統會慢一點）
final class FakeTextHost: NSObject, UITextDocumentProxy {
    private(set) var text = ""
    private var cursor = 0
    private var reported: (before: String, after: String)?
    var lag = 0.0
    /// 系統拒絕移動游標
    var refusesToMove = false
    /// 每次問都給不一樣的編號
    var changesIdentifier = false
    private var id = UUID()
    var documentIdentifier: UUID { get { changesIdentifier ? UUID() : id } set { id = newValue } }
    /// 系統不給輸入框編號
    var hidesIdentifier = false
    override func responds(to s: Selector!) -> Bool {
        if hidesIdentifier, s == #selector(getter: UITextDocumentProxy.documentIdentifier) { return false }
        return super.responds(to: s)
    }
    var selectedText: String?
    /// 這一欄是什麼（驗證碼、密碼…）
    var textContentType: UITextContentType!
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !text.isEmpty }
    private var parts: (before: String, after: String) { (String(text.prefix(cursor)), String(text.dropFirst(cursor))) }
    var documentContextBeforeInput: String? { let b = (reported ?? parts).before; return b.isEmpty ? nil : b }
    /// 游標在最後面時給 nil，和看過的系統行為一樣
    var documentContextAfterInput: String? { let a = (reported ?? parts).after; return a.isEmpty ? nil : a }

    func place(_ s: String, cursor at: Int) { text = s; cursor = at; reported = nil }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        guard !refusesToMove else { return }
        if lag > 0 {
            reported = parts
            DispatchQueue.main.asyncAfter(deadline: .now() + lag) { [weak self] in self?.reported = nil }
        }
        cursor = max(0, min(text.count, cursor + offset))
    }

    func insertText(_ s: String) {
        let p = parts
        text = p.before + s + p.after
        cursor += s.count
        reported = nil
        if text.count > 400 { text = String(text.suffix(200)); cursor = text.count }   // 壓力測試不要越積越多
    }

    func deleteBackward() {
        guard cursor > 0 else { return }
        let p = parts
        text = String(p.before.dropLast()) + p.after
        cursor -= 1
        reported = nil
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
}

/// 接上假輸入框的鍵盤
final class HostedKeyboard: KeyboardViewController {
    let host = FakeTextHost()
    override var textDocumentProxy: UITextDocumentProxy { host }
    override var needsInputModeSwitchKey: Bool { true }
}
