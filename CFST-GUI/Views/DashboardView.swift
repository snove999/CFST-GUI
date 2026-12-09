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
    @State private var advancedExpanded: Bool = false

    // 高级折叠：可接受状态码（文本解析后写 config.cfip.acceptableCodes）。
    @State private var acceptableCodes: String = ""
    @State private var acceptableCodesError: String? = nil

    /// 域名输入框直接绑定 config.cfip.domain：初始值即配置值，改动即写回。
    private var domainBinding: Binding<String> {
        Binding(
            get: { appState.config.cfip.domain },
            set: { appState.config.cfip.domain = $0 }
        )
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
            if acceptableCodes.isEmpty {
                acceptableCodes = appState.config.cfip.acceptableCodes
                    .map(String.init).joined(separator: ",")
            }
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
                .onChange(of: speedMode) { _, newMode in
                    newMode.apply(to: &appState.config)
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
                    Text("\(appState.results.count) / \(appState.summary.total)")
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
                        .onChange(of: acceptableCodes) { _, newValue in
                            applyAcceptableCodes(newValue)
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

    /// 解析可接受状态码文本并写回 config.cfip.acceptableCodes；
    /// 解析失败显示错误，不静默丢弃。
    private func applyAcceptableCodes(_ text: String) {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let codes = parts.compactMap { Int($0) }
        guard !parts.isEmpty, codes.count == parts.count else {
            acceptableCodesError = "解析失败：仅支持逗号分隔的数字，例如 200,301,302"
            return
        }
        acceptableCodesError = nil
        appState.config.cfip.acceptableCodes = codes
    }
}

#Preview {
    DashboardView().environmentObject(AppState())
}
