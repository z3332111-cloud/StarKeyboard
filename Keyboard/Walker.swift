import UIKit

/// 選字列上面散步的角色。一次只用一組，也只讀選中的那組圖
enum WalkerKind: String, CaseIterable {
    case cat, hamster, rabbit

    var title: String {
        switch self {
        case .cat: return "小貓撿小魚"
        case .hamster: return "倉鼠撿葵花子"
        case .rabbit: return "兔子撿胡蘿蔔"
        }
    }

    /// 食物吊在線上、碰到嘴就不見；不是的話平躺在地上，走到就撿起來
    var hangs: Bool { true }

    /// 圖上的位置（像素，從左上角算），換圖時要一起對。角色面向右、食物在牠右邊時的樣子；反過來時程式會鏡射
    struct Anchors {
        /// 角色的嘴巴（120×96 的格子）
        let mouth: CGPoint
        /// 食物先碰到嘴巴的那一點、線綁著的那一點
        let bite, hook: CGPoint
    }
    var anchors: Anchors {
        switch self {
        case .cat: return Anchors(mouth: CGPoint(x: 101, y: 59), bite: CGPoint(x: 3, y: 40), hook: CGPoint(x: 32, y: 27))
        case .rabbit: return Anchors(mouth: CGPoint(x: 98, y: 53), bite: CGPoint(x: 4, y: 40), hook: CGPoint(x: 36, y: 25))
        // 倉鼠之後改成跑滾輪，不吊東西；先放大概的位置
        case .hamster: return Anchors(mouth: CGPoint(x: 101, y: 59), bite: CGPoint(x: 3, y: 27), hook: CGPoint(x: 27, y: 3))
        }
    }
    /// 角色站著時，食物的左邊離角色圖的左邊多遠就是碰到嘴（點）
    var reach: Double { Double(anchors.mouth.x - anchors.bite.x) / 3 }
    /// 食物吊在走道上緣往下多遠：和嘴巴一樣高
    var itemTop: CGFloat { (anchors.mouth.y - anchors.bite.y) / 3 }
    var hook: CGPoint { CGPoint(x: anchors.hook.x / 3, y: anchors.hook.y / 3) }

    /// 同時看得到幾個
    var visibleItems: Int { hangs ? 1 : 3 }
    /// 食物一格多大（點；圖是 3 倍）
    var itemSize: CGSize { self == .cat ? CGSize(width: 24, height: 18) : CGSize(width: 18, height: 18) }

    /// 圖還沒放進來的角色，設定裡不會出現
    var isReady: Bool { WalkerArt.path(rawValue + "-walk") != nil }
    static let ready: [WalkerKind] = allCases.filter { $0.isReady }
}

/// 一組角色的圖：每個檔案是一張橫排的連續動作，全部面向右邊，張數自動算
/// 檔名：cat-walk（走路、原地踏步）、cat-sit（從站到坐，倒著播是站起來）、cat-idle（坐著休息）、cat-item（hamster、rabbit 也一樣）。
/// 除了 walk，少了哪個檔都不會出錯
final class WalkerArt {
    /// 角色一格（120×96，3 倍圖）
    static let size = CGSize(width: 40, height: 32)

    struct Strip {
        let image: CGImage
        let frames: Int

        init?(_ image: CGImage?, size: CGSize = WalkerArt.size) {
            guard let image = image, image.height > 0 else { return nil }
            let cell = CGFloat(image.height) * size.width / size.height
            let n = Int((CGFloat(image.width) / cell).rounded())
            guard n > 0 else { return nil }
            self.image = image
            frames = n
        }

        func rect(_ i: Int) -> CGRect {
            CGRect(x: CGFloat(i % frames) / CGFloat(frames), y: 0, width: 1 / CGFloat(frames), height: 1)
        }
    }

    let kind: WalkerKind
    let walk: Strip
    let sit: Strip?
    let idle: Strip?
    /// 地上的小魚、葵花子、胡蘿蔔；沒有圖就只有角色自己走
    let item: Strip?

    init(kind: WalkerKind, walk: Strip, sit: Strip? = nil, idle: Strip?, item: Strip? = nil) {
        self.kind = kind
        self.walk = walk
        self.sit = sit
        self.idle = idle
        self.item = item
    }

