import XCTest
@testable import KeyboardCore

/// 鍵盤不見時分得出是哪一種：程式出錯、記憶體快滿、卡住、正常收掉、畫面被換掉、不知道
final class ScreenLogTests: XCTestCase {
    private var d: UserDefaults!
    private var suite = ""

    override func setUp() { suite = "screenlog-\(UUID().uuidString)"; d = UserDefaults(suiteName: suite) }
    override func tearDown() { d.removePersistentDomain(forName: suite) }

    func testNormalUseSaysNothing() {
        let a = ScreenLog(defaults: d, run: "A")
        XCTAssertNil(a.appear(1)); XCTAssertNil(a.settle(1)); a.disappear(1)
        XCTAssertNil(a.appear(1)); a.disappear(1)
        XCTAssertNil(ScreenLog(defaults: d, run: "B").appear(1))
    }

    /// 新畫面比舊畫面先到：只是晚一點說收起，不能說當掉
    func testNewScreenBeforeOldOneSaysGoodbye() {
        let a = ScreenLog(defaults: d, run: "A")
        XCTAssertNil(a.appear(1))
        XCTAssertNil(a.appear(2))
        a.disappear(1)
        XCTAssertNil(a.settle(2))
        XCTAssertEqual(a.showing, [2])
    }

    /// 反過來：舊畫面晚收起，不能把新畫面的記號清掉，不然之後真的出事就漏掉
    func testLateGoodbyeKeepsTheNewScreensMark() {
        let a = ScreenLog(defaults: d, run: "A")
        _ = a.appear(1); _ = a.appear(2)
        a.disappear(1); a.disappear(1)
        XCTAssertEqual(ScreenLog(defaults: d, run: "B").appear(1), .unknown, "畫面 2 還開著程式就沒了")
    }

    /// 12:33 那次：程式還在、舊畫面一直沒說收起，新畫面就載入了
    func testScreenReplacedWhileTheProgramLives() {
        let a = ScreenLog(defaults: d, run: "A")
        _ = a.appear(1)
        XCTAssertNil(a.appear(2))
        XCTAssertEqual(a.settle(2), .replaced)
        XCTAssertNil(a.settle(2), "只說一次")
        XCTAssertTrue(a.events.contains { $0.contains("沒說收起就換成畫面2") })
        a.disappear(2)
        XCTAssertNil(ScreenLog(defaults: d, run: "B").appear(1), "被換掉的那個不能一直算成還開著")
    }

    func testReleasedScreenIsNotCountedAsShowing() {
        let a = ScreenLog(defaults: d, run: "A")
        _ = a.appear(1); a.released(1)
        XCTAssertNil(ScreenLog(defaults: d, run: "B").appear(1))
    }

    func testReasons() {
        func ending(_ use: (ScreenLog) -> Void, hadError: Bool = false) -> ScreenLog.Ending? {
            d.removePersistentDomain(forName: suite)
            let a = ScreenLog(defaults: d, run: "A")
            _ = a.appear(1)
            use(a)
            return ScreenLog(defaults: d, run: "B").appear(1, hadError: hadError)
        }
        XCTAssertEqual(ending({ _ in }), .unknown)
        XCTAssertEqual(ending({ $0.remaining(104) }), .unknown, "還有很多記憶體，不能說是記憶體不夠")
        XCTAssertEqual(ending({ $0.remaining(60); $0.remaining(18) }), .lowMemory)
        XCTAssertEqual(ending({ $0.stuck("更新選字列") }), .stuck("更新選字列"))
        XCTAssertEqual(ending({ $0.stuck("更新選字列"); $0.stuck(nil) }), .unknown, "後來又動了")
        XCTAssertEqual(ending({ $0.host(inBackground: true) }), .background)
        XCTAssertEqual(ending({ $0.host(inBackground: true); $0.host(inBackground: false) }), .unknown)
        XCTAssertEqual(ending({ _ in }, hadError: true), .error)
        XCTAssertNil(ending({ $0.willExit("重新開始") }), "自己結束的不算")
        for e in [ScreenLog.Ending.unknown, .background, .replaced, .lowMemory] { XCTAssertFalse(e.text.contains("當掉"), e.text) }
    }

    func testEventsStayBounded() {
        let a = ScreenLog(defaults: d, run: "A")
        for i in 0..<300 { a.note("\(i)") }
        XCTAssertEqual(a.events.count, ScreenLog.maxEvents)
        XCTAssertTrue(a.events.last!.hasSuffix(" 299"))
    }

    func testMainWatch() {
        var waiting: [() -> Void] = [], stuck: [String] = [], back: [Double] = []
        let w = MainWatch(limit: 1, post: { waiting.append($0) })
        w.onStuck = { stuck.append($0) }; w.onBack = { back.append($0) }
        w.tick(now: 10)
        w.tick(now: 10.5); XCTAssertEqual(stuck.count, 0)
        WaitTrace.part("更新選字列") { WaitTrace.part("量字寬") { w.tick(now: 11.1) } }
        XCTAssertEqual(stuck, ["更新選字列 → 量字寬"])
        w.tick(now: 11.6); XCTAssertEqual(stuck.count, 1, "同一次只記一次")
        w.answered(asked: 10, now: 13)
        XCTAssertEqual(back, [3]); XCTAssertEqual(w.takeLongest(), 3); XCTAssertEqual(w.takeLongest(), 0)
        // 整個程式被系統暫停：不是主執行緒卡住
        w.tick(now: 14); w.tick(now: 60); w.tick(now: 60.5)
        XCTAssertEqual(stuck.count, 1)
        // 真的用計時器跑一次
        let real = MainWatch(limit: 0.2, post: { _ in })
        let saw = expectation(description: "卡住")
        real.onStuck = { _ in saw.fulfill() }
        real.start()
        wait(for: [saw], timeout: 5)
        real.stop()
    }

    /// 三個畫面連續快速切換：舊畫面的檢查晚到，不能把後來的、還在用的畫面刪掉
    func testThreeScreensSwitchedQuickly() {
        let a = ScreenLog(defaults: d, run: "A")
        _ = a.appear(1); _ = a.appear(2); _ = a.appear(3)
        XCTAssertNil(a.settle(1)); XCTAssertNil(a.settle(2), "不是最新的畫面，不能下判斷")
        XCTAssertEqual(a.showing, [1, 2, 3])
        XCTAssertNil(a.settle(3, visible: { _ in true }), "還看得到的不算被換掉")
        _ = a.appear(1)
        a.disappear(2); a.disappear(3)
        XCTAssertNil(a.settle(1))
        XCTAssertEqual(a.showing, [1])
    }

    /// 卡住的時候被收起來：不能留著「正在卡住」，下次會當成死因
    func testStuckIsClearedWhenHiddenOrPaused() {
        var back = 0
        let w = MainWatch(limit: 1, post: { _ in })
        w.onBack = { _ in back += 1 }
        w.tick(now: 10); w.tick(now: 10.5); w.tick(now: 11.2)
        w.stop(); XCTAssertEqual(back, 1)
        w.tick(now: 20); w.tick(now: 20.5); w.tick(now: 21.2)
        w.tick(now: 60); XCTAssertEqual(back, 2, "整個程式被暫停")
    }
}
