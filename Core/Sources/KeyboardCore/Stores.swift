import Foundation

enum JSONFile {
    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        var protectedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? protectedURL.setResourceValues(values)
    }
}

/// 讀自己存的檔案，分清楚「真的沒有」和「現在讀不到」。分不清楚時一律當成讀不到，才不會拿空的去蓋掉原本的
enum SafeFile {
    enum Contents { case missing, unreadable, data(Data) }

    static func read(_ url: URL) -> Contents {
        if let data = try? Data(contentsOf: url) { return .data(data) }
        // 只有系統明確說「沒有這個檔案」才算沒有（fileExists 查不到權限時也會說沒有）
        let missing: Bool = url.withUnsafeFileSystemRepresentation { path in
            guard let path = path else { return false }
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT
        }
        return missing ? .missing : .unreadable
    }

    /// 壞掉的檔案改名留著（不刪）。移不走回傳 false：這時候不能在原本的位置寫新的
    static func setAside(_ url: URL) -> Bool {
        let name = "damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json"
        let kept = url.deletingPathExtension().appendingPathExtension(name)
        return (try? FileManager.default.moveItem(at: url, to: kept)) != nil
    }
}

/// 存檔的門：手機鎖定時，受保護的檔案「在，但是讀不到」。
/// 這時候不能把它當成沒有資料，不然下一次存檔就把原本的蓋掉了。讀不到就先不准寫，讀到、合併好才放行。
final class GuardedFile {
    let url: URL?
    /// 「讀最新的、合在一起、寫回去」整段要一次做完，不然兩個畫面同時存會互相蓋掉。同一條執行緒可以重複進來
    static let lock = NSRecursiveLock()
    /// 檔案讀不到（或壞掉的那份移不走）：先不准寫
    private(set) var isLocked = false

    /// 測試用：模擬存不進去（空間滿了、剛好又鎖起來）
    var beforeWrite: (() throws -> Void)?

    init(_ url: URL?) { self.url = url }

    /// 改過、但還沒存進檔案（空間滿了、手機鎖著）：留在記憶體裡，之後補存
    private(set) var needsSave = false