    static func path(_ name: String) -> String? { Bundle.main.path(forResource: name, ofType: "png") }

    static func load(_ kind: WalkerKind) -> WalkerArt? {
        // 不用 UIImage(named:)：那個會一直留在系統快取裡
        func strip(_ part: String, _ size: CGSize) -> Strip? {
            path(kind.rawValue + "-" + part).flatMap { Strip(UIImage(contentsOfFile: $0)?.cgImage, size: size) }
        }
        return strip("walk", size).map { WalkerArt(kind: kind, walk: $0, sit: strip("sit", size), idle: strip("idle", size), item: strip("item", kind.itemSize)) }
    }
}

/// 選字列上面的走道。走路、踏步、坐下時才一格一格重畫；坐著只偶爾動一下，再久就完全不動
final class WalkerView: UIView {
    private(set) var walk = CatWalk()
    private let body = CALayer()
    private var items: [CALayer] = []
    private var line: CALayer?
    private var art: WalkerArt?
    private var link: CADisplayLink?
    private var idleTimer: Timer?
    private var idleTick = 0
    private var lastTime: CFTimeInterval = 0

    private static let idleInterval = 0.125
    /// 休息時大部分時間不動：每一輪先停這麼久，再播一次動作（眨眼、啃葵花子）
    private static let holdTicks = 14

    /// display link 會抓住目標，用這個中間人才不會讓鍵盤放不掉
    private final class Proxy {
        weak var view: WalkerView?
        @objc func tick(_ l: CADisplayLink) {
            if let v = view { v.tick(l) } else { l.invalidate() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        body.contentsGravity = .resizeAspect
        body.bounds = CGRect(origin: .zero, size: WalkerArt.size)
        layer.addSublayer(body)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        link?.invalidate()
        idleTimer?.invalidate()
    }

    var kind: WalkerKind? { art?.kind }
    var isAnimating: Bool { link != nil || idleTimer != nil }

    func setArt(_ a: WalkerArt?) {
        art = a
        stop()
        walk.canSit = a?.sit != nil || a?.idle != nil
        walk.sitsGradually = a?.sit != nil
        walk.hangs = a?.kind.hangs == true && a?.item != nil
        if let k = a?.kind { walk.mouth = k.reach; walk.lureWidth = Double(k.itemSize.width) }
        walk.jump()
        body.contents = nil
        for l in items { l.removeFromSuperlayer() }
        items = []
        line?.removeFromSuperlayer()
        line = nil
        if walk.hangs {
            let l = Self.makeLine()
            layer.insertSublayer(l, at: 0)
            line = l
        }
        if let a = a, let strip = a.item {
            items = (0..<a.kind.visibleItems).map { _ in
                let l = CALayer()
                l.contentsGravity = .resizeAspect
                l.bounds = CGRect(origin: .zero, size: a.kind.itemSize)
                l.contents = strip.image
                // 東西在角色後面，走過去時像是被身體蓋住、撿走
                layer.insertSublayer(l, below: body)
                return l
            }
        }
        draw()
    }

    func stop() {
        link?.invalidate()
        link = nil
        idleTimer?.invalidate()
        idleTimer = nil
    }

    /// animated = false：剛打開鍵盤，直接坐在現在的位置
    func update(context: String, composing: Int, animated: Bool) {
        guard art != nil else { return }
        walk.update(context: context, composing: composing)
        // 關掉動態效果的人：不走路、不踏步，只換位置
        if !animated || UIAccessibility.isReduceMotionEnabled || window == nil { walk.jump() }
        if walk.isLively { startWalking() } else if link == nil { rest() }
        draw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        walk.lap = Double(bounds.width + WalkerArt.size.width)
        draw()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { walk.jump(); stop() }
    }

    private func startWalking() {
        idleTimer?.invalidate()
        idleTimer = nil
        guard link == nil else { return }
        let p = Proxy()
        p.view = self
        let l = CADisplayLink(target: p, selector: #selector(Proxy.tick(_:)))
        l.preferredFramesPerSecond = 60
        lastTime = 0
        l.add(to: .main, forMode: .common)
        link = l
    }

    fileprivate func tick(_ l: CADisplayLink) {
        let dt = lastTime == 0 ? 1.0 / 60 : min(0.1, l.timestamp - lastTime)
        lastTime = l.timestamp
        let lively = walk.advance(dt)
        l.preferredFramesPerSecond = walk.isMoving || walk.isSwinging ? 60 : 30   // 原地的動作不用那麼密，把時間留給打字
        if !lively {
            link?.invalidate()
            link = nil
            rest()
        }
        draw()
    }

    private func rest() {
        idleTick = 0
        guard idleTimer == nil, walk.canSit, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleInterval, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if self.walk.sit < 1 {   // 還站著：時間到了就坐下
                if self.walk.advance(Self.idleInterval) { self.startWalking() }
                self.draw()
                return
            }
            self.idleTick += 1
            // 半分鐘沒打字就不動了，省電
            if Double(self.idleTick) * Self.idleInterval > 30 { self.idleTick = 0; self.idleTimer?.invalidate(); self.idleTimer = nil }
            self.draw()
        }
    }

    private func draw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let art = art else { return }
        drawItems(art)
        let strip: WalkerArt.Strip
        let i: Int
        if walk.sit >= 1, let idle = art.idle {
            strip = idle
            i = max(0, idleTick % (Self.holdTicks + idle.frames) - Self.holdTicks)
        } else if walk.sit > 0, let sit = art.sit {
            strip = sit
            i = walk.sitFrame(of: sit.frames)
        } else {
            strip = art.walk
            i = walk.frame(of: art.walk.frames)
        }
        if (body.contents as AnyObject?) !== strip.image { body.contents = strip.image }
        body.contentsRect = strip.rect(i)
        let w = WalkerArt.size.width
        body.position = CGPoint(x: CGFloat(walk.position(catWidth: Double(w))) + w / 2, y: bounds.height - WalkerArt.size.height / 2)
        body.transform = walk.facesLeft ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
    }

