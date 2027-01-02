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

    private func sweep(_ name: String, tones: Bool) throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).txt")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
        // 每個鍵隔幾毫秒：很快、正常、慢慢打
        let paces = (ProcessInfo.processInfo.environment["SWEEP_PACES"] ?? "150").split(separator: ",").compactMap { Double($0) }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
        let prefixes = engine.syllablePrefixes(), syllables = engine.completeSyllables()
        for pace in paces {
            var right = 0, chars = 0, rightChars = 0, top3 = 0, top10 = 0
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
                if ok || shown.prefix(3).contains(sentence) { top3 += 1 }
                if ok || shown.contains(sentence) { top10 += 1 }
                chars += sentence.count
                rightChars += zip(got, sentence).filter { $0 == $1 }.count
                report.append("\(ok ? "OK" : "BAD")\t" + (name == "chat_check" ? "\(report.count)" : "\(sentence)\t\(got)\t\(steps.joined(separator: " | "))"))
            }
            let n = Double(lines.count)
            print(String(format: "SWEEP %@ tones=%@ pace=%.0fms sentences=%d exact=%.3f chars=%.3f top3=%.3f top10=%.3f", name, tones ? "yes" : "no", pace, lines.count,
                         Double(right) / n, Double(rightChars) / Double(chars), Double(top3) / n, Double(top10) / n))
            if let out = ProcessInfo.processInfo.environment["SWEEP_OUT"] {
                try report.joined(separator: "\n").write(toFile: out + "/\(name)-\(tones ? "tones" : "plain")-\(Int(pace)).tsv", atomically: true, encoding: .utf8)
            }
        }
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
