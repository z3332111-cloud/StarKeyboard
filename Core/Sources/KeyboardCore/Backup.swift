import Foundation

// 全部備份：選字記憶、剪貼簿、貼圖、照片、字體、設定裝成一個檔案，換手機或換成別的安裝方式時搬得走。
// 資料都在鍵盤自己的空間（App 看不到），鍵盤又只有幾十 MB 記憶體可以用，所以：
// 1. 鍵盤把資料寫成一個檔（BackupArchive，一小段一小段寫，不整份讀進記憶體）
// 2. 分成小塊，透過只有自己 App 和鍵盤看得到的具名剪貼簿交給 App（BackupKeyboardSide ↔ BackupAppSide）
// 3. App 存成檔案；匯入時反過來

enum BackupFailure: LocalizedError, Equatable {
    case notBackup, newer, damaged, unreadable, interrupted, badSize
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notBackup: return "這不是糯糯鍵盤的備份檔。"
        case .newer: return "這份備份是比較新的版本做的，請先更新糯糯鍵盤。"
        case .damaged: return "備份檔不完整或壞掉了，沒有動到現在的資料。"
        case .unreadable: return "有些資料現在讀不到，請解鎖手機後再試一次。"
        case .interrupted: return "傳到一半中斷了，請再試一次。"
        case .badSize: return "備份太大了，放不下。"
        case .message(let text): return text
        }
    }
}

/// 檢查檔案有沒有壞（CRC-32）
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func update(_ crc: UInt32, _ data: Data) -> UInt32 {
        var c = ~crc
        table.withUnsafeBufferPointer { t in
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for b in raw { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
            }
        }
        return ~c
    }
}

/// 每一小段用完就放掉（鍵盤記憶體很小，照片、字體不能整份堆著）
private func pooled<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}

/// 備份檔：8 個字的記號、目錄長度（4 bytes）、目錄（JSON）、接著每個檔案的內容
enum BackupArchive {
    static let magic = Data("NUONUOB1".utf8)
    static let format = "nuonuo-backup"
    static let version = 1
    static let fileExtension = "nuonuo"
    static let maxEntries = 5000
    static let maxManifest = 4 * 1024 * 1024
    static let maxTotal = 1024 * 1024 * 1024
    private static let piece = 256 * 1024

    /// 每一種檔案最大多大。清單要整份讀進記憶體，鍵盤能用的很少：太大會被系統關掉，所以做備份和匯入時都先擋。
    /// 正常用不會到（選字記憶最多 6000 個詞，大約 1～2MB）；照片、貼圖、字體是整個檔案搬過去，不讀進記憶體
    static func maxSize(of name: String) -> Int {
        let mb = 1024 * 1024
        switch name {
        case "learned.json", "learned-pinyin.json": return 4 * mb
        case "clipboard.json": return 8 * mb
        case "shortcuts.json", "emoticons.json", "photos.json": return 2 * mb
        case "settings.json", "fonts.json": return mb / 4
        default: return 128 * mb
        }
    }

    struct Entry: Codable, Equatable {
        let name: String
        let size: Int
        let crc: UInt32
    }

    struct Manifest: Codable {
        let format: String
        let version: Int
        /// 什麼時候做的（1970 年起的秒數）
        let created: Double
        /// 哪一版糯糯做的
        let app: String
        /// 裡面有什麼（words、clips…各幾個），給人看的
        let summary: [String: Int]
        let entries: [Entry]
    }

    enum Source {
        case data(Data)
        case file(URL)
    }

    /// 檔名只收英文數字和 - _ .，最多一層資料夾：備份檔不能把東西寫到別的地方
    static func isSafe(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), name.utf8.count <= 160 else { return false }
        return parts.allSatisfy { part in
            guard let first = part.utf8.first, first != UInt8(ascii: ".") else { return false }
            return part.utf8.allSatisfy { b in
                (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
                    || b == UInt8(ascii: "-") || b == UInt8(ascii: "_") || b == UInt8(ascii: ".")
            }
        }
    }

