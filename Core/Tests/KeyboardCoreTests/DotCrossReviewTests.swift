import XCTest
@testable import KeyboardCore

/// Same data-driven common words and explicit edge cases on both revisions.
final class DotCrossReviewTests: XCTestCase {
    private func session(_ e: ZhuyinEngine, _ keys: String) -> ZhuyinSession {
        let s = ZhuyinSession()
        s.engine = e
        s.composer.validPrefixes = e.syllablePrefixes()
        s.composer.validSyllables = e.completeSyllables()
        for ch in keys { _ = s.type(ch) }
        s.refresh(context: "")
        return s
    }
    private func reading(_ db: SQLiteDB, _ word: String) -> [String]? {
        var result: [String]?
        db.run("SELECT reading FROM phrases WHERE phrase = ?1 ORDER BY score DESC LIMIT 1", [.text(word)]) {
            result = SQLiteDB.text($0, 0).split(separator: "-").map(String.init)
        }
        return result
    }
    private func rank(_ list: [Candidate], _ word: String) -> Int {
        (list.firstIndex(where: { $0.text == word }).map { $0 + 1 }) ?? 0
    }

    func testCrossReview() throws {
        let url = try XCTUnwrap(TypingHabitTests.dictionaryURL())
        let db = try XCTUnwrap(SQLiteDB(path: url.path))
        let index = PhraseIndex.load(from: db)
        let e = ZhuyinEngine(index: index, userModel: UserPhraseModel(fileURL: nil))
        var out: [String] = []
        func emit(_ fields: [String]) { out.append(fields.joined(separator: "\t")) }
        let everyday = ["上山","下山","爬山","山路","山上","山下","山洞","火山","山坡","山谷","山水","山茶花","湖邊","湖畔","海邊","馬路","走路","道路","路上","路邊","路口","路過","迷路","街上","街道","逛街","街角","夜市","市場","社區","超市","飯店","咖啡店","飲料店","便利商店","麥當勞","珍珠奶茶","新郎官","法官","感官","器官","五官","官網","長官","主管","校長","董事長","執行長","班長","委員","班級委員","家長委員","新加坡","馬來西亞","加拿大","日本","韓國","美國","台灣","老規矩","感恩節","情人節","聖誕節","好開心","我知道","隨便你","什麼事","自己來","不用了","是這樣","真的嗎","你好可愛","好想睡","好好笑","回家了","吃晚餐","好漂亮","我不知道","我想回家","國際","交通","警察","政府","醫院","戲院","理髮院","洗衣店","文具店","麵包店","山海經"]
        let special = ["國安局","公安局","立法院","外交部","警察局","國務院","觀光局","勞工局","眾議員","參議員","中南海","古埃及","台北市","新竹縣","湖口鄉","淡水河","中央山脈","台灣海峽","高雄港","台北車站","馬六甲海峽","國防部長","教育部長","秘書長","國安局長","新北市長","黃海岱","韓國瑜","賈靜雯"]
        var known = 0
        for (group, words) in [("daily",everyday),("special",special)] {
            for word in words {
                guard let rd = reading(db,word), !rd.isEmpty else {
                    emit(["QA_EXTRA","missing-dict",group,word]); continue
                }
                known += 1
                let full = rd.joined()
                let initials = rd.map { String($0.prefix(1)) }.joined()
                let mixed = rd.enumerated().map { $0.offset % 2 == 0 ? String($0.element.prefix(1)) : $0.element }.joined()
                for (variant, keys) in [("full",full),("initials",initials),("mixed",mixed)] {
                    let list = session(e,keys).candidates
                    emit(["QA_EXTRA","word",group,word,variant,keys,String(rank(list,word)),list.prefix(5).map(\.text).joined(separator:"|")])
                }
            }
        }

        let mixedCases = [("ㄕㄇ","什麼"),("ㄓㄉ","知道"),("ㄗㄐ","自己"),("ㄙㄧ","所以"),("ㄊㄞㄅㄟㄕ","台北市"),("ㄓㄉㄇ","知道嗎"),("ㄏㄏㄏㄏ","哈哈哈哈"),("ㄕㄨ","書"),("ㄕㄨㄛ","說"),("ㄨㄛㄓㄉ","我知道"),("ㄨㄛㄏㄎㄒ","我好開心"),("ㄋㄏㄎㄞ","你好可愛"),("ㄋㄎㄞ","你可愛"),("ㄨㄛㄑㄇㄉㄌ","我去麥當勞"),("ㄨㄛㄑㄊㄅㄕ","我去台北市"),("ㄨㄛㄑㄅㄎㄗ",""),("ㄑㄅㄎㄗ",""),("ㄉㄏㄏㄙ",""),("ㄗㄈㄆㄋ","")]
        for (keys,want) in mixedCases {
            let list = session(e,keys).candidates
            emit(["QA_EXTRA","sentence",keys,want,String(rank(list,want)),list.prefix(5).map(\.text).joined(separator:"|")])
        }

        // One actual full-phonetic choice, then query abbreviations and reload a fresh model from disk.
        for word in ["立法院","國安局","公安局","台北市","新竹縣","淡水河","老規矩","黃海岱","韓國瑜","馬來西亞"] {
            guard let rd = reading(db,word), !rd.isEmpty else { continue }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:dir) }
            let file = dir.appendingPathComponent("learned.json")
            let model = UserPhraseModel(fileURL: file)
            let typed = ZhuyinEngine(index:index,userModel:model)
            let full = rd.joined()
            let abbr = rd.map { String($0.prefix(1)) }.joined()
            let before = rank(session(typed,abbr).candidates,word)
            let chooser = session(typed,full)
            let chosenIndex = chooser.candidates.firstIndex(where: {$0.text == word})
            var committed = ""
            if let i = chosenIndex { committed = chooser.pick(i,learn:true) }
            model.flushPendingWrites()
            let after = rank(session(typed,abbr).candidates,word)
            let reloaded = ZhuyinEngine(index:index,userModel:UserPhraseModel(fileURL:file))
            let persisted = rank(session(reloaded,abbr).candidates,word)
            emit(["QA_EXTRA","learn-zhuyin",word,full,abbr,String(before),String(chosenIndex.map{$0 + 1} ?? 0),committed,String(after),String(persisted)])
        }
        // Pinyin's UI learns directly via the engine. Reproduce that core call and reopen its separate file.
        let pyTable = PinyinEngine.loadTable(from: db)
        for (word,full,abbreviation) in [("國安局","guo'an'ju","g'a'j"),("公安局","gong'an'ju","g'a'j"),("立法院","li'fa'yuan","l'f'y"),("台北市","tai'bei'shi","t'b'sh"),("老規矩","lao'gui'ju","l'g'j")] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:dir) }
            let file = dir.appendingPathComponent("learned-pinyin.json")
            let model = UserPhraseModel(fileURL:file)
            let eng = ZhuyinEngine(index:index,userModel:model,column:"plain")
            let py = PinyinEngine(engine:eng,table:pyTable)
            let before = rank(py.candidates(for:abbreviation),word)
            let fullRank = rank(py.candidates(for:full),word)
            if fullRank > 0 {
                eng.learn(readings:py.readings(for:py.segment(full)),text:word,chosen:true)
                model.flushPendingWrites()
            }
            let after = rank(py.candidates(for:abbreviation),word)
            let reloaded = PinyinEngine(engine:ZhuyinEngine(index:index,userModel:UserPhraseModel(fileURL:file),column:"plain"),table:pyTable)
            emit(["QA_EXTRA","learn-pinyin",word,full,abbreviation,String(before),String(fullRank),String(after),String(rank(reloaded.candidates(for:abbreviation),word))])
        }

        // Engine-only timing on synthetic, fixed typing patterns (not physical iPhone UI latency).
        let perfKeys = ["ㄍㄢㄐ","ㄏㄎㄒ","ㄋㄏ","ㄏㄏㄏㄏ","ㄨㄛㄓㄉ","ㄨㄛㄏㄎㄒ","ㄨㄛㄑㄇㄉㄌ","ㄑㄅㄎㄗ","ㄉㄏㄏㄙ","ㄓㄜㄕㄨㄛㄉㄜ","ㄎㄜㄞ","ㄇㄠㄇㄧ","ㄕㄨㄛ","ㄕㄇ","ㄓㄉ","ㄗㄐ","ㄍㄞㄐ","ㄏㄣㄢㄐㄧㄥ","ㄊㄅㄕ","ㄌㄈㄩ","ㄐㄧㄣㄊㄧㄢㄕㄨㄎㄜㄋㄞㄏㄜ"]
        let prefixes=e.syllablePrefixes(), syllables=e.completeSyllables()
        let inputs=perfKeys.map { keys -> [String] in
            var c=ZhuyinComposer()
            c.validPrefixes=prefixes
            c.validSyllables=syllables
            for ch in keys { c.input(ch) }
            return c.readings
        }
        let pe=ZhuyinEngine(index:index,userModel:UserPhraseModel(fileURL:nil))
        func measure(_ inputs:[[String]], cold:Bool, repeats:Int) -> [Double] {
            var times:[Double]=[]
            for _ in 0..<repeats {
                for reading in inputs {
                    if cold { pe.trimCaches() }
                    let start=DispatchTime.now().uptimeNanoseconds
                    _=pe.candidates(for:reading, before:"今天")
                    let end=DispatchTime.now().uptimeNanoseconds
                    times.append(Double(end-start)/1_000_000)
                }
            }
            return times.sorted()
        }
        func report(_ label:String,_ times:[Double]) {
            func p(_ q:Double)->String { String(format:"%.3f",times[Int(Double(times.count-1)*q)]) }
            emit(["QA_EXTRA","performance",label,"n=\(times.count)","p50_ms=\(p(0.5))","p95_ms=\(p(0.95))","p99_ms=\(p(0.99))","max_ms=\(p(1.0))"])
        }
        report("cold",measure(inputs,cold:true,repeats:3))
        _=measure(inputs,cold:false,repeats:1)
        report("warm",measure(inputs,cold:false,repeats:12))
        XCTAssertGreaterThan(known,75)
        emit(["QA_EXTRA","summary","known=\(known)","rows=\(out.count)"])
        let output = try XCTUnwrap(ProcessInfo.processInfo.environment["QA_EXTRA_PATH"])
        try (out.joined(separator:"\n") + "\n").write(toFile:output,atomically:true,encoding:.utf8)
        print(out.last ?? "")
    }
}
