// CanaryService.swift
// 三级金丝雀执行逻辑：L1 轻量巡检 → L2 有限探测 → L3 全量测速。
//
// 范围变更（2026-12-09 用户决定，17:11 纠正为准）：L3 的后台调度保留，
// 手动执行是在原有基础上新增，不是替代。后台排期的 L3 与手动执行的 L3
// 共用 runLevel3 核心，区别只在等待预算与通知文案（见 onFullRun 与
// runLevel3 的 manual 参数）。
//
// iOS 后台限制（三处写明之二：本文件与 SchedulerService.swift，
// 第三处在 README.md 已知限制）：
// - BGAppRefreshTask 由系统择机执行，不保证准时；单次执行时间有限
//   （约 30 秒量级），超时会被系统中断。L1/L2 是轻量探测，适配该预算；
//   L3 全量下载在后台很可能被系统中断，跑不完会发本地通知请用户打开
//   App 补跑，不要声称后台能保证全量测速。
// - L3 整轮测速由 App 层经 onFullRun 闭包提供（跑 ProbeEngine.run）；
//   本服务不直接持有 AppState / ProbeEngine，避免循环依赖。
//   onFullRun 未注入或整轮未完成时，只记状态 + 发通知，不编造结果。
//
// 诚实性说明：
// - L2 剔除只记入 CanaryState.failedAddresses，不写 HistoryStore：
//   HistoryStore 去重键是 address+batchId，用 merge 写一条 verdict 非 ok 的
//   新记录（新 batchId）会新增一条记录而非覆盖原通过记录，等于伪造历史，
//   所以不那么做。失效列表只活在金丝雀状态里，L1 下次巡检会跳过已失效地址。
// - 冷却（cooldownMinutes）与跳过正在跑的测速（skipIfActive）在 run 入口执行；
//   L1 升级触发的 L2 是同一次调用内的继续执行，不再重复过冷却检查。

import Foundation
import UserNotifications

// MARK: - 整轮测速结果（L3 回调返回）

/// App 层整轮测速的结果摘要。completed=false 表示后台预算内没跑完
///（或未开始），CanaryService 只记状态 + 发通知，不按完成处理。
/// cancelled=true 表示用户在 Dashboard 点了取消（taskState == .cancelled），
/// 不是完成也不是超时未完成，取消分支单独处理。
public struct CanaryFullRunResult: Sendable {
    public var passed: Int
    public var total: Int
    public var completed: Bool
    public var cancelled: Bool

    public init(passed: Int = 0, total: Int = 0, completed: Bool = false, cancelled: Bool = false) {
        self.passed = passed
        self.total = total
        self.completed = completed
        self.cancelled = cancelled
    }
}

/// 手动 L3 的执行结果：完成 / 未完成 / 已取消 / 门禁拒绝。
/// runLevel3Manually 与 AppState.runCanaryLevel3Manually 透传本 enum，
/// 调用方按它显示文案，不再用 Bool 猜。
public enum Level3ManualOutcome: Sendable {
    case completed
    case incomplete
    case cancelled
    case rejected
}

// MARK: - 金丝雀状态（Documents/canary-state.json）

/// 金丝雀持久状态。各级连续失败计数、各级上次运行时间与结果摘要、
/// 冷却截止时间、L2 判失效的地址列表、是否需补货。
public struct CanaryState: Codable, Sendable, Equatable {
    public var level1ConsecutiveFailures: Int = 0
    public var level2ConsecutiveFailures: Int = 0
    public var level3ConsecutiveFailures: Int = 0
    public var level1LastRunAt: Date?
    public var level2LastRunAt: Date?
    public var level3LastRunAt: Date?
    public var level1LastSummary: String?
    public var level2LastSummary: String?
    public var level3LastSummary: String?
    public var cooldownUntil: Date?
    public var failedAddresses: [String] = []
    public var needsRestock: Bool = false
    public var updatedAt: Date = Date()

    public init() {}

    enum CodingKeys: String, CodingKey {
        case level1ConsecutiveFailures = "level1_consecutive_failures"
        case level2ConsecutiveFailures = "level2_consecutive_failures"
        case level3ConsecutiveFailures = "level3_consecutive_failures"
        case level1LastRunAt = "level1_last_run_at"
        case level2LastRunAt = "level2_last_run_at"
        case level3LastRunAt = "level3_last_run_at"
        case level1LastSummary = "level1_last_summary"
        case level2LastSummary = "level2_last_summary"
        case level3LastSummary = "level3_last_summary"
        case cooldownUntil = "cooldown_until"
        case failedAddresses = "failed_addresses"
        case needsRestock = "needs_restock"
        case updatedAt = "updated_at"
    }
}