    /// 一小段一小段讀完整個檔案
    static func forEachPiece(of url: URL, _ body: (Data) throws -> Void) throws {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        while try pooled({ () throws -> Bool in
            guard let d = try h.read(upToCount: piece), !d.isEmpty else { return false }
            try body(d)
            return true
        }) {}
    }

    static func checksum(of url: URL) throws -> (size: Int, crc: UInt32) {
        var size = 0
        var crc: UInt32 = 0
        try forEachPiece(of: url) { size += $0.count; crc = CRC32.update(crc, $0) }
        return (size, crc)
    }

    static func write(_ items: [(name: String, source: Source)], summary: [String: Int], app: String,
                      created: Date = Date(), to url: URL) throws {
        guard items.count <= maxEntries, Set(items.map { $0.name }).count == items.count,
              items.allSatisfy({ isSafe($0.name) }) else { throw BackupFailure.damaged }
        var entries: [Entry] = []
        var total = 0
        for item in items {
            switch item.source {
            case .data(let d): entries.append(Entry(name: item.name, size: d.count, crc: CRC32.update(0, d)))
            case .file(let f):
                let sum = try checksum(of: f)
                entries.append(Entry(name: item.name, size: sum.size, crc: sum.crc))
            }
            total += entries[entries.count - 1].size
            if entries[entries.count - 1].size > maxSize(of: item.name) {
                throw item.name == "clipboard.json"
                    ? BackupFailure.message("剪貼簿的內容太多，放不進備份。先刪掉一些很長的紀錄，或選「不含剪貼簿」。") : BackupFailure.badSize
            }
            guard total <= maxTotal else { throw BackupFailure.badSize }
        }
        let manifest = try JSONEncoder().encode(Manifest(format: format, version: version, created: created.timeIntervalSince1970,
                                                         app: app, summary: summary, entries: entries))
        guard manifest.count <= maxManifest else { throw BackupFailure.badSize }
        try createEmpty(url)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        let n = UInt32(manifest.count)
        try out.write(contentsOf: Data([UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)]))
        try out.write(contentsOf: manifest)
        for (item, entry) in zip(items, entries) {
            switch item.source {
            case .data(let d): try out.write(contentsOf: d)
            case .file(let f):
                var size = 0
                try forEachPiece(of: f) { size += $0.count; try out.write(contentsOf: $0) }
                // 算完大小之後檔案又變了：這份不能用
                guard size == entry.size else { throw BackupFailure.interrupted }
            }
        }
    }

    /// 開一個空檔（和其他資料一樣：手機鎖著時讀不到）
    static func createEmpty(_ url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try Data().write(to: url, options: .completeFileProtection)
        #else
        try Data().write(to: url)
        #endif
    }

    /// 讀備份檔。先看目錄對不對，內容要用 verify() 整份檢查過才能用
    final class Reader {
        let url: URL
        let manifest: Manifest
        private var offsets: [String: Int] = [:]

        init(_ url: URL) throws {
            self.url = url
            let h: FileHandle
            do { h = try FileHandle(forReadingFrom: url) } catch { throw BackupFailure.unreadable }
            defer { try? h.close() }
            guard let head = try h.read(upToCount: 12), head.count == 12, head.prefix(8) == BackupArchive.magic else { throw BackupFailure.notBackup }
            let length = head.suffix(4).reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= BackupArchive.maxManifest,
                  let raw = try h.read(upToCount: length), raw.count == length else { throw BackupFailure.damaged }
            struct Version: Decodable { let format: String; let version: Int }
            guard let v = try? JSONDecoder().decode(Version.self, from: raw), v.format == BackupArchive.format else { throw BackupFailure.notBackup }
            guard v.version <= BackupArchive.version else { throw BackupFailure.newer }
            guard let m = try? JSONDecoder().decode(Manifest.self, from: raw) else { throw BackupFailure.damaged }
            guard m.entries.count <= BackupArchive.maxEntries else { throw BackupFailure.damaged }
            var at = 12 + length
            for e in m.entries {
                guard BackupArchive.isSafe(e.name), offsets[e.name] == nil, e.size >= 0, e.size <= BackupArchive.maxSize(of: e.name) else { throw BackupFailure.damaged }
                offsets[e.name] = at
                at += e.size
                guard at <= BackupArchive.maxTotal + BackupArchive.maxManifest + 12 else { throw BackupFailure.damaged }
            }
            // 檔案要剛好這麼長：少一截（沒下載完）或多一截都不收
            guard try h.seekToEnd() == UInt64(at) else { throw BackupFailure.damaged }
            manifest = m
        }

        func has(_ name: String) -> Bool { offsets[name] != nil }

        private func forEachPiece(_ e: Entry, _ body: (Data) throws -> Void) throws {
            let h = try FileHandle(forReadingFrom: url)
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(offsets[e.name]!))
            var left = e.size
            while left > 0 {
                try pooled {
                    guard let d = try h.read(upToCount: min(left, BackupArchive.piece)), !d.isEmpty else { throw BackupFailure.damaged }
                    left -= d.count
                    try body(d)
                }
            }
        }

        /// 每個檔案都檢查一次有沒有壞
        func verify() throws {
            for e in manifest.entries {
                var crc: UInt32 = 0
                try forEachPiece(e) { crc = CRC32.update(crc, $0) }
                guard crc == e.crc else { throw BackupFailure.damaged }
            }
        }

        /// 一個小檔案的內容（大小在打開時就檢查過上限）；沒有就是 nil
        func data(_ name: String) throws -> Data? {
            guard let e = manifest.entries.first(where: { $0.name == name }) else { return nil }
            var all = Data(capacity: e.size)
            try forEachPiece(e) { all.append($0) }
            return all
        }

        /// 檢查碼對、但內容不是我們的格式也不行：全部看得懂才開始合併，不會合併到一半才發現有問題。
        /// 一次只留一份在記憶體
        func checkContents() throws {
            let checks: [(String, (Data) -> Bool)] = [
                ("learned.json", UserPhraseModel.canRead), ("learned-pinyin.json", UserPhraseModel.canRead),
                ("clipboard.json", ClipboardStore.canRead), ("shortcuts.json", ShortcutStore.canRead), ("emoticons.json", EmoticonStore.canRead),
            ]
            for (name, canRead) in checks {
                try pooled { if let d = try data(name), !canRead(d) { throw BackupFailure.damaged } }
            }
        }

        /// 全部拿出來放到一個資料夾
        func extractAll(to directory: URL) throws {
            for e in manifest.entries {
                let target = directory.appendingPathComponent(e.name)
                try BackupArchive.createEmpty(target)
                let out = try FileHandle(forWritingTo: target)
                defer { try? out.close() }
                try forEachPiece(e) { try out.write(contentsOf: $0) }
            }
        }
    }
}

