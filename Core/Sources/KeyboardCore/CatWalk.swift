import Foundation

/// 選字列上面的小貓：打一個字往前一步，刪掉就回頭走。這裡只算步數和位置，不碰畫面。
struct CatWalk {
    /// 一個字走多遠（點）
    static let stride = 14.0
    /// 走多遠播完一輪走路的圖：一個字播半輪（左右腳各一步）。圖有幾張都可以，張數多就比較順
    static let cycle = stride * 2
    /// 地上的東西放在多前面；離身體剩這麼近就算撿起來了
    static let itemAhead = 38.0
    static let itemReach = 27.0

    private(set) var steps = 0
    /// 沒有折返的總距離；畫的時候再換算成走道上的位置
    private(set) var x = 0.0
    /// 累積走了多遠（決定播到哪一張）
    private(set) var walked = 0.0
    private(set) var facesLeft = false
    /// 走出右邊要多遠才會從左邊再出來（走道寬＋貓寬）
    var lap = 400.0

    private var committed = 0
    private var lastContext = ""

    var target: Double { Double(steps) * Self.stride }
    var isMoving: Bool { x != target }

    /// 更新字數。context：游標前面的字；composing：還沒送出的字數（打注音時也會走，送出時就不會突然往前衝）
    mutating func update(context: String, composing: Int) {
        committed = Self.count(committed, from: lastContext, to: context)
        lastContext = context
        steps = max(0, committed + max(0, composing))
        if target != x { facesLeft = target < x }
        // 差超過一圈（貼一大段、整段刪掉）：多的圈數不用真的走完
        let gap = target - x
        if abs(gap) >= lap, lap > 0 { x += (gap / lap).rounded(.towardZero) * lap }
        if x == target { settle() }
    }

    /// 直接站到定點（剛打開鍵盤、使用者關掉動態效果）
    mutating func jump() {
        x = target
        settle()
    }

    /// 走 dt 秒；回傳是不是還要繼續走
    @discardableResult
    mutating func advance(_ dt: Double) -> Bool {
        let gap = target - x
        guard gap != 0 else { return false }
        // 平常一步約 0.2 秒；離得遠就小跑步跟上，打得快也不會越差越遠
        let speed = max(70, abs(gap) / 0.35)
        let move = min(abs(gap), speed * max(0, dt))
        walked += move
        if move >= abs(gap) - 0.01 { x = target; settle() } else { x += gap > 0 ? move : -move }
        return x != target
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