    /// 深色的細線鑲白邊：淺色、深色、照片背景上都看得到
    private static func makeLine() -> CALayer {
        let l = CALayer(), core = CALayer()
        l.anchorPoint = CGPoint(x: 0.5, y: 0)
        l.bounds = CGRect(x: 0, y: 0, width: 5.0 / 3, height: 1)
        l.backgroundColor = UIColor(white: 1, alpha: 0.9).cgColor
        core.backgroundColor = UIColor(white: 0.25, alpha: 1).cgColor
        core.frame = CGRect(x: 1.0 / 3, y: 0, width: 1, height: WalkerArt.size.height * 2)
        l.addSublayer(core)
        l.masksToBounds = true
        return l
    }

    private func drawLure(_ fish: CALayer, _ kind: WalkerKind) {
        let lure = walk.lure, size = kind.itemSize, tied = kind.hook
        let hidden = CGFloat(1 - walk.drop) * (kind.itemTop + size.height)   // 新的從上緣外面垂下來
        let y = bounds.height - WalkerArt.size.height + kind.itemTop - hidden
        let hook = CGPoint(x: lure.mirrored ? size.width - tied.x : tied.x, y: tied.y)
        fish.transform = lure.mirrored ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        fish.position = CGPoint(x: CGFloat(lure.x) + size.width / 2, y: y + size.height / 2)
        guard let line = line else { return }
        let end = CGPoint(x: CGFloat(lure.x) + hook.x, y: y + hook.y), top = CGPoint(x: CGFloat(lure.top) + hook.x, y: 0)
        line.isHidden = end.y <= 0
        guard !line.isHidden else { return }
        line.bounds.size.height = hypot(end.x - top.x, end.y)
        line.position = top
        line.transform = CATransform3DMakeRotation(-atan2(end.x - top.x, end.y), 0, 0, 1)
    }

    private func drawItems(_ art: WalkerArt) {
        guard let strip = art.item, !items.isEmpty else { return }
        let size = art.kind.itemSize
        if walk.hangs { return drawLure(items[0], art.kind) }
        for item in walk.items(items.count) {
            let l = items[item.index % items.count]
            let x = walk.position(catWidth: Double(WalkerArt.size.width), ahead: item.offset)
            l.contentsRect = strip.rect(item.index)
            l.position = CGPoint(x: CGFloat(x) + size.width / 2, y: bounds.height - size.height / 2)
        }
    }
}
