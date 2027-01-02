import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 很小的 SQLite 包裝：只做查詢和插入，查詢語句會快取起來重複用
final class SQLiteDB {
    enum Value {
        case text(String)
        case double(Double)
        case int(Int)
    }

    private var db: OpaquePointer?
    private let path: String
    private let readOnly: Bool
    private var statements: [String: OpaquePointer] = [:]
    /// 同一個連線不能兩個執行緒同時用（選字在背景、繁簡轉換在畫面上）：一次只讓一個查
    private let lock = TracedLock()

    init?(path: String, readOnly: Bool = true) {
        self.path = path
        self.readOnly = readOnly
        guard let opened = Self.open(path, readOnly: readOnly) else { return nil }
        db = opened
    }

    private static func open(_ path: String, readOnly: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
            sqlite3_close(db)
            return nil
        }
        // SQLite 自己的暫存最多 1MB（預設會更大，鍵盤記憶體很少）
        sqlite3_exec(db, "PRAGMA cache_size = -1024", nil, nil, nil)
        return db
    }

    static func inMemory() -> SQLiteDB? {
        SQLiteDB(path: ":memory:", readOnly: false)
    }

    deinit {
        for (_, stmt) in statements { sqlite3_finalize(stmt) }
        sqlite3_close(db)
    }

    @discardableResult
    func execute(_ sql: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    /// 回傳有沒有真的查完（查完但沒有資料也是 true）。
    /// 檔案在開著的時候被換掉或刪掉，系統會讓連線失效，之後每次查都失敗。以前當成「沒有這個字」，
    /// 結果只剩學過的字：打 ㄋㄧˇ 送出「你好」。現在照原本的路徑重新打開，再查一次
    @discardableResult
    func run(_ sql: String, _ args: [Value] = [], row: ((OpaquePointer) -> Void)? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if WaitTrace.on { WaitTrace.add { $0.queries += 1 } }
        let first = step(sql, args, row: row)
        if first.done { return true }
        // 重開也沒用的話（檔案真的壞了），1 秒內不再試：一個鍵要查很多次，每次都重開會卡住打字
        let now = ProcessInfo.processInfo.systemUptime
        guard readOnly, now >= nextReopen else { return false }
        reopens += 1
        nextReopen = now + 1
        // 已經給出去幾筆的不能重查（會重複）
        guard reopen(), first.rows == 0, step(sql, args, row: row).done else { return false }
        nextReopen = 0
        return true
    }
    private var nextReopen: TimeInterval = 0
    /// 重新打開過幾次（測試用）
    private(set) var reopens = 0

    private func step(_ sql: String, _ args: [Value], row: ((OpaquePointer) -> Void)?) -> (done: Bool, rows: Int) {
        // 沒有這張表（舊字典）：重開也不會有，算查完了
        guard let stmt = prepare(sql) else { return (sqlite3_errcode(db) == SQLITE_ERROR, 0) }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        for (i, arg) in args.enumerated() {
            let index = Int32(i + 1)
            switch arg {
            case .text(let s): sqlite3_bind_text(stmt, index, s, -1, SQLITE_TRANSIENT)
            case .double(let d): sqlite3_bind_double(stmt, index, d)
            case .int(let n): sqlite3_bind_int64(stmt, index, Int64(n))
            }
        }
        var rows = 0
        while true {
            let code = sqlite3_step(stmt)
            guard code == SQLITE_ROW else { return (code == SQLITE_DONE, rows) }
            rows += 1
            row?(stmt)
        }
    }

    /// 打不開新的就留著舊的，下次查再試
    private func reopen() -> Bool {
        guard let fresh = Self.open(path, readOnly: readOnly) else { return false }
        for (_, stmt) in statements { sqlite3_finalize(stmt) }
        statements = [:]
        sqlite3_close(db)
        db = fresh
        return true
    }

    static func text(_ stmt: OpaquePointer, _ column: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: c)
    }

    static func double(_ stmt: OpaquePointer, _ column: Int32) -> Double {
        sqlite3_column_double(stmt, column)
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        if let stmt = statements[sql] { return stmt }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { return nil }
        statements[sql] = s
        return s
    }
}
