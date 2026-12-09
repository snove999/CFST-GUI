// ResultsView.swift
// CFST-GUI — Results：结果列表（10 列信息，iOS 上用行卡片展示）、排序、筛选、
// 分页加载更多、导出、单地址重测、复制结果。
// 数据来自 AppState.results（[ProbeRow]）；历史来自 HistoryStore；
// 导出走 CSVExporter；GitHub 导出走 GitHubExportService。

import Foundation
import SwiftUI
import UIKit

/// 时间范围：本次结果 / 历史记录。
enum ResultsTimeRange: String, CaseIterable, Identifiable {
    case current = "本次"
    case history = "历史"

    var id: String { rawValue }
}

struct ResultsView: View {
    @EnvironmentObject private var appState: AppState

    @State private var timeRange: ResultsTimeRange = .current
    @State private var ipFilter: String = ""
    @State private var countryFilter: String = "全部"
    @State private var visibleCount: Int = 50
    @State private var copiedMessage: String? = nil
    @State private var isExporting: Bool = false
    @State private var showShareSheet: Bool = false
    @State private var shareItems: [Any] = []
    @State private var historyRows: [ProbeRow] = []
    /// 历史记录里无法解析的判定原文（row.id → 原始 verdict 字符串）：
    /// 旧数据里可能有未知判定值，不冒充成“超时”，卡片/复制/导出直接显示原文（见 M11）。
    @State private var unknownVerdicts: [UUID: String] = [:]
    @State private var isLoadingHistory: Bool = false
    @State private var retestingAddress: String? = nil

