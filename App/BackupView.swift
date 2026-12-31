import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「備份與搬家」：資料都在鍵盤那邊，所以要叫出糯糯鍵盤，一塊一塊拿過來存成檔案；匯入時再交給鍵盤合併。
@MainActor
final class BackupModel: ObservableObject {
    @Published private(set) var state = BackupAppSide.State.idle
    /// 選好、檢查過的備份檔，等使用者按「開始匯入」
    @Published var chosen: BackupArchive.Manifest?
    @Published private(set) var checking = false
    /// 存好了沒（檔案選單按了取消就還沒存）
    @Published var saved = false

    private static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nuonuo-backup", isDirectory: true)
    private let side: BackupAppSide
    private var chosenFile: URL?
    private var timer: Timer?

    init() {
        // 上次做好、已經存到別的地方的暫存檔，不要一直佔空間
        try? FileManager.default.removeItem(at: Self.directory)
        side = BackupAppSide(outbox: PasteboardBoard.fromApp, inbox: PasteboardBoard.fromKeyboard, directory: Self.directory)
    }

    var isRunning: Bool { side.isRunning }

    func export(clipboard: Bool) {
        saved = false
        side.startExport(clipboard: clipboard)
        watch()
    }

    func importChosen() {
        guard let file = chosenFile else { return }
        chosen = nil
        side.startImport(file)
        watch()
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        if side.isRunning { side.cancel() }
        UIApplication.shared.isIdleTimerDisabled = false
        state = side.state
    }

    private func watch() {
        state = side.state
        // 傳的時候螢幕不要自己關掉
        UIApplication.shared.isIdleTimerDisabled = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        side.tick()
        if state != side.state { state = side.state }
        guard !side.isRunning else { return }
        timer?.invalidate()
        timer = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// 選了檔案：複製一份到自己的空間、整份檢查過，再讓使用者看裡面有什麼
    func open(_ url: URL) {
        checking = true
        let copy = Self.directory.appendingPathComponent("import." + BackupArchive.fileExtension)
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<BackupArchive.Manifest, Error> in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return Result {
                    let fm = FileManager.default
                    try fm.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.removeItem(at: copy)
                    do { try fm.copyItem(at: url, to: copy) } catch {
                        throw BackupFailure.message("讀不到這個檔案。如果在 iCloud 上，先在「檔案」App 下載好再試一次。")
                    }
                    let reader = try BackupArchive.Reader(copy)
                    try reader.checkEverything()
                    return reader.manifest
                }
            }.value
            checking = false
            switch result {
            case .success(let manifest): chosenFile = copy; chosen = manifest
            case .failure(let error):
                state = .failed((error as? LocalizedError)?.errorDescription ?? "讀不到這個檔案。")
            }
        }
    }
}