// MARK: - App 和鍵盤之間分塊傳

struct BackupMessage: Codable, Equatable {
    enum Op: String, Codable {
        // App → 鍵盤
        case export, `import`, done
        // 鍵盤 → App
        case chunk, ack, working, applied, failed
    }
    var session: String
    var op: Op
    var index = 0
    var total = 0
    var size = 0
    var crc: UInt32 = 0
    /// 什麼時候送的：太舊的（App 中途關掉留下來的）不理
    var time: Double = 0
    var text: String?
    var summary: [String: Int]?
    var clipboard: Bool?
}

/// 一邊寫、另一邊讀的地方（手機上是具名剪貼簿；測試用記憶體）
protocol BackupBoard: AnyObject {
    var changeCount: Int { get }
    func read() -> (message: BackupMessage, data: Data?)?
    func write(_ message: BackupMessage, data: Data?)
    func clear()
}

enum BackupLink {
    static func size(of url: URL) throws -> Int {
        guard let n = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { throw BackupFailure.unreadable }
        return n.intValue
    }

    /// 一塊 1MB：鍵盤一次只拿一塊在手上
    static var chunkSize = 1024 * 1024
    static let staleAfter = 30.0
    static func chunks(_ size: Int) -> Int { max(1, (size + chunkSize - 1) / chunkSize) }

    static func read(_ url: URL, chunk index: Int) throws -> Data {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(index) * UInt64(chunkSize))
        return try h.read(upToCount: chunkSize) ?? Data()
    }

    static func append(_ data: Data, to url: URL) throws {
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: data)
    }
}

