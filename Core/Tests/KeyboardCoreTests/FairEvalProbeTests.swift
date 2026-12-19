import XCTest
@testable import KeyboardCore

/// 一次性的對照：拿 Project Key 公開的盲測集（MIT 倉庫，各句依來源授權）量一下整句正確率。
/// 對方要求這份測試集不能拿來訓練或調整輸入法，所以這裡只量、只印出來，不據此調任何參數；量完就移除。
final class FairEvalProbeTests: XCTestCase {
    private static let base = "https://raw.githubusercontent.com/KoukeNeko/Project-Key/main/tests/fair/"
    private static let files = ["fresh-2026-12-c-written.tsv", "fresh-2026-12-c.tsv", "fresh-2026-12-c-wiki.tsv"]

    func testProbeFairEval() throws {
        guard let url = TypingHabitTests.dictionaryURL(), let db = SQLiteDB(path: url.path) else {
            throw XCTSkip("沒有 zhuyin.sqlite")
        }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
        var rows: [(register: String, before: String, sentence: String, readings: [String])] = []
        for name in Self.files {
            guard let remote = URL(string: Self.base + name), let data = try? Data(contentsOf: remote),
                  let text = String(data: data, encoding: .utf8) else { throw XCTSkip("下載不到 \(name)") }
            for line in text.split(separator: "\n").dropFirst() {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 6 else { continue }
                rows.append((f[1], f[3], f[4], f[5].split(separator: " ").map(String.init)))
            }
        }
        var main: [String: (ok: Int, total: Int)] = [:]
        var ctx: [String: (ok: Int, total: Int)] = [:]
        func top(_ readings: [String], _ before: String) -> String {
            let list = engine.candidates(for: readings, before: before)
            if let first = list.first, first.span == readings.count { return first.text }
            return engine.bestSegments(readings).map { $0.text }.joined()
        }
        var samples: [String] = []
        for r in rows {
            let a = top(r.readings, "")
            let b = top(r.readings, r.before)
            main[r.register, default: (0, 0)].total += 1
            ctx[r.register, default: (0, 0)].total += 1
            if a == r.sentence { main[r.register]!.ok += 1 } else if samples.count < 30 { samples.append("\(r.register) \(r.sentence) => \(a)") }
            if b == r.sentence { ctx[r.register]!.ok += 1 }
        }
        func rate(_ m: [String: (ok: Int, total: Int)]) -> Double {
            let per = m.values.map { Double($0.ok) / Double($0.total) }
            return per.reduce(0, +) / Double(max(per.count, 1))
        }
        print("FAIREVAL sentences=\(rows.count) main=\(rate(main)) context=\(rate(ctx))")
        for key in main.keys.sorted() {
            print("FAIREVAL \(key) main=\(Double(main[key]!.ok) / Double(main[key]!.total)) context=\(Double(ctx[key]!.ok) / Double(ctx[key]!.total))")
        }
        for s in samples { print("FAIREVAL fail \(s)") }
    }
}