    /// 上次自己讀或寫完時檔案的樣子。不一樣就是別人改過（例如舊的鍵盤程式還沒結束），要先合在一起再寫
    private var seen: String?
    private func look() -> String? {
        guard let url = url else { return nil }
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path = path else { return nil }
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            #if os(Linux)
            let t = info.st_mtim
            #else
            let t = info.st_mtimespec
            #endif
            return "\(info.st_ino) \(info.st_size) \(t.tv_sec).\(t.tv_nsec)"
        }
    }
    private var changedElsewhere: Bool { let now = look(); return now != nil && now != seen }

    /// 每一種東西的名字
    typealias Names = [String: Set<String>]
    /// 上次自己讀或寫完時檔案裡有哪些。nil：還沒讀到過
    private var known: Names?
    func remember(_ names: Names) { if !isLocked { known = names } }

    /// 檔案被別人改過，兩邊合在一起。上次有、現在其中一邊沒有的，是那一邊刪掉的，不要讓它回來
    func combine<T>(_ kind: String, mine: [T], theirs: [T], name: (T) -> String) -> [T] {
        if !needsSave, known != nil { return theirs }   // 這邊沒有還沒存的：檔案裡的就是最新的，連順序都照它
        let before = known?[kind] ?? [], has = Set(theirs.map(name))
        var all = Set(mine.map(name))
        return mine.filter { has.contains(name($0)) || !before.contains(name($0)) }
            + theirs.filter { !before.contains(name($0)) && all.insert(name($0)).inserted }
    }

    /// 上次讀或寫的時候，這個名字在不在那一類裡。nil：還沒讀到過檔案
    func had(_ kind: String, _ name: String) -> Bool? { known.map { $0[kind]?.contains(name) ?? false } }

    /// 分類兩邊不一樣時聽誰的：和上次一樣的那邊沒有改過，聽有改的；兩邊都是新的就不要弄丟
    func category(_ kind: String, _ name: String, mine: String?, theirs: String?) -> String? {
        guard let had = had(kind, name), had else { return mine ?? theirs }
        let same = self.had(kind + "：" + (mine ?? ""), name) ?? false
        return same ? theirs : mine
    }
    static func categoryNames(_ kind: String, _ list: [(name: String, category: String?)]) -> Names {
        var out: Names = [kind: Set(list.map { $0.name })]
        for (name, category) in list { out[kind + "：" + (category ?? ""), default: []].insert(name) }
        return out
    }

    /// 存檔。ready：讀得到原本的內容、也合在一起了。沒存成就記著，回傳有沒有存好
    func save<T: Encodable>(_ value: @autoclosure () -> T, _ names: @autoclosure () -> Names, ready: Bool) -> Bool {
        needsSave = true
        guard ready, (try? write(value(), names())) != nil else { return false }
        return true
    }

    /// 讀內容。沒有檔案、讀不到、壞掉都回傳 nil；壞掉的那份改名留著，不刪
    func read(_ canRead: (Data) -> Bool) -> Data? {
        // 「讀、發現壞了、移走」也要一次做完：中間別的畫面可能已經移走壞的、存好新的
        Self.lock.lock(); defer { Self.lock.unlock() }
        isLocked = false
        guard let url = url else { return nil }
        seen = look()   // 先看樣子再讀：讀的時候被改了，下次會再讀一次
        switch SafeFile.read(url) {
        case .missing: break
        case .unreadable: isLocked = true
        case .data(let data):
            if canRead(data) { return data }
            isLocked = !SafeFile.setAside(url)
        }
        return nil
    }

    /// 之前讀不到、或被別人改過：再讀一次，交給 merge 在記憶體裡合好。這裡不寫檔，
    /// 和接下來的改動一次寫進去（分兩次寫，第二次失敗就會只改一半）。回傳現在能不能寫
    func absorb(_ canRead: (Data) -> Bool, merge: (Data) -> Names) -> Bool {
        guard isLocked || changedElsewhere else { return true }
        guard let data = read(canRead) else { return !isLocked }
        let clean = !needsSave && known != nil
        known = merge(data)
        if !clean { needsSave = true }
        return true
    }

    /// 記憶體裡的改過了：接下來合併要兩邊都看
    func changed() { needsSave = true }

    /// 剛剛沒存成的改動已經取消了，沒有東西要補存
    func nothingToSave() { needsSave = false }

    func write<T: Encodable>(_ value: T, _ names: Names) throws {
        guard let url = url else { return }
        guard !isLocked else { throw BackupFailure.unreadable }
        try beforeWrite?()
        try JSONFile.write(value, to: url)
        seen = look()
        known = names
        needsSave = false
    }
}

// MARK: - 剪貼簿紀錄

struct ClipItem: Codable, Equatable {
    var id: UUID
    var text: String
    var pinned: Bool
    var date: Date
    var category: String? = nil
}

final class ClipboardStore {
    static let maxTextLength = 20000

    /// 新的在前面
    private(set) var items: [ClipItem] = []
    private(set) var categories: [String] = []
    private struct Snapshot: Codable { let items: [ClipItem]; let categories: [String] }
    let file: GuardedFile
    var limit: Int {
        didSet { change { trim(); save() } }
    }

    init(fileURL: URL?, limit: Int = 200) {
        self.limit = limit
        file = GuardedFile(fileURL)
        if let data = file.read(Self.canRead) {
            if let saved = try? JSONDecoder().decode(Snapshot.self, from: data) {
                items = saved.items; categories = saved.categories
            } else if let legacy = try? JSONDecoder().decode([ClipItem].self, from: data) { items = legacy }
        }
        file.remember(Self.names(items, categories))
    }

    private static func names(_ items: [ClipItem], _ categories: [String]) -> GuardedFile.Names {
        GuardedFile.categoryNames("文字", items.map { ($0.text, $0.category) })
            .merging(["分類": Set(categories), "釘選": Set(items.filter { $0.pinned }.map { $0.text })]) { a, _ in a }
    }

