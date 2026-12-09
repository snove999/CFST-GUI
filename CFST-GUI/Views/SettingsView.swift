// SettingsView.swift
// CFST-GUI — 设置：探测（probe / CFIP）/ 金丝雀 /
// 通知（Telegram）/ 安全 / 存储 / WebDAV / 更新 / 诊断。
//
// 接线说明（2026-12-09 协调方统一改接后）：
// - 配置的唯一事实来源是 AppState.config（ContentView.swift），
//   本 View 不自持 AppConfig：读 appState.config，改完调
//   appState.saveConfig() 持久化（v2 信封由 ConfigStore 负责）。
//   启动时配置由 ContentView 的 loadInitialState() 读入。
// - AppConfig 有 probe / cfip / export / github 四个顶层字段（Models/Config.swift），
//   定时与金丝雀配置、WebDAV 地址/用户名用 UserDefaults 存（不进配置 JSON），
//   密码与 Telegram 凭证存 Keychain。
// - 范围变更（2026-12-09）：CFIP 回写不做，DNS 功能不做；
//   本文件不含回写开关、回写列表、DNS 相关内容。
// 只用 SwiftUI / Foundation / UIKit。不引用 Engine 层。

import Foundation
import SwiftUI
import UIKit

// MARK: - 枚举显示名（私有扩展，不新增模型类型）

private extension ProbeStrategy {
    var displayName: String {
        switch self {
        case .full: return "full（全量，含下载）"
        case .fast: return "fast（仅延迟）"
        }
    }
}

private extension CFIPDelayMode {
    var displayName: String {
        switch self {
        case .w204: return "w204（热连接 generate_204，默认）"
        case .tcp: return "tcp（TCP 建连）"
        case .tls: return "tls（TLS 握手）"
        case .ttfb: return "ttfb（首字节）"
        }
    }
}

private extension CFIPUpstreamMode {
    var displayName: String {
        switch self {
        case .gvt1n0: return "gvt1 n=0"
        case .gvt1n1: return "gvt1 n=1"
        case .gvt1n2: return "gvt1 n=2"
        case .dl: return "dl.google.com（u=dl）"
        }
    }
}

private extension ProbeSortOrder {
    var displayName: String {
        switch self {
        case .speed: return "按速度"
        case .delay: return "按延迟"
        }
    }
}

struct SettingsView: View {
    // MARK: - 配置（唯一事实来源是 AppState.config，见文件头接线说明）

    @EnvironmentObject private var appState: AppState

    // MARK: - 网络（DoH 测试输入；DoH 端点由 DoHService 固定为 dns.alidns.com，
    // 测试域名默认填端点主机名 dns.alidns.com，界面上直接显示填好的值）

    /// DoH 测试域名默认值：阿里 DoH 端点的主机名，唯一来源是 DoHService.endpoint。
    private static let defaultDoHTestDomain = DoHService.endpoint.host ?? "dns.alidns.com"

    @State private var dohDomain: String = Self.defaultDoHTestDomain
    @State private var dohResult: String? = nil

    // MARK: - 金丝雀（CanaryConfig，UserDefaults 持久化）

    @State private var canary = CanaryConfig()
    /// 三级每日时间输入框文本（逗号分隔的 HH:mm）；提交时解析，合法才进 canary。
    @State private var level3DailyTimesText: String = ""
    @FocusState private var level3DailyTimesFocused: Bool
    /// 晚高峰 L3 两次确认的阶段：0 无弹窗，1 第一次，2 第二次。
    /// 只用一个 .alert：1→2 先关再隔一拍重开，避免两个 .alert 叠在同一
    /// View 上、第二个弹不出来导致用户卡住（见 M28）。
    @State private var l3PeakConfirmStage: Int = 0
    @State private var l3Running = false
    private let schedulerService = SchedulerService()

    // MARK: - 通知（Telegram；Token/Chat ID 存 Keychain，见 TelegramService）

    @State private var telegramBotToken: String = ""
    @State private var telegramChatID: String = ""
    @State private var telegramHasCredentials = false
    /// 是否已给 DoH 测试域名赋过默认值：只赋一次，之后 .task 再跑也不重置
    /// 用户已改的域名（见 M27）。
    @State private var didInitDoHDomain = false

    // MARK: - GitHub 导出（仓库配置进 AppConfig.github，PAT 存 Keychain .githubPAT）

    @State private var githubPAT: String = ""
    @State private var githubPATSaved = false

    // MARK: - 存储

    @State private var historyCount: Int? = nil

