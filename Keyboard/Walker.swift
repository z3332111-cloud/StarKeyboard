import UIKit

/// 選字列上面散步的角色。一次只用一組，也只讀選中的那組圖
enum WalkerKind: String, CaseIterable {
    case cat, hamster, rabbit

    var title: String {
        switch self {
        case .cat: return "小貓追魚"
        case .hamster: return "倉鼠撿葵花子"
        case .rabbit: return "兔子撿胡蘿蔔"
        }
    }

    /// 魚會逃，永遠追不到；葵花子和胡蘿蔔放在地上，走到就撿起來
    var chases: Bool { self == .cat }
    /// 地上同時看得到幾個
    var visibleItems: Int { self == .hamster ? 3 : 1 }
    /// 前面那個東西一格多大（點；圖是 3 倍）
    var itemSize: CGSize { chases ? CGSize(width: 24, height: 18) : CGSize(width: 18, height: 18) }

    /// 圖還沒放進來的角色，設定裡不會出現
    var isReady: Bool { WalkerArt.path(rawValue + "-walk") != nil }
    static let ready: [WalkerKind] = allCases.filter { $0.isReady }
}

/// 一組角色的圖：每個檔案是一張橫排的連續動作，全部面向右邊，張數自動算
/// 檔名：cat-walk、cat-idle、cat-item（hamster、rabbit 也一樣）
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
    let idle: Strip?
    /// 前面的魚、葵花子、胡蘿蔔；沒有圖就只有角色自己走
    let item: Strip?

    init(kind: WalkerKind, walk: Strip, idle: Strip?, item: Strip? = nil) {
        self.kind = kind
        self.walk = walk
        self.idle = idle
        self.item = item
    }

    static func path(_ name: String) -> String? { Bundle.main.path(forResource: name, ofType: "png") }

    static func load(_ kind: WalkerKind) -> WalkerArt? {
        // 不用 UIImage(named:)：那個會一直留在系統快取裡
        func strip(_ part: String, _ size: CGSize) -> Strip? {
            path(kind.rawValue + "-" + part).flatMap { Strip(UIImage(contentsOfFile: $0)?.cgImage, size: size) }
        }
        return strip("walk", size).map { WalkerArt(kind: kind, walk: $0, idle: strip("idle", size), item: strip("item", kind.itemSize)) }
    }
}

/// 選字列上面的走道。只有在走路時才每一格重畫；停下來只偶爾動一下，再久就完全不動
final class WalkerView: UIView {
    private(set) var walk = CatWalk()
    private let body = CALayer()
    private var items: [CALayer] = []
    /// 魚的左邊在貓左邊前面多遠：貓鼻子前面一點點，永遠差一步
    private static let fishAhead = 44.0
    private var art: WalkerArt?
    private var link: CADisplayLink?
    private var idleTimer: Timer?
    private var idleTick = 0
    private var lastTime: CFTimeInterval = 0

    private static let idleInterval = 0.125
    /// 停下來先站一下再換成休息的樣子，打字中間的空檔才不會一直坐下又站起來
    private static let standTicks = 4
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
        if a == nil { stop() }
        body.contents = nil
        for l in items { l.removeFromSuperlayer() }
        items = []
        if let a = a, let strip = a.item {
            items = (0..<(a.kind.chases ? 1 : a.kind.visibleItems)).map { _ in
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

    /// animated = false：剛打開鍵盤，直接站在現在的位置
    func update(context: String, composing: Int, animated: Bool) {
        guard art != nil else { return }
        walk.update(context: context, composing: composing)
        if !animated || UIAccessibility.isReduceMotionEnabled || window == nil { walk.jump() }
        if walk.isMoving { startWalking() } else if link == nil { rest() }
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
        if !walk.advance(dt) {
            link?.invalidate()
            link = nil
            rest()
        }
        draw()
    }

    private func rest() {
        idleTick = 0
        guard idleTimer == nil, let art = art, art.idle != nil || (art.kind.chases && art.item != nil),
              window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleInterval, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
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
        if !walk.isMoving, let idle = art.idle, idleTimer == nil || idleTick >= Self.standTicks {
            strip = idle
            i = max(0, idleTick % (Self.holdTicks + idle.frames) - Self.holdTicks)
        } else {
            strip = art.walk
            i = walk.frame(of: art.walk.frames)
        }
        if (body.contents as AnyObject?) !== strip.image { body.contents = strip.image }
        body.contentsRect = strip.rect(i)
        let w = WalkerArt.size.width
        body.position = CGPoint(x: CGFloat(walk.position(catWidth: Double(w))) + w / 2, y: bounds.height - WalkerArt.size.height / 2)
        body.transform = turned
    }

    private var turned: CATransform3D { walk.facesLeft ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity }

    private func drawItems(_ art: WalkerArt) {
        guard let strip = art.item, !items.isEmpty else { return }
        let size = art.kind.itemSize
        func x(_ ahead: Double) -> CGFloat {
            CGFloat(walk.position(catWidth: Double(WalkerArt.size.width), ahead: ahead)) + size.width / 2
        }
        if art.kind.chases {
            // 打字時魚在前面逃；刪字時貓回頭，魚也轉過來跟在後面逗牠
            let bob = sin(walk.walked / 9 + Double(idleTick) * 0.2) * 2   // 上下輕輕漂
            items[0].contentsRect = strip.rect(walk.frame(of: strip.frames) + idleTick / 2)
            items[0].position = CGPoint(x: x(Self.fishAhead), y: bounds.height / 2 + CGFloat(bob))
            items[0].transform = turned
        } else {
            for item in walk.items(items.count) {
                let l = items[item.index % items.count]
                l.contentsRect = strip.rect(item.index)
                l.position = CGPoint(x: x(item.offset), y: bounds.height - size.height / 2)
            }
        }
    }
}
