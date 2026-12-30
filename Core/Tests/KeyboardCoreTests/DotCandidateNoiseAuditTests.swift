import XCTest
@testable import KeyboardCore

/// Diagnostic QA (not a blanket blacklist): actual production dictionary and engine, fresh local learning.
/// Candidate appearance is reported for human review; a legitimate phonetic match is not a failed test.
final class DotCandidateNoiseAuditTests: XCTestCase {
    struct Probe {
        let group: String
        let keys: String
        let target: String
        let context: String
        init(_ group: String, _ keys: String, _ target: String = "", _ context: String = "") {
            self.group = group; self.keys = keys; self.target = target; self.context = context
        }
    }

    func testCandidateNoiseAudit() throws {
        let url = try XCTUnwrap(TypingHabitTests.dictionaryURL(), "QA must use built production dictionary")
        let db = try XCTUnwrap(SQLiteDB(path: url.path))
        let model = UserPhraseModel(fileURL: nil)
        let engine = ZhuyinEngine(db: db, userModel: model)
        let prefixes = engine.syllablePrefixes()
        let full = engine.completeSyllables()

        var report: [String] = []
        func emit(_ line: String) { report.append(line) }
        let watch = ["國安局", "公安局", "國安會", "觀光局", "勞工局", "監察院", "中研院", "眾議院", "眾議員", "國台辦", "外交部", "國務院", "檢察院", "行政院",
                     "立法院", "警察局", "人民解放軍", "中共中央", "中央軍委", "統戰部", "中南海",
                     "韓國瑜", "賈靜雯"]
        var dictionary: [String: [(String, Double)]] = [:]
        for word in watch {
            db.run("SELECT reading, score FROM phrases WHERE phrase = ?1", [.text(word)]) { stmt in
                dictionary[word, default: []].append((SQLiteDB.text(stmt, 0), SQLiteDB.double(stmt, 1)))
            }
            let rows = dictionary[word, default: []].map { "\($0.0):\($0.1)" }.joined(separator: ",")
            emit("QA_DICT\t\(word)\t\(rows)")
        }

        var probes: [Probe] = [
            Probe("positive", "ㄍㄨㄛˊㄢㄐㄩˊ", "國安局"),
            Probe("positive", "ㄍㄨㄥㄢㄐㄩˊ", "公安局"),
            Probe("positive", "ㄍㄨㄛㄢㄐㄩ", "國安局"),
            Probe("positive", "ㄍㄨㄥㄢㄐㄩ", "公安局")
        ]
        let targeted = ["ㄍ","ㄍㄢ","ㄍㄢㄐ","ㄍㄐ","ㄍㄍ","ㄍㄍㄐ","ㄍㄢㄍ","ㄍㄢㄐㄩ","ㄍㄨㄛ","ㄍㄨㄥ",
                        "ㄍㄨㄛㄢ","ㄍㄨㄥㄢ","ㄍㄨㄛㄢㄐ","ㄍㄨㄥㄢㄐ","ㄍㄨㄛㄐ","ㄍㄨㄥㄐ",
                        "ㄍㄡㄢㄐ","ㄍㄨㄢㄐ","ㄎㄢㄐ","ㄍㄞㄐ","ㄍㄣㄐ","ㄍㄤㄐ","ㄍㄢㄑ",
                        "ㄍㄢㄒ","ㄍㄢㄧ","ㄍㄢㄩ","ㄍㄢㄉ","ㄍㄢㄏ","ㄍㄢㄌ","ㄍㄢㄕ",
                        "ㄍㄨㄛˊㄢ","ㄍㄨㄥㄢ","ㄏㄍㄩ","ㄐㄐㄧㄨ","ㄍㄊㄅ","ㄨㄐㄅ","ㄓㄧㄩ",
                        "ㄌㄈㄩ","ㄍㄨㄩ","ㄓㄊㄅ","ㄌㄍㄐ","ㄐㄔㄩ","ㄐㄔㄐ"]
        for keys in targeted { probes.append(Probe("partial", keys)) }
        for keys in ["ㄍ", "ㄍㄢ", "ㄍㄢㄐ", "ㄍㄨㄛ", "ㄍㄨㄥ"] {
            for context in ["我剛剛", "今天", "晚安"] { probes.append(Probe("context", keys, "", context)) }
        }

        probes += [
            Probe("normal","ㄨㄛㄐㄩㄝㄉㄜ","我覺得"),
            Probe("normal","ㄏㄣㄢㄐㄧㄥ","很安靜"),
            Probe("normal","ㄍㄤㄍㄤ","剛剛"),
            Probe("normal","ㄍㄨㄥㄩㄢ","公園"),
            Probe("normal","ㄍㄨㄛㄐㄧㄚ","國家"),
            Probe("normal","ㄍㄢㄐㄧㄥ","乾淨"),
            Probe("normal","ㄍㄢㄐ","感覺"),
            Probe("normal","ㄍㄢㄏ","乾旱"),
            Probe("normal","ㄍㄢㄉ","感到"),
            Probe("normal","ㄍㄞㄐ","改進"),
            Probe("normal","ㄍㄣㄐ","根據"),
            Probe("normal","ㄍㄨㄛㄖㄢ","果然"),
            Probe("normal","ㄨㄢㄢ","晚安"),
            Probe("normal","ㄗㄠㄢ","早安"),
            Probe("normal","ㄎㄜㄞ","可愛"),
            Probe("normal","ㄇㄠㄇㄧ","貓咪"),
            Probe("normal","ㄕㄢㄊㄨㄟ","閃退"),
            Probe("normal","ㄔㄚㄅㄨㄉ","差不多"),
            Probe("normal","ㄏㄏㄏㄏ","哈哈哈哈"),
            Probe("normal","ㄋㄏ","你好"),
            Probe("normal","ㄏㄎㄒ","好開心"),
            Probe("normal","ㄨㄍㄋㄐ",""),
            Probe("normal","ㄐㄧㄣㄊㄧㄢ","今天"),
            Probe("normal","ㄏㄠˇㄎㄢˋ","好看"),
            Probe("normal","ㄏㄞㄧㄡ","還有"),
            Probe("normal","ㄕㄨㄖㄨ","輸入"),
            Probe("normal","ㄎㄢㄕㄨ","看書"),
            Probe("normal","ㄍㄞㄐㄧㄣ","改進"),
            Probe("normal","ㄕㄣㄇㄜ","什麼")
        ]

        var seed: UInt64 = 0xD0720261230
        func random(_ max: Int) -> Int {
            seed = seed &* 2862933555777941757 &+ 3037000493
            return Int((seed >> 32) % UInt64(max))
        }
        let initials = Array("ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙ")
        for ch in initials { probes.append(Probe("random-initial", String(ch))) }
        for _ in 0..<100 {
            var chars: [Character] = []
            for _ in 0..<(2 + random(3)) { chars.append(initials[random(initials.count)]) }
            probes.append(Probe("random-initial", String(chars)))
        }
        let all = Array("ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙㄧㄨㄩㄚㄛㄜㄝㄞㄟㄠㄡㄢㄣㄤㄥㄦˊˇˋ˙")
        for _ in 0..<80 {
            var chars: [Character] = []
            for _ in 0..<(2 + random(7)) { chars.append(all[random(all.count)]) }
            probes.append(Probe("random-noise", String(chars)))
        }

        func phoneticFit(_ c: Candidate, _ word: String, _ readings: [String]) -> String {
            // If a longer match is a word completion, it must match the actually typed prefix.
            if c.text != word { return "inside-other-candidate" }
            let settled = ZhuyinEngine.settleSplits(Array(readings.prefix(c.span)))
            let plain = settled.map { $0.hasSuffix("~") ? String($0.dropLast()) : $0 }
            var variants = [plain]
            let expanded = settled.flatMap { ZhuyinEngine.splitAbbreviation($0) ?? [$0] }
            let cleaned = expanded.map { $0.hasSuffix("~") ? String($0.dropLast()) : $0 }
            if cleaned != plain { variants.append(cleaned) }
            if dictionary[word, default: []].isEmpty { return "no-dictionary-entry" }
            for (saved, _) in dictionary[word, default: []] {
                let fullParts = saved.split(separator: "-")
                for variant in variants where !variant.isEmpty && fullParts.count >= variant.count {
                    let input = variant.map { Substring($0) }
                    if ZhuyinEngine.matchPenalty(input, Array(fullParts.prefix(input.count))) != nil {
                        return fullParts.count == input.count ? "matched-reading" : "prefix-prediction"
                    }
                }
            }
            return "unmatched-or-fuzzy"
        }

        var total = 0
        var flagged = 0
        var flaggedTop10 = 0
        var unmatched = 0
        var prefixOnly = 0
        var groups: [String: Int] = [:]
        var normalTotal = 0
        var normalFirst = 0
        var normalTop10 = 0
        var positiveMisses = 0
        var used = Set<String>()
        for p in probes {
            guard used.insert("\(p.group)|\(p.keys)|\(p.context)").inserted else { continue }
            let session = ZhuyinSession()
            session.engine = engine
            session.composer.validPrefixes = prefixes
            session.composer.validSyllables = full
            for char in p.keys { _ = session.type(char) }
            let readings = session.composer.readings
            // Same candidate entry point used by KeyboardViewController.scheduleCandidateRefresh.
            let candidates = engine.candidates(for: readings, before: p.context)
            total += 1
            groups[p.group, default: 0] += 1
            if p.group == "normal" && !p.target.isEmpty {
                normalTotal += 1
                if candidates.first?.text == p.target { normalFirst += 1 }
                if candidates.prefix(10).contains(where: { $0.text == p.target }) { normalTop10 += 1 }
            }
            if p.group == "positive" && !candidates.prefix(30).contains(where: { $0.text == p.target }) {
                positiveMisses += 1
            }
            let top = candidates.prefix(10).map(\.text).joined(separator: "|")
            emit("QA_ALL\t\(p.group)\t\(p.keys)\t\(p.context)\t\(candidates.map(\.text).joined(separator: "|"))")
            emit("QA_CASE\t\(p.group)\t\(p.keys)\t\(p.context)\t\(readings.joined(separator: " "))\t\(p.target)\t\(top)\t\(candidates.count)")
            if p.group == "positive" { continue }
            // Scan the entire expandable candidate list, not only the row visible by default.
            for (rank, candidate) in candidates.enumerated() {
                for word in watch where candidate.text.contains(word) {
                    let fit = phoneticFit(candidate, word, readings)
                    flagged += 1
                    if rank < 10 { flaggedTop10 += 1 }
                    if fit == "unmatched-or-fuzzy" || fit == "no-dictionary-entry" { unmatched += 1 }
                    if fit == "prefix-prediction" { prefixOnly += 1 }
                    emit("QA_HIT\t\(p.group)\t\(p.keys)\t\(p.context)\t\(readings.joined(separator: " "))\t\(rank+1)\t\(candidate.text)\t\(word)\t\(fit)\t\(candidate.span)\t\(candidate.kind)")
                }
            }
        }
        // Separate contextual prediction (without typing) from phonetic candidate generation.
        for context in ["國","公安","國安","公","我剛剛","今天","晚安","很","跟","剛剛","這個"] {
            let result = engine.associations(after: context, limit: 30)
            emit("QA_ASSOC\t\(context)\t\(result.joined(separator:"|"))")
        }
        emit("QA_SUMMARY\ttotal=\(total)\tgroups=\(groups.sorted{$0.key < $1.key}.map{"\($0.key):\($0.value)"}.joined(separator:","))\twatchHits=\(flagged)\ttop10Hits=\(flaggedTop10)\tunmatchedOrFuzzy=\(unmatched)\tprefixPredictions=\(prefixOnly)\tnormalFirst=\(normalFirst)/\(normalTotal)\tnormalTop10=\(normalTop10)/\(normalTotal)\tpositiveMisses=\(positiveMisses)")
        let summary = try XCTUnwrap(report.last)
        print(summary)
        let output = try XCTUnwrap(ProcessInfo.processInfo.environment["QA_RESULT_PATH"], "QA result path must be configured")
        try (report.joined(separator: "\n") + "\n").write(toFile: output, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(total, 200, "QA corpus must not be silently skipped")
        XCTAssertEqual(model.summary().count, 0, "Fresh-model audit should not modify learning")
    }
}
