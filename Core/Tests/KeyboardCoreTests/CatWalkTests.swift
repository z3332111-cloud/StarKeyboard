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

    func testComposingWalksAndCommitDoesNotJump() {
        var c = CatWalk()
        c.update(context: "", composing: 2)
        _ = finish(&c)
        XCTAssertEqual(c.steps, 2)
        c.update(context: "你好", composing: 0)
        XCTAssertFalse(c.isMoving, "送出時字數一樣，貓不用動")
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

    func testFishStaysAheadAndNeverLeavesTheLane() {
        var c = CatWalk()
        c.lap = 430
        XCTAssertEqual(c.position(catWidth: 40, ahead: 44), 44)
        for n in 1...80 {
            c.update(context: String(repeating: "魚", count: n), composing: 0)
            _ = finish(&c)
            let cat = c.position(catWidth: 40), fish = c.position(catWidth: 40, ahead: 44)
            XCTAssertTrue(fish >= -40 && fish <= 390)
            // 平常差 44；魚已經從左邊進來、貓還在右邊時，剛好差一圈
            XCTAssertTrue(abs(fish - cat - 44) < 0.001 || abs(fish - cat - 44 + 430) < 0.001)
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