/// 鍵盤這邊真正做事的人：把資料寫成備份檔、把備份檔合併進來。做完在主執行緒回報
protocol BackupHost: AnyObject {
    func makeBackup(to url: URL, clipboard: Bool, done: @escaping (Result<[String: Int], Error>) -> Void)
    func applyBackup(_ url: URL, done: @escaping (Result<[String: Int], Error>) -> Void)
}

/// 鍵盤這一邊：只回答 App 問的，同一個問題問幾次都沒關係（App 沒收到回答會再問一次）
final class BackupKeyboardSide {
    private let inbox: BackupBoard
    private let outbox: BackupBoard
    private let file: URL
    weak var host: BackupHost?

    private enum State {
        case idle
        case building
        case sending(size: Int, summary: [String: Int])
        case receiving(next: Int)
        case applying
        /// 做完或失敗了：App 再問就再回答一次
        case finished(BackupMessage)
    }
    private var state = State.idle
    private var session = ""
    private var seen = -1
    private var lastContact = 0.0
    /// 背景正在寫或讀暫存檔。App 中途取消也要等它做完，才能開始下一份（不然兩份會寫同一個檔案）
    private var working = false

    init(inbox: BackupBoard, outbox: BackupBoard, directory: URL) {
        self.inbox = inbox
        self.outbox = outbox
        file = directory.appendingPathComponent("transfer." + BackupArchive.fileExtension)
        // 上次鍵盤傳到一半被關掉，留下來的那塊
        if outbox.read() != nil { outbox.clear() }
    }

    /// 正在傳：鍵盤看快一點、也不要自己重新開始
    var isBusy: Bool {
        if working { return true }
        switch state {
        case .idle, .finished: return false
        default: return true
        }
    }

    /// 每隔一下看一次 App 有沒有說話
    func poll(now: Double = Date().timeIntervalSince1970) {
        let count = inbox.changeCount
        guard count != seen else {
            // App 不見了（關掉、切走太久）：暫存的檔案不要留著
            switch state {
            case .sending, .receiving:
                // App 送到一半的那塊也清掉，不要一直留在剪貼簿
                if now - lastContact > BackupLink.staleAfter { reset(); inbox.clear(); seen = inbox.changeCount }
            default: break
            }
            return
        }
        seen = count
        guard let (m, data) = inbox.read(), abs(now - m.time) < BackupLink.staleAfter else { return }
        lastContact = now
        switch m.op {
        case .export: export(m)
        case .import: receive(m, data)
        case .done: if m.session == session { reset() }
        default: break
        }
    }

    private func reply(_ op: BackupMessage.Op, index: Int = 0, total: Int = 0, size: Int = 0, crc: UInt32 = 0,
                       text: String? = nil, summary: [String: Int]? = nil, data: Data? = nil) {
        let m = BackupMessage(session: session, op: op, index: index, total: total, size: size, crc: crc,
                              time: Date().timeIntervalSince1970, text: text, summary: summary)
        if op == .failed || op == .applied {
            state = .finished(m)
            try? FileManager.default.removeItem(at: file)
        }
        outbox.write(m, data: data)
    }