    /// 檔案裡有這裡不知道的：合進來，不寫檔
    private func absorb() -> Bool {
        file.absorb(Self.canRead) { data in
            let saved = (try? JSONDecoder().decode(Snapshot.self, from: data))
                ?? Snapshot(items: (try? JSONDecoder().decode([ClipItem].self, from: data)) ?? [], categories: [])
            let theirs = Dictionary(saved.items.map { ($0.text, $0) }, uniquingKeysWith: { a, _ in a })
            let names = file.combine("分類", mine: categories, theirs: saved.categories) { $0 }
            var ids = Set<UUID>()
            let all = file.combine("文字", mine: items, theirs: saved.items) { $0.text }.map { item -> ClipItem in
                var item = item
                // 釘選、分類聽有改過的那一邊；兩邊都是新加的就都留，免得被當成暫存清掉
                if let other = theirs[item.text] {
                    if file.had("文字", item.text) == true {
                        if item.pinned == file.had("釘選", item.text) { item.pinned = other.pinned }
                    } else { item.pinned = item.pinned || other.pinned }
                    item.category = file.category("文字", item.text, mine: item.category, theirs: other.category)
                }
                if let c = item.category, !names.contains(c) { item.category = nil; item.pinned = true }
                if !ids.insert(item.id).inserted { item.id = UUID(); ids.insert(item.id) }
                return item
            }
            items = all.enumerated().sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset < $1.offset }.map { $0.element }
            categories = names
            return Self.names(saved.items, saved.categories)
        }
    }

    /// 之前讀不到：再讀一次，讀到就和這段時間新加的合在一起。回傳現在能不能正常存檔
    @discardableResult
    func reloadIfLocked() -> Bool {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        return absorb() && (!file.needsSave || file.save(Snapshot(items: items, categories: categories), Self.names(items, categories), ready: true))
    }

    /// 改東西：先看檔案裡最新的，再改、再整理、再存，中間別的畫面不能插進來
    private func change<T>(_ work: () throws -> T) rethrows -> T {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        return try work()
    }

    /// 畫面上指的那一筆現在在哪裡。別的畫面也存過同樣的字的話編號會不一樣，那就認字
    private func place(_ shown: ClipItem) -> Int? { items.firstIndex { $0.id == shown.id } ?? items.firstIndex { $0.text == shown.text } }

    /// 釘選的在最上面，其餘照時間
    var ordered: [ClipItem] {
        items.filter { $0.pinned } + items.filter { !$0.pinned }
    }

    @discardableResult
    func add(_ text: String, date: Date = Date()) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let stored = text.count > Self.maxTextLength ? String(text.prefix(Self.maxTextLength)) : text
        change {
            if let i = items.firstIndex(where: { $0.text == stored }) {
                var item = items.remove(at: i)
                item.date = date
                items.insert(item, at: 0)
            } else {
                items.insert(ClipItem(id: UUID(), text: stored, pinned: false, date: date), at: 0)
            }
            trim()
            save()
        }
        return true
    }

    struct ImportResult { let added: Int; let duplicates: Int; let skipped: Int }

    /// Prepare and persist before changing memory. Imported entries never evict existing history.
    func importEntries(_ entries: [ClipboardArchive.Entry], categories incoming: [String] = []) throws -> ImportResult {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        let mergedCategories = try ClipboardArchive.validateCategories(categories + incoming + entries.compactMap { $0.category })
        guard entries.count <= ClipboardArchive.maxEntries else { throw ClipboardArchive.Failure.tooMany }
        guard entries.allSatisfy({ $0.text.unicodeScalars.count <= Self.maxTextLength }) else { throw ClipboardArchive.Failure.tooLong }
        var existing = items
        var unique: [ClipboardArchive.Entry] = []
        var index: [String: Int] = [:]
        var duplicates = 0
        for entry in entries where !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let i = existing.firstIndex(where: { $0.text == entry.text }) {
                existing[i].pinned = existing[i].pinned || entry.pinned
                if existing[i].category == nil { existing[i].category = entry.category }
                duplicates += 1
            } else if let i = index[entry.text] {
                unique[i].pinned = unique[i].pinned || entry.pinned
                if unique[i].category == nil { unique[i].category = entry.category }
                duplicates += 1
            } else {
                index[entry.text] = unique.count
                unique.append(entry)
            }
        }
        var capacity = max(0, limit - existing.filter { !$0.pinned && $0.category == nil }.count)
        var added: [ClipItem] = []
        var skipped = 0
        for entry in unique {
            guard entry.pinned || entry.category != nil || capacity > 0 else { skipped += 1; continue }
            if !entry.pinned && entry.category == nil { capacity -= 1 }
            added.append(ClipItem(id: UUID(), text: entry.text, pinned: entry.pinned, date: Date(), category: entry.category))
        }
        let merged = added + existing
        try file.write(Snapshot(items: merged, categories: mergedCategories), Self.names(merged, mergedCategories))
        items = merged
        categories = mergedCategories
        return ImportResult(added: added.count, duplicates: duplicates, skipped: skipped)
    }

    /// 備份檔裡的剪貼簿看不看得懂
    static func canRead(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(Snapshot.self, from: data)) != nil || (try? JSONDecoder().decode([ClipItem].self, from: data)) != nil
    }

    /// 全部備份還原：只加沒有的，不擠掉現有的紀錄；日期照備份的，釘選、分類兩邊都留。
    /// 分類最多 50 個，放不下的那幾類改成釘選（不會跟著暫存被清掉）
    func mergeBackup(_ data: Data) throws -> ImportResult {
        let snap: Snapshot
        if let s = try? JSONDecoder().decode(Snapshot.self, from: data) { snap = s }
        else if let old = try? JSONDecoder().decode([ClipItem].self, from: data) { snap = Snapshot(items: old, categories: []) }
        else { throw BackupFailure.damaged }
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        var names = categories
        for name in snap.categories + snap.items.compactMap({ $0.category }) where !names.contains(name) {
            if let more = try? ClipboardArchive.validateCategories(names + [name]) { names = more }
        }
        var merged = items
        var place: [String: Int] = [:]
        for (i, item) in merged.enumerated() where place[item.text] == nil { place[item.text] = i }
        var ids = Set(merged.map { $0.id })
        var added = 0, duplicates = 0, skipped = 0
        var fresh: [ClipItem] = []
        // 先看兩邊都有的（可能因此變成釘選、有分類，空出位子），再放新的
        for var item in snap.items.sorted(by: { $0.date > $1.date }) {
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if item.text.count > Self.maxTextLength { item.text = String(item.text.prefix(Self.maxTextLength)) }
            if let c = item.category, !names.contains(c) { item.category = nil; item.pinned = true }
            guard let i = place[item.text] else { fresh.append(item); continue }
            merged[i].pinned = merged[i].pinned || item.pinned
            if merged[i].category == nil { merged[i].category = item.category }
            duplicates += 1
        }
        var capacity = max(0, limit - merged.filter { !$0.pinned && $0.category == nil }.count)
        for var item in fresh where place[item.text] == nil {
            if !item.pinned && item.category == nil {
                guard capacity > 0 else { skipped += 1; continue }
                capacity -= 1
            }
            if !ids.insert(item.id).inserted { item.id = UUID(); ids.insert(item.id) }
            place[item.text] = merged.count
            merged.append(item)
            added += 1
        }
        // 新的在前面
        merged = merged.enumerated().sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset < $1.offset }
            .map { $0.element }
        try commitFolders(merged, names)
        return ImportResult(added: added, duplicates: duplicates, skipped: skipped)
    }

    /// Folder changes are committed atomically with their contents. Deleting a folder never deletes text.
    func addCategory(_ raw: String) throws {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !categories.contains(name) else { throw ClipboardArchive.Failure.duplicateCategory }
        try commitFolders(items, try ClipboardArchive.validateCategories(categories + [name]))
    }
    func renameCategory(_ old: String, to raw: String) throws {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard categories.contains(old) else { throw ClipboardArchive.Failure.invalid }
        guard name == old || !categories.contains(name) else { throw ClipboardArchive.Failure.duplicateCategory }
        let names = try ClipboardArchive.validateCategories(categories.map { $0 == old ? name : $0 })
        try commitFolders(items.map { item in var copy = item; if copy.category == old { copy.category = name }; return copy }, names)
    }
    func deleteCategory(_ name: String) throws {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        try commitFolders(items.map { item in var copy = item; if copy.category == name { copy.category = nil }; return copy }, categories.filter { $0 != name })
    }
    func assign(_ id: UUID, to category: String?) throws {
        let shown = items.first { $0.id == id }
        try change {
            guard category == nil || categories.contains(category!) else { throw ClipboardArchive.Failure.invalid }
            var next = items
            if let shown, let i = place(shown) { next[i].category = category }
            try commitFolders(next, categories)
        }
    }
    private func commitFolders(_ changed: [ClipItem], _ names: [String]) throws {
        try file.write(Snapshot(items: changed, categories: names), Self.names(changed, names))
        items = changed; categories = names
    }

    /// 改已存的文字。取消編輯時不要呼叫。空白不會覆蓋原本的內容。
    @discardableResult
    func updateText(_ id: UUID, _ text: String) -> Bool {
        let stored = text.count > Self.maxTextLength ? String(text.prefix(Self.maxTextLength)) : text
        guard !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard var shown = items.first(where: { $0.id == id }) else { return false }
        change {
            if let i = place(shown) { items[i].text = stored } else {
                shown.text = stored   // 別的畫面剛刪掉：改的字是使用者打的，留著
                items.insert(shown, at: 0)
            }
            save()
        }
        return true
    }

    func togglePin(_ id: UUID) {
        guard let shown = items.first(where: { $0.id == id }) else { return }
        change {
            guard let i = place(shown) else { return }
            items[i].pinned = !shown.pinned   // 照按的時候看到的：別的畫面也按了釘，不會變回沒釘
            save()
        }
    }

    func remove(_ id: UUID) {
        guard let shown = items.first(where: { $0.id == id }) else { return }
        change {
            if let i = place(shown) { items.remove(at: i) }
            save()
        }
    }

    func clearUnpinned() {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        items.removeAll { !$0.pinned && $0.category == nil }
        save()
    }

    /// 超過上限就刪掉最舊、沒釘選的
    private func trim() {
        var unpinned = 0
        items = items.filter { item in
            if item.pinned || item.category != nil { return true }
            unpinned += 1
            return unpinned <= limit
        }
    }

    @discardableResult
    private func save() -> Bool {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        file.changed()
        let ready = absorb()   // 還讀不到：先記在記憶體裡
        return file.save(Snapshot(items: items, categories: categories), Self.names(items, categories), ready: ready)
    }
    /// 剛剛沒存成的再存一次
    func saveAgain() -> Bool { !file.needsSave || save() }
}

