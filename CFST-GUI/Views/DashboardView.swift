// DashboardView.swift
// CFST-GUI — Dashboard：启动/暂停/恢复/取消、进度、摘要、活动流、实时测速行、
// 域名输入、测速方式选择、高级折叠。
// 全部字段接 AppState 真实状态与 AppConfig 真实配置。

import Foundation
import SwiftUI

// MARK: - 测速方式

enum SpeedTestMode: String, CaseIterable, Identifiable {
    case realPath = "真实路径"
    case builtinStatic = "内置静态源"
    case auto = "自动"

    var id: String { rawValue }

    /// 测速方式说明（展示用）。
    var description: String {
        switch self {
        case .realPath: return "使用真实路径测速，上游配置保持不变"
        case .builtinStatic: return "上游切换为 dl 静态源（dl.google.com）"
        case .auto: return "自动选择测速源，上游配置保持不变"
        }
    }

    /// 把选择映射到真实配置。realPath / auto 不动 upstream；
    /// builtinStatic 把 config.cfip.upstream 置为 .dl。
    func apply(to config: inout AppConfig) {
        switch self {
        case .realPath, .auto:
            break
        case .builtinStatic:
            config.cfip.upstream = .dl
        }
    }
}

// MARK: - Dashboard

struct DashboardView: View {
    @EnvironmentObject private var appState: AppState

    @State private var domainError: String? = nil
    @State private var speedMode: SpeedTestMode = .auto
    /// 切到内置静态源之前的上游：切回时恢复它（见 B9）。
    @State private var previousUpstream: CFIPUpstreamMode? = nil
    @State private var advancedExpanded: Bool = false

    // 高级折叠：可接受状态码（本地编辑，提交/失焦时才写 config.cfip.acceptableCodes）。
    @State private var acceptableCodes: String = ""
    @State private var acceptableCodesError: String? = nil
    @FocusState private var acceptableCodesFocused: Bool

    /// 域名输入框直接绑定 config.cfip.domain：初始值即配置值，改动即写回并保存。
    private var domainBinding: Binding<String> {
        Binding(
            get: { appState.config.cfip.domain },
            set: {
                appState.config.cfip.domain = $0
                Task { await appState.saveConfig() }
            }
        )
    }

    /// 从配置同步测速方式：上游是 .dl 即内置静态源，否则保持当前选择
    /// （realPath 与 auto 行为相同，只纠正不一致的状态，不乱改用户选择）。
    private func syncSpeedModeFromConfig() {
        if appState.config.cfip.upstream == .dl {
            speedMode = .builtinStatic
        } else if speedMode == .builtinStatic {
            speedMode = .auto
        }
    }

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GradientTitleText(text: "CFST-GUI")
                    Text("Cloudflare IP 测速")
                        .foregroundStyle(AppTheme.secondaryText)

