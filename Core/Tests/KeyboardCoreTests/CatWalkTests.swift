import XCTest
@testable import KeyboardCore

final class CatWalkTests: XCTestCase {
    private func finish(_ c: inout CatWalk) -> Double {
        var t = 0.0
        while c.isMoving && t < 10 { c.advance(1.0 / 60); t += 1.0 / 60 }
        return t
    }

    func testStepsForwardAndBack() {
        var c = CatWalk()
        XCTAssertEqual(c.position(catWidth: 40), 0)
        for s in ["早", "早安", "早安呀"] {
            c.update(context: s, composing: 0)
            XCTAssertFalse(c.facesLeft)
            _ = finish(&c)
        }
        XCTAssertEqual(c.x, 3 * CatWalk.stride)
        c.update(context: "早安", composing: 0)
        XCTAssertTrue(c.facesLeft, "刪字要回頭")
        _ = finish(&c)
        XCTAssertEqual(c.x, 2 * CatWalk.stride)
        XCTAssertTrue(c.facesLeft)
        c.update(context: "早安啊", composing: 0)
        XCTAssertFalse(c.facesLeft, "又打字就轉回來")
    }

    func testSendingGoesHomeAndFacesForward() {
        var c = CatWalk()
        c.update(context: String(repeating: "字", count: 200), composing: 0)
        XCTAssertLessThan(finish(&c), 3, "貼一大段也不用走很久")
        c.update(context: "", composing: 0)
        XCTAssertLessThan(finish(&c), 3)
        XCTAssertEqual(c.position(catWidth: 40), 0)
        XCTAssertFalse(c.facesLeft)
    }

    private func run(_ c: inout CatWalk, _ seconds: Double) { for _ in 0..<Int((seconds * 60).rounded()) { c.advance(1.0 / 60) } }

    func testMarchesInPlaceWhileComposingThenWalksWhenSent() {
        var c = CatWalk()
        var frames = Set<Int>()
        for n in 1...2 {
            c.update(context: "", composing: n)
            for _ in 0..<60 { c.advance(1.0 / 60); frames.insert(c.frame(of: 12)); XCTAssertEqual(c.x, 0, "還沒送出，位置不動") }
        }
        XCTAssertEqual(frames.count, 12, "整輪踏步都有播到")
        XCTAssertEqual(c.items(1)[0].index, 0, "小魚還在地上")
        c.update(context: "你好", composing: 0)
        XCTAssertEqual(c.steps, 2, "送出兩個字走兩步")
        _ = finish(&c)
        XCTAssertEqual(c.x, 2 * CatWalk.stride)
        XCTAssertEqual(c.items(1)[0].index, 2)
        run(&c, 0.5)
        XCTAssertTrue([0, 6].contains(c.frame(of: 12)), "腳要踩在地上才停")
        // 只刪注音不後退
        c.update(context: "你好", composing: 1)
        run(&c, 0.3)
        c.update(context: "你好", composing: 0)
        run(&c, 0.3)
        XCTAssertEqual(c.x, 2 * CatWalk.stride)
        XCTAssertFalse(c.facesLeft)
    }

    func testSitsAfterAPauseAndStandsUpBeforeMoving() {
        var c = CatWalk()
        XCTAssertEqual(c.sit, 1, "一開始坐著")
        XCTAssertFalse(c.isLively)
        c.update(context: "早", composing: 0)
        XCTAssertTrue(c.isLively)
        c.advance(1.0 / 60)
        XCTAssertEqual(c.x, 0, "先站起來再走")
        XCTAssertLessThan(c.sit, 1)
        _ = finish(&c)
        XCTAssertEqual(c.sit, 0)
        run(&c, CatWalk.sitDelay - 0.1)
        XCTAssertEqual(c.sit, 0, "剛停下來先站著")
        XCTAssertFalse(c.isLively, "站著等的時候不用一直重畫")
        var frames: [Int] = []
        for _ in 0..<60 { c.advance(1.0 / 60); if c.sit > 0, c.sit < 1 { frames.append(c.sitFrame(of: 4)) } }
        XCTAssertEqual(c.sit, 1)
        XCTAssertEqual(Set(frames), [0, 1, 2, 3])
        XCTAssertEqual(frames, frames.sorted())
        XCTAssertFalse(c.isLively)
        // 沒有坐下的連續圖：直接切換
        c.sitsGradually = false
        c.update(context: "早", composing: 1)
        c.advance(1.0 / 60)
        XCTAssertEqual(c.sit, 0)
        // 注音打到一半放著：最後也會坐下
        run(&c, CatWalk.marchLimit + CatWalk.sitDelay + 1)
        XCTAssertEqual(c.sit, 1)
        XCTAssertFalse(c.isLively)
        // 沒有坐著的圖：站著
        c.canSit = false
        c.jump()
        run(&c, 5)
        XCTAssertEqual(c.sit, 0)
        XCTAssertFalse(c.isLively)
    }

