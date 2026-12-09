// ContentView.swift
// CFST-GUI — App 入口：4 个 Tab + 共享 AppState + 深紫色主题。
// AppState 是真实状态机：持有 ProbeEngine，按 ProbeEvent 更新状态，
// 配置经 ConfigStore 持久化，完成时把结果写入 HistoryStore。

import Foundation
import SwiftUI

// MARK: - 任务状态

enum ProbeTaskState: String, CaseIterable {
    case idle = "空闲"
    case running = "测速中"
    case paused = "已暂停"
    case done = "已完成"
    case cancelled = "已取消"
    case failed = "失败"
}

struct ActivityEntry: Identifiable, Hashable {
    let id = UUID()
    var time: Date = Date()
    var title: String
    var detail: String = ""
}

// MARK: - AppState（真实状态机）

/// 全 App 共享状态。
/// 引擎：`ProbeEngine`（actor），经 `run(domain:entries:probe:cfip:)` 返回的
/// AsyncStream<ProbeEvent> 驱动；配置：`ConfigStore` 强类型快照；
/// 历史：完成时经 `HistoryStore.merge` 写入。
@MainActor
final class AppState: ObservableObject {
    @Published var config: AppConfig = AppConfig.default()
    @Published var entries: [SourceEntry] = []
    @Published var profiles: [SourceProfile] = []
    @Published var activeProfileID: UUID? = nil
    /// 本次分享导入的计数摘要（如“提取 94 条，成功导入 94 条”）；无分享文件时为 nil。
    @Published var lastShareImportSummary: String? = nil

    /// 活动档案 ID 的 UserDefaults 键（存 UUID 字符串）。
    static let activeProfileIDDefaultsKey = "cfst.activeProfileID"
    @Published var results: [ProbeRow] = []
    @Published var summary = ProbeSummary()
    @Published var taskState: ProbeTaskState = .idle
    @Published var isRunning: Bool = false
    @Published var progress: Double = 0 // 0...1
    /// .progress 事件带来的本轮总数（summary.total 只在完成时才置好，见 B8）。
    @Published var progressTotal: Int = 0
    @Published var activity: [ActivityEntry] = []
    @Published var averageSpeedMbps: Double? = nil
    @Published var currentSpeedMbps: Double? = nil
    @Published var currentSpeedURL: String = ""
    @Published var currentColo: String = ""
    @Published var currentIP: String = ""
    @Published var statusMessage: String = ""

    var isPaused: Bool { taskState == .paused }

    private let engine = ProbeEngine()
    private var consumeTask: Task<Void, Never>?
    private var isImportingShareFiles = false
    /// 启动加载进行中（loadInitialState ①–③ 步）：此期间 scenePhase 的
    /// 前台导入必须跳过，等 loadInitialState 自己在最后一步做导入（见 B1）。
    private(set) var isLoadingInitialState = false
    /// 已导入但删不掉的分享文件（相对路径）：只记一次，下次启动前不再重复处理，
    /// 避免每次回到前台都重新导入一遍（见 M1）。
    private var failedConsumePaths: Set<String> = []

    // MARK: - 后台任务（通用后台刷新 + 金丝雀 L1/L2/L3）

    /// 后台服务实例由 AppState 持有（@StateObject 生命周期稳定）：
    /// ContentView 每次 body 重算都会重建 View 结构体，服务放 View 里
    /// 会被反复重建，放 AppState 内只创建一次。
    let schedulerService = SchedulerService()
    let canaryService = CanaryService()