                    domainSection
                    modeSection
                    controlsSection
                    progressSection
                    summarySection
                    speedRowSection
                    activitySection
                    advancedSection
                }
                .padding()
            }
        }
        .onAppear {
            // 每次出现都从配置重同步本地镜像：WebDAV 还原 / Settings 改动后
            // 不留过期值（见 M6）。
            acceptableCodes = appState.config.cfip.acceptableCodes
                .map(String.init).joined(separator: ",")
            syncSpeedModeFromConfig()
        }
        .onChange(of: appState.config.cfip.upstream) { _, _ in
            // Settings 改了上游时同步测速方式；本页自己切上游时映射是幂等的。
            syncSpeedModeFromConfig()
        }
    }

    // MARK: 域名输入（必填）

    private var domainSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text("测速域名").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("例如 speed.cloudflare.com", text: domainBinding)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: appState.config.cfip.domain) { _, newValue in
                        if !newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                            domainError = nil
                        }
                    }
                if let domainError {
                    Text(domainError)
                        .font(.caption)
                        .foregroundStyle(AppTheme.danger)
                }
                Text("域名为必填项，未填写无法启动测速。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: 测速方式

    private var modeSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text("测速方式").font(.headline).foregroundStyle(AppTheme.primaryText)
                Picker("测速方式", selection: $speedMode) {
                    ForEach(SpeedTestMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: speedMode) { oldMode, newMode in
                    // 切到内置静态源：记下当前上游再置 .dl；切回时恢复记下的上游
                    // （若期间上游已被别处改掉，就不恢复，避免覆盖别人的改动）。
                    // 改动即保存（见 B10）。
                    if newMode == .builtinStatic {
                        previousUpstream = appState.config.cfip.upstream
                        appState.config.cfip.upstream = .dl
                    } else if oldMode == .builtinStatic, appState.config.cfip.upstream == .dl {
                        appState.config.cfip.upstream = previousUpstream ?? .gvt1n0
                    }
                    Task { await appState.saveConfig() }
                }
                Text(speedMode.description)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: 启动 / 暂停 / 恢复 / 取消

    private var controlsSection: some View {
        VStack(spacing: 10) {
            Button("启动测速") { startTapped() }
                .buttonStyle(PrimaryGradientButtonStyle(isEnabled: canStart))
                .disabled(!canStart)
            HStack(spacing: 10) {
                Button("暂停") { Task { await appState.pauseProbe() } }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: appState.isRunning && !appState.isPaused))
                    .disabled(!appState.isRunning || appState.isPaused)
                Button("恢复") { Task { await appState.resumeProbe() } }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: appState.isPaused))
                    .disabled(!appState.isPaused)
                Button("取消") { Task { await appState.cancelProbe() } }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: appState.isRunning || appState.isPaused))
                    .disabled(!appState.isRunning && !appState.isPaused)
            }
            Text("状态：\(appState.taskState.rawValue)")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryText)
            if !appState.statusMessage.isEmpty {
                Text(appState.statusMessage)
                    .font(.caption)
                    .foregroundStyle(AppTheme.danger)
            }
        }
    }

    private var canStart: Bool {
        !appState.isRunning && !appState.config.cfip.domain.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func startTapped() {
        let trimmed = appState.config.cfip.domain.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            domainError = "请填写测速域名（必填）"
            return
        }
        domainError = nil
        speedMode.apply(to: &appState.config)
        Task { await appState.startProbe(domain: trimmed) }
    }

    // MARK: 进度条

    private var progressSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("测速进度").font(.headline).foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    // 总数取 .progress 事件带来的 progressTotal（summary.total
                    // 只在完成时才置好，进行中会显示 "N / 0"，见 B8）。
                    Text("\(appState.results.count) / \(appState.progressTotal > 0 ? appState.progressTotal : appState.summary.total)")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryText)
                }
                ProgressView(value: appState.progress)
                    .tint(AppTheme.accentEnd)
                Text("\(Int(appState.progress * 100))%")
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: 摘要卡片

    private var summarySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("摘要").font(.headline).foregroundStyle(AppTheme.primaryText)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    summaryCell(title: "Total", value: "\(appState.summary.total)")
                    summaryCell(title: "Passed", value: "\(appState.summary.passed)")
                    summaryCell(title: "Failed", value: "\(appState.summary.failed)")
                    summaryCell(title: "Skipped", value: "\(appState.summary.skipped)")
                    summaryCell(title: "Processed", value: "\(appState.results.count)")
                    summaryCell(title: "平均延迟", value: formattedDelay(appState.summary.averageDelayMs))
                    summaryCell(title: "最优 IP", value: appState.summary.bestIP ?? "-")
                    summaryCell(title: "最优速度", value: formattedSpeed(appState.summary.bestSpeedMbps))
                }
            }
        }
    }

    private func summaryCell(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.bold()).foregroundStyle(AppTheme.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(AppTheme.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func formattedDelay(_ ms: Double?) -> String {
        guard let ms else { return "-" }
        return String(format: "%.0f ms", ms)
    }

    // MARK: 实时测速行

    private var speedRowSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text("实时测速详情").font(.headline).foregroundStyle(AppTheme.primaryText)
                speedRow(label: "平均速度", value: formattedSpeed(appState.averageSpeedMbps))
                speedRow(label: "当前速度", value: formattedSpeed(appState.currentSpeedMbps))
                speedRow(label: "机房", value: appState.currentColo.isEmpty ? "-" : appState.currentColo)
                speedRow(label: "IP", value: appState.currentIP.isEmpty ? "-" : appState.currentIP)
                if !appState.currentSpeedURL.isEmpty {
                    speedRow(label: "测速地址", value: appState.currentSpeedURL)
                }
            }
        }
    }

    private func speedRow(label: String, value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(AppTheme.secondaryText)
            Spacer()
            Text(value).foregroundStyle(AppTheme.primaryText).fontWeight(.medium)
        }
        .font(.subheadline)
    }

    private func formattedSpeed(_ mbps: Double?) -> String {
        guard let mbps else { return "-" }
        return String(format: "%.2f MB/s", mbps)
    }

    // MARK: 活动流

    private var activitySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                Text("活动流").font(.headline).foregroundStyle(AppTheme.primaryText)
                if appState.activity.isEmpty {
                    Text("暂无活动").font(.subheadline).foregroundStyle(AppTheme.secondaryText)
                } else {
                    ForEach(appState.activity.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).foregroundStyle(AppTheme.primaryText)
                            if !entry.detail.isEmpty {
                                Text(entry.detail).font(.caption).foregroundStyle(AppTheme.secondaryText)
                            }
                            Text(entry.time, style: .time)
                                .font(.caption2)
                                .foregroundStyle(AppTheme.secondaryText)
                        }
                        Divider().background(AppTheme.cardBorder)
                    }
                }
            }
        }
    }

    // MARK: 高级折叠

    private var advancedSection: some View {
        CardView {
            DisclosureGroup("高级设置", isExpanded: $advancedExpanded) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("CFIP 固定走 Worker /__speed，Host/路径由域名决定。")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryText)
                    Text("TLS 由引擎按 SNI 限定处理，不由界面开关。")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryText)
                    TextField("可接受状态码（逗号分隔）", text: $acceptableCodes)
                        .textFieldStyle(.roundedBorder)
                        .focused($acceptableCodesFocused)
                        .onSubmit { commitAcceptableCodes() }
                        .onChange(of: acceptableCodesFocused) { _, focused in
                            if !focused { commitAcceptableCodes() }
                        }
                    if let acceptableCodesError {
                        Text(acceptableCodesError)
                            .font(.caption)
                            .foregroundStyle(AppTheme.danger)
                    }
                }
                .padding(.top, 8)
            }
            .foregroundStyle(AppTheme.primaryText)
        }
    }

    /// 提交可接受状态码：只在回车 / 失焦时写回配置，输入中不写半成品
    /// （见 M5）；清空视为放弃本次编辑，恢复当前配置值，不报错。
    private func commitAcceptableCodes() {
        let text = acceptableCodes.trimmingCharacters(in: .whitespaces)
        if text.isEmpty {
            acceptableCodesError = nil
            acceptableCodes = appState.config.cfip.acceptableCodes
                .map(String.init).joined(separator: ",")
            return
        }
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let codes = parts.compactMap { Int($0) }
        guard codes.count == parts.count else {
            acceptableCodesError = "解析失败：仅支持逗号分隔的数字，例如 200,301,302"
            return
        }
        acceptableCodesError = nil
        acceptableCodes = codes.map(String.init).joined(separator: ",")
        appState.config.cfip.acceptableCodes = codes
        Task { await appState.saveConfig() }
    }
}

#Preview {
    DashboardView().environmentObject(AppState())
}
