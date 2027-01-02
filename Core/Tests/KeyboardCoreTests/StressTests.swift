import XCTest
@testable import KeyboardCore

/// 極限測試：正式字典、大量快速按鍵、一直學新詞。量每次算候選字的時間和記憶體，看會不會越來越慢、越用越多。
/// STRESS_KEYS 可以加大按鍵數（預設 12000）。
final class StressTests: XCTestCase {
    func testManyKeysStayFastAndBounded() throws {
        guard let path = Self.dictionary(), let db = SQLiteDB(path: path) else { throw XCTSkip("沒有 zhuyin.sqlite") }
        let total = ProcessInfo.processInfo.environment["STRESS_KEYS"].flatMap(Int.init) ?? 12000
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: UserPhraseModel.backupURL(for: file)) }
        let engine = ZhuyinEngine(db: db, userModel: UserPhraseModel(fileURL: file, asynchronousWrites: true))
        let s = ZhuyinSession()
        s.engine = engine
        s.composer.validPrefixes = engine.syllablePrefixes()
        s.composer.validSyllables = engine.completeSyllables()
        var readings: [String] = []
        db.run("SELECT reading FROM phrases WHERE length(phrase) BETWEEN 2 AND 4 AND score > -5.5 ORDER BY phrase LIMIT 20000") { readings.append(SQLiteDB.text($0, 0)) }
        var seed: UInt64 = 20270102
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }

        var text = "", times: [Double] = [], keys = 0, sent = 0, longest = 0, mark = 0
        var memory: [Double] = []
        func refresh() {
            let t = ProcessInfo.processInfo.systemUptime
            s.refresh(context: String(text.suffix(40)))
            times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
        }
        let began = ProcessInfo.processInfo.systemUptime
        while keys < total {
            let tones = next(2) == 0
            for c in readings[next(readings.count)] where c != "-" && (tones || !"ˊˇˋ˙".contains(c)) {
                text += s.type(c); keys += 1; refresh()
            }
            longest = max(longest, s.composer.readings.count)
            switch next(12) {
            case 0: for _ in 0..<next(12) { if !s.backspace(), !text.isEmpty { text.removeLast() }; keys += 1; refresh() }
            case 1...3: if !s.candidates.isEmpty { text += s.pick(next(min(8, s.candidates.count)), learn: true); keys += 1; sent += 1; refresh() }
            case 4, 5: text += s.enter(); keys += 1; sent += 1; refresh()
            case 6: if case .commit(let t) = s.space() { text += t; sent += 1 }; keys += 1; refresh()
            case 7: for _ in 0..<next(6) { _ = s.moveCursor(-1); keys += 1 }; refresh()
            default: break   // 不送出，一直接著打，組字區越來越長
            }
            if text.count > 4000 { text = String(text.suffix(200)) }
            if keys / (total / 10) > mark { mark = keys / (total / 10); memory.append(Self.residentMB()) }
        }
        text += s.commitAll()
        XCTAssertFalse(PhoneticText.containsPhonetic(text))
        let seconds = ProcessInfo.processInfo.systemUptime - began
        let sorted = times.sorted()
        func p(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
        let tenth = times.count / 10
        let early = times.prefix(tenth).sorted()[tenth / 2], late = times.suffix(tenth).sorted()[tenth / 2]
        print(String(format: "STRESS keys=%d sent=%d longest=%d seconds=%.1f p50=%.2fms p95=%.2fms p99=%.2fms max=%.1fms first_tenth_p50=%.2f last_tenth_p50=%.2f",
                     keys, sent, longest, seconds, p(0.5), p(0.95), p(0.99), sorted.last ?? 0, early, late))
        print("STRESS memory " + memory.map { String(format: "%.0f", $0) }.joined(separator: " "))
        XCTAssertLessThan(late, early * 4 + 2, "用越久越慢")
        if memory.count >= 8, memory[1] > 0 { XCTAssertLessThan(memory.last! - memory[2], 40, "記憶體一直漲") }
    }

    private static func residentMB() -> Double {
        #if os(Linux)
        guard let s = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8), let pages = Double(s.split(separator: " ")[1]) else { return 0 }
        return pages * 4096 / 1_048_576
        #else
        return 0
        #endif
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