// MARK: - 我的表符、自製貼圖、最近使用

struct StickerRef: Codable, Equatable {
    var id: UUID
    var file: String
    /// 放在哪個分類（nil＝沒分類，只在「全部」）
    var category: String? = nil
}

final class EmoticonStore {
    private struct Contents: Codable {
        var custom: [String]
        var stickers: [StickerRef]
        var recents: [String: [String]]
        /// 「※ 符號」裡自己加的符號（舊版存檔沒有這一項）
        var symbols: [String]?
        /// 貼圖的分類（舊版存檔沒有這一項）
        var stickerFolders: [String]?
    }

    /// 貼圖分類的名字不行時的原因
    enum FolderError: LocalizedError {
        case empty, tooLong, duplicate
        var errorDescription: String? {
            switch self {
            case .empty: return "先打分類的名字"
            case .tooLong: return "分類名字最多 20 個字"
            case .duplicate: return "已經有這個分類了"
            }
        }
    }

    static let defaultCustom = ["(๑•̀ㅂ•́)و✧", "ʕ•ᴥ•ʔ", "✿♡✿", "(｡･ω･｡)ﾉ♡"]

    private var contents: Contents
    private let directory: URL?
    let file: GuardedFile

    init(directory: URL?) {
        self.directory = directory
        file = GuardedFile(directory?.appendingPathComponent("emoticons.json"))
        if let data = file.read(Self.canRead), let saved = try? JSONDecoder().decode(Contents.self, from: data) {
            contents = saved
        } else {
            // 只是暫時讀不到：不要放內建的，不然合併時使用者刪掉的又會跑回來
            contents = Contents(custom: file.isLocked ? [] : Self.defaultCustom, stickers: [], recents: [:])
        }
        file.remember(Self.names(contents))
    }

