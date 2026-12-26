import SwiftUI
import UserNotifications

/// 簽名到期提醒：免費 Apple ID 簽的 App 7 天就到期，到期後鍵盤會打不開。
/// 在快到期前用一般 App 的通知提醒（時間、日期、隔幾天可以自己設）。
/// 會讀 App 裡的簽名檔（embedded.mobileprovision）看這次什麼時候到期；重新簽過（到期日變了）就自動照新的到期日重排。
enum SignReminder {
    private static let d = UserDefaults.standard
    private static let onKey = "signReminderOn"
    private static let dateKey = "signReminderDate"
    private static let everyKey = "signReminderEvery"
    private static let expiryKey = "signReminderLastExpiry"
    /// 一次排好幾則（第一次沒處理，之後每隔幾天再提醒）
    private static let ids = (0..<6).map { "nuonuo-sign-reminder-\($0)" }

    static var isOn: Bool {
        get { d.bool(forKey: onKey) }
        set { d.set(newValue, forKey: onKey) }
    }

    /// 之後每隔幾天再提醒一次（預設 5 天）
    static var everyDays: Int {
        get { let v = d.integer(forKey: everyKey); return v > 0 ? v : 5 }
        set { d.set(max(1, min(30, newValue)), forKey: everyKey) }
    }

    /// 下一次提醒的時間
    static var nextDate: Date {
        get {
            let t = d.double(forKey: dateKey)
            return t > 0 ? Date(timeIntervalSince1970: t) : suggestedDate(keepingTimeOf: nil)
        }
        set { d.set(newValue.timeIntervalSince1970, forKey: dateKey) }
    }

    /// 這次安裝的簽名什麼時候到期（讀不到就是 nil，例如從 Xcode 直接裝的）
    static let expiry: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }()

    /// 建議的提醒時間：到期前 2 天（免費簽名就是裝好後第 5 天）；讀不到到期日就是今天起 everyDays 天後。
    /// 時間（幾點幾分）沿用之前設的，沒設過就是晚上 8 點
    static func suggestedDate(keepingTimeOf old: Date?) -> Date {
        let cal = Calendar.current
        var base = expiry.map { cal.date(byAdding: .day, value: -2, to: $0) ?? $0 }
            ?? cal.date(byAdding: .day, value: everyDays, to: Date()) ?? Date()
        if base < Date() { base = cal.date(byAdding: .hour, value: 1, to: Date()) ?? Date() }
        let time = old.map { cal.dateComponents([.hour, .minute], from: $0) } ?? DateComponents(hour: 20, minute: 0)
        let day = cal.dateComponents([.year, .month, .day], from: base)
        var c = DateComponents()
        c.year = day.year; c.month = day.month; c.day = day.day; c.hour = time.hour; c.minute = time.minute
        return cal.date(from: c) ?? base
    }

    /// 打開 App 時：發現重新簽過（到期日變了）就照新的到期日重排；過期的提醒往後推
    static func refreshOnLaunch() {
        guard isOn else { return }
        if let e = expiry, abs(e.timeIntervalSince1970 - d.double(forKey: expiryKey)) > 60 {
            d.set(e.timeIntervalSince1970, forKey: expiryKey)
            nextDate = suggestedDate(keepingTimeOf: nextDate)
        }
        var next = nextDate
        while next < Date() {
            next = Calendar.current.date(byAdding: .day, value: everyDays, to: next) ?? Date().addingTimeInterval(86_400)
        }
        nextDate = next
        schedule()
    }

    /// 照現在的設定重排通知
    static func schedule() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard isOn else { return }
        let cal = Calendar.current
        for (i, id) in ids.enumerated() {
            guard let date = cal.date(byAdding: .day, value: everyDays * i, to: nextDate), date > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = "糯糯鍵盤：記得更新簽名"
            content.body = i == 0
                ? "簽名快到期了，到期後鍵盤會打不開。打開 SideStore 重新簽名（或重新安裝）就好。"
                : "還沒更新簽名嗎？到期後鍵盤會打不開，記得打開 SideStore 重新簽名。"
            content.sound = .default
            let parts = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            center.add(UNNotificationRequest(identifier: id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }

    /// 傳一則測試通知（5 秒後）
    static func test() {
        let content = UNMutableNotificationContent()
        content.title = "糯糯鍵盤：記得更新簽名"
        content.body = "這是測試通知。時間到了就會像這樣提醒你。"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nuonuo-sign-test", content: content,
                                                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
    }

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }
}

/// App 開著的時候通知也要跳出來（不然測試通知看不到）
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }
}

/// 首頁的「簽名到期提醒」
struct SignReminderSection: View {
    @State private var on = SignReminder.isOn
    @State private var date = SignReminder.nextDate
    @State private var every = SignReminder.everyDays
    @State private var message: String?

    var body: some View {
        Section {
            if let e = SignReminder.expiry {
                let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()),
                                                           to: Calendar.current.startOfDay(for: e)).day ?? 0
                Label(days >= 0 ? "這次的簽名 \(e.formatted(date: .abbreviated, time: .shortened)) 到期（還有 \(days) 天）"
                                : "這次的簽名已經過期了，記得重新簽名",
                      systemImage: days <= 2 ? "exclamationmark.triangle" : "checkmark.seal")
                    .font(.footnote)
            }
            Toggle("快到期時跳通知提醒我", isOn: Binding(get: { on }, set: { want in
                if want {
                    SignReminder.requestPermission { ok in
                        if ok {
                            on = true
                            SignReminder.isOn = true
                            date = SignReminder.suggestedDate(keepingTimeOf: SignReminder.nextDate)
                            save()
                        } else {
                            on = false
                            message = "通知被關掉了：到「設定」App › 通知 › 糯糯鍵盤，打開「允許通知」再試一次。"
                        }
                    }
                } else {
                    on = false
                    SignReminder.isOn = false
                    SignReminder.schedule()
                }
            }))
            if on {
                DatePicker("下一次提醒", selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    .onChange(of: date) { _ in save() }
                Stepper("之後每 \(every) 天再提醒一次", value: $every, in: 1...30)
                    .onChange(of: every) { _ in save() }
                Button("我剛重新簽好了：從今天重新算") {
                    let cal = Calendar.current
                    let time = cal.dateComponents([.hour, .minute], from: date)
                    var day = cal.dateComponents([.year, .month, .day], from: cal.date(byAdding: .day, value: every, to: Date()) ?? Date())
                    day.hour = time.hour; day.minute = time.minute
                    date = cal.date(from: day) ?? date
                    save()
                    message = "好了！下一次會在 \(date.formatted(date: .abbreviated, time: .shortened)) 提醒。"
                }
                Button("傳一則測試通知（5 秒後）") { SignReminder.test() }
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("簽名到期提醒")
        } footer: {
            Text("免費 Apple ID 簽的 App 7 天就到期，到期後鍵盤會打不開。打開後預設在到期前 2 天（第 5 天）晚上 8 點提醒，日期、時間、隔幾天都可以自己改；重新簽好後打開一次 App，會照新的到期日自動重排。")
        }
    }

    private func save() {
        SignReminder.nextDate = date
        SignReminder.everyDays = every
        SignReminder.schedule()
    }
}
