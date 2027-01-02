import XCTest
@testable import KeyboardCore

final class StageLogTests: XCTestCase {
    private var url: URL!
    override func setUp() { url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    /// 突然被關掉：沒有機會收尾，下次打開還是看得到最後一筆
    func testTheLastStepSurvivesASuddenEnd() {
        let old = StageLog(url: url)
        for i in 1...5 { old.add("第 \(i) 步") }
        let next = StageLog(url: url)   // 舊的沒有關、沒有存檔的動作
        XCTAssertEqual(next.last(2), ["第 4 步", "第 5 步"])
        next.add("新的\n程式")
        XCTAssertEqual(next.last(2), ["第 5 步", "新的 程式"])
        withExtendedLifetime(old) {}
    }

    func testOldStepsAreTrimmedAtALineStart() {
        let first = StageLog(url: url, keep: 200)
        for i in 1000..<1100 { first.add("步驟\(i)") }
        let next = StageLog(url: url, keep: 200)
        let left = next.last(999)
        XCTAssertEqual(left.last, "步驟1099")
        XCTAssertLessThan(left.count, 25)
        XCTAssertTrue(left.allSatisfy { $0.hasPrefix("步驟1") }, "\(left)")
    }

    func testManyThreadsDoNotMixLines() {
        let log = StageLog(url: url, keep: 1_000_000)
        DispatchQueue.concurrentPerform(iterations: 200) { log.add("行\($0)完") }
        XCTAssertEqual(Set(log.last(999)).count, 200)
        XCTAssertTrue(log.last(999).allSatisfy { $0.hasPrefix("行") && $0.hasSuffix("完") })
    }
}
