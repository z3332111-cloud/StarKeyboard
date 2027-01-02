import XCTest
@testable import KeyboardCore

/// 一句一句照真的按鍵順序打日常聊天句，有打聲調和不打聲調各一次。
/// SWEEP_OUT 給了資料夾就把每一步選字列前幾名寫出來，方便用眼睛看有沒有怪詞。
final class ChatSweepTests: XCTestCase {
    func testSweepWithTones() throws { try sweep("chat_sweep", tones: true) }
    func testSweepWithoutTones() throws { try sweep("chat_sweep", tones: false) }
    /// 驗證用：調整時只看這份的總分、不看錯了哪些，才知道是真的變好還是只背了答案
    func testCheckWithTones() throws { try sweep("chat_check", tones: true) }
    func testCheckWithoutTones() throws { try sweep("chat_check", tones: false) }

    private func sweep(_ name: String, tones: Bool) throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).txt")
        let sentences = try String(contentsOf: folder, encoding: .utf8).split(separator: "\n").map(String.init)
        var readings: [String: (String, Double)] = [:]
        db.run("SELECT reading, phrase, score FROM phrases") { stmt in
            let r = SQLiteDB.text(stmt, 0), p = SQLiteDB.text(stmt, 1), s = SQLiteDB.double(stmt, 2)
            guard r.split(separator: "-").count == p.count else { return }
            if let old = readings[p], old.1 >= s { return }
            readings[p] = (r, s)
        }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: nil))
        let prefixes = engine.syllablePrefixes(), syllables = engine.completeSyllables()
        do {
            var right = 0, chars = 0, rightChars = 0, used = 0
            var report: [String] = []
            for sentence in sentences {
                guard let parts = Self.readings(sentence, readings) else { report.append("SKIP\t\(sentence)"); continue }
                used += 1
                let s = ZhuyinSession()
                s.engine = engine
                s.composer.validPrefixes = prefixes
                s.composer.validSyllables = syllables
                var steps: [String] = []
                for r in parts {
                    for c in r where tones || !"ˊˇˋ˙".contains(c) { _ = s.type(c) }
                    if tones, !r.contains(where: { "ˊˇˋ˙".contains($0) }) {
                        _ = s.space()
                        // 真人按空白到下一個鍵至少隔這麼久；完全沒有間隔會被當成不小心碰到空白
                        if r.count == 1 { Thread.sleep(forTimeInterval: ZhuyinComposer.accidentalSpaceWindowAlone + 0.02) }
                    }
                    s.refresh(context: "")
                    steps.append(s.candidates.prefix(8).map { $0.text }.joined(separator: " "))
                }
                let got = s.commitAll()
                // 學習不能影響下一句
                engine.resetLearning()
                if got == sentence { right += 1 }
                chars += sentence.count
                rightChars += zip(got, sentence).filter { $0 == $1 }.count
                report.append("\(got == sentence ? "OK" : "BAD")\t\(sentence)\t\(got)\t\(steps.joined(separator: " | "))")
            }
            print(String(format: "SWEEP %@ tones=%@ sentences=%d exact=%.3f chars=%.3f", name, tones ? "yes" : "no", used, Double(right) / Double(used), Double(rightChars) / Double(chars)))
            if name == "chat_sweep", let out = ProcessInfo.processInfo.environment["SWEEP_OUT"] {
                try report.joined(separator: "\n").write(toFile: out + "/\(name)-\(tones ? "tones" : "plain").tsv", atomically: true, encoding: .utf8)
            }
            XCTAssertGreaterThan(used, sentences.count * 9 / 10)
        }
    }

    private static func readings(_ sentence: String, _ table: [String: (String, Double)]) -> [String]? {
        let chars = Array(sentence)
        var i = 0
        var out: [String] = []
        while i < chars.count {
            guard let n = stride(from: min(6, chars.count - i), through: 1, by: -1).first(where: { table[String(chars[i..<(i + $0)])] != nil }) else { return nil }
            out += table[String(chars[i..<(i + n)])]!.0.split(separator: "-").map(String.init)
            i += n
        }
        return out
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
