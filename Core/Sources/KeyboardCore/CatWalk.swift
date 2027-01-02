import Foundation

/// 選字列上面的小貓：送出一個字往前一步，刪掉就回頭走；注音還在打時原地踏步，停下來就坐下。
/// 這裡只算步數、位置和姿勢，不碰畫面。
struct CatWalk {
    /// 一個字走多遠（點）
    static let stride = 14.0
    /// 走多遠播完一輪走路的圖：一個字播半輪（左右腳各一步）。圖有幾張都可以，張數多就比較順
    static let cycle = stride * 2
    /// 地上的東西放在多前面；離身體剩這麼近就算撿起來了
    static let itemAhead = 38.0
    static let itemReach = 27.0
    /// 停下來多久才坐下（秒）：選字、想下一句的空檔不會一直坐下又站起來
    static let sitDelay = 1.5
    /// 坐下、站起來要多久；站起來快一點，才跟得上打字
    static let sitTime = 0.32, riseTime = 0.16
    /// 原地踏步一秒踏多遠（點）：一步 0.4 秒，比往前走悠閒
    static let marchSpeed = stride / 0.4
    /// 注音打到一半放著這麼久沒再按鍵，也算停下來了（不會踏個不停，省電）
    static let marchLimit = 5.0

    private(set) var steps = 0
    /// 沒有折返的總距離；畫的時候再換算成走道上的位置
    private(set) var x = 0.0
    /// 累積走了多遠（決定播到哪一張）
    private(set) var walked = 0.0
    private(set) var facesLeft = false
    /// 走出右邊要多遠才會從左邊再出來（走道寬＋貓寬）
    var lap = 400.0

    /// 0 是站著、1 是坐好了，中間是正在坐下或站起來
    private(set) var sit = 1.0
    /// 有沒有坐下的樣子可以用；沒有就一直站著
    var canSit = true
    /// 有沒有從站到坐的連續圖；沒有就直接切換
    var sitsGradually = true

    /// 食物吊在線上、一直在角色面前（小貓的魚）；不是的話就平放在地上
    var hangs = false
    /// 面向右邊時，魚的左邊離身體左邊剩這麼遠就是碰到嘴，魚就不見。每個角色不一樣
    var mouth = 36.0
    /// 身體和魚多寬
    static let bodyWidth = 40.0
    var lureWidth = 24.0
    /// 站定時魚離嘴巴多遠。要比一步短，走一步才碰得到
    static let lureGap = 11.0
    /// 轉身時線盪多久停、新的魚多快垂下來
    static let swingTime = 0.9, dropTime = 0.15
    private var swung = swingTime, swingFrom = 0.0
    private var lureLeft = false, lureIndex = 0, lureRel = 0.0
    /// 新的魚垂下來多少（1 是垂好了）
    private(set) var drop = 1.0
    var isSwinging: Bool { hangs && swung < Self.swingTime }

    /// 在滾輪裡跑（倉鼠）：人不移動，輪子跟著腳轉；腳停了輪子再慢慢停
    var onWheel = false
    /// 輪子一共滾了多遠（往左跑會變少）、現在多快
    private(set) var rolled = 0.0
    private var rollSpeed = 0.0
    static let coastTime = 0.3
    /// 輪子轉了多少（弧度，正的是順時針）：往右跑，輪子也往右滾
    func wheelAngle(radius: Double) -> Double { radius > 0 ? (rolled / radius).truncatingRemainder(dividingBy: 2 * .pi) : 0 }

    private var composing = false
    private var sinceKey = 0.0
    private var still = 0.0
    private var committed = 0
    private var lastContext = ""

    var target: Double { Double(steps) * Self.stride }
    var isMoving: Bool { x != target }
    /// 注音還沒送出：原地踏步
    var isMarching: Bool { composing && sinceKey < Self.marchLimit }
    /// 要用到腳：往前走、往回走、原地踏步，或是最後一步還沒踩完
    private var usesFeet: Bool { isMoving || isMarching || !feetAreDown }
    private var feetAreDown: Bool { let n = walked / Self.stride; return abs(n - n.rounded()) < 1e-6 }
    /// 要一格一格播（走路、踏步、正在坐下或站起來）；不用的時候畫面就不必一直重畫
    var isLively: Bool { usesFeet || (onWheel && rollSpeed != 0) || isSwinging || (hangs && drop < 1) || (canSit && sit < 1 && still >= Self.sitDelay) }