    private static func names(_ c: Contents) -> GuardedFile.Names {
        GuardedFile.categoryNames("貼圖", c.stickers.map { ($0.file, $0.category) })
            .merging(["表符": Set(c.custom), "符號": Set(c.symbols ?? []), "分類": Set(c.stickerFolders ?? [])]) { a, _ in a }
    }

    /// 檔案裡有這裡不知道的：合進來，不寫檔。圖檔一時看不到也留在清單裡
    private func absorb() -> Bool {
        file.absorb(Self.canRead) { data in
            guard let saved = try? JSONDecoder().decode(Contents.self, from: data) else { return [:] }
            var next = contents
            next.custom = file.combine("表符", mine: contents.custom, theirs: saved.custom) { $0 }
            next.symbols = file.combine("符號", mine: contents.symbols ?? [], theirs: saved.symbols ?? []) { $0 }
            let folders = file.combine("分類", mine: contents.stickerFolders ?? [], theirs: saved.stickerFolders ?? []) { $0 }
            next.stickerFolders = folders
            var ids = Set<UUID>()
            let theirs = Dictionary(saved.stickers.map { ($0.file, $0.category) }, uniquingKeysWith: { a, _ in a })
            next.stickers = file.combine("貼圖", mine: contents.stickers, theirs: saved.stickers) { $0.file }.map { ref in
                var ref = ref
                if let other = theirs[ref.file] { ref.category = file.category("貼圖", ref.file, mine: ref.category, theirs: other) }
                if let c = ref.category, !folders.contains(c) { ref.category = nil }
                if !ids.insert(ref.id).inserted { ref.id = UUID(); ids.insert(ref.id) }
                return ref
            }
            for (kind, list) in saved.recents {
                let now = next.recents[kind] ?? []
                next.recents[kind] = Array((now + list.filter { !now.contains($0) }).prefix(40))
            }
            contents = next
            return Self.names(saved)
        }
    }