    private let pageSize = 50

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            VStack(spacing: 12) {
                GradientTitleText(text: "测速结果", font: .title2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                timeRangeSection
                filterSection
                sortSection
                exportSection
                resultsList
                loadMoreSection
            }
            .padding()
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(activityItems: shareItems)
        }
        .onAppear { copiedMessage = nil }
        .onChange(of: appState.taskState) { _, _ in copiedMessage = nil }
        .onChange(of: timeRange) { _, newRange in
            visibleCount = pageSize
            // 切范围时清空筛选：旧范围的值在新范围里可能不存在，
            // 留着会筛出空列表还看不出原因（见 L7）。
            ipFilter = ""
            countryFilter = "全部"
            if newRange == .history {
                Task { await loadHistory() }
            }
        }
        .onChange(of: ipFilter) { _, _ in visibleCount = pageSize }
        .onChange(of: countryFilter) { _, _ in visibleCount = pageSize }
    }

    // MARK: 时间范围

    private var timeRangeSection: some View {
        CardView {
            Picker("时间范围", selection: $timeRange) {
                ForEach(ResultsTimeRange.allCases) { range in
                    Text(range.rawValue).tag(range)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    // MARK: 筛选

    /// 当前数据源里的国家去重（排序后）做选择器；"全部"表示不过滤。
    private var countries: [String] {
        Array(Set(sourceRows.compactMap { $0.country }.filter { !$0.isEmpty })).sorted()
    }

    private var filterSection: some View {
        CardView {
            VStack(spacing: 8) {
                TextField("按 IP 筛选", text: $ipFilter)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("国家").foregroundStyle(AppTheme.secondaryText)
                    Spacer()
                    Picker("国家", selection: $countryFilter) {
                        Text("全部").tag("全部")
                        ForEach(countries, id: \.self) { country in
                            Text(country).tag(country)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
        }
    }

    // MARK: 排序（与 config.cfip.sortBy 联动）

    /// 排序选择即改 config.cfip.sortBy 并持久化。
    private var sortBinding: Binding<ProbeSortOrder> {
        Binding(
            get: { appState.config.cfip.sortBy },
            set: { order in
                appState.config.cfip.sortBy = order
                Task { await appState.saveConfig() }
            }
        )
    }

    private func sortLabel(_ order: ProbeSortOrder) -> String {
        switch order {
        case .speed: return "速度"
        case .delay: return "延迟"
        }
    }

    private var sortSection: some View {
        CardView {
            HStack {
                Text("排序").foregroundStyle(AppTheme.secondaryText)
                Picker("排序", selection: sortBinding) {
                    ForEach(ProbeSortOrder.allCases, id: \.self) { order in
                        Text(sortLabel(order)).tag(order)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .disabled(timeRange == .history)
        .opacity(timeRange == .history ? 0.5 : 1)
    }

    // MARK: 导出

    private var exportSection: some View {
        CardView {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button("导出 CSV") { exportCSV() }
                        .buttonStyle(PrimaryGradientButtonStyle())
                    Button("导出 GitHub") { exportGitHub() }
                        .buttonStyle(PrimaryGradientButtonStyle())
                }
                HStack(spacing: 10) {
                    Button("复制全部结果") { copyAllResults() }
                        .buttonStyle(.bordered)
                        .tint(AppTheme.accentEnd)
                }
                if isLoadingHistory {
                    ProgressView().tint(AppTheme.accentEnd)
                }
                if let copiedMessage {
                    Text(copiedMessage).font(.caption).foregroundStyle(AppTheme.secondaryText)
                }
            }
        }
    }

    // MARK: 数据源与筛选/排序

    /// 本次用 appState.results；历史用 HistoryStore 读到的记录（已按时间倒序）。
    private var sourceRows: [ProbeRow] {
        timeRange == .current ? appState.results : historyRows
    }

    private var displayedRows: [ProbeRow] {
        let ipNeedle = ipFilter.trimmingCharacters(in: .whitespaces).lowercased()
        var rows = sourceRows.filter { row in
            (ipNeedle.isEmpty || row.ip.lowercased().contains(ipNeedle)) &&
            (countryFilter == "全部" || (row.country ?? "") == countryFilter)
        }
        // 历史按时间倒序展示（HistoryStore.query 已排好），不重排；
        // 本次结果按 config.cfip.sortBy 排序。
        if timeRange == .current {
            rows = sortRows(rows, by: appState.config.cfip.sortBy)
        }
        return rows
    }

    /// 与 ProbeEngine.sortRows 一致：速度高→低（同速延迟低→高），
    /// 延迟低→高（同延迟速度高→低）；缺失值排最后。
    private func sortRows(_ rows: [ProbeRow], by order: ProbeSortOrder) -> [ProbeRow] {
        rows.sorted { a, b in
            switch order {
            case .speed:
                let aSpeed = a.downloadMbps ?? -1
                let bSpeed = b.downloadMbps ?? -1
                if aSpeed != bSpeed { return aSpeed > bSpeed }
                let aDelay = a.delayMs ?? .greatestFiniteMagnitude
                let bDelay = b.delayMs ?? .greatestFiniteMagnitude
                if aDelay != bDelay { return aDelay < bDelay }
                return a.ip < b.ip
            case .delay:
                let aDelay = a.delayMs ?? .greatestFiniteMagnitude
                let bDelay = b.delayMs ?? .greatestFiniteMagnitude
                if aDelay != bDelay { return aDelay < bDelay }
                let aSpeed = a.downloadMbps ?? -1
                let bSpeed = b.downloadMbps ?? -1
                if aSpeed != bSpeed { return aSpeed > bSpeed }
                return a.ip < b.ip
            }
        }
    }

    // MARK: 结果列表（行卡片，含 10 列信息）

    private var resultsList: some View {
        Group {
            if displayedRows.isEmpty {
                CardView {
                    Text(timeRange == .history && isLoadingHistory ? "历史加载中…" : "暂无结果")
                        .foregroundStyle(AppTheme.secondaryText)
                        .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(Array(displayedRows.prefix(visibleCount).enumerated()), id: \.element.id) { index, row in
                            resultCard(row, index: index)
                        }
                    }
                }
            }
        }
    }

    /// 一行卡片展示 10 列：# / IP / 端口 / 机房 / 国家 / 状态码 / 延迟 / 速度 / 收到 / 判定。
    private func resultCard(_ row: ProbeRow, index: Int) -> some View {
        let isRetesting = retestingAddress == row.address
        return CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("#\(index + 1)").font(.caption).foregroundStyle(AppTheme.secondaryText)
                    Text(row.ip).font(.headline).foregroundStyle(AppTheme.primaryText)
                    Text(":\(row.port)").foregroundStyle(AppTheme.secondaryText)
                    Spacer()
                    Text(verdictText(for: row))
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(row.verdict.isPassed ? AppTheme.success.opacity(0.25) : AppTheme.danger.opacity(0.25))
                        .clipShape(Capsule())
                        .foregroundStyle(AppTheme.primaryText)
                }
                HStack(spacing: 12) {
                    infoChip(label: "机房", value: row.colo ?? "-")
                    infoChip(label: "国家", value: row.country ?? "-")
                    infoChip(label: "状态码", value: row.statusCode.map(String.init) ?? "-")
                }
                HStack(spacing: 12) {
                    infoChip(label: "延迟", value: row.delayMs.map { String(format: "%.0f ms", $0) } ?? "-")
                    infoChip(label: "速度", value: row.downloadMbps.map { String(format: "%.2f MB/s", $0) } ?? "-")
                    infoChip(label: "收到", value: formatBytes(row.receivedBytes))
                }
                if let note = row.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                }
                HStack(spacing: 10) {
                    Button(isRetesting ? "重测中…" : "重测") { retest(row) }
                        .buttonStyle(.bordered)
                        .tint(AppTheme.accentEnd)
                        .disabled(isRetesting)
                    Button("复制") { copyRow(row) }
                        .buttonStyle(.bordered)
                        .tint(AppTheme.accentEnd)
                }
            }
        }
    }

    /// 判定显示文案：历史记录里有未知判定值时显示原文（如“未知：xxx”），
    /// 不冒充成“超时”（见 M11）；本次结果直接用 verdict.displayText。
    private func verdictText(for row: ProbeRow) -> String {
        if let raw = unknownVerdicts[row.id] {
            return "未知：\(raw)"
        }
        return row.verdict.displayText
    }

    private func infoChip(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption).foregroundStyle(AppTheme.secondaryText)
            Text(value).font(.caption).foregroundStyle(AppTheme.primaryText)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.2f MB", Double(bytes) / (1024 * 1024))
    }

    // MARK: 分页加载更多

    private var loadMoreSection: some View {
        Group {
            if displayedRows.count > visibleCount {
                Button("加载更多（\(visibleCount)/\(displayedRows.count)）") {
                    visibleCount += pageSize
                }
                .buttonStyle(PrimaryGradientButtonStyle())
            }
        }
    }

    // MARK: - 历史

    private func loadHistory() async {
        isLoadingHistory = true
        let stored = await HistoryStore.shared.query()
        var unknowns: [UUID: String] = [:]
        historyRows = stored.map { record in
            let row = Self.probeRow(from: record)
            if ProbeVerdictReason(rawValue: record.verdict) == nil {
                unknowns[row.id] = record.verdict
            }
            return row
        }
        unknownVerdicts = unknowns
        isLoadingHistory = false
    }

    /// StoredHistoryRecord → ProbeRow：写入时缺失值记为 0/"" 哨兵，
    /// 这里还原为 nil；verdict 按 rawValue 解析。解析失败的未知值不在
    /// 这里冒充成 .timeout——调用方把原文记进 unknownVerdicts，
    /// 卡片/复制/导出显示“未知：原文”，枚举值本身只影响是否计入通过
    /// （未知值不计入通过，与 .timeout 一致）。
    private static func probeRow(from record: StoredHistoryRecord) -> ProbeRow {
        ProbeRow(
            ip: record.ip,
            port: record.port,
            colo: record.colo.isEmpty ? nil : record.colo,
            country: record.country.isEmpty ? nil : record.country,
            statusCode: record.statusCode == 0 ? nil : record.statusCode,
            delayMs: record.delayMs <= 0 ? nil : record.delayMs,
            downloadMbps: record.downloadMbps <= 0 ? nil : record.downloadMbps,
            receivedBytes: record.receivedBytes,
            verdict: ProbeVerdictReason(rawValue: record.verdict) ?? .timeout
        )
    }

    // MARK: - 操作

    private func retest(_ row: ProbeRow) {
        retestingAddress = row.address
        Task {
            await appState.retestRow(row)
            retestingAddress = nil
        }
    }

    private func copyRow(_ row: ProbeRow) {
        let text = "\(row.address) \(row.colo ?? "-") \(row.country ?? "-") " +
            "\(row.statusCode.map(String.init) ?? "-") " +
            "\(row.delayMs.map { String(format: "%.0f", $0) } ?? "-")ms " +
            "\(row.downloadMbps.map { String(format: "%.2f", $0) } ?? "-")MB/s " +
            "\(formatBytes(row.receivedBytes)) \(verdictText(for: row))"
        UIPasteboard.general.string = text
        copiedMessage = "已复制：\(row.address)"
    }

    /// ProbeRow → CSVExporter 输入：colo/country 缺失填 ""，statusCode 缺失填 0，
    /// delayMs/downloadMbps 缺失填 -1，verdict 用 rawValue；未知判定写原文。
    private func exportRows(from rows: [ProbeRow]) -> [ExportRow] {
        rows.map { row in
            (
                ip: row.ip,
                port: row.port,
                colo: row.colo ?? "",
                country: row.country ?? "",
                statusCode: row.statusCode ?? 0,
                delayMs: row.delayMs ?? -1,
                downloadMbps: row.downloadMbps ?? -1,
                receivedBytes: row.receivedBytes,
                verdict: unknownVerdicts[row.id] ?? row.verdict.rawValue
            )
        }
    }

    private func copyAllResults() {
        let rows = displayedRows
        UIPasteboard.general.string = CSVExporter.csvString(rows: exportRows(from: rows))
        copiedMessage = "已复制 \(rows.count) 条结果（CSV）"
    }

    /// CSV 导出是同步调用：isExporting 在这里守不住任何东西（按钮点第二次
    /// 也进不来同步函数体），删掉这处，isExporting 只留给异步的 GitHub 导出用（见 M4）。
    private func exportCSV() {
        do {
            let rows = exportRows(from: displayedRows)
            let url = try CSVExporter.exportCSV(rows: rows)
            appState.appendActivity(title: "导出 CSV", detail: "\(rows.count) 条，\(url.lastPathComponent)")
            copiedMessage = "已导出 \(rows.count) 条：\(url.lastPathComponent)"
            shareItems = [url]
            showShareSheet = true
        } catch {
            copiedMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    /// GitHub 导出目标：读 appState.config.github + Keychain PAT，
    /// 复用 GitHubExportService.configuredTarget；owner/repo/PAT 均非空
    /// 才返回目标，否则 nil，调用方只显示“未配置仓库/Token”、不发起请求。
    private var gitHubTarget: GitHubExportTarget? {
        GitHubExportService.configuredTarget(
            github: appState.config.github,
            personalAccessToken: KeychainService.read(.githubPAT)
        )
    }

    private func exportGitHub() {
        guard !isExporting else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                guard let token = KeychainService.read(.githubPAT), !token.isEmpty,
                      let target = gitHubTarget else {
                    throw GitHubExportError.invalidInput("未配置仓库/Token")
                }
                let csv = CSVExporter.csvString(rows: exportRows(from: displayedRows))
                let topN = GitHubExportService.topNCSV(csv, topN: appState.config.github.topN)
                let url = try await GitHubExportService.shared.exportCSV(
                    csvText: topN, target: target, personalAccessToken: token
                )
                appState.appendActivity(title: "导出 GitHub", detail: url)
                copiedMessage = "已导出到 GitHub：\(url)"
            } catch {
                copiedMessage = "GitHub 导出失败：\(error.localizedDescription)"
            }
        }
    }

}

#Preview {
    ResultsView().environmentObject(AppState())
}