// MARK: - 状态存储（actor 串行读写；坏文件改名留档后重建）

/// 金丝雀状态文件存储。损坏处理仿照 HistoryStore.quarantineFile：
/// 解码失败时把原文件改名 canary-state.json.corrupt-时间戳 留档，
/// 改名失败则不覆盖原文件、按空状态返回。
private actor CanaryStateStore {
    private static let fileName = "canary-state.json"

    private var state: CanaryState
    private let fileURL: URL
    private let fileManager = FileManager.default

    init() {
        fileURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Self.fileName)
        state = Self.load(url: fileURL)
    }

    func current() -> CanaryState { state }

    func update(_ mutate: @Sendable (inout CanaryState) -> Void) throws {
        mutate(&state)
        state.updatedAt = Date()
        try save(state)
    }

    private static func load(url: URL) -> CanaryState {
        guard FileManager.default.fileExists(atPath: url.path) else { return CanaryState() }
        guard let data = try? Data(contentsOf: url) else { return CanaryState() }
        if let decoded = try? JSONDecoder().decode(CanaryState.self, from: data) {
            return decoded
        }
        // 损坏：改名留档后重建；改名失败也不覆盖原文件。
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss.SSS"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: Date())
        }()
        let backupURL = url.appendingPathExtension("corrupt-\(stamp)")
        try? FileManager.default.moveItem(at: url, to: backupURL)
        return CanaryState()
    }

    /// 保存失败直接抛给调用方，不静默吞掉：状态丢了会影响下次巡检
    ///（失败计数、冷却、失效列表），调用方按运行失败处理。
    private func save(_ state: CanaryState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: [.atomic])
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

// MARK: - 服务

/// 三级金丝雀执行器。只持有探测器与状态存储；AppState / ProbeEngine
/// 不直接持有，L3 整轮与“是否正在测速”都经注入闭包取得。
/// 返回值语义与 SchedulerService.onCanaryTask 一致：
/// true = 本次执行完成（或已按规则跳过），可调度下一次；
/// false = 本次没完成（域名未配、整轮回调未配、整轮未跑完）。
public final class CanaryService: Sendable {

    /// L1 单次巡检最多检查的保留 IP 数：后台预算约 30 秒，
    /// 每个 IP 两次往返（域名检查 + 延迟），取最新 20 个去重后的通过地址。
    private static let maxLevel1CheckCount = 20
    /// L2 单次探测最多检查的失效 IP 数：与 L1 同预算，每个 IP 一次全量下载，
    /// 超出的留待下次巡检，不硬撑后台预算。
    private static let maxLevel2CheckCount = 20

    private let latency = LatencyProber()
    private let download = DownloadProber()
    private let stateStore = CanaryStateStore()

    /// 是否有测速正在跑（App 层注入，读 AppState.isRunning）。
    public nonisolated(unsafe) var isProbeActive: (@Sendable () async -> Bool)?

    /// L3 整轮测速（App 层注入，跑一次完整 ProbeEngine.run 并回填摘要）。
    /// manual 参数区分两种调用：后台排期的 L3（manual=false）在后台预算内
    /// 最多等 25 秒；手动执行的 L3（manual=true）在前台等整轮结束，无上限。
    public nonisolated(unsafe) var onFullRun: (@Sendable (_ manual: Bool) async -> CanaryFullRunResult)?

    public init() {}

    /// 当前金丝雀状态（供界面/诊断读）。
    public func currentState() async -> CanaryState {
        await stateStore.current()
    }

    // MARK: - 入口

    public func run(
        level: CanaryLevel,
        config: CanaryConfig,
        probe: ProbeConfig,
        cfip: CFIPConfig,
        skipIfActive: Bool = true
    ) async -> Bool {
        guard config.enabled else { return true }
        // 金丝雀自建的探测器也要跟绕过代理开关，否则关了开关仍直连。
        latency.bypassProxy = probe.bypassProxy
        download.bypassProxy = probe.bypassProxy
        let now = Date()

        // 冷却：上次升级/全量后 cooldownMinutes 内跳过本次，记摘要后返回。
        let state = await stateStore.current()
        if let until = state.cooldownUntil, now < until {
            await note(level: level, summary: "冷却中跳过（至 \(until))")
            return true
        }
        // 已有测速在跑时跳过本次（skipIfActive），记摘要后返回。
        if skipIfActive, let isActive = isProbeActive, await isActive() {
            await note(level: level, summary: "已有测速在跑，跳过本次")
            return true
        }

        switch level {
        case .level1:
            return await runLevel1ThenMaybeLevel2(config: config, probe: probe, cfip: cfip)
        case .level2:
            return await runLevel2Standalone(config: config, probe: probe, cfip: cfip)
        case .level3:
            return await runLevel3(config: config, probe: probe, cfip: cfip, manual: false) == .completed
        }
    }