    /// 更新字數。context：游標前面的字；composing：還沒送出的字數（只決定要不要原地踏步，不會往前走）
    mutating func update(context: String, composing: Int) {
        committed = Self.count(committed, from: lastContext, to: context)
        lastContext = context
        steps = max(0, committed)
        self.composing = composing > 0
        sinceKey = 0
        if usesFeet || target != x { still = 0 }
        if target != x { facesLeft = target < x }
        // 差超過一圈（貼一大段、整段刪掉）：多的圈數不用真的走完
        let gap = target - x
        if abs(gap) >= lap, lap > 0 { x += (gap / lap).rounded(.towardZero) * lap }
        if x == target { settle() }
        followLure()
    }

    /// 直接到定點坐好（剛打開鍵盤、使用者關掉動態效果）
    mutating func jump() {
        x = target
        rollSpeed = 0
        walked = (walked / Self.stride).rounded() * Self.stride
        composing = false
        still = 0
        sit = canSit ? 1 : 0
        settle()
        followLure()
        swung = Self.swingTime
        drop = 1
        lureRel = lureTarget
    }

    /// 過了 dt 秒；回傳是不是還要一格一格播
    @discardableResult
    mutating func advance(_ dt: Double) -> Bool {
        let dt = max(0, dt)
        let before = walked
        defer { roll(walked - before, dt) }
        sinceKey += dt
        if sit == 0 || !usesFeet {   // 先站起來，線才開始盪
            swung = min(Self.swingTime, swung + dt)
            drop = min(1, drop + dt / Self.dropTime)
        }
        defer { followLure() }
        if usesFeet {
            still = 0
            if sit > 0 {   // 坐著：先站起來再走
                sit = sitsGradually ? max(0, sit - dt / Self.riseTime) : 0
            } else if isMoving {
                move(dt)
            } else if isMarching {
                facesLeft = false
                walked += Self.marchSpeed * dt
            } else {       // 最後一步踩完再停，腳不會停在半空中
                let end = (walked / Self.stride).rounded(.up) * Self.stride
                walked = min(end, walked + Self.marchSpeed * dt)
            }
        } else {
            still += dt
            if canSit, sit < 1, still >= Self.sitDelay { sit = sitsGradually ? min(1, sit + dt / Self.sitTime) : 1 }
        }
        return usesFeet || isLively
    }

    private mutating func roll(_ stepped: Double, _ dt: Double) {
        guard onWheel, dt > 0 else { return }
        if stepped > 0 {
            rollSpeed = (facesLeft ? -stepped : stepped) / dt
        } else {
            rollSpeed *= exp(-dt / Self.coastTime)
            if abs(rollSpeed) < 2 { rollSpeed = 0 }
        }
        rolled += rollSpeed * dt
    }

    // MARK: 釣魚線

    private var nextItem: Int { Int(((x - Self.lureGap) / Self.stride).rounded(.up)) }
    /// 線不盪的時候，魚的左邊離身體左邊多遠
    private var lureTarget: Double {
        facesLeft ? Self.bodyWidth - mouth - Self.lureGap - lureWidth : Double(nextItem) * Self.stride + mouth + Self.lureGap - x
    }

    /// 轉身就開始盪；往前走碰到嘴就換一條新的垂下來。往回走時魚只是跟著
    private mutating func followLure() {
        let n = nextItem
        if facesLeft != lureLeft {
            lureLeft = facesLeft
            swingFrom = lureRel
            swung = 0
        } else if !facesLeft, n > lureIndex {
            drop = 0
            swung = Self.swingTime
        }
        lureIndex = n
        lureRel = lureTarget + (swingFrom - lureTarget) * swing
    }

