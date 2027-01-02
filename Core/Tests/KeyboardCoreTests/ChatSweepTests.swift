import XCTest
@testable import KeyboardCore

/// 一句一句照固定的按鍵順序、固定的打字節奏打日常聊天句，有打聲調和不打聲調各一次。
/// 注音寫死在 Fixtures 裡（句子＋Tab＋每個字的注音），改字典不會連輸入也跟著變，改前改後才能比。
/// SWEEP_OUT 給了資料夾就把每句的結果和選字列寫出來；驗證組只寫對錯、不寫內容。
final class ChatSweepTests: XCTestCase {
    func testSweepWithTones() throws { try sweep("chat_sweep", tones: true) }
    func testSweepWithoutTones() throws { try sweep("chat_sweep", tones: false) }
    /// 驗證用：調整時只看這份的總分、不看錯了哪些，才知道是真的變好還是只背了答案
    func testCheckWithTones() throws { try sweep("chat_check", tones: true) }
    func testCheckWithoutTones() throws { try sweep("chat_check", tones: false) }
    /// 句尾語氣詞加分、日常短詞可能搶走的詞（向外拉、歐洲、騎白馬、十八）和工作用語
    func testRiskWithTones() throws { try sweep("chat_risk", tones: true) }
    func testRiskWithoutTones() throws { try sweep("chat_risk", tones: false) }

    /// 別人封存的驗收句（格式和 Fixtures 一樣：句子＋Tab＋每個字的注音，中間空一格；後面可以再加 Tab＋分類）。
    /// 用 tools/blind_check.sh 跑（會先對檔案指紋）。只印總分和分類總分，不印也不寫任何一句的內容。
    /// SWEEP_OUT 會留下每一題對錯（只有編號）；SWEEP_BASE 給另一版留下的資料夾，就算出變好、變差各幾題
    func testExternalFile() throws {
        let env = ProcessInfo.processInfo.environment
        guard let file = env["SWEEP_FILE"] else { throw XCTSkip("沒有指定外部句子檔") }
        // 題數、分類數要剛好：少一題或空檔都不能算過
        let rows = try String(contentsOfFile: file, encoding: .utf8).split(whereSeparator: \.isNewline).map { $0.split(separator: "\t").map(String.init) }
        let kinds = Set(rows.compactMap { $0.count > 2 ? $0[2] : nil }).count
        if rows.isEmpty || env["SWEEP_COUNT"].map({ Int($0) != rows.count }) == true || env["SWEEP_GROUPS"].map({ Int($0) != kinds }) == true {
            XCTFail("題數或分類數不對：\(rows.count) 句、\(kinds) 類")
            return
        }
        for tones in [true, false] { try sweep("external", tones: tones, file: URL(fileURLWithPath: file)) }
    }