    // MARK: - L3 手动执行门禁与入口

    /// 手动执行 L3 的门禁结果。
    public enum Level3ManualGate: Sendable {
        /// 可执行。
        case ready
        /// 已有测速在跑。
        case probeActive
        /// 冷却期内，附冷却截止时间。
        case coolingUntil(Date)
    }

    /// 手动 L3 执行前门禁：冷却期内或已有测速在跑时拒绝。
    /// 不检查 config.enabled：手动执行是用户明确点的动作，开关只管后台巡检。
    /// 拒绝时不记状态，由调用方提示用户。
    public func checkLevel3Manual(config: CanaryConfig) async -> Level3ManualGate {
        let now = Date()
        let state = await stateStore.current()
        if let until = state.cooldownUntil, now < until {
            return .coolingUntil(until)
        }
        if let isActive = isProbeActive, await isActive() {
            return .probeActive
        }
        return .ready
    }

    /// 手动执行 L3 全量测速（新增入口，供 Settings 金丝雀区按钮调用；
    /// 不是后台 L3 的替代，后台排期的 L3 仍走 run(level: .level3)）。
    /// 执行前再过一次门禁：两次晚高峰确认期间状态可能已变。
    /// 门禁拒绝时返回 .rejected，不跑、不记状态。
    public func runLevel3Manually(
        config: CanaryConfig, probe: ProbeConfig, cfip: CFIPConfig
    ) async -> Level3ManualOutcome {
        switch await checkLevel3Manual(config: config) {
        case .ready:
            break
        case .probeActive, .coolingUntil:
            return .rejected
        }
        return await runLevel3(config: config, probe: probe, cfip: cfip, manual: true)
    }

    // MARK: - L1 轻量巡检

    /// L1：取 HistoryStore 最新 verdict=="ok" 的保留 IP（按 address 去重取最新，
    /// 最多 20 个），逐个 checkServesDomain + measureLatency（delayMode 取当前
    /// 配置，超时取 probe.traceTimeoutMs），只判连通/延迟，不下载。
    /// 有失败时连续失败计数 +1；计数达 level1FailThreshold 时本次直接接着跑 L2。
    private func runLevel1ThenMaybeLevel2(
        config: CanaryConfig, probe: ProbeConfig, cfip: CFIPConfig
    ) async -> Bool {
        guard !cfip.domain.isEmpty else {
            await note(level: .level1, summary: "测速域名未配置，未巡检")
            return false
        }
        let (checked, failed) = await sweepLevel1(probe: probe, cfip: cfip)
        let now = Date()
        do {
            try await stateStore.update { state in
                state.level1LastRunAt = now
                if failed.isEmpty {
                    state.level1ConsecutiveFailures = 0
                } else {
                    state.level1ConsecutiveFailures += 1
                }
                state.level1LastSummary = "巡检 \(checked) 个，通过 \(checked - failed.count)，失败 \(failed.count)"
            }
        } catch {
            return false
        }
        guard !failed.isEmpty else { return true }
        let failures = await stateStore.current().level1ConsecutiveFailures
        guard failures >= max(1, config.level1FailThreshold) else { return true }
        // 升级：本次直接接着跑 L2（同一次调用内，不再重复过冷却检查）。
        return await runLevel2(failed: failed, config: config, cfip: cfip)
    }

    /// L1 扫一遍保留 IP，返回（实际检查数，失败列表）。中途 Task 取消即停，
    /// 已查的结果照常计入（后台预算内能查多少算多少）；checked 只计真正
    /// 查过的，不含因取消没轮到的。
    private func sweepLevel1(
        probe: ProbeConfig, cfip: CFIPConfig
    ) async -> (checked: Int, failed: [(address: String, ip: String, port: Int)]) {
        let records = await HistoryStore.shared.query()
        var seen = Set<String>()
        var targets: [StoredHistoryRecord] = []
        for record in records where record.verdict == "ok" {
            guard seen.insert(record.address).inserted else { continue }
            targets.append(record)
            if targets.count >= Self.maxLevel1CheckCount { break }
        }
        var checked = 0
        var failed: [(address: String, ip: String, port: Int)] = []
        for record in targets {
            if Task.isCancelled { break }
            checked += 1
            if !(await checkOne(record: record, probe: probe, cfip: cfip)) {
                failed.append((record.address, record.ip, record.port))
            }
        }
        return (checked, failed)
    }