    /// 之前讀不到：再讀一次，讀到就和這段時間新加的合在一起。回傳現在能不能正常存檔
    @discardableResult
    func reloadIfLocked() -> Bool {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        return absorb() && (!file.needsSave || file.save(contents, Self.names(contents), ready: true))
    }

    /// 改東西：先看檔案裡最新的，再改、再整理、再存，中間別的畫面不能插進來
    private func change<T>(_ work: () throws -> T) rethrows -> T {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        return try work()
    }

    var custom: [String] { contents.custom }
    var customSymbols: [String] { contents.symbols ?? [] }
    var stickers: [StickerRef] { contents.stickers }
    var stickerDirectory: URL? { directory?.appendingPathComponent("stickers", isDirectory: true) }

    func addCustom(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        change {
            contents.custom.removeAll { $0 == t }
            contents.custom.insert(t, at: 0)
            save()
        }
    }

    /// 一次加很多個表符（只存一次檔）：照原本的順序放在最前面，重複的不再加。回傳拿到幾個
    @discardableResult
    func addCustomBatch(_ items: [String]) -> Int {
        var seen = Set<String>()
        let list = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !list.isEmpty else { return 0 }
        change {
            contents.custom.removeAll { seen.contains($0) }
            contents.custom.insert(contentsOf: list, at: 0)
            save()
        }
        return list.count
    }