    // MARK: - WebDAV（地址/用户名存 UserDefaults，密码存 Keychain .webdavPassword）

    @State private var webdavURL: String = ""
    @State private var webdavUsername: String = ""
    @State private var webdavPassword: String = ""
    @State private var webdavPasswordSaved = false

    // MARK: - 诊断 / 分享

    @State private var statusMessage: String? = nil
    @State private var showShareSheet: Bool = false
    @State private var shareItems: [Any] = []
    @State private var workerEndpointText: String? = nil
    @State private var appGroupStatusText: String = ""

    // MARK: - UserDefaults 键（金丝雀/WebDAV 非敏感配置；不进配置 JSON）
    // 金丝雀的键与读写由 SchedulerService 集中提供（loadCanaryConfig /
    // canaryDefaultsKey），本处不另写字面量。

    private static let webdavURLDefaultsKey = "cfst.settings.webdavURL"
    private static let webdavUsernameDefaultsKey = "cfst.settings.webdavUsername"

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.locale = Locale.current
        return f
    }()

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GradientTitleText(text: "设置", font: .title2)
                    networkSection
                    probeSection
                    cfipSection
                    githubSection
                    canarySection
                    notifySection
                    securitySection
                    storageSection
                    webdavSection
                    updateSection
                    diagnosticsSection
                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryText)
                    }
                }
                .padding()
            }
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(activityItems: shareItems)
        }
        .task {
            await loadAll()
        }
    }

    // MARK: - 加载 / 保存

    /// 启动加载：AppConfig 由 AppState.loadInitialState() 读入，本处不重复读；
    /// 金丝雀/WebDAV（UserDefaults）、Telegram/WebDAV 凭证存在性（Keychain）。
    private func loadAll() async {
        if !didInitDoHDomain {
            dohDomain = Self.defaultDoHTestDomain
            didInitDoHDomain = true
        }
        canary = SchedulerService.loadCanaryConfig()
        level3DailyTimesText = canary.level3DailyTimes.joined(separator: ",")
        webdavURL = UserDefaults.standard.string(forKey: Self.webdavURLDefaultsKey) ?? ""
        webdavUsername = UserDefaults.standard.string(forKey: Self.webdavUsernameDefaultsKey) ?? ""
        webdavPasswordSaved = KeychainService.exists(.webdavPassword)
        githubPATSaved = KeychainService.exists(.githubPAT)
        telegramHasCredentials = TelegramService.hasCredentials()
        historyCount = await HistoryStore.shared.query().count
    }

    /// 每处配置改动即调：先用 AppConfig.normalized() 钳制越界值，
    /// 再调 AppState.saveConfig() 持久化（v2 信封由 ConfigStore 负责）。
    private func saveConfig() {
        appState.config = appState.config.normalized()
        Task { await appState.saveConfig() }
    }

    /// AppConfig 字段的读写绑定：写即 normalized + saveConfig()。
    private func binding<Value>(_ keyPath: WritableKeyPath<AppConfig, Value>) -> Binding<Value> {
        Binding(
            get: { appState.config[keyPath: keyPath] },
            set: { appState.config[keyPath: keyPath] = $0; saveConfig() }
        )
    }

    private var speedTokenBinding: Binding<String> {
        Binding(
            get: { appState.config.cfip.speedToken ?? "" },
            set: { appState.config.cfip.speedToken = $0.isEmpty ? nil : $0; saveConfig() }
        )
    }

    // MARK: - 网络（DoH）

    private var networkSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("网络").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("DoH 测试域名", text: $dohDomain)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button("测试 DoH") { testDoH() }
                    .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                if let dohResult {
                    Text(dohResult)
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                }
                Text("DoH 端点固定为 dns.alidns.com（DoHService），A / AAAA 并行、IPv4 优先，失败回退系统 DNS。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Toggle("绕过代理直连测速", isOn: binding(\.probe.bypassProxy))
                Text("开：测速连接忽略系统代理、不走 VPN 隧道，直接用本机 Wi-Fi / 蜂窝出口测；代理若开全量隧道可能仍绕不过，以实测为准。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    /// DoHService.shared.resolve(hostname:) 真实查询，结果回填界面。
    private func testDoH() {
        let hostname = dohDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostname.isEmpty else {
            statusMessage = "DoH 测试：请先填写域名（默认 dns.alidns.com）"
            return
        }
        Task {
            do {
                let result = try await DoHService.shared.resolve(hostname: hostname)
                let fallback = result.fellBackToSystemDNS ? "（DoH 失败，已回退系统 DNS）" : ""
                await MainActor.run {
                    dohResult = "DoH \(result.hostname)：IPv4 \(result.ipv4.joined(separator: ", "))；IPv6 \(result.ipv6.joined(separator: ", "))\(fallback)"
                    statusMessage = nil
                }
            } catch {
                await MainActor.run {
                    dohResult = nil
                    statusMessage = "DoH 测试失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 探测（ProbeConfig）

    private var probeSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("探测").font(.headline).foregroundStyle(AppTheme.primaryText)
                Picker("策略", selection: binding(\.probe.strategy)) {
                    ForEach(ProbeStrategy.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                stepperRow(label: "单源候选池上限", value: binding(\.probe.sourcePoolLimit), range: 1...262144, step: 100)
                stepperRow(label: "单源 IP 上限", value: binding(\.probe.sourceIPLimit), range: 1...10000, step: 50)
                stepperRow(label: "测速端口", value: binding(\.probe.tcpPort), range: 1...65535)
                stepperRow(label: "TCP 发包次数", value: binding(\.probe.pingTimes), range: 1...10)
                stepperRow(label: "TCP 建连超时（毫秒）", value: binding(\.probe.tcpConnectTimeoutMs), range: 100...10000, step: 100)
                stepperRow(label: "追踪超时（毫秒）", value: binding(\.probe.traceTimeoutMs), range: 100...10000, step: 100)
                stepperRow(label: "延迟上限（毫秒）", value: binding(\.probe.maxDelayMs), range: 100...99999, step: 100)
                HStack {
                    Text("最低速度（MB/s）").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper(String(format: "%.1f", appState.config.probe.minSpeedMbps),
                            value: binding(\.probe.minSpeedMbps), in: 0...100, step: 0.5)
                        .foregroundStyle(AppTheme.primaryText)
                }
                Text("改动即保存；越界值由 AppConfig.normalized() 钳制后进引擎。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: - 测速（CFIPConfig）

    private var cfipSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("测速（CFIP）").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("测速域名（必填，Worker 域名）", text: binding(\.cfip.domain))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Picker("延迟模式", selection: binding(\.cfip.delayMode)) {
                    ForEach(CFIPDelayMode.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                stepperRow(label: "下载流数", value: binding(\.cfip.streams), range: 1...16)
                stepperRow(label: "重复次数", value: binding(\.cfip.repeatCount), range: 1...5)
                stepperRow(label: "线程数", value: binding(\.cfip.threads), range: 1...64)
                stepperRow(label: "下载时长（秒）", value: binding(\.cfip.downloadSeconds), range: 1...60)
                stepperRow(label: "下载上限（MB）", value: binding(\.cfip.maxMB), range: 1...500, step: 10)
                stepperRow(label: "超时（毫秒）", value: binding(\.cfip.timeoutMs), range: 100...10000, step: 100)
                stepperRow(label: "真实路径超时（毫秒）", value: binding(\.cfip.realPathTimeoutMs), range: 100...30000, step: 500)
                stepperRow(label: "每次拉取（MB）", value: binding(\.cfip.speedMB), range: 1...200)
                Picker("上游", selection: binding(\.cfip.upstream)) {
                    ForEach(CFIPUpstreamMode.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                SecureField("SPEED_TOKEN（可空）", text: speedTokenBinding)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Toggle("无下载体时保留该行", isOn: binding(\.cfip.allowNoDownloadBody))
                Picker("排序", selection: binding(\.cfip.sortBy)) {
                    ForEach(ProbeSortOrder.allCases, id: \.self) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    // MARK: - GitHub 导出

    private var githubSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("GitHub").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("仓库 Owner", text: binding(\.github.owner))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                TextField("仓库 Repo", text: binding(\.github.repo))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                TextField("分支（默认 main）", text: binding(\.github.branch))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                stepperRow(label: "导出前 N 条", value: binding(\.github.topN), range: 1...100)
                SecureField(githubPATSaved ? "PAT（已保存在 Keychain，留空沿用）" : "PAT", text: $githubPAT)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Text("PAT 存于 Keychain（.githubPAT），不写入配置 JSON、不打日志；留空沿用已保存的。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Button("测试连接") { testGitHub() }
                    .buttonStyle(.bordered).tint(AppTheme.accentEnd)
            }
        }
    }

    /// GitHub 连通性测试：有输入的新 PAT 先存 Keychain，留空则用已保存的；
    /// GET /repos/{owner}/{repo}，200 即通，回显仓库 full_name。
    private func testGitHub() {
        Task {
            if !githubPAT.isEmpty {
                githubPATSaved = KeychainService.save(githubPAT, for: .githubPAT)
            }
            let token = githubPAT.isEmpty ? KeychainService.read(.githubPAT) : githubPAT
            do {
                let fullName = try await GitHubExportService.shared.testConnection(
                    github: appState.config.github, personalAccessToken: token)
                await MainActor.run {
                    githubPAT = ""
                    statusMessage = "GitHub 连接成功：\(fullName)"
                }
            } catch {
                await MainActor.run { statusMessage = "GitHub 测试失败：\(error.localizedDescription)" }
            }
        }
    }

    private func stepperRow(label: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int = 1) -> some View {
        HStack {
            Text(label).foregroundStyle(AppTheme.primaryText)
            Spacer()
            Stepper("\(value.wrappedValue)", value: value, in: range, step: step)
                .foregroundStyle(AppTheme.primaryText)
        }
    }

    // MARK: - 金丝雀

    private var canarySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("金丝雀").font(.headline).foregroundStyle(AppTheme.primaryText)
                Toggle("金丝雀巡检", isOn: Binding(
                    get: { canary.enabled },
                    set: { canary.enabled = $0; applyCanary() }
                ))
                HStack {
                    Text("一级巡检间隔（分钟）").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper("\(canary.level1IntervalMinutes)", value: Binding(
                        get: { canary.level1IntervalMinutes },
                        set: { canary.level1IntervalMinutes = $0; applyCanary() }
                    ), in: 5...1440, step: 5)
                        .foregroundStyle(AppTheme.primaryText)
                }
                HStack {
                    Text("最少保留 IP").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper("\(canary.minKeepIPs)", value: Binding(
                        get: { canary.minKeepIPs },
                        set: { canary.minKeepIPs = $0; applyCanary() }
                    ), in: 0...100)
                        .foregroundStyle(AppTheme.primaryText)
                }
                HStack {
                    Text("三级间隔（分钟）").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper("\(canary.level3IntervalMinutes)", value: Binding(
                        get: { canary.level3IntervalMinutes },
                        set: { canary.level3IntervalMinutes = $0; applyCanary() }
                    ), in: 0...10080, step: 60)
                        .foregroundStyle(AppTheme.primaryText)
                }
                TextField("三级每日时间（逗号分隔，如 02:00,14:00）", text: $level3DailyTimesText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .focused($level3DailyTimesFocused)
                    .onSubmit { commitLevel3DailyTimes() }
                    .onChange(of: level3DailyTimesFocused) { _, focused in
                        if !focused { commitLevel3DailyTimes() }
                    }
                    .onDisappear { commitLevel3DailyTimes() }
                Text("每日时间优先于间隔（间隔填 0 表示只用每日时间）；高峰期禁用时顺延到次日 01:00。改完按回车或点别处离开输入框即保存。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                HStack {
                    Text("冷却（分钟）").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper("\(canary.cooldownMinutes)", value: Binding(
                        get: { canary.cooldownMinutes },
                        set: { canary.cooldownMinutes = $0; applyCanary() }
                    ), in: 0...1440, step: 5)
                        .foregroundStyle(AppTheme.primaryText)
                }
                Text("下次巡检：一级 \(canaryNextRunText.0) / 二级 \(canaryNextRunText.1) / 三级 \(canaryNextRunText.2)")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Text("后台巡检由系统择机执行，不保证准时；三级全量在后台很可能被中断，未完成会发通知请打开 App 补跑。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Text("三级全量测速在高峰期（19:30–次日 01:00）且配置禁用时顺延到高峰结束；也可手动执行，晚高峰期间手动执行需两次确认。手动执行与金丝雀开关挂钩：开关关着时按钮不可点。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Button(l3Running ? "L3 全量测速进行中…" : "手动执行 L3 全量测速") { requestManualLevel3() }
                    .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    .disabled(l3Running || !canary.enabled)
            }
        }
        .alert(
            l3PeakConfirmStage == 2 ? "再次确认" : "晚高峰期间不建议跑 L3",
            isPresented: Binding(
                get: { l3PeakConfirmStage != 0 },
                set: { if !$0 { l3PeakConfirmStage = 0 } }
            )
        ) {
            Button("取消", role: .cancel) { l3PeakConfirmStage = 0 }
            if l3PeakConfirmStage == 1 {
                Button("继续") {
                    // 先关掉第一个弹窗，隔一拍再开第二个，
                    // 保证两个弹窗不叠在一起（见 M28）。
                    l3PeakConfirmStage = 0
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        l3PeakConfirmStage = 2
                    }
                }
            } else {
                Button("确认执行", role: .destructive) {
                    l3PeakConfirmStage = 0
                    runManualLevel3()
                }
            }
        } message: {
            Text(l3PeakConfirmStage == 2
                 ? "请再次确认：晚高峰期间跑 L3 全量测速可能较慢、消耗较多流量，还可能影响你正在使用的网络。确定要执行吗？"
                 : "现在是晚高峰期间（19:30–次日 01:00），不建议跑 L3 全量测速。全量测速会占用较长时间和较多流量。")
        }
    }

    private var canaryNextRunText: (String, String, String) {
        guard canary.enabled else { return ("未启用", "未启用", "未启用") }
        let runs = SchedulerCalculation.nextCanaryRuns(from: Date(), config: canary)
        func text(_ date: Date?) -> String {
            guard let date else { return "—" }
            return Self.timeFormatter.string(from: date)
        }
        return (text(runs.level1), text(runs.level2), text(runs.level3))
    }

    /// 三级每日时间提交：解析 level3DailyTimesText（逗号分隔的 HH:mm）。
    /// 为空表示清除每日时间（只用间隔）；任一非法不保存，提示格式后
    /// 保留输入框原文本供修改；合法才规范化为 HH:mm、保存并重调度。
    /// 回车、失焦、页面消失都可能触发提交：算出的值与当前值一致且文本
    /// 已是规范化形式时直接返回，不重复保存/重调度，不碰 statusMessage，
    /// 避免重复提交导致提示乱跳。
    private func commitLevel3DailyTimes() {
        let raw = level3DailyTimesText.trimmingCharacters(in: .whitespacesAndNewlines)
        let newValue: [String]
        if raw.isEmpty {
            newValue = []
        } else {
            var parsed: [(hour: Int, minute: Int)] = []
            for token in raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                guard let time = SchedulerCalculation.parseDailyTime(token) else {
                    statusMessage = "时间格式应为 HH:mm，多个用逗号分隔"
                    return
                }
                parsed.append(time)
            }
            newValue = parsed.map { String(format: "%02d:%02d", $0.hour, $0.minute) }
        }
        let normalizedText = newValue.joined(separator: ",")
        if newValue == canary.level3DailyTimes && level3DailyTimesText == normalizedText {
            return
        }
        canary.level3DailyTimes = newValue
        level3DailyTimesText = normalizedText
        statusMessage = nil
        applyCanary()
    }

    /// 存 UserDefaults + 调 SchedulerService.scheduleCanary(config:) 提交/取消
    /// L1/L2/L3 后台任务（改配置即重调度；禁用时取消三个 identifier 的请求）。
    /// 启用时申请本地通知授权（L1/L2/L3 巡检与手动 L3 结果通知用）。
    /// 后台任务注册与执行回调由 AppState.setupBackgroundTasks() 在启动时注入。
    private func applyCanary() {
        if let data = try? JSONEncoder().encode(canary) {
            UserDefaults.standard.set(data, forKey: SchedulerService.canaryDefaultsKey)
        }
        schedulerService.scheduleCanary(config: canary)
        if canary.enabled {
            Task {
                _ = await schedulerService.requestNotificationAuthorization()
            }
        }
    }

    /// 手动执行 L3：先过门禁（在跑 / 冷却），拒绝只提示、不跑、不记状态；
    /// 再查晚高峰：非高峰直接跑，高峰弹两次系统确认框（见 canarySection 的
    /// .alert），两次都确认才跑，任一次取消都不跑。
    /// 挂钩（2026-12-09 用户决定）：按钮与金丝雀开关挂钩，开关关着时按钮禁用，
    /// 开开关后才能点手动 L3；运行中同样禁用。
    private func requestManualLevel3() {
        Task {
            switch await appState.canaryService.checkLevel3Manual(config: canary) {
            case .ready:
                break
            case .probeActive:
                await MainActor.run { statusMessage = "已有测速在跑，L3 未执行" }
                return
            case .coolingUntil(let until):
                let minutes = max(1, Int(ceil(until.timeIntervalSince(Date()) / 60)))
                await MainActor.run { statusMessage = "金丝雀冷却中，L3 未执行（剩余约 \(minutes) 分钟）" }
                return
            }
            let isPeak = CanaryPeakHours.isPeak(Date(), utcOffsetMinutes: canary.utcOffsetMinutes)
            await MainActor.run {
                if isPeak {
                    l3PeakConfirmStage = 1
                } else {
                    runManualLevel3()
                }
            }
        }
    }

    /// 真正跑手动 L3：经 AppState.runCanaryLevel3Manually 调
    /// CanaryService.runLevel3Manually（执行前再过一次门禁，确认期间状态可能已变）。
    /// 跑完按 L3 逻辑更新金丝雀状态；通过数低于最少保留数时由服务发通知。
    private func runManualLevel3() {
        guard !l3Running else { return }
        l3Running = true
        Task {
            let outcome = await appState.runCanaryLevel3Manually(canary: canary)
            await MainActor.run {
                l3Running = false
                switch outcome {
                case .completed:
                    statusMessage = "手动 L3 已完成"
                case .incomplete:
                    statusMessage = "手动 L3 未完成，请重试"
                case .cancelled:
                    statusMessage = "手动 L3 已取消"
                case .rejected:
                    statusMessage = "手动 L3 未执行"
                }
            }
        }
    }

    // MARK: - 通知（Telegram Bot）

    private var notifySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("通知").font(.headline).foregroundStyle(AppTheme.primaryText)
                SecureField("Bot Token", text: $telegramBotToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                TextField("Chat ID", text: $telegramChatID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                if telegramHasCredentials {
                    Text("Token 与 Chat ID 已保存在 Keychain 中；留空则沿用已保存的凭证。")
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                } else {
                    Text("Token 与 Chat ID 保存在 Keychain 中，不写入配置 JSON。")
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                }
                Button("测试通知") { testTelegram() }
                    .buttonStyle(.bordered).tint(AppTheme.accentEnd)
            }
        }
    }

    /// TelegramService.sendTestMessage() 发一条“CFST-GUI 测试消息”，回显真实返回。
    /// 只填了 Token / Chat ID 其中一个时拒绝测试：只存一半会丢掉另一半，
    /// 测的还是旧凭证（见 B26）；都留空则测已保存的凭证。
    private func testTelegram() {
        Task {
            let token = telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let chatID = telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty != chatID.isEmpty {
                await MainActor.run { statusMessage = "Token 与 Chat ID 需同时填写（或都留空沿用已保存的）" }
                return
            }
            if !token.isEmpty, !chatID.isEmpty {
                _ = TelegramService.saveCredentials(token: token, chatID: chatID)
                await MainActor.run { telegramHasCredentials = true }
            }
            guard TelegramService.hasCredentials() else {
                await MainActor.run { statusMessage = "Telegram 未配置：请填写 Bot Token 与 Chat ID" }
                return
            }
            do {
                let messageID = try await TelegramService.sendTestMessage()
                await MainActor.run {
                    telegramBotToken = ""
                    statusMessage = "Telegram 测试成功：消息已发送（message_id \(messageID)）"
                }
            } catch {
                await MainActor.run { statusMessage = "Telegram 测试失败：\(error.localizedDescription)" }
            }
        }
    }

    // MARK: - 安全

    private var securitySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("安全").font(.headline).foregroundStyle(AppTheme.primaryText)
                Text("WebDAV 密码存于 Keychain（KeychainService .webdavPassword），Telegram Token 与 Chat ID 存于 Keychain（TelegramService），GitHub PAT 存于 Keychain（.githubPAT）。密码与 Token 不写入配置 JSON、不打日志。")
                    .font(.subheadline).foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: - 存储

    private var storageSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("存储").font(.headline).foregroundStyle(AppTheme.primaryText)
                HStack {
                    Text("历史保留策略").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Text("30 天 / 上限 12000 条").font(.caption).foregroundStyle(AppTheme.secondaryText)
                }
                if let historyCount {
                    HStack {
                        Text("当前历史记录").foregroundStyle(AppTheme.primaryText)
                        Spacer()
                        Text("\(historyCount) 条").font(.caption).foregroundStyle(AppTheme.secondaryText)
                    }
                }
                Text("保留策略由 HistoryStore 固定（HistorySchema.retentionDays = 30，maxRecords = 12000），不可改。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                Button("清理历史记录") { clearHistory() }
                    .buttonStyle(.bordered).tint(AppTheme.danger)
            }
        }
    }

    /// HistoryStore.merge([])：按保留策略清理过期/超量记录，回显清理条数。
    private func clearHistory() {
        Task {
            do {
                let before = await HistoryStore.shared.query().count
                let (kept, warning) = try await HistoryStore.shared.merge([])
                let dropped = max(0, before - kept)
                await MainActor.run {
                    historyCount = kept
                    statusMessage = "已按保留策略清理历史：保留 \(kept) 条，超出上限删除 \(dropped) 条（30 天 / 12000 条）" + (warning.map { "。\($0)" } ?? "")
                }
            } catch {
                await MainActor.run { statusMessage = "清理历史失败：\(error.localizedDescription)" }
            }
        }
    }

    // MARK: - WebDAV

    private var webdavSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("WebDAV").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("WebDAV 地址", text: $webdavURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                TextField("用户名", text: $webdavUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                SecureField(webdavPasswordSaved ? "密码（已保存在 Keychain，留空沿用）" : "密码", text: $webdavPassword)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 10) {
                    Button("测试连接") { testWebDAV() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    Button("备份") { backupToWebDAV() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    Button("还原") { restoreFromWebDAV() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                }
                Text("备份文件：WebDAV 地址下的 cfst-gui-config.json（当前配置快照）。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    private var webdavRemoteFileURL: String? {
        let base = webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { return nil }
        return base + "/cfst-gui-config.json"
    }

    /// WebDAV 凭证：地址/用户名必填；密码优先取输入框，留空则取 Keychain 已保存的。
    /// 三者缺一即返回 nil，调用方提示未配置、不发起请求。
    private func webdavCredentials() -> (baseURL: String, username: String, password: String)? {
        let base = webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = webdavUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = webdavPassword.isEmpty
            ? (KeychainService.read(.webdavPassword) ?? "")
            : webdavPassword
        guard !base.isEmpty, !username.isEmpty, !password.isEmpty else { return nil }
        return (base, username, password)
    }

    /// 有输入的新密码先存 Keychain，地址/用户名存 UserDefaults。
    private func persistWebDAVSettings() {
        UserDefaults.standard.set(webdavURL, forKey: Self.webdavURLDefaultsKey)
        UserDefaults.standard.set(webdavUsername, forKey: Self.webdavUsernameDefaultsKey)
        if !webdavPassword.isEmpty {
            webdavPasswordSaved = KeychainService.save(webdavPassword, for: .webdavPassword)
        }
    }

    private func testWebDAV() {
        Task {
            guard let creds = webdavCredentials() else {
                await MainActor.run { statusMessage = "WebDAV 未配置：请填写地址、用户名与密码" }
                return
            }
            persistWebDAVSettings()
            do {
                _ = try await WebDAVService.shared.testConnection(
                    baseURL: creds.baseURL, username: creds.username, password: creds.password)
                await MainActor.run {
                    webdavPassword = ""
                    statusMessage = "WebDAV 连接成功：\(creds.baseURL)"
                }
            } catch {
                await MainActor.run { statusMessage = "WebDAV 测试失败：\(error.localizedDescription)" }
            }
        }
    }

    private func backupToWebDAV() {
        Task {
            guard let creds = webdavCredentials(), let remote = webdavRemoteFileURL else {
                await MainActor.run { statusMessage = "WebDAV 未配置：请填写地址、用户名与密码" }
                return
            }
            persistWebDAVSettings()
            do {
                // 先把当前配置落盘，再 PUT 配置文件。
                try await ConfigStore.shared.saveTyped(appState.config.normalized())
                let localURL = await ConfigStore.shared.configURL
                try await WebDAVService.shared.backup(
                    localFileURL: localURL, remoteURL: remote,
                    username: creds.username, password: creds.password)
                await MainActor.run {
                    webdavPassword = ""
                    statusMessage = "WebDAV 备份成功：\(remote)"
                }
            } catch {
                await MainActor.run { statusMessage = "WebDAV 备份失败：\(error.localizedDescription)" }
            }
        }
    }

    /// WebDAV 还原：先下到临时文件、解析校验通过后再覆盖现用配置，
    /// 垃圾文件不碰线上配置（见 B27）；成功后也刷新其他页可能过期
    /// 的状态（历史条数，见 M6）。
    private func restoreFromWebDAV() {
        Task {
            guard let creds = webdavCredentials(), let remote = webdavRemoteFileURL else {
                await MainActor.run { statusMessage = "WebDAV 未配置：请填写地址、用户名与密码" }
                return
            }
            persistWebDAVSettings()
            do {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cfst-gui-config-restore-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                _ = try await WebDAVService.shared.restore(
                    remoteURL: remote, localFileURL: tempURL,
                    username: creds.username, password: creds.password)
                let data = try Data(contentsOf: tempURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let envelope = try decoder.decode(ConfigSnapshotEnvelope<AppConfig>.self, from: data)
                guard envelope.schemaVersion == ConfigSchema.version else {
                    throw ConfigStoreError.malformed("schema_version 为 \(envelope.schemaVersion)")
                }
                let localURL = await ConfigStore.shared.configURL
                try data.write(to: localURL, options: [.atomic])
                let (snapshot, _) = try await ConfigStore.shared.loadTyped(AppConfig.self)
                let count = await HistoryStore.shared.query().count
                await MainActor.run {
                    appState.config = snapshot.normalized()
                    dohDomain = Self.defaultDoHTestDomain
                    webdavPassword = ""
                    historyCount = count
                    statusMessage = "WebDAV 还原成功，已重新加载配置"
                }
            } catch {
                await MainActor.run { statusMessage = "WebDAV 还原失败：\(error.localizedDescription)" }
            }
        }
    }

    // MARK: - 更新

    private var updateSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("更新").font(.headline).foregroundStyle(AppTheme.primaryText)
                Text("当前版本 \(appVersion)")
                    .foregroundStyle(AppTheme.primaryText)
                Text("工程内没有更新检查服务，不联网检查新版本。")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
    }

    // MARK: - 诊断

    private var diagnosticsSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("诊断").font(.headline).foregroundStyle(AppTheme.primaryText)
                // App Group 状态：读 SharedContainerService.lastResolutionError，
                // 有解析错误就直接显示报错文案，否则显示容器是否可用。
                if !appGroupStatusText.isEmpty {
                    Text(appGroupStatusText)
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                }
                HStack(spacing: 10) {
                    Button("刷新 App Group 状态") { refreshAppGroupStatus() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    Button("导出配置备份") { exportConfig() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    Button("查看 Worker 端点") { loadWorkerEndpoint() }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                }
                if let workerEndpointText {
                    Text("注入说明：整块复制（含首尾注释与最外层那对大括号），粘贴到 Worker 的 async fetch(request, env, ctx) { 的下一行。端点 /__gen204（延迟）与 /__speed（下载，mb=1~200，默认 50；Worker 设了 SPEED_TOKEN 时须带对 token）。")
                        .font(.caption).foregroundStyle(AppTheme.secondaryText)
                    Text(workerEndpointText)
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.secondaryText)
                        .lineLimit(12)
                    HStack(spacing: 10) {
                        Button("复制 Worker 端点") {
                            UIPasteboard.general.string = workerEndpointText
                            statusMessage = "Worker 端点已复制"
                        }
                        .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                        Button("分享 Worker 端点") { shareWorkerEndpoint() }
                            .buttonStyle(.bordered).tint(AppTheme.accentEnd)
                    }
                }
            }
        }
        .onAppear { refreshAppGroupStatus() }
    }

    /// App Group 状态：解析成功显示实际选中的组（运行时自动选的，不一定是
    /// 配置组），失败显示报错文案。只在进入诊断区和点刷新时解析一次，
    /// 不在 body 里每次算。
    private func refreshAppGroupStatus() {
        if let resolved = try? SharedContainerService.resolveContainer() {
            appGroupStatusText = "App Group：可用（\(resolved.group)）"
        } else if let error = SharedContainerService.lastResolutionError {
            appGroupStatusText = "App Group：\(error)"
        } else {
            appGroupStatusText = "App Group：不可用（未签名安装时可能不生效）"
        }
    }

    /// ConfigStore.exportZIP()：导出当前配置为 ZIP 并分享（无日志收集服务，不冒充诊断包）。
    private func exportConfig() {
        Task {
            do {
                let url = try await ConfigStore.shared.exportZIP()
                await MainActor.run {
                    shareItems = [url]
                    showShareSheet = true
                }
            } catch {
                await MainActor.run { statusMessage = "导出配置失败：\(error.localizedDescription)" }
            }
        }
    }

    /// 读取 Bundle 内 Resources/worker_endpoint.js（CFIP Worker 端点，本地资源；
    /// 该文件已在 project.pbxproj 的 Resources 构建阶段中）。
    private func loadWorkerEndpoint() {
        if let url = Bundle.main.url(forResource: "worker_endpoint", withExtension: "js", subdirectory: "Resources"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            workerEndpointText = text
        } else if let url = Bundle.main.url(forResource: "worker_endpoint", withExtension: "js"),
                  let text = try? String(contentsOf: url, encoding: .utf8) {
            workerEndpointText = text
        } else {
            workerEndpointText = nil
            statusMessage = "未找到 Bundle 内 Resources/worker_endpoint.js，请确认资源已加入 Target"
        }
    }

    private func shareWorkerEndpoint() {
        guard let workerEndpointText else { return }
        shareItems = [workerEndpointText]
        showShareSheet = true
    }
}

#Preview {
    SettingsView().environmentObject(AppState())
}
