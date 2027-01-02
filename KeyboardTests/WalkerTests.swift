import UIKit
import XCTest

/// 圖還沒畫好之前，用程式做的色塊當假圖，只檢查走路、回頭、停下來和放得掉
@MainActor
final class WalkerTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func art(_ kind: WalkerKind = .cat, sits: Bool = true) throws -> WalkerArt {
        func sheet(_ n: Int, _ w: Int = 120, _ h: Int = 96) -> CGImage? {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: w * n, height: h), format: f).image { c in
                for i in 0..<n { UIColor(hue: CGFloat(i) / CGFloat(n), saturation: 1, brightness: 1, alpha: 1).setFill(); c.fill(CGRect(x: i * w + 10, y: 10, width: w - 20, height: h - 20)) }
            }.cgImage
        }
        let walk = try XCTUnwrap(WalkerArt.Strip(sheet(12)))
        let idle = try XCTUnwrap(WalkerArt.Strip(sheet(6)))
        let sit = try XCTUnwrap(WalkerArt.Strip(sheet(4)))
        XCTAssertEqual(sit.frames, 4)
        XCTAssertEqual(walk.frames, 12)
        XCTAssertEqual(idle.frames, 6)
        let item = try XCTUnwrap(WalkerArt.Strip(sheet(1, Int(kind.itemSize.width) * 3, Int(kind.itemSize.height) * 3), size: kind.itemSize))
        XCTAssertEqual(item.frames, 1)
        return WalkerArt(kind: kind, walk: walk, sit: sits ? sit : nil, idle: idle, item: item)
    }

    func testWalksForwardTurnsBackAndRests() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let v = WalkerView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
        window.addSubview(v)
        v.layoutIfNeeded()
        let a = try art()
        v.setArt(a)
        let cat = try XCTUnwrap(v.layer.sublayers?.last)
        v.update(context: "", composing: 0, animated: false)
        XCTAssertEqual(cat.position.x, 20, accuracy: 0.1, "沒打字時在最左邊")
        XCTAssertNotNil(cat.contents)
        let layers = try XCTUnwrap(v.layer.sublayers)
        XCTAssertEqual(layers.count, 3, "線、魚、貓；線和魚畫在貓後面")
        let line = layers[0], fish = layers[1]
        XCTAssertNotNil(fish.contents)
        let ahead = CGFloat(WalkerKind.cat.reach + CatWalk.lureGap) + 12 - 20
        XCTAssertEqual(fish.position.x - cat.position.x, ahead, accuracy: 0.1, "魚吊在貓面前")
        XCTAssertEqual(line.frame.minY, 0, accuracy: 0.1, "線從走道上緣垂下來")
        XCTAssertEqual(line.frame.maxY, fish.frame.minY + WalkerKind.cat.hook.y, accuracy: 0.1, "線接著魚")

        if UIAccessibility.isReduceMotionEnabled { throw XCTSkip("這台模擬器關掉了動態效果") }
        func shows(_ s: WalkerArt.Strip?) -> Bool { (cat.contents as AnyObject?) === s?.image }
        XCTAssertTrue(shows(a.idle), "打開時坐著")
        v.update(context: "", composing: 2, animated: true)
        pump(1)
        XCTAssertTrue(shows(a.walk), "注音還沒送出：原地踏步")
        XCTAssertTrue(v.isAnimating)
        XCTAssertEqual(cat.position.x, 20, accuracy: 0.1)
        v.update(context: "早安呀", composing: 0, animated: true)
        pump(1)
        XCTAssertEqual(cat.position.x, 20 + 3 * 14, accuracy: 0.1)
        XCTAssertEqual(cat.transform.m11, 1)
        v.update(context: "早", composing: 0, animated: true)
        pump(1.5)
        XCTAssertEqual(cat.position.x, 20 + 14, accuracy: 0.1)
        XCTAssertEqual(cat.transform.m11, -1, "刪字要回頭")
        XCTAssertEqual(fish.transform.m11, -1)
        XCTAssertEqual(fish.position.x, 12, accuracy: 0.1, "魚盪到左前方；太靠左就貼著邊")
        XCTAssertEqual(line.transform.m11, 1, accuracy: 0.001, "停了之後線是直的")

        pump(2)
        XCTAssertTrue(shows(a.idle), "停一下就坐著休息")
        // 沒有坐下的連續圖也不會出錯
        let plain = try art(sits: false)
        v.setArt(plain)
        v.update(context: "早", composing: 1, animated: true)
        pump(0.5)
        XCTAssertTrue(shows(plain.walk))
        v.update(context: "早", composing: 0, animated: true)
        pump(2.5)
        XCTAssertTrue(shows(plain.idle))

        v.update(context: "早", composing: 1, animated: true)
        v.setArt(nil)
        XCTAssertFalse(v.isAnimating, "踏步到一半收起鍵盤也要停")
        XCTAssertNil(cat.contents)
        XCTAssertNil(fish.superlayer)
        XCTAssertNil(line.superlayer)
    }

    /// 每隻的嘴巴、食物大小不一樣：食物都要剛好碰到嘴，換角色時舊的要拿掉
    func testEveryWalkerBitesAtItsOwnMouth() throws {
        let v = WalkerView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
        v.layoutIfNeeded()
        for kind in WalkerKind.allCases {
            v.setArt(try art(kind))
            v.update(context: "一二三", composing: 0, animated: false)
            let layers = try XCTUnwrap(v.layer.sublayers)
            XCTAssertEqual(layers.count, 3, "線、食物、角色")
            let food = layers[1].frame, body = layers[2].frame, a = kind.anchors
            XCTAssertEqual(layers[1].bounds.size, kind.itemSize)
            let gap = (food.minX + a.bite.x / 3) - (body.minX + a.mouth.x / 3)
            XCTAssertEqual(gap, CGFloat(CatWalk.lureGap), accuracy: 0.1, "差不到一步，走一步就碰到")
            XCTAssertEqual(food.minY + a.bite.y / 3, body.minY + a.mouth.y / 3, accuracy: 0.1, "和嘴巴一樣高")
        }
    }

    func testViewIsReleasedWhileWalking() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        weak var left: WalkerView?
        let a = try art()
        autoreleasepool {
            let v = WalkerView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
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