    func testTurnsForwardWhenTypingAgainAfterDeleting() {
        var c = CatWalk()
        c.update(context: "早安", composing: 0)
        _ = finish(&c)
        c.update(context: "早", composing: 0)
        _ = finish(&c)
        XCTAssertTrue(c.facesLeft)
        c.update(context: "早", composing: 1)
        run(&c, 0.3)
        XCTAssertFalse(c.facesLeft)
        XCTAssertEqual(c.x, CatWalk.stride)
    }

    func testPicksOneItemPerCharacterAndPutsItBack() {
        var c = CatWalk()
        XCTAssertEqual(c.items(3).map { $0.index }, [0, 1, 2])
        XCTAssertEqual(c.items(1)[0].offset, CatWalk.itemAhead)
        for n in 1...5 {
            c.update(context: String(repeating: "撿", count: n), composing: 0)
            _ = finish(&c)
            XCTAssertEqual(c.items(1)[0].index, n, "一個字撿一個")
            XCTAssertEqual(c.items(1)[0].offset, CatWalk.itemAhead, accuracy: 0.001, "站定後，下一個永遠在一樣的地方")
        }
        c.update(context: "撿撿撿", composing: 0)
        _ = finish(&c)
        XCTAssertEqual(c.items(1)[0].index, 3, "刪掉就放回去")
    }

    func testMoreFramesPlayTheSameStride() {
        var c = CatWalk()
        c.update(context: "一", composing: 0)
        _ = finish(&c)
        XCTAssertEqual(c.frame(of: 8), 4)
        XCTAssertEqual(c.frame(of: 12), 6)
    }

    func testFoodNeverLeavesTheLane() {
        var c = CatWalk()
        c.lap = 430
        for n in 1...80 {
            c.update(context: String(repeating: "魚", count: n), composing: 0)
            _ = finish(&c)
            for item in c.items(3) {
                let p = c.position(catWidth: 40, ahead: item.offset)
                XCTAssertTrue(p >= -40 && p <= 390)
            }
        }
    }

    func testLongTextWithTheBeginningCutOff() {
        let text = Array("今天天氣很好我們一起去公園散步然後吃冰淇淋再回家看電影聽音樂寫日記早點睡覺明天還要上班呢")
        XCTAssertEqual(CatWalk.count(500, from: String(text[0..<30]), to: String(text[1..<31])), 501)
        XCTAssertEqual(CatWalk.count(501, from: String(text[1..<31]), to: String(text[0..<30])), 500)
        XCTAssertEqual(CatWalk.count(500, from: String(text[0..<30]), to: "完全不同的地方"), 7)
    }

    func testWalksOffTheRightAndComesBackFromTheLeft() {
        var c = CatWalk()
        c.lap = 430
        var seen: [Double] = []
        for n in 1...60 {
            c.update(context: String(repeating: "走", count: n), composing: 0)
            _ = finish(&c)
            seen.append(c.position(catWidth: 40))
        }
        XCTAssertTrue(seen.allSatisfy { $0 >= -40 && $0 <= 390 })
        XCTAssertGreaterThan(zip(seen, seen.dropFirst()).filter { $1 < $0 }.count, 0)
        XCTAssertTrue((0..<8).contains(c.frame(of: 8)))
        XCTAssertEqual(c.frame(of: 0), 0)
    }
}
