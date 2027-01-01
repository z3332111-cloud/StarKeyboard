import UIKit

/// 小貓的圖：每個檔案是一張橫排的連續動作（一格 120×96，3 倍圖），全部面向右邊
final class WalkingCatArt {
    static let size = CGSize(width: 40, height: 32)
    /// 魚（一格 72×60，3 倍圖）
    static let fishSize = CGSize(width: 24, height: 20)

    struct Strip {
        let image: CGImage
        let frames: Int

        init?(_ image: CGImage?, size: CGSize = WalkingCatArt.size) {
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

    let walk: Strip
    let idle: Strip?
    /// 貓在追的魚；沒有圖就只有貓
    let fish: Strip?

    init(walk: Strip, idle: Strip?, fish: Strip? = nil) {
        self.walk = walk
        self.idle = idle
        self.fish = fish
    }

    /// 沒有圖就沒有這個功能（設定裡也不會出現開關）
    static let isAvailable = Bundle.main.path(forResource: "cat-walk", ofType: "png") != nil

    static func load() -> WalkingCatArt? {
        // 不用 UIImage(named:)：那個會一直留在系統快取裡
        func strip(_ name: String, _ size: CGSize = WalkingCatArt.size) -> Strip? {
            Bundle.main.path(forResource: name, ofType: "png").flatMap { Strip(UIImage(contentsOfFile: $0)?.cgImage, size: size) }
        }
        return strip("cat-walk").map { WalkingCatArt(walk: $0, idle: strip("cat-idle"), fish: strip("fish-swim", fishSize)) }
    }
}

/// 選字列上面的走道。只有在走路時才每一格重畫；停下來只偶爾眨眼，再久就完全不動
final class WalkingCatView: UIView {
    private(set) var walk = CatWalk()
    private let cat = CALayer()
    private let fish = CALayer()
    /// 魚的左邊在貓左邊前面多遠：貓鼻子前面一點點，永遠差一步
    private static let fishAhead = 44.0
    private var art: WalkingCatArt?
    private var link: CADisplayLink?
    private var idleTimer: Timer?
    private var idleTick = 0
    private var lastTime: CFTimeInterval = 0

    /// 坐著時播的順序：大部分時間不動，偶爾眨眼、動尾巴
    private static let idlePattern = [0, 0, 0, 0, 0, 1, 2, 3]

    /// display link 會抓住目標，用這個中間人才不會讓鍵盤放不掉
    private final class Proxy {
        weak var view: WalkingCatView?
        @objc func tick(_ l: CADisplayLink) {
            if let v = view { v.tick(l) } else { l.invalidate() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        cat.contentsGravity = .resizeAspect
        cat.bounds = CGRect(origin: .zero, size: WalkingCatArt.size)
        layer.addSublayer(cat)
        fish.contentsGravity = .resizeAspect
        fish.bounds = CGRect(origin: .zero, size: WalkingCatArt.fishSize)
        layer.addSublayer(fish)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        link?.invalidate()
        idleTimer?.invalidate()
    }

    var hasArt: Bool { art != nil }
    var isAnimating: Bool { link != nil || idleTimer != nil }

    func setArt(_ a: WalkingCatArt?) {
        art = a
        if a == nil { stop() }
        cat.contents = nil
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
        walk.lap = Double(bounds.width + WalkingCatArt.size.width)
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
        l.preferredFramesPerSecond = 30
        lastTime = 0
        l.add(to: .main, forMode: .common)
        link = l
    }

    fileprivate func tick(_ l: CADisplayLink) {
        let dt = lastTime == 0 ? 1.0 / 30 : min(0.1, l.timestamp - lastTime)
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
        guard idleTimer == nil, art?.idle != nil || art?.fish != nil, window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.idleTick += 1
            // 半分鐘沒打字就不動了，省電
            if self.idleTick > 100 { self.idleTick = 0; self.idleTimer?.invalidate(); self.idleTimer = nil }
            self.draw()
        }
    }

    private func draw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let art = art else { cat.contents = nil; fish.contents = nil; return }
        drawFish(art)
        let strip: WalkingCatArt.Strip
        let i: Int
        // 停下來先站一下再坐，打字中間的空檔才不會一直坐下又站起來
        if !walk.isMoving, let idle = art.idle, idleTimer == nil || idleTick >= 3 {
            strip = idle
            i = Self.idlePattern[idleTick % Self.idlePattern.count] % idle.frames
        } else {
            strip = art.walk
            i = walk.frame(of: art.walk.frames)
        }
        if (cat.contents as AnyObject?) !== strip.image { cat.contents = strip.image }
        cat.contentsRect = strip.rect(i)
        let w = WalkingCatArt.size.width
        cat.position = CGPoint(x: CGFloat(walk.position(catWidth: Double(w))) + w / 2, y: bounds.height - WalkingCatArt.size.height / 2)
        cat.transform = walk.facesLeft ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
    }

    /// 打字時魚在前面逃；刪字時貓回頭，魚也轉過來跟在後面逗牠
    private func drawFish(_ art: WalkingCatArt) {
        guard let strip = art.fish else { fish.contents = nil; return }
        if (fish.contents as AnyObject?) !== strip.image { fish.contents = strip.image }
        fish.contentsRect = strip.rect(walk.frame(of: strip.frames) + idleTick)
        let size = WalkingCatArt.fishSize
        let x = walk.position(catWidth: Double(WalkingCatArt.size.width), ahead: Self.fishAhead)
        // 上下輕輕漂
        let bob = sin(walk.walked / 9 + Double(idleTick) * 0.5) * 2
        fish.position = CGPoint(x: CGFloat(x) + size.width / 2, y: bounds.height / 2 + CGFloat(bob))
        fish.transform = walk.facesLeft ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
    }
}