    private func fail(_ error: Error) {
        reply(.failed, text: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }

    private func reset() {
        state = .idle
        session = ""
        try? FileManager.default.removeItem(at: file)
        outbox.clear()
    }

    private func export(_ m: BackupMessage) {
        if m.session == session {
            switch state {
            case .building: reply(.working)
            case .sending(let size, let summary): send(m.index, size: size, summary: summary)
            case .finished(let last): outbox.write(last, data: nil)
            default: fail(BackupFailure.interrupted)
            }
            return
        }
        guard !working else { return }
        session = m.session
        // 問到一半才接上（鍵盤中途重新開始過）：前面的塊已經不見了
        guard m.index == 0 else { fail(BackupFailure.interrupted); return }
        guard let host else { fail(BackupFailure.interrupted); return }
        state = .building
        working = true
        reply(.working)
        let mine = session
        host.makeBackup(to: file, clipboard: m.clipboard ?? true) { [weak self] result in
            guard let self, self.finishWork(mine) else { return }
            do {
                let summary = try result.get()
                let size = try BackupLink.size(of: self.file)
                self.state = .sending(size: size, summary: summary)
                self.send(0, size: size, summary: summary)
            } catch { self.fail(error) }
        }
    }

    /// 背景的事做完了；App 已經取消的話，把暫存檔丟掉
    private func finishWork(_ mine: String) -> Bool {
        working = false
        guard session == mine else { try? FileManager.default.removeItem(at: file); return false }
        return true
    }

    private func send(_ index: Int, size: Int, summary: [String: Int]) {
        let total = BackupLink.chunks(size)
        guard index >= 0, index < total else { fail(BackupFailure.interrupted); return }
        pooled {
            do {
                let data = try BackupLink.read(file, chunk: index)
                reply(.chunk, index: index, total: total, size: size, crc: CRC32.update(0, data), summary: summary, data: data)
            } catch { fail(error) }
        }
    }

    private func receive(_ m: BackupMessage, _ data: Data?) {
        if m.session != session {
            guard !working else { return }
            session = m.session
            guard m.index == 0 else { fail(BackupFailure.interrupted); return }
            guard m.size > 0, m.size <= BackupArchive.maxTotal + BackupArchive.maxManifest + 12 else { fail(BackupFailure.badSize); return }
            do { try BackupArchive.createEmpty(file) } catch { fail(error); return }
            state = .receiving(next: 0)
        }
        switch state {
        case .receiving(let next):
            guard m.index == next, let data else {
                if m.index == next - 1 { reply(.ack, index: m.index) } else { fail(BackupFailure.interrupted) }
                return
            }
            guard CRC32.update(0, data) == m.crc else { fail(BackupFailure.damaged); return }
            do { try BackupLink.append(data, to: file) } catch { fail(error); return }
            guard next + 1 == m.total else {
                state = .receiving(next: next + 1)
                reply(.ack, index: next)
                return
            }
            apply(size: m.size)
        case .applying: reply(.working)
        case .finished(let last): outbox.write(last, data: nil)
        default: fail(BackupFailure.interrupted)
        }
    }

    private func apply(size: Int) {
        guard (try? BackupLink.size(of: file)) == size else { fail(BackupFailure.damaged); return }
        guard let host else { fail(BackupFailure.interrupted); return }
        state = .applying
        working = true
        reply(.working)
        let mine = session
        host.applyBackup(file) { [weak self] result in
            guard let self, self.finishWork(mine) else { return }
            do { self.reply(.applied, summary: try result.get()) } catch { self.fail(error) }
        }
    }
}

/// App 這一邊：一塊一塊問鍵盤要（匯出），或一塊一塊交給鍵盤（匯入）
final class BackupAppSide {
    enum State: Equatable {
        case idle
        /// 還沒看到糯糯鍵盤
        case waiting
        /// 0～1
        case moving(Double)
        /// 鍵盤正在整理或合併
        case working
        case exported(URL, [String: Int])
        case imported([String: Int])
        case failed(String)
    }

    private(set) var state = State.idle
    private let outbox: BackupBoard
    private let inbox: BackupBoard
    private let directory: URL
    private var source: URL?
    private var target: URL?
    private var current: BackupMessage?
    private var seen = -1
    private var lastSent = 0.0
    private var lastHeard = 0.0
    private static let resendAfter = 3.0
    private static let giveUpAfter = 25.0

    init(outbox: BackupBoard, inbox: BackupBoard, directory: URL) {
        self.outbox = outbox
        self.inbox = inbox
        self.directory = directory
        // 上次 App 傳到一半被關掉，兩邊留下來的那塊
        for board in [outbox, inbox] where board.read() != nil { board.clear() }
    }

    var isRunning: Bool {
        switch state {
        case .waiting, .moving, .working: return true
        default: return false
        }
    }

    func startExport(clipboard: Bool, now: Double = Date().timeIntervalSince1970) {
        cancel()
        let name = "糯糯備份-" + Self.stamp(now) + "." + BackupArchive.fileExtension
        let url = directory.appendingPathComponent(name)
        do { try BackupArchive.createEmpty(url) } catch { state = .failed("手機空間不夠，沒辦法做備份。"); return }
        target = url
        begin(BackupMessage(session: UUID().uuidString, op: .export, clipboard: clipboard), now)
    }

