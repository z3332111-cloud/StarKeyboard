import UIKit
import XCTest

/// 圖還沒畫好之前，用程式做的色塊當假圖，只檢查走路、回頭、停下來和放得掉
@MainActor
final class WalkingCatTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func art() throws -> WalkingCatArt {
        func sheet(_ n: Int, _ w: Int = 120, _ h: Int = 96) -> CGImage? {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: w * n, height: h), format: f).image { c in
                for i in 0..<n { UIColor(hue: CGFloat(i) / CGFloat(n), saturation: 1, brightness: 1, alpha: 1).setFill(); c.fill(CGRect(x: i * w + 10, y: 10, width: w - 20, height: h - 20)) }
            }.cgImage
        }
        let walk = try XCTUnwrap(WalkingCatArt.Strip(sheet(8)))
        let idle = try XCTUnwrap(WalkingCatArt.Strip(sheet(4)))
        XCTAssertEqual(walk.frames, 8)
        XCTAssertEqual(idle.frames, 4)
        let fish = try XCTUnwrap(WalkingCatArt.Strip(sheet(4, 72, 60), size: WalkingCatArt.fishSize))
        XCTAssertEqual(fish.frames, 4)
        return WalkingCatArt(walk: walk, idle: idle, fish: fish)
    }

    func testWalksForwardTurnsBackAndRests() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let v = WalkingCatView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
        window.addSubview(v)
        v.layoutIfNeeded()
        v.setArt(try art())
        let cat = try XCTUnwrap(v.layer.sublayers?.first)
        v.update(context: "", composing: 0, animated: false)
        XCTAssertEqual(cat.position.x, 20, accuracy: 0.1, "沒打字時站在最左邊")
        XCTAssertNotNil(cat.contents)
        let fish = try XCTUnwrap(v.layer.sublayers?.last)
        XCTAssertNotNil(fish.contents)
        XCTAssertEqual(fish.position.x - cat.position.x, 36, accuracy: 0.1, "魚在貓鼻子前面")

        if UIAccessibility.isReduceMotionEnabled { throw XCTSkip("這台模擬器關掉了動態效果") }
        v.update(context: "早安", composing: 1, animated: true)
        pump(1.5)
        XCTAssertEqual(cat.position.x, 20 + 3 * 14, accuracy: 0.1)
        XCTAssertEqual(cat.transform.m11, 1)
        v.update(context: "早", composing: 0, animated: true)
        pump(1.5)
        XCTAssertEqual(cat.position.x, 20 + 14, accuracy: 0.1)
        XCTAssertEqual(cat.transform.m11, -1, "刪字要回頭")
        XCTAssertEqual(fish.transform.m11, -1, "魚也轉過來")
        XCTAssertEqual(fish.position.x - cat.position.x, 36, accuracy: 0.1)

        v.setArt(nil)
        XCTAssertFalse(v.isAnimating, "收起鍵盤就停")
        XCTAssertNil(cat.contents)
        XCTAssertNil(fish.contents)
    }

    func testViewIsReleasedWhileWalking() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        weak var left: WalkingCatView?
        let a = try art()
        autoreleasepool {
            let v = WalkingCatView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
            window.addSubview(v)
            v.setArt(a)
            v.update(context: "走路走到一半", composing: 0, animated: true)
            left = v
            v.removeFromSuperview()
        }
        pump(0.3)
        XCTAssertNil(left)
    }
}
