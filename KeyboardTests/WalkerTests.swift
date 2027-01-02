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
        return WalkerArt(walker: Walker(kind: kind, color: nil), walk: walk, sit: sits ? sit : nil, idle: idle, item: kind.hangs ? item : nil,
                         wheel: kind.onWheel ? sheet(1, 96) : nil, stand: kind.onWheel ? sheet(1, 96) : nil)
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
        for kind in WalkerKind.allCases where kind.hangs {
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

    /// 倉鼠和別隻一樣，打一個字往前一步、刪字往回走，滾輪跟著一起走；停了輪子也停，腳架不轉
    func testHamsterRunsInTheWheel() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let v = WalkerView(frame: CGRect(x: 0, y: 0, width: 390, height: 32))
        window.addSubview(v)
        v.layoutIfNeeded()
        v.setArt(try art(.hamster))
        v.update(context: "", composing: 0, animated: false)
        let layers = try XCTUnwrap(v.layer.sublayers)
        XCTAssertEqual(layers.count, 3, "腳架、倉鼠、輪子")
        let stand = layers[0], hamster = layers[1], wheel = layers[2]
        XCTAssertEqual(wheel.position.x, 20, accuracy: 0.1, "從最左邊出發")
        XCTAssertEqual(wheel.position, stand.position)
        XCTAssertEqual(hamster.position.x, wheel.position.x, accuracy: 0.1, "倉鼠在輪子正中間")
        if UIAccessibility.isReduceMotionEnabled { throw XCTSkip("這台模擬器關掉了動態效果") }
        v.update(context: "早安呀大家", composing: 0, animated: true)
        pump(0.3)
        XCTAssertGreaterThan(v.wheelAngle, 0, "往右跑，輪子往右滾")
        XCTAssertEqual(hamster.position.x, wheel.position.x, accuracy: 0.1, "一起走")
        XCTAssertEqual(stand.position.x, wheel.position.x, accuracy: 0.1)
        XCTAssertTrue(CATransform3DIsIdentity(stand.transform), "腳架不轉")
        pump(3)
        XCTAssertEqual(hamster.transform.m11, 1)
        XCTAssertEqual(wheel.position.x, 20 + 5 * CGFloat(CatWalk.stride), accuracy: 0.5, "五個字走五步")
        let stopped = v.wheelAngle
        pump(0.5)
        XCTAssertEqual(v.wheelAngle, stopped, "停了就不再轉")
        v.update(context: "早安呀大", composing: 0, animated: true)
        pump(0.25)
        XCTAssertEqual(hamster.transform.m11, -1, "刪字反著跑")
        pump(2)
        XCTAssertEqual(wheel.position.x, 20 + 4 * CGFloat(CatWalk.stride), accuracy: 0.5, "刪一個字往回一步")
        v.setArt(nil)
        XCTAssertNil(wheel.superlayer); XCTAssertNil(stand.superlayer)
        XCTAssertFalse(v.isAnimating)
    }

    /// 真的圖：每隻、每色都讀得到、格數對；別的花色不會跟著載入
    func testRealArtForEveryColour() throws {
        WalkerArt.folderForTest = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Keyboard/Resources/Walker")
        defer { WalkerArt.folderForTest = nil }
        for kind in WalkerKind.allCases {
            XCTAssertTrue(kind.isReady, kind.rawValue)
            for color in kind.colors.isEmpty ? [""] : kind.colors.map({ $0.id }) {
                let a = try XCTUnwrap(WalkerArt.load(Walker(kind: kind, color: color)), "\(kind) \(color)")
                XCTAssertEqual([a.walk.frames, a.sit?.frames, a.idle?.frames], [12, 4, 6])
                XCTAssertEqual(a.item == nil, !kind.hangs)
                XCTAssertEqual(a.item?.frames ?? 1, 1)
                XCTAssertEqual(a.wheel == nil, !kind.onWheel); XCTAssertEqual(a.stand == nil, !kind.onWheel)
            }
        }
        XCTAssertEqual(Walker(kind: .rabbit, color: "壞掉的").name, "rabbit-A")
        XCTAssertEqual(Walker(kind: .cat, color: "B").name, "cat")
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

/// 整個鍵盤一起跑：開著和關著小動物，打字的結果要一模一樣
@MainActor
final class WalkerTypingTests: XCTestCase {
    private func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func all<T>(_ type: T.Type, in v: UIView) -> [T] { ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) } }
    private func press(_ vc: KeyboardViewController, _ a: KeyAction) { all(KeyboardGridView.self, in: vc.view).first?.onKey?(KeySpec(face: .text(""), action: a)) }
    private func bar(_ vc: KeyboardViewController) throws -> TopBarView { try XCTUnwrap(all(TopBarView.self, in: vc.view).first) }
    private func lane(_ vc: KeyboardViewController) throws -> WalkerView { try XCTUnwrap(all(WalkerView.self, in: vc.view).first) }
    private var window: UIWindow!
    private var old: (on: Bool, kind: String) = (false, "")
    private let settings = KeyboardSettings.shared

    override func setUpWithError() throws {
        let roots = [Bundle.main.bundleURL, Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("StarKeyboard.app"), Bundle(for: Self.self).bundleURL.deletingLastPathComponent()]
        KeyboardViewController.testResources = try XCTUnwrap(roots.flatMap { [$0.appendingPathComponent("PlugIns/StarKeyboardExtension.appex"), $0.appendingPathComponent("StarKeyboardExtension.appex")] }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("zhuyin.sqlite").path) }, "要用正式字典")
        KeyboardViewController.forgetSharedEnginesForTest()
        KeyboardViewController.forgetParked()
        KeyboardViewController.allowsRestart = false
        WalkerArt.folderForTest = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Keyboard/Resources/Walker")
        old = (settings.walkerOn, settings.walkerKind.rawValue)
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
    }
    override func tearDown() {
        window?.isHidden = true; window = nil
        settings.walkerOn = old.on
        WalkerArt.folderForTest = nil
        CrashTrail.remainingForTest = nil
        KeyboardViewController.testResources = nil
        KeyboardViewController.forgetSharedEnginesForTest()
        KeyboardViewController.forgetParked()
        KeyboardViewController.allowsRestart = true
    }

    private func open(_ on: Bool) throws -> HostedKeyboard {
        settings.walkerOn = on
        settings.walkerKind = .cat
        let vc = HostedKeyboard()
        vc.loadViewIfNeeded()
        vc.view.frame = CGRect(x: 0, y: 480, width: 390, height: 340)
        vc.beginAppearanceTransition(true, animated: false)
        window.addSubview(vc.view)
        vc.endAppearanceTransition()
        for _ in 0..<400 where !vc.dictionaryReady { pump(0.05) }
        XCTAssertTrue(vc.dictionaryReady)
        if on { let l = try lane(vc); for _ in 0..<100 where l.walker == nil { pump(0.05) }; XCTAssertEqual(l.walker?.name, "cat", "圖要真的讀進來") }
        vc.view.layoutIfNeeded()
        return vc
    }
    private func close(_ vc: KeyboardViewController) {
        vc.beginAppearanceTransition(false, animated: false)
        vc.view.removeFromSuperview()
        vc.endAppearanceTransition()
    }

    func testTypingIsTheSameWithOrWithoutTheAnimal() throws {
        func run(_ on: Bool) throws -> (seen: [String], ms: [Double], memory: Double) {
            let vc = try open(on)
            defer { close(vc) }
            vc.forgetLearnedForTest()
            let top = try bar(vc)
            var seen: [String] = [], ms: [Double] = [], seed: UInt64 = 7
            func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
            let words = ["ㄋㄧˇ", "ㄏㄠˇ", "ㄨㄛˇ", "ㄇㄣ˙", "ㄕˋ", "ㄗㄞˋ", "ㄧㄠˋ", "ㄑㄩˋ", "ㄐㄧㄚ"]
            func key(_ a: KeyAction) { let t = CACurrentMediaTime(); press(vc, a); ms.append((CACurrentMediaTime() - t) * 1000) }
            for n in 0..<160 {
                switch next(8) {
                case 0: key(.backspace)
                case 1: key(.space)
                case 2: if !vc.typedReadings.isEmpty, !vc.shownCandidates.isEmpty { top.pressCandidate(next(min(5, vc.shownCandidates.count))) }
                default: for c in words[next(words.count)] { key(.zhuyin(c)) }
                }
                vc.waitForLookups(); pump(0.03); vc.waitForLookups(); pump(0.02)
                vc.view.layoutIfNeeded()
                let chips = all(UIButton.self, in: top).filter { !$0.isHidden }.compactMap { b in b.title(for: .normal).map { "\($0)@\(b.convert(b.bounds, to: top).integral)" } }
                seen.append("\(n) \(vc.host.text)|\(vc.typedReadings)|\(chips)|\(top.bounds.size)")
            }
            seen.append(vc.learnedForTest)
            if on { XCTAssertNotNil(try lane(vc).walker, "跑完還在，真的有在動"); XCTAssertEqual(top.frame.minY, 32, "走道在選字列上面，不重疊") }
            else { XCTAssertNil(try lane(vc).walker); XCTAssertEqual(top.frame.minY, 0) }
            return (seen, ms.sorted(), CrashTrail.footprintMB())
        }
        _ = try run(false)   // 第一次一定比較慢，不算
        // 雲端的機器忽快忽慢（同樣都關著，兩次也會差十幾毫秒）：關、開輪流各三次，各拿最順的一次比
        var offs: [Double] = [], ons: [Double] = []
        let p = { (v: [Double]) in v[v.count * 95 / 100] }
        for round in 1...3 {
            let off = try run(false), on = try run(true)
            XCTAssertEqual(off.seen.count, on.seen.count)
            for (a, b) in zip(off.seen, on.seen) { XCTAssertEqual(a, b); if a != b { break } }
            offs.append(p(off.ms)); ons.append(p(on.ms))
            print(String(format: "REAL 小動物 第 %d 輪 關 p50=%.1f p95=%.1f ms %.1f MB｜開 p50=%.1f p95=%.1f ms %.1f MB", round, off.ms[off.ms.count / 2], p(off.ms), off.memory, on.ms[on.ms.count / 2], p(on.ms), on.memory))
        }
        XCTAssertLessThanOrEqual(ons.min()! - offs.min()!, 5)
    }

    /// 記憶體一輪比一輪高，是測試自己留著（每一步暫時的東西要到整個測試結束才清），還是鍵盤放不掉？動物有沒有關係？
    /// 每一輪打 160 下，記開前、打完、收起並清完三個數字，同時數還活著的鍵盤畫面、底板和動物。診斷時自己一個程序跑
    func testMemoryGrowthIsNotTheKeyboard() throws {
        final class Weak { weak var v: WalkerView?; init(_ v: WalkerView?) { self.v = v } }
        var lanes: [Weak] = []
        let words = ["ㄋㄧˇ", "ㄏㄠˇ", "ㄨㄛˇ", "ㄗㄞˋ", "ㄧㄠˋ"]
        func maybeClean(_ clean: Bool, _ work: () throws -> Void) throws { if clean { try autoreleasepool { try work() } } else { try work() } }
        func round(_ on: Bool, _ clean: Bool) throws -> [Int] {
            var out = [Int(CrashTrail.footprintMB())]
            try maybeClean(clean) {
                let vc = try open(on)
                lanes.append(Weak(try lane(vc)))
                for n in 0..<160 {
                    try maybeClean(clean) {
                        for c in words[n % words.count] { press(vc, .zhuyin(c)) }
                        if n % 4 == 3 { press(vc, .space) }
                        vc.waitForLookups(); pump(0.03)
                        vc.view.layoutIfNeeded()
                        _ = all(UIButton.self, in: try bar(vc)).compactMap { $0.title(for: .normal) }
                    }
                }
                out.append(Int(CrashTrail.footprintMB()))
                close(vc)
            }
            pump(0.5)
            CrashTrail.giveBackFreed()
            return out + [Int(CrashTrail.footprintMB())]
        }
        _ = try round(false, true); _ = try round(true, true)   // 第一次要載字典和圖，不算
        lanes = []
        let (views, boards) = (KeyboardViewController.alive, KeyboardViewController.aliveBoards)
        var ends: [String: [Int]] = [:]
        for (name, order, clean) in [("關關關", [false, false, false], true), ("開關開關", [true, false, true, false], true), ("關開關開", [false, true, false, true], true), ("關關關、不清", [false, false, false], false)] {
            var rows: [[Int]] = []
            for on in order { rows.append(try round(on, clean)) }
            ends[name] = rows.map { $0[2] }
            print("REAL 記憶體一輪一輪 \(name) 開前／打完／收起清完=\(rows) 多留的畫面=\(KeyboardViewController.alive - views) 底板=\(KeyboardViewController.aliveBoards - boards) 動物=\(lanes.filter { $0.v != nil }.count) " + CrashTrail.breakdown())
        }
        for name in ["關關關", "開關開關", "關開關開"] {
            let e = ends[name]!
            XCTAssertLessThan(e.last! - e.first!, 12, "\(name)：每一步都清還是一直升，就是鍵盤放不掉")
        }
    }

    func testLaneHidesWhenTooNarrow() throws {
        let vc = try open(true)
        defer { close(vc) }
        let l = try lane(vc), top = try bar(vc), barHeight = top.frame.height
        XCTAssertEqual(l.frame.height, 32)
        vc.view.frame.size.width = 200
        vc.view.setNeedsLayout(); vc.view.layoutIfNeeded()
        XCTAssertEqual(l.frame.height, 0)
        XCTAssertEqual(top.frame.minY, 0)
        XCTAssertEqual(top.frame.height, barHeight, "選字列高度不變")
    }

    func testLaneLetsTouchesThroughAndGoesAwayWhenMemoryIsLow() throws {
        let vc = try open(true)
        defer { close(vc) }
        let l = try lane(vc), height = l.frame.height
        XCTAssertEqual(height, 32)
        XCTAssertFalse(l.isUserInteractionEnabled)
        XCTAssertNil(l.hitTest(CGPoint(x: 100, y: 16), with: nil))
        for c in "ㄋㄧˇ" { press(vc, .zhuyin(c)) }
        vc.waitForLookups(); pump(0.2)
        XCTAssertTrue(l.isAnimating || UIAccessibility.isReduceMotionEnabled)
        // 使用中只剩 30MB：圖放掉、計時停掉；走道留著，打到一半鍵盤不能突然變矮，字也不能少
        CrashTrail.remainingForTest = 30
        for c in "ㄏㄠˇ" { press(vc, .zhuyin(c)); pump(0.3) }
        vc.checkMemoryNow()
        XCTAssertNil(l.walker); XCTAssertFalse(l.isAnimating)
        vc.view.layoutIfNeeded()
        XCTAssertEqual(l.frame.height, height)
        XCTAssertEqual(vc.typedReadings.count, 2)
    }
}