    /// 工具自己的檢查：假句子檔、兩版比較、輸出裡不能有句子
    func testExternalReportHasNoSentences() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(Self.compare(["OK\t0", "BAD\t2", "BAD\t1", "OK\t0"], ["BAD\t1", "OK\t0", "BAD\t3", "OK\t0"]), "better=1 worse=2 same=1")
        let file = dir.appendingPathComponent("x.txt")
        try "你好嗎\tㄋㄧˇ ㄏㄠˇ ㄇㄚ˙\t聊天\n今天天氣很好\tㄐㄧㄣ ㄊㄧㄢ ㄊㄧㄢ ㄑㄧˋ ㄏㄣˇ ㄏㄠˇ\t聊天\r\n".write(to: file, atomically: true, encoding: .utf8)
        try sweep("external", tones: true, file: file, out: dir.path)
        let left = try String(contentsOf: dir.appendingPathComponent("external-tones-150.tsv"), encoding: .utf8)
        XCTAssertEqual(left.split(separator: "\n").count, 2)
        XCTAssertFalse(left.unicodeScalars.contains { $0.value > 127 }, "不能寫出句子內容")
    }

    /// 兩版一題一題比（對錯一樣時看錯幾個字）
    private static func compare(_ old: [String], _ new: [String]) -> String {
        func rank(_ s: String) -> Int { let p = s.split(separator: "\t"); return (p[0] == "OK" ? 0 : 1000) + (Int(p[1]) ?? 0) }
        var better = 0, worse = 0
        for (a, b) in zip(old, new) { if rank(b) < rank(a) { better += 1 } else if rank(b) > rank(a) { worse += 1 } }
        return "better=\(better) worse=\(worse) same=\(min(old.count, new.count) - better - worse)"
    }

    private func sweep(_ name: String, tones: Bool, file: URL? = nil, out: String? = ProcessInfo.processInfo.environment["SWEEP_OUT"]) throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let url = file ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).txt")
        let lines = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map { $0.split(separator: "\t").map(String.init) }
        for (i, l) in lines.enumerated() where l.count < 2 || l[0].count != l[1].split(separator: " ").count {
            XCTFail("第 \(i + 1) 行的字數和注音數不一樣")
            return
        }
        var groups: [String: (right: Int, all: Int)] = [:]
        // 每個鍵隔幾毫秒：很快、正常、慢慢打
        let paces = (ProcessInfo.processInfo.environment["SWEEP_PACES"] ?? "150").split(separator: ",").compactMap { Double($0) }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
        let prefixes = engine.syllablePrefixes(), syllables = engine.completeSyllables()
        for pace in paces {
            var right = 0, chars = 0, wrongChars = 0, top1 = 0, top3 = 0, top10 = 0
            var report: [String] = []
            for line in lines {
                let sentence = line[0]
                let s = ZhuyinSession()
                var now = 1000.0
                s.clock = { now }
                s.engine = engine
                s.composer.validPrefixes = prefixes
                s.composer.validSyllables = syllables
                var steps: [String] = []
                for r in line[1].split(separator: " ") {
                    for c in r where tones || !"ˊˇˋ˙".contains(c) { now += pace / 1000; _ = s.type(c) }
                    if tones, !r.contains(where: { "ˊˇˋ˙".contains($0) }) { now += pace / 1000; _ = s.space() }
                    s.refresh(context: "")
                    steps.append(s.candidates.prefix(10).map { $0.text }.joined(separator: " "))
                }
                let shown = s.candidates.prefix(10).map { $0.text }
                let got = s.commitAll()
                // 學習不能影響下一句
                engine.resetLearning()
                let ok = got == sentence
                if ok { right += 1 }
                // 選字列上真的看得到整句才算；和按送出的結果（exact）分開，不互相灌水
                if shown.first == sentence { top1 += 1 }
                if shown.prefix(3).contains(sentence) { top3 += 1 }
                if shown.contains(sentence) { top10 += 1 }
                chars += sentence.count
                let off = Self.distance(Array(got), Array(sentence))
                wrongChars += off
                if line.count > 2 { groups[line[2], default: (0, 0)].all += 1; if ok { groups[line[2]]!.right += 1 } }
                if file != nil { report.append("\(ok ? "OK" : "BAD")\t\(off)"); continue }
                report.append("\(ok ? "OK" : "BAD")\t" + (name == "chat_check" ? "\(report.count)" : "\(sentence)\t\(got)\t\(steps.joined(separator: " | "))"))
            }
            let n = Double(lines.count)
            print(String(format: "SWEEP %@ tones=%@ pace=%.0fms sentences=%d commit_exact=%.3f commit_chars=%.3f bar_top1=%.3f bar_top3=%.3f bar_top10=%.3f", name, tones ? "yes" : "no", pace, lines.count,
                         Double(right) / n, 1 - Double(wrongChars) / Double(chars), Double(top1) / n, Double(top3) / n, Double(top10) / n))
            for (g, n) in groups.sorted(by: { $0.key < $1.key }) { print("SWEEP \(name) tones=\(tones ? "yes" : "no") \(g) \(n.right)/\(n.all)") }
            if file != nil, let base = ProcessInfo.processInfo.environment["SWEEP_BASE"],
               let old = try? String(contentsOfFile: base + "/\(name)-\(tones ? "tones" : "plain")-\(Int(pace)).tsv", encoding: .utf8) {
                print("SWEEP \(name) tones=\(tones ? "yes" : "no") 和另一版比 " + Self.compare(old.split(separator: "\n").map(String.init), report))
            }
            if let out {
                try report.joined(separator: "\n").write(toFile: out + "/\(name)-\(tones ? "tones" : "plain")-\(Int(pace)).tsv", atomically: true, encoding: .utf8)
            }
        }
    }

    /// 要改幾個字才會一樣：中間漏一個字只算錯一個，不會讓後面全部算錯
    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let up = row[j + 1]
                row[j + 1] = min(x == y ? diagonal : diagonal + 1, up + 1, row[j] + 1)
                diagonal = up
            }
        }
        return row[b.count]
    }

    private static func dictionary() -> String? {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let p = url.appendingPathComponent("Keyboard/Resources/zhuyin.sqlite").path
            if FileManager.default.fileExists(atPath: p) { return p }
            url.deleteLastPathComponent()
        }
        return nil
    }
}
