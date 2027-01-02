import Foundation

/// 每一步用了多少記憶體。直接接在檔案後面寫：寫完就在系統手上，鍵盤下一刻被關掉也留得住
/// （UserDefaults 是另外排隊存的，突然被關掉時最後幾筆常常不見）。只有步驟名稱和大小，沒有內容
final class StageLog {
    private let url: URL
    private var fd: Int32 = -1
    private let keep: Int

    /// keep：檔案最多留多少位元組（打開時整理一次）
    init(url: URL, keep: Int = 16_000) {
        self.url = url
        self.keep = keep
        let old = (try? Data(contentsOf: url)) ?? Data()
        if old.count > keep * 2 {
            // 從完整的一行開始留
            let tail = old.suffix(keep)
            let start = tail.firstIndex(of: 10).map { tail.index(after: $0) } ?? tail.startIndex
            try? Data(tail[start...]).write(to: url, options: .atomic)
        }
        fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    }
    deinit { if fd >= 0 { close(fd) } }

    /// 哪一條執行緒都可以；一行一次寫完，不會和別行混在一起
    func add(_ line: String) {
        guard fd >= 0 else { return }
        let bytes = Array((line.replacingOccurrences(of: "\n", with: " ") + "\n").utf8)
        _ = write(fd, bytes, bytes.count)
    }

    func last(_ n: Int) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(n).map(String.init)
    }
}