    /// 单个 IP 的 L1 检查：域名服务检查通过且非 1034，再按当前 delayMode
    /// 测延迟；延迟超过 probe.maxDelayMs 也判失败。任一步抛错/不服务/
    /// 1034/超延迟即判失败。
    private func checkOne(record: StoredHistoryRecord, probe: ProbeConfig, cfip: CFIPConfig) async -> Bool {
        do {
            let check = try await latency.checkServesDomain(
                ip: record.ip, port: record.port, domain: cfip.domain, timeoutMs: probe.traceTimeoutMs
            )
            guard check.servesDomain, !check.isZone1034 else { return false }
            let result = try await latency.measureLatency(
                ip: record.ip, port: record.port, domain: cfip.domain,
                mode: cfip.delayMode, pingTimes: probe.pingTimes, timeoutMs: probe.traceTimeoutMs
            )
            return result.delayMs < Double(probe.maxDelayMs)
        } catch {
            return false
        }
    }

    // MARK: - L2 有限探测

    /// L2 独立触发：先用状态里的失效地址列表；列表为空时先扫一遍 L1 找当前失败，
    /// 再对失败的做 L2。
    private func runLevel2Standalone(
        config: CanaryConfig, probe: ProbeConfig, cfip: CFIPConfig
    ) async -> Bool {
        guard !cfip.domain.isEmpty else {
            await note(level: .level2, summary: "测速域名未配置，未探测")
            return false
        }
        let stored = await stateStore.current().failedAddresses
        let failed: [(address: String, ip: String, port: Int)] = stored.compactMap { address in
            Self.parseAddress(address).map { (address, $0.ip, $0.port) }
        }
        if failed.isEmpty {
            let (_, freshFailed) = await sweepLevel1(probe: probe, cfip: cfip)
            guard !freshFailed.isEmpty else {
                await note(level: .level2, summary: "L1 复核无失败，无需探测")
                return true
            }
            return await runLevel2(failed: freshFailed, config: config, cfip: cfip)
        }
        return await runLevel2(failed: failed, config: config, cfip: cfip)
    }

    /// L2：对 L1 失败的 IP 各做一次 DownloadProber.measure（复用当前 CFIPConfig），
    /// 下载量（bytes 换算 MB）低于 level2MinDownloadMBs 或抛错即判失效。
    /// 单次最多查 maxLevel2CheckCount 个，超出的留待下次巡检。
    /// 失效的只记入 CanaryState.failedAddresses（见文件头：不伪造历史记录）。
    /// 跑完后进入冷却（cooldownMinutes）。
    private func runLevel2(
        failed: [(address: String, ip: String, port: Int)],
        config: CanaryConfig, cfip: CFIPConfig
    ) async -> Bool {
        let targets = Array(failed.prefix(Self.maxLevel2CheckCount))
        var invalid: [(address: String, ip: String, port: Int)] = []
        for target in targets {
            if Task.isCancelled { break }
            do {
                let result = try await download.measure(
                    ip: target.ip, port: target.port, domain: cfip.domain, config: cfip
                )
                let mb = Double(result.bytes) / 1024 / 1024
                if mb < config.level2MinDownloadMBs {
                    invalid.append(target)
                }
            } catch {
                invalid.append(target)
            }
        }
        let invalidSnapshot = invalid
        let now = Date()
        do {
            try await stateStore.update { state in
                state.level2LastRunAt = now
                if invalidSnapshot.isEmpty {
                    state.level2ConsecutiveFailures = 0
                } else {
                    state.level2ConsecutiveFailures += 1
                }
                state.level2LastSummary = "探测 \(targets.count) 个，失效 \(invalidSnapshot.count)"
                // 失效的记入列表；L2 通过的从列表移除（恢复）。
                var failedSet = Set(state.failedAddresses)
                for target in invalidSnapshot { failedSet.insert(target.address) }
                for target in targets where !invalidSnapshot.contains(where: { $0.address == target.address }) {
                    failedSet.remove(target.address)
                }
                state.failedAddresses = Array(failedSet).sorted()
                if config.cooldownMinutes > 0 {
                    state.cooldownUntil = now.addingTimeInterval(TimeInterval(config.cooldownMinutes * 60))
                }
            }
        } catch {
            return false
        }
        return true
    }

    // MARK: - L3 全量测速