struct BackupView: View {
    @StateObject private var model = BackupModel()
    @State private var asking = false
    @State private var showingImporter = false
    @State private var showingSaver = false
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        List {
            Section {
                Text("記住的字、快捷片語、表符、貼圖、背景照片、空白鍵圖案、自己匯入的字體，還有所有外觀和輸入設定，存成一個檔案。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { asking = true } label: {
                    Label("備份全部資料", systemImage: "square.and.arrow.up")
                }
                .disabled(busy)
                .confirmationDialog("要包含剪貼簿嗎？", isPresented: $asking, titleVisibility: .visible) {
                    Button("全部備份（含剪貼簿）") { model.export(clipboard: true) }
                    Button("不含剪貼簿") { model.export(clipboard: false) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("備份檔沒有加密，拿到檔案的人都看得到內容。剪貼簿裡可能有密碼或聊天內容。存到 iCloud 這類雲端硬碟，那邊也會有一份。")
                }
            } header: { Text("備份") }

            Section {
                Text("詞、剪貼簿、貼圖、照片會和現在的合併，不會刪掉現在有的。外觀和輸入設定會換成備份裡的。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { showingImporter = true } label: {
                    Label(model.checking ? "正在檢查檔案…" : "選備份檔匯入", systemImage: "square.and.arrow.down")
                }
                .disabled(busy)
            } header: { Text("匯入") }

            if model.state != .idle {
                Section { status } header: { Text("進度") }
            }
        }
        .navigationTitle("備份與搬家")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data, .item]) { result in
            if case .success(let url) = result { model.open(url) }
        }
        .sheet(isPresented: $showingSaver) {
            if case .exported(let url, _) = model.state {
                FileSaver(url: url) { ok in showingSaver = false; if ok { model.saved = true } }
            }
        }
        .alert("匯入這份備份？", isPresented: Binding(get: { model.chosen != nil }, set: { if !$0 { model.chosen = nil } }), presenting: model.chosen) { _ in
            Button("開始匯入") { model.importChosen() }
            Button("取消", role: .cancel) {}
        } message: { m in
            Text("\(Self.date(m.created)) 用 v\(m.app) 做的\n\(Self.list(m.summary))\n\n現在的外觀和輸入設定會換成備份裡的，其他資料只會增加。想留著現在的樣子，先取消，做一份備份再匯入。")
        }
        .onChange(of: model.state) { state in
            switch state {
            case .exported: typing = false; showingSaver = true
            case .imported, .failed: typing = false
            default: break
            }
        }
        .onDisappear { if model.isRunning { model.cancel() } }
    }

    private var busy: Bool { model.isRunning || model.checking }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .idle: EmptyView()
        case .waiting, .moving, .working:
            if case .moving(let part) = model.state {
                ProgressView(value: part)
                Text("正在傳 \(Int(part * 100))%").font(.subheadline)
            } else if model.state == .working {
                HStack(spacing: 8) { ProgressView(); Text("糯糯鍵盤正在整理…").font(.subheadline) }
            } else {
                HStack(spacing: 8) { ProgressView(); Text("等糯糯鍵盤出現…").font(.subheadline) }
            }
            // 鍵盤要開著才能傳：給它一個框
            TextField("點這裡，叫出糯糯鍵盤", text: $typed)
                .focused($typing)
                .textFieldStyle(.roundedBorder)
                // 框要先出現才點得到；選單、提示關掉也要一點時間
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { if model.isRunning { typing = true } } }
            Text("如果出現的不是糯糯鍵盤，長按 🌐 切換過來。要先打開「允許完整取用」。傳完以前不要收起鍵盤或離開這一頁。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("取消", role: .cancel) { typing = false; model.cancel() }
        case .exported(_, let summary):
            Label(model.saved ? "備份存好了" : "備份做好了，還沒存", systemImage: model.saved ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(model.saved ? .green : .orange)
            Text(Self.list(summary)).font(.footnote).foregroundStyle(.secondary)
            Button(model.saved ? "再存一份到別的地方" : "選地方存起來") { showingSaver = true }
        case .imported(let added):
            Label("匯入完成", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text(Self.result(added)).font(.footnote).foregroundStyle(.secondary)
        case .failed(let text):
            Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.subheadline)
        }
    }

    private static let titles: [(key: String, title: String, unit: String)] = [
        ("words", "記住的字詞", "個"), ("clips", "剪貼簿", "筆"), ("shortcuts", "快捷片語", "個"), ("emoticons", "表符和符號", "個"),
        ("stickers", "貼圖", "張"), ("photos", "背景照片", "張"), ("fonts", "自己的字體", "個"),
    ]

    private static func list(_ s: [String: Int]) -> String {
        titles.compactMap { t in s[t.key].map { "\(t.title) \($0) \(t.unit)" } }.joined(separator: "、")
    }

    private static func result(_ s: [String: Int]) -> String {
        let added = titles.compactMap { t in s[t.key].flatMap { $0 > 0 ? "\(t.title) \($0) \(t.unit)" : nil } }
        var text = added.isEmpty ? "備份裡的資料本來就都有了，沒有重複加。" : "新增：" + added.joined(separator: "、") + "。"
        if let n = s["skippedClips"], n > 0 { text += "\n剪貼簿滿了，有 \(n) 筆放不下；到 ⚙ 把上限調大再匯入一次就會補上。" }
        if let n = s["missing"], n > 0 { text += "\n有 \(n) 張貼圖或照片在備份檔裡找不到圖，沒辦法還原。" }
        return text + "\n主題或字體如果要下載，鍵盤會自己下載好再換。"
    }

    private static func date(_ seconds: Double) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: Date(timeIntervalSince1970: seconds))
    }
}

/// 系統的「儲存到檔案」：知道使用者真的存了還是按了取消
private struct FileSaver: UIViewControllerRepresentable {
    let url: URL
    let done: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let done: (Bool) -> Void
        init(_ done: @escaping (Bool) -> Void) { self.done = done }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(!urls.isEmpty) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(false) }
    }
}