    /// 剪貼簿貼來的一大串顏文字拆成一個一個：一行一個；同一行用 Tab 或兩個以上的空白隔開也算
    /// （顏文字裡常常有一個空白，所以單一空白不拆）
    static func splitEmoticons(_ text: String) -> [String] {
        var out: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            var piece = ""
            var spaces = 0
            func flush() {
                let t = piece.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                piece = ""
            }
            for ch in line {
                if ch == "\t" { flush(); spaces = 0; continue }
                if ch == " " {
                    spaces += 1
                    if spaces >= 2 { flush() } else { piece.append(ch) }
                    continue
                }
                spaces = 0
                piece.append(ch)
            }
            flush()
        }
        return out
    }

    func removeCustom(_ text: String) {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        contents.custom.removeAll { $0 == text }
        save()
    }

    /// 加自己的符號；用空白隔開可以一次加好幾個。回傳加了幾個
    @discardableResult
    func addSymbols(_ text: String) -> Int {
        let parts = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty else { return 0 }
        change {
            var list = customSymbols
            for p in parts.reversed() {
                list.removeAll { $0 == p }
                list.insert(p, at: 0)
            }
            contents.symbols = list
            save()
        }
        return parts.count
    }

    func removeSymbol(_ text: String) {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        contents.symbols = customSymbols.filter { $0 != text }
        save()
    }

    // MARK: 貼圖分類

    var stickerFolders: [String] { contents.stickerFolders ?? [] }

    private func folderName(_ raw: String, except old: String? = nil) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FolderError.empty }
        guard name.count <= 20 else { throw FolderError.tooLong }
        guard name == old || !stickerFolders.contains(name) else { throw FolderError.duplicate }
        return name
    }

    /// 新增分類，回傳整理過的名字
    @discardableResult
    func addStickerFolder(_ raw: String) throws -> String {
        try change {
            let name = try folderName(raw)
            contents.stickerFolders = stickerFolders + [name]
            save()
            return name
        }
    }

    @discardableResult
    func renameStickerFolder(_ old: String, to raw: String) throws -> String {
        try change {
            let name = try folderName(raw, except: old)
            contents.stickerFolders = stickerFolders.map { $0 == old ? name : $0 }
            for i in contents.stickers.indices where contents.stickers[i].category == old {
                contents.stickers[i].category = name
            }
            save()
            return name
        }
    }

    /// 移除分類：裡面的貼圖不會刪掉，回到「全部」
    func removeStickerFolder(_ name: String) {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        contents.stickerFolders = stickerFolders.filter { $0 != name }
        for i in contents.stickers.indices where contents.stickers[i].category == name {
            contents.stickers[i].category = nil
        }
        save()
    }

    /// 把貼圖移到某個分類（nil＝不分類）
    func moveSticker(_ id: UUID, to folder: String?) {
        guard let shown = contents.stickers.first(where: { $0.id == id }) else { return }
        change {
            guard folder == nil || stickerFolders.contains(folder!) else { return }
            guard let i = contents.stickers.firstIndex(where: { $0.file == shown.file }) else { return }
            contents.stickers[i].category = folder
            save()
        }
    }

    /// 圖和清單都存好才算加好；有一個存不進去就回傳 nil，圖也不留
    @discardableResult
    func addSticker(pngData: Data, folder: String? = nil) -> StickerRef? {
        guard let dir = stickerDirectory else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        let inFolder = folder.flatMap { stickerFolders.contains($0) ? $0 : nil }
        let ref = StickerRef(id: UUID(), file: UUID().uuidString + ".png", category: inFolder)
        let url = dir.appendingPathComponent(ref.file)
        do {
            #if os(iOS)
            try pngData.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try pngData.write(to: url, options: .atomic)
            #endif
        } catch {
            return nil
        }
        let waiting = file.needsSave
        contents.stickers.insert(ref, at: 0)
        if save() { return ref }
        contents.stickers.removeAll { $0.id == ref.id }
        if !waiting { file.nothingToSave() }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    func stickerURL(_ ref: StickerRef) -> URL? {
        stickerDirectory?.appendingPathComponent(ref.file)
    }

    /// 先存好少了這張的清單，才刪圖。清單存不進去就什麼都不動，回傳 false
    @discardableResult
    func removeSticker(_ ref: StickerRef) -> Bool {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        let ready = absorb()
        guard let i = contents.stickers.firstIndex(where: { $0.file == ref.file }) else { return ready }   // 清單讀不到：不知道刪了沒，不能說刪好了
        let waiting = file.needsSave
        let gone = contents.stickers.remove(at: i)
        guard save() else {
            contents.stickers.insert(gone, at: min(i, contents.stickers.count))
            if !waiting { file.nothingToSave() }
            return false
        }
        if let url = stickerURL(gone) { try? FileManager.default.removeItem(at: url) }
        return true
    }

    /// 備份檔裡的表符和貼圖清單看不看得懂
    static func canRead(_ data: Data) -> Bool { (try? JSONDecoder().decode(Contents.self, from: data)) != nil }

    /// 全部備份還原：表符、符號、分類、貼圖都只加沒有的。files 是備份裡放貼圖檔的資料夾；圖檔不見的那張跳過
    func mergeBackup(_ data: Data, files: URL) throws -> (emoticons: Int, stickers: Int, missing: Int) {
        guard let saved = try? JSONDecoder().decode(Contents.self, from: data) else { throw BackupFailure.damaged }
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        _ = absorb()
        var next = contents
        // 剛裝好、還沒動過（只有內建那幾個）：直接照備份的順序
        let mine = next.custom == Self.defaultCustom ? [] : next.custom
        next.custom = mine + saved.custom.filter { !mine.contains($0) }
        let symbols = next.symbols ?? []
        let moreSymbols = (saved.symbols ?? []).filter { !symbols.contains($0) }
        if !moreSymbols.isEmpty { next.symbols = symbols + moreSymbols }
        let folders = next.stickerFolders ?? []
        let moreFolders = (saved.stickerFolders ?? []).filter { !folders.contains($0) }
        if !moreFolders.isEmpty { next.stickerFolders = folders + moreFolders }
        for (kind, list) in saved.recents {
            let now = next.recents[kind] ?? []
            next.recents[kind] = Array((now + list.filter { !now.contains($0) }).prefix(40))
        }
        var stickers = 0, missing = 0
        // 圖先複製一份，清單存好了才清掉備份那邊的：中間不管在哪裡停下來，再還原一次都不會少圖
        var copied: [(from: URL, to: URL)] = []
        var done = false
        defer { for m in copied { try? FileManager.default.removeItem(at: done ? m.from : m.to) } }
        if let dir = stickerDirectory {
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // 解鎖後合併自己的清單：圖檔一時看不到也要留著，不然會只剩圖、清單卻沒有了
            let own = files.standardizedFileURL.path == dir.standardizedFileURL.path
            let have = Set(next.stickers.map { $0.file })
            for var ref in saved.stickers where !have.contains(ref.file) && !ref.file.contains("/") && BackupArchive.isSafe(ref.file) {
                let from = files.appendingPathComponent(ref.file)
                let to = dir.appendingPathComponent(ref.file)
                if !own {
                    guard fm.fileExists(atPath: from.path) else { missing += 1; continue }
                    if !fm.fileExists(atPath: to.path) {
                        // 先用別的名字：複製到一半停下來的，不能被當成好的圖
                        let part = to.appendingPathExtension("part")
                        try? fm.removeItem(at: part)
                        try fm.copyItem(at: from, to: part)
                        #if os(iOS)
                        try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: part.path)
                        #endif
                        try fm.moveItem(at: part, to: to)
                        copied.append((from, to))
                    }
                }
                if next.stickers.contains(where: { $0.id == ref.id }) { ref.id = UUID() }
                if let c = ref.category, !(next.stickerFolders ?? []).contains(c) { ref.category = nil }
                next.stickers.append(ref)
                stickers += 1
            }
        }
        let added = max(0, next.custom.count - contents.custom.count) + moreSymbols.count
        try file.write(next, Self.names(next))
        contents = next
        done = true
        return (added, stickers, missing)
    }

    func recents(_ kind: String) -> [String] {
        contents.recents[kind] ?? []
    }

    func pushRecent(_ text: String, kind: String, limit: Int = 40) {
        change {
            var list = recents(kind)
            list.removeAll { $0 == text }
            list.insert(text, at: 0)
            if list.count > limit { list.removeLast(list.count - limit) }
            contents.recents[kind] = list
            save()
        }
    }

    @discardableResult
    private func save() -> Bool {
        GuardedFile.lock.lock(); defer { GuardedFile.lock.unlock() }
        file.changed()
        let ready = absorb()
        return file.save(contents, Self.names(contents), ready: ready)
    }
    /// 剛剛沒存成的再存一次
    func saveAgain() -> Bool { !file.needsSave || save() }
}
