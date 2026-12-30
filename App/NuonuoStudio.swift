import SwiftUI
import UIKit

/// App 專屬的霧光視覺系統。使用動態色，尊重系統深色模式。
/// 不變更鍵盤擴充功能的個人設定，也不加入模糊或大型背景圖。
enum NuonuoStudio {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
    // 與糯糯原本的深紫品牌圖示呼應，細金色只用在品牌與重點操作。
    static let gilded = Color(UIColor(hex: 0xE0C9A4))
    static let accent = adaptive(0x735D90, 0xC5B2E3)
    static let selectionInk = adaptive(0xFFFFFF, 0x30243E)
    static let paper = adaptive(0xF8F5FA, 0x1C1923)
    static let card = adaptive(0xFFFFFF, 0x282430)
    static let hero = adaptive(0xEDE4F3, 0x352D43)
    static let line = adaptive(0xDED4E6, 0x494052)

    static func heading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("NUONUO · STUDIO").font(.system(size: 10, weight: .semibold))
                .tracking(1.5).foregroundStyle(accent)
            Text(title).font(.system(size: 28, weight: .semibold, design: .serif))
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }
}