    /// L3：经 onFullRun 跑一次完整整轮。未注入回调、整轮未完成时只记状态 +
    /// 发本地通知，不自动编造 IP。结果低于 minKeepIPs
    /// 时记 needsRestock 并通知。跑完后进入冷却（cooldownMinutes）。
    /// manual=false（后台排期）：未完成时通知请用户打开 App 补跑；
    /// manual=true（手动执行，前台）：不发“打开 App 补跑”类通知。
    /// 取消分支：用户在 Dashboard 点了取消时只记摘要“已取消（通过 x/y）”，
    /// 不重置连续失败计数、不设 needsRestock、不进冷却、不发通知。
    private func runLevel3(
        config: CanaryConfig, probe: ProbeConfig, cfip: CFIPConfig, manual: Bool = false
    ) async -> Level3ManualOutcome {
        _ = probe
        guard let fullRun = onFullRun else {
            await note(level: .level3, summary: manual ? "未配置整轮测速回调，未执行" : "未配置整轮测速回调，已通知用户打开 App 补跑")
            if !manual {
                await notify(
                    title: "CFST-GUI 金丝雀三级",
                    body: "三级全量测速时间到了，后台无法自动完成，请打开 App 补跑。"
                )
            }
            return .incomplete
        }
        let result = await fullRun(manual)
        let now = Date()
        if result.cancelled {
            // 取消只记摘要：不重置连续失败计数、不设 needsRestock、不进冷却、
            // 不发通知。摘要持久化是备注性质，失败不改变“已取消”的结果。
            try? await stateStore.update { state in
                state.level3LastRunAt = now
                state.level3LastSummary = "已取消（通过 \(result.passed)/\(result.total)）"
            }
            return .cancelled
        }
        guard result.completed else {
            // 未完成：只记失败计数与摘要，不进冷却、不碰 needsRestock
            //（上轮的 needsRestock 仍有效，不能用一次没跑完的结果清掉）。
            do {
                try await stateStore.update { state in
                    state.level3LastRunAt = now
                    state.level3ConsecutiveFailures += 1
                    state.level3LastSummary = "全量测速通过 \(result.passed)/\(result.total)（后台未完成）"
                }
            } catch {
                return .incomplete
            }
            await notify(
                title: "CFST-GUI 金丝雀三级",
                body: manual
                    ? "手动 L3 全量测速未完成（通过 \(result.passed)/\(result.total)），请重试。"
                    : "后台全量测速未完成（通过 \(result.passed)/\(result.total)），请打开 App 补跑。"
            )
            return .incomplete
        }
        do {
            try await stateStore.update { state in
                state.level3LastRunAt = now
                state.level3ConsecutiveFailures = 0
                state.level3LastSummary = "全量测速通过 \(result.passed)/\(result.total)"
                state.needsRestock = result.passed < config.minKeepIPs
                if config.cooldownMinutes > 0 {
                    state.cooldownUntil = now.addingTimeInterval(TimeInterval(config.cooldownMinutes * 60))
                }
            }
        } catch {
            return .incomplete
        }
        if result.passed < config.minKeepIPs {
            await notify(
                title: "CFST-GUI 金丝雀三级",
                body: "保留 IP 不足（通过 \(result.passed)，最少保留 \(config.minKeepIPs)），请打开 App 补货。"
            )
        }
        return .completed
    }

    // MARK: - 工具

    /// 记某级结果摘要（跳过/未配置等分支用）。只写摘要，不碰
    /// levelXLastRunAt：没跑的分支不算“上次运行”，否则界面上的
    /// “上次运行”会显示跳过的时间。摘要持久化失败不影响巡检结果。
    private func note(level: CanaryLevel, summary: String) async {
        try? await stateStore.update { state in
            switch level {
            case .level1:
                state.level1LastSummary = summary
            case .level2:
                state.level2LastSummary = summary
            case .level3:
                state.level3LastSummary = summary
            }
        }
    }

    /// 发一条本地通知（L3 未完成 / 需补货时请用户打开 App）。
    /// identifier 用 UUID：秒级时间戳两条通知同秒会互相覆盖。
    private func notify(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "cfst-canary-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// 解析 "ip:port"（IPv6 为 "[ip]:port"）回 ip 与 port。
    private static func parseAddress(_ address: String) -> (ip: String, port: Int)? {
        if address.hasPrefix("[") {
            guard let close = address.firstIndex(of: "]") else { return nil }
            let ip = String(address[address.index(after: address.startIndex)..<close])
            let rest = address[address.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
            return (ip, port)
        }
        guard let colon = address.lastIndex(of: ":") else { return nil }
        let ip = String(address[..<colon])
        guard let port = Int(address[address.index(after: colon)...]) else { return nil }
        return (ip, port)
    }
}
