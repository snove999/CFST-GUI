import SwiftUI

/// CFST-GUI — Cloudflare 优选 IP 测速（iOS 原生版）。
///
/// 本文件只写 SwiftUI 入口 + 深紫主题背景，不引用任何 Services / Engine 类型，
/// 避免那些文件尚未就绪时编译失败。
@main
struct CFSTGUIApp: App {
    var body: some Scene {
        WindowGroup {
            ZStack {
                // 深紫主题背景：深紫 → 藏青渐变。
                LinearGradient(
                    colors: [
                        Color(red: 0.16, green: 0.08, blue: 0.38),
                        Color(red: 0.05, green: 0.06, blue: 0.20),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ContentView()
            }
            .preferredColorScheme(.dark)
        // 启动时共享容器检查在 AppState.loadInitialState() 里做：
        // 读 Share Extension 写进 App Group 的待处理文件并导入 entries。
        }
    }
}
