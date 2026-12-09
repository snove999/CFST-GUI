import SwiftUI

/// CFST-GUI — Cloudflare 优选 IP 测速（iOS 原生版）。
/// 只做 SwiftUI 入口；背景用 AppTheme 的渐变（ContentView 里画），
/// 不在这里另写一份颜色，免得两处紫色对不上。
@main
struct CFSTGUIApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