    /// App 启动时调一次（ContentView .task 在 loadInitialState() 之后调）：
    /// 注册通用后台刷新 + 三级金丝雀后台任务，注入执行回调。
    /// - onRefreshTask（通用后台刷新机制）：定时任务已删除，当前无定时功能
    ///   经此回调跑测速；触发时仅确认完成，不自动重排（无定时配置可供参考，
    ///   不编造间隔）。机制本身保留，供需要后台唤醒的调用方使用。
    /// - onCanaryTask：按 identifier 对应的 level 分发到 CanaryService 执行，
    ///   跑完按当前金丝雀配置重调度（三级）。
    /// - onFullRun：跑一次完整整轮并回填摘要。manual=false（后台排期的 L3）
    ///   在后台预算内最多等 25 秒；manual=true（手动执行的 L3，前台）
    ///   等整轮结束，无上限；取消时提前退出。
    func setupBackgroundTasks() {
        let scheduler = schedulerService
        let canary = canaryService
        scheduler.registerBackgroundTask()
        scheduler.registerCanaryTasks()
        canary.isProbeActive = { [weak self] in
            guard let self else { return false }
            return await self.isRunning
        }
        canary.onFullRun = { [weak self] manual in
            guard let self else { return CanaryFullRunResult(passed: 0, total: 0, completed: false) }
            let domain = await self.config.cfip.domain
            let entriesEmpty = await self.entries.isEmpty
            guard !domain.isEmpty, !entriesEmpty else {
                return CanaryFullRunResult(passed: 0, total: 0, completed: false)
            }
            await self.startProbe(domain: domain)
            if manual {
                // 前台手动 L3：等整轮结束，无后台预算上限。
                while await self.isRunning {
                    if Task.isCancelled { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            } else {
                // 后台 L3：后台预算约 30 秒，最多等 25 秒，超时按未完成回填，
                // 由 CanaryService 发通知请用户打开 App 补跑。
                for _ in 0..<25 {
                    let running = await self.isRunning
                    if !running { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            let summary = await self.summary
            // 完成以 taskState 为准，不以 !isRunning 猜：用户在 Dashboard 点取消
            // 时 isRunning 已为 false，之前会被误判为“完成”。
            let state = await self.taskState
            return CanaryFullRunResult(
                passed: summary.passed, total: summary.total,
                completed: state == .done, cancelled: state == .cancelled
            )
        }
        scheduler.onRefreshTask = { () async -> Bool in
            // 通用定时任务已删除，refresh 机制保留：触发时仅确认完成。
            return true
        }
        scheduler.onCanaryTask = { [weak self, scheduler, canary] level in
            guard let self else { return false }
            let config = SchedulerService.loadCanaryConfig()
            guard config.enabled else { return true }
            let appConfig = await self.config
            // 金丝雀后台巡检恒跳过正在跑的测速（原通用定时任务的
            // skipIfActive 字段已随定时任务删除，此处不再从配置读）。
            let finished = await canary.run(
                level: level, config: config,
                probe: appConfig.probe, cfip: appConfig.cfip, skipIfActive: true
            )
            scheduler.scheduleCanary(config: config)
            return finished
        }
    }

    /// 手动执行 L3 全量测速（Settings 金丝雀区按钮调用）。
    /// 门禁（在跑/冷却）与整轮执行都在 CanaryService.runLevel3Manually 内；
    /// 晚高峰两次确认在调用方（SettingsView）完成后再调本方法，本方法不做弹窗。
    func runCanaryLevel3Manually(canary: CanaryConfig) async -> Level3ManualOutcome {
        await canaryService.runLevel3Manually(config: canary, probe: config.probe, cfip: config.cfip)
    }

    // MARK: 探测

    /// 启动一轮探测。域名写入 config.cfip.domain 并持久化；
    /// isRunning 时直接返回，不重复启动。
    func startProbe(domain: String) async {
        guard !isRunning else { return }
        guard !entries.isEmpty else {
            statusMessage = "没有可测的 IP，请先在 Sources 导入"
            appendActivity(title: "测速未开始", detail: "源列表为空")
            return
        }
        let trimmed = domain.trimmingCharacters(in: .whitespaces)
        config.cfip.domain = trimmed
        await saveConfig()

        taskState = .running
        isRunning = true
        progress = 0
        progressTotal = 0
        results = []
        summary = ProbeSummary()
        averageSpeedMbps = nil
        currentSpeedMbps = nil
        currentSpeedURL = ""
        currentColo = ""
        currentIP = ""
        statusMessage = ""
        appendActivity(title: "任务已启动", detail: trimmed.isEmpty ? "未填写域名" : trimmed)

        let stream = await engine.run(
            domain: trimmed, entries: entries,
            probe: config.probe, cfip: config.cfip
        )
        consumeTask = Task {
            for await event in stream {
                handle(event)
            }
            // 流正常结束时终端事件已置好状态；未置好则兜底收尾。
            if isRunning {
                isRunning = false
                if taskState == .running { taskState = .done }
            }
        }
    }

    func pauseProbe() async {
        guard isRunning else { return }
        await engine.pause()
        taskState = .paused
        appendActivity(title: "任务已暂停")
    }

    func resumeProbe() async {
        guard taskState == .paused else { return }
        await engine.resume()
        taskState = .running
        appendActivity(title: "任务已恢复")
    }

    func cancelProbe() async {
        await engine.cancel()
        consumeTask?.cancel()
        consumeTask = nil
        isRunning = false
        taskState = .cancelled
        appendActivity(title: "任务已取消")
    }

    /// 单地址重测：调 engine.rerunSingle，用新行替换 results 里同 address 的行并更新 summary。
    /// 重排用 config.cfip.sortBy，与引擎完成路径的排序一致（见 B11）。
    func retestRow(_ row: ProbeRow) async {
        do {
            let newRow = try await engine.rerunSingle(address: row.address)
            if let index = results.firstIndex(where: { $0.address == row.address }) {
                results[index] = newRow
            } else {
                results.append(newRow)
            }
            let sorted = sortRows(results, by: config.cfip.sortBy)
            summary = ProbeSummary.summarize(sortedRows: sorted, total: summary.total, skipped: summary.skipped)
            updateAverageSpeed()
            appendActivity(title: "重测完成 \(newRow.address)", detail: newRow.verdict.displayText)
        } catch {
            statusMessage = "重测 \(row.address) 失败：\(error.localizedDescription)"
            appendActivity(title: "重测失败 \(row.address)", detail: error.localizedDescription)
        }
    }

    /// 与 ProbeEngine.sortRows / ResultsView.sortRows 同一套比较器：
    /// 速度高→低（同速延迟低→高），延迟低→高（同延迟速度高→低），缺失值排最后。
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

    // MARK: 配置持久化

    /// 保存当前 config 到 ConfigStore；失败记 statusMessage。
    func saveConfig() async {
        do {
            try await ConfigStore.shared.saveTyped(config)
        } catch {
            statusMessage = "配置保存失败：\(error.localizedDescription)"
        }
    }

    /// 启动时调用，顺序固定且显式（改顺序前先看这里）：
    /// ① 读配置 → ② 读 profiles → ③ 从 UserDefaults 恢复活动档案 ID，
    /// 命中则把该档案的 sources 设为 entries 初始值 → ④ 导入分享文件
    /// （去重追加；有活动档案时把导入后的 entries 写回该档案并持久化，
    /// 写回在 importPendingShareFiles 末尾做）。
    /// 进行中 isLoadingInitialState 为 true，scenePhase 的前台导入会跳过，
    /// 避免导入写进还空着的 entries 后又被第 ③ 步覆盖（见 B1）。
    func loadInitialState() async {
        isLoadingInitialState = true
        defer { isLoadingInitialState = false }
        do {
            let (snapshot, _) = try await ConfigStore.shared.loadTyped(AppConfig.self)
            config = snapshot.normalized()
        } catch {
            config = AppConfig.default()
            appendActivity(title: "配置加载失败，已使用默认配置", detail: error.localizedDescription)
        }
        // ② 读 profiles。
        profiles = await SourceProfileStore.loadForStartup()
        // ③ 恢复活动档案 ID；ID 无效或档案已被删则清掉该键。
        if let idString = UserDefaults.standard.string(forKey: Self.activeProfileIDDefaultsKey),
           let id = UUID(uuidString: idString),
           let active = profiles.first(where: { $0.id == id }) {
            activeProfileID = id
            entries = active.sources
        } else {
            activeProfileID = nil
            entries = []
            if UserDefaults.standard.string(forKey: Self.activeProfileIDDefaultsKey) != nil {
                UserDefaults.standard.removeObject(forKey: Self.activeProfileIDDefaultsKey)
            }
        }
        // ④ 分享导入（见 importPendingShareFiles，可在启动和回到前台时复用）。
        await importPendingShareFiles()
    }

    /// 分享导入：读共享容器待处理文件，逐行提取 IP:port 后去重追加。
    /// 启动时和回到前台时都调；无待处理文件时什么都不做，不清空已有摘要。
    /// 并发调用直接返回，第二次调用时文件已被消费，也不会重复导入。
    /// 新条目先攒在本地、循环结束一次追加进 entries，避免每次 append
    /// 都触发 SourcesView 的档案写回（见 M2）；删不掉的文件只记一次，
    /// 下次不再重复处理（见 M1）。
    func importPendingShareFiles() async {
        guard !isImportingShareFiles else { return }
        isImportingShareFiles = true
        defer { isImportingShareFiles = false }
        var shareFileCount = 0
        var shareExtractedTotal = 0
        var shareAddedTotal = 0
        var failedConsumeCount = 0
        var freshEntries: [SourceEntry] = []
        var seenKeys = Set(entries.map { $0.dedupKey(defaultPort: config.probe.tcpPort) })
        for pending in SharedContainerService.importPendingSharedFiles() {
            // 上次已导入但删不掉的文件：跳过，不再重复处理。
            if failedConsumePaths.contains(pending.relativePath) { continue }
            shareFileCount += 1
            let parsed = await SourceParser.parse(
                pending.content,
                defaultPort: config.probe.tcpPort,
                origin: "share"
            )
            shareExtractedTotal += parsed.valid.count
            var added = 0
            for entry in parsed.valid {
                let key = entry.dedupKey(defaultPort: config.probe.tcpPort)
                guard seenKeys.insert(key).inserted else { continue }
                freshEntries.append(entry)
                added += 1
            }
            shareAddedTotal += added
            if SharedContainerService.consumeSharedFile(relativePath: pending.relativePath) {
                // 已消费。
            } else {
                failedConsumeCount += 1
                failedConsumePaths.insert(pending.relativePath)
                appendActivity(
                    title: "分享文件删除失败",
                    detail: "\(pending.fileName) 已导入，但共享容器里的文件删不掉，下次不再重复导入"
                )
            }
            appendActivity(
                title: "分享导入 \(pending.fileName)",
                detail: "提取 \(parsed.valid.count) 条，成功导入 \(added) 条"
            )
        }
        guard shareFileCount > 0 else { return }
        // 一次追加：只触发一次 entries 变化与档案写回。
        entries.append(contentsOf: freshEntries)
        lastShareImportSummary = "提取 \(shareExtractedTotal) 条，成功导入 \(shareAddedTotal) 条"
        statusMessage = "分享导入：\(lastShareImportSummary!)" + (failedConsumeCount > 0 ? "；\(failedConsumeCount) 个文件删除失败" : "")
        // 写回活动档案：分享导入后的 entries 才是最终值，持久化它，
        // 避免下次启动时活动档案的旧 sources 把分享条目覆盖掉。
        if let activeID = activeProfileID,
           let index = profiles.firstIndex(where: { $0.id == activeID }) {
            profiles[index].sources = entries
            profiles[index].updatedAt = Date()
            try? await SourceProfileStore.shared.save(profiles)
        }
    }

    func appendActivity(title: String, detail: String = "") {
        activity.append(ActivityEntry(title: title, detail: detail))
        if activity.count > 200 {
            activity.removeFirst(activity.count - 200)
        }
    }

    // MARK: 事件处理

    private func handle(_ event: ProbeEvent) {
        switch event {
        case .progress(let completed, let total):
            progress = total > 0 ? Double(completed) / Double(total) : 0
            progressTotal = total
        case .stage(_, let address):
            if let address { currentIP = address }
        case .speed(let address, let mbps):
            currentIP = address
            currentSpeedMbps = mbps
            currentSpeedURL = "https://\(config.cfip.domain)/__speed"
        case .rowCompleted(let row):
            results.append(row)
            if let colo = row.colo { currentColo = colo }
            updateAverageSpeed()
        case .completed(let rows, let summary):
            results = rows
            self.summary = summary
            progress = 1
            isRunning = false
            taskState = .done
            updateAverageSpeed()
            appendActivity(
                title: "任务完成",
                detail: "通过 \(summary.passed)/\(summary.total)，最优 \(summary.bestIP ?? "-")"
            )
            Task { await writeHistory(rows: rows) }
        case .failed(let message):
            isRunning = false
            taskState = .failed
            statusMessage = message
            appendActivity(title: "任务失败", detail: message)
        case .cancelled:
            isRunning = false
            taskState = .cancelled
            appendActivity(title: "任务已取消")
        }
    }

    private func updateAverageSpeed() {
        let speeds = results.compactMap { $0.downloadMbps }
        averageSpeedMbps = speeds.isEmpty ? nil : speeds.reduce(0, +) / Double(speeds.count)
    }

    /// 完成时把本轮结果写入 HistoryStore；写不进去只记 activity，不编造。
    private func writeHistory(rows: [ProbeRow]) async {
        let batchId = UUID().uuidString
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let records = rows.map { row in
            StoredHistoryRecord(
                address: row.address, batchId: batchId, timestamp: nowMs,
                ip: row.ip, port: row.port,
                colo: row.colo ?? "", country: row.country ?? "",
                statusCode: row.statusCode ?? 0,
                delayMs: row.delayMs ?? 0,
                downloadMbps: row.downloadMbps ?? 0,
                receivedBytes: row.receivedBytes,
                verdict: row.verdict.rawValue
            )
        }
        do {
            let (mergedCount, warning) = try await HistoryStore.shared.merge(records)
            if let warning {
                appendActivity(title: "历史写入提示", detail: warning)
            } else {
                appendActivity(title: "历史已保存", detail: "\(mergedCount) 条记录")
            }
        } catch {
            appendActivity(title: "历史写入失败", detail: error.localizedDescription)
        }
    }
}

// MARK: - 深紫色主题

enum AppTheme {
    static let backgroundTop = Color(red: 0.13, green: 0.07, blue: 0.30)
    static let backgroundBottom = Color(red: 0.03, green: 0.05, blue: 0.16)
    static let card = Color.white.opacity(0.08)
    static let cardBorder = Color.white.opacity(0.12)
    static let primaryText = Color.white
    static let secondaryText = Color.white.opacity(0.65)
    static let accentStart = Color(red: 0.55, green: 0.36, blue: 1.0)
    static let accentEnd = Color(red: 0.13, green: 0.83, blue: 0.93)
    static let success = Color.green
    static let danger = Color.red
    static let warning = Color.orange

    static var backgroundGradient: LinearGradient {
        LinearGradient(colors: [backgroundTop, backgroundBottom],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var accentGradient: LinearGradient {
        LinearGradient(colors: [accentStart, accentEnd],
                       startPoint: .leading, endPoint: .trailing)
    }
}

/// 紫到青渐变标题文字。
struct GradientTitleText: View {
    let text: String
    var font: Font = .largeTitle

    var body: some View {
        Text(text)
            .font(font.weight(.bold))
            .foregroundStyle(AppTheme.accentGradient)
    }
}

/// 紫色渐变主按钮样式。
struct PrimaryGradientButtonStyle: ButtonStyle {
    var isEnabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Color.white)
            .padding(.vertical, 12)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
            .background(isEnabled ? AppTheme.accentGradient : LinearGradient(
                colors: [Color.gray.opacity(0.5), Color.gray.opacity(0.5)],
                startPoint: .leading, endPoint: .trailing))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.85 : 1.0)
    }
}

/// 半透明卡片容器。
struct CardView<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding()
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(AppTheme.cardBorder, lineWidth: 1))
    }
}

// MARK: - ContentView：TabView（4 个 Tab）

struct ContentView: View {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView()
                .tabItem { Label("Dashboard", systemImage: "gauge.with.dots.needle.33percent") }
                .tag(0)
            ResultsView()
                .tabItem { Label("Results", systemImage: "list.bullet.rectangle") }
                .tag(1)
            SourcesView()
                .tabItem { Label("Sources", systemImage: "tray.and.arrow.down") }
                .tag(2)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(3)
        }
        .environmentObject(appState)
        .tint(AppTheme.accentEnd)
        .onOpenURL { url in
            // 只认 cfstgui://share-import：校验 host，不合规的 URL 不切 tab；
            // 认到就切到 Sources 并直接触发一次分享导入（不只靠 scenePhase，
            // App 已在前台时 scenePhase 不变，导入不会触发，见 B15/M10）。
            // 启动加载未完成时跳过，loadInitialState 自己在最后一步做导入。
            guard url.scheme == "cfstgui", url.host == "share-import" else { return }
            selectedTab = 2
            guard !appState.isLoadingInitialState else { return }
            Task { await appState.importPendingShareFiles() }
        }
        .task {
            await appState.loadInitialState()
            appState.setupBackgroundTasks()
        }
        .onChange(of: scenePhase) { _, newPhase in
            // 分享后回到 App：扩展 0.6 秒就关，主 App 只有回到前台时
            // 再查一次共享容器，才能立即看到分享导入结果和源列表。
            // 启动加载未完成时跳过，等 loadInitialState 自己导入（见 B1）。
            guard newPhase == .active else { return }
            guard !appState.isLoadingInitialState else { return }
            Task { await appState.importPendingShareFiles() }
        }
    }
}

#Preview {
    ContentView()
}