    /// 這個檔案要先用 BackupArchive.Reader 檢查過
    func startImport(_ url: URL, now: Double = Date().timeIntervalSince1970) {
        cancel()
        do {
            let size = try BackupLink.size(of: url)
            source = url
            begin(BackupMessage(session: UUID().uuidString, op: .import, total: BackupLink.chunks(size), size: size), now)
        } catch { state = .failed(BackupFailure.unreadable.errorDescription!) }
    }

    func cancel() {
        if isRunning { finish() }
        if let target { try? FileManager.default.removeItem(at: target) }
        target = nil
        source = nil
        current = nil
        state = .idle
    }

    private static func stamp(_ now: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: Date(timeIntervalSince1970: now))
    }

    private func begin(_ m: BackupMessage, _ now: Double) {
        current = m
        seen = inbox.changeCount
        lastHeard = 0
        state = .waiting
        send(now)
    }

    private func send(_ now: Double) {
        guard var m = current else { return }
        m.time = now
        lastSent = now
        pooled {
            var data: Data?
            if m.op == .import, let source {
                guard let d = try? BackupLink.read(source, chunk: m.index) else { stop(BackupFailure.unreadable); return }
                data = d
                m.crc = CRC32.update(0, d)
            }
            outbox.write(m, data: data)
        }
    }

    /// 跟鍵盤說結束了（它會把暫存的檔案刪掉）
    private func finish() {
        guard let m = current else { return }
        outbox.write(BackupMessage(session: m.session, op: .done, time: Date().timeIntervalSince1970), data: nil)
    }

    private func stop(_ error: BackupFailure) {
        finish()
        inbox.clear()
        if let target { try? FileManager.default.removeItem(at: target) }
        target = nil
        current = nil
        state = .failed(error.errorDescription!)
    }

    func tick(now: Double = Date().timeIntervalSince1970) {
        guard isRunning, let m = current else { return }
        let count = inbox.changeCount
        if count != seen {
            seen = count
            pooled {
                if let (answer, data) = inbox.read(), answer.session == m.session {
                    lastHeard = now
                    hear(answer, data, now)
                }
            }
            return
        }
        // 講過話之後很久沒回：鍵盤收起來或被系統關掉了
        if lastHeard > 0, now - lastHeard > Self.giveUpAfter { stop(.interrupted); return }
        if now - lastSent > Self.resendAfter { send(now) }
    }

    private func hear(_ a: BackupMessage, _ data: Data?, _ now: Double) {
        guard var m = current else { return }
        switch a.op {
        case .working:
            state = .working
        case .failed:
            stop(.message(a.text ?? "鍵盤那邊沒有完成，請再試一次。"))
        case .chunk where m.op == .export:
            // 重複收到同一塊：不理
            guard a.index == m.index, let target, let data else { return }
            // 傳壞了：當作沒收到，等一下會再要一次
            guard CRC32.update(0, data) == a.crc else { return }
            do { try BackupLink.append(data, to: target) } catch { stop(.message("手機空間不夠，沒辦法存備份。")); return }
            guard a.index + 1 == a.total else {
                m.index += 1
                current = m
                state = .moving(Double(m.index) / Double(max(1, a.total)))
                send(now)
                return
            }
            // 全部收完：整份檢查過才算好
            do {
                guard try BackupLink.size(of: target) == a.size else { throw BackupFailure.damaged }
                try BackupArchive.Reader(target).verify()
            } catch { stop(.message("備份沒有完整收到，請再試一次。")); return }
            finish()
            current = nil
            self.target = nil   // 檔案交給 App，之後 cancel 不要刪掉
            state = .exported(target, a.summary ?? [:])
        case .ack where m.op == .import:
            guard a.index == m.index else { return }
            m.index += 1
            current = m
            state = .moving(Double(m.index) / Double(max(1, m.total)))
            send(now)
        case .applied where m.op == .import:
            finish()
            current = nil
            state = .imported(a.summary ?? [:])
        default: break
        }
    }
}