    /// 1 是還在原來那邊、0 是到了新的這邊、負的是盪過頭；來回一兩下就停
    private var swing: Double {
        guard swung < Self.swingTime else { return 0 }
        return exp(-5 * swung) * cos(9 * swung) * (1 - swung / Self.swingTime)
    }

    /// 魚的左邊、線的上端（對應魚的左邊）在走道上的位置；mirrored：魚在左邊，要左右反過來
    var lure: (x: Double, top: Double, mirrored: Bool) {
        let mirrored = lureRel + lureWidth / 2 < Self.bodyWidth / 2
        if !facesLeft, !isSwinging {
            let p = position(catWidth: Self.bodyWidth, ahead: lureRel)
            return (p, p, mirrored)
        }
        let p = position(catWidth: Self.bodyWidth)
        func place(_ rel: Double) -> Double { rel < 0 ? max(0, p + rel) : p + rel }   // 太靠左邊就貼著邊邊
        let fish = place(lureRel)
        // 線的上端先到，魚跟在後面甩過去
        let t = min(1, swung / 0.25), ease = t * t * (3 - 2 * t)
        let top = place(lureTarget + (isSwinging ? (swingFrom - lureTarget) * (1 - ease) : 0))
        return (fish, max(fish - 12, min(fish + 12, top)), mirrored)
    }

    private mutating func move(_ dt: Double) {
        let gap = target - x
        // 平常一步約 0.2 秒；離得遠就小跑步跟上，打得快也不會越差越遠
        let speed = max(70, abs(gap) / 0.35)
        let move = min(abs(gap), speed * dt)
        walked += move
        if move >= abs(gap) - 0.01 { x = target; settle() } else { x += gap > 0 ? move : -move }
    }

    /// 回到起點就轉回來面向右邊，準備出發
    private mutating func settle() {
        if steps == 0 { facesLeft = false }
    }

    /// 貓的左邊在走道上的位置：從左邊出發，走出右邊後從左邊進來
    /// ahead：在貓前面多遠（地上的食物用；先從右邊出去、先從左邊進來，角色再跟上）
    func position(catWidth: Double, ahead: Double = 0) -> Double {
        guard lap > 0 else { return 0 }
        var p = (x + ahead + catWidth).truncatingRemainder(dividingBy: lap)
        if p < 0 { p += lap }
        return p - catWidth
    }

    func frame(of count: Int) -> Int {
        guard count > 0 else { return 0 }
        return Int(walked / Self.cycle * Double(count) + 1e-6) % count   // 小數加總會差一點點，補回來
    }

    /// 從站到坐的第幾張；站起來時倒著播
    func sitFrame(of count: Int) -> Int { max(0, min(count - 1, Int(sit * Double(count)))) }

    /// 地上接下來的幾個（小魚、葵花子、胡蘿蔔）：一個字一個，走到就撿起來，刪字往回走就放回原位。
    /// offset 是離角色左邊多遠；index 固定跟著那一個走
    func items(_ count: Int) -> [(index: Int, offset: Double)] {
        let first = Int(((x + Self.itemReach - Self.itemAhead) / Self.stride).rounded(.up))
        return (0..<count).map { (first + $0, Double(first + $0) * Self.stride + Self.itemAhead - x) }
    }

    /// 算游標前面有幾個字。iPhone 只給鍵盤看最近的一段，字多了開頭會被切掉，所以看「多了幾個、少了幾個」，不能直接數
    static func count(_ n: Int, from old: String, to new: String) -> Int {
        if new.isEmpty { return 0 }
        if new == old { return n }
        if new.hasPrefix(old) { return n + new.count - old.count }
        if old.hasPrefix(new) { return max(new.count, n - (old.count - new.count)) }
        // 開頭被切掉：用最後幾個字對位置
        let tail = 12
        if old.count >= tail, let r = new.range(of: String(old.suffix(tail)), options: .backwards) {
            return max(new.count, n + new.distance(from: r.upperBound, to: new.endIndex))
        }
        if new.count >= tail, let r = old.range(of: String(new.suffix(tail)), options: .backwards) {
            return max(new.count, n - old.distance(from: r.upperBound, to: old.endIndex))
        }
        return new.count   // 換了地方，重新數
    }
}
