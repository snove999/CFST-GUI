// SchedulerService.swift
// 金丝雀后台巡检（L1/L2/L3）+ 通用后台刷新机制 + 下次运行时间计算。
//
// 范围变更（2026-12-09 用户决定）：通用定时任务已删除，本文件不含
// 通用定时配置、通用定时调度与自动导出开关；但通用后台刷新
//（BGAppRefreshTask，refresh identifier、注册、onRefreshTask）作为
// iOS BackgroundTasks 的机制保留，不随定时功能删除。
// 金丝雀 L1/L2/L3 的后台调度全部保留；L3 另加手动执行（不替代后台）。
// 手动 GitHub 导出保留（ResultsView 直接调 GitHubExportService）。
//
// iOS 说明：iOS 没有 Android 的 WorkManager / 前台服务，
// 后台巡检只能用 BackgroundTasks（BGAppRefreshTask，由系统择机执行，
// 不保证准时）+ 到时发 UserNotifications 提醒。
// 本文件只做：配置、计算下次运行时间、注册/调度后台任务、发提醒。
// 实际探测执行由调用方（Engine/Task 层）在前台或后台任务回调里触发。
//
// iOS 后台限制（金丝雀同样适用，两处写明之二：本文件与 CanaryService.swift，
// 第三处在 README.md 已知限制）：
// - BGAppRefreshTask 由系统择机执行，不保证准时；单次执行时间有限
//   （约 30 秒量级），超时会被系统中断，任务须尽快完成并调
//   setTaskCompleted。
// - L1/L2 是轻量探测，适配该预算；L3 全量下载在后台很可能被系统中断，
//   跑不完会发本地通知请用户打开 App 补跑，不要声称后台能保证全量测速；
//   L3 也可手动执行（前台，无后台预算上限）。
// - 各级 cadence 不同，用 3 个独立 identifier（canary-l1/l2/l3），
//   各级才能各设 earliestBeginDate；单 identifier 下后提交的请求会覆盖
//   先提交的同 identifier 请求，各级调度互相覆盖。通用后台刷新另占
//   一个 identifier（com.ios.cfst-gui.refresh），与金丝雀互不干扰。

import BackgroundTasks
import Foundation
import UserNotifications

// MARK: - 配置类型（本文件内定义，不引用 Models 类型）

/// 金丝雀配置（与上游 scheduler.CanaryOpsConfig 语义一致）。
public struct CanaryConfig: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// 1 级：轻量巡检间隔（分钟）。
    public var level1IntervalMinutes: Int
    /// 1 级：连续失败多少次后升级到 2 级。
    public var level1FailThreshold: Int
    /// 2 级：巡检间隔（分钟）。
    public var level2IntervalMinutes: Int
    /// 2 级：每日固定时间点 "HH:mm"。
    public var level2DailyTimes: [String]
    /// 2 级：每次最少下载量（MB），低于则视为失效。
    public var level2MinDownloadMBs: Double
    /// 3 级：全量测速间隔（分钟）。
    public var level3IntervalMinutes: Int
    /// 3 级：每日固定时间点 "HH:mm"。
    public var level3DailyTimes: [String]
    /// 高峰期禁用 3 级全量测速（后台排期时顺延到高峰结束；手动执行不跳过，
    /// 改为晚高峰期间两次确认，见 CanaryService.runLevel3Manually）。
    public var disableLevel3DuringPeakHours: Bool
    /// 最少保留有效 IP 数；低于则 3 级补货。
    public var minKeepIPs: Int
    /// 升级/降级冷却（分钟）。
    public var cooldownMinutes: Int
    /// 时区偏移（分钟），默认 480 = UTC+8。
    /// 保留字段（旧配置兼容）：每日固定时间点与高峰期一律按设备本地时区算，
    /// 不再用本偏移（见 L3 修正：两处曾用不同时区基准）。
    public var utcOffsetMinutes: Int

    public init(
        enabled: Bool = false,
        level1IntervalMinutes: Int = 60,
        level1FailThreshold: Int = 3,
        level2IntervalMinutes: Int = 360,
        level2DailyTimes: [String] = [],
        level2MinDownloadMBs: Double = 10,
        level3IntervalMinutes: Int = 1440,
        level3DailyTimes: [String] = [],
        disableLevel3DuringPeakHours: Bool = true,
        minKeepIPs: Int = 20,
        cooldownMinutes: Int = 30,
        utcOffsetMinutes: Int = 480
    ) {
        self.enabled = enabled
        self.level1IntervalMinutes = level1IntervalMinutes
        self.level1FailThreshold = level1FailThreshold
        self.level2IntervalMinutes = level2IntervalMinutes
        self.level2DailyTimes = level2DailyTimes
        self.level2MinDownloadMBs = level2MinDownloadMBs
        self.level3IntervalMinutes = level3IntervalMinutes
        self.level3DailyTimes = level3DailyTimes
        self.disableLevel3DuringPeakHours = disableLevel3DuringPeakHours
        self.minKeepIPs = minKeepIPs
        self.cooldownMinutes = cooldownMinutes
        self.utcOffsetMinutes = utcOffsetMinutes
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case level1IntervalMinutes = "level1_interval_minutes"
        case level1FailThreshold = "level1_fail_threshold"
        case level2IntervalMinutes = "level2_interval_minutes"
        case level2DailyTimes = "level2_daily_times"
        case level2MinDownloadMBs = "level2_min_download_mbs"
        case level3IntervalMinutes = "level3_interval_minutes"
        case level3DailyTimes = "level3_daily_times"
        case disableLevel3DuringPeakHours = "disable_level3_during_peak_hours"
        case minKeepIPs = "min_keep_ips"
        case cooldownMinutes = "cooldown_minutes"
        case utcOffsetMinutes = "utc_offset_minutes"
    }
}

// MARK: - 金丝雀高峰期

/// 金丝雀高峰期：每天 19:30 至次日 01:00（设备本地墙钟）。
/// 上游 scheduler.IsCanaryPeakHours 语义：高峰期内 3 级全量测速按配置跳过。
/// 本 App：后台排期的 L3 在高峰期顺延到高峰结束；手动执行的 L3 不跳过，
/// 改为晚高峰期间两次确认（Settings 金丝雀区“手动执行 L3 全量测速”按钮）。
/// 时区：每日固定时间点（nextDailyTime）与高峰期都按设备本地时区；
/// utcOffsetMinutes 参数只为兼容旧调用方保留，不再参与计算。
public enum CanaryPeakHours {
    public static let startMinutes = 19 * 60 + 30  // 19:30
    public static let endMinutes = 1 * 60          // 次日 01:00

    /// now 是否落在高峰期（设备本地时区）。
    public static func isPeak(_ now: Date, utcOffsetMinutes: Int? = nil) -> Bool {
        _ = utcOffsetMinutes
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let minutes = calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now)
        if startMinutes <= endMinutes {
            return minutes >= startMinutes && minutes < endMinutes
        }
        return minutes >= startMinutes || minutes < endMinutes
    }

    /// 高峰期结束时间（即次日 01:00 的本地时间点）。
    /// 只在高峰期内调用（唯一调用方已保证）：已过当天 19:30 → 明天 01:00；
    /// 凌晨段（< 01:00）→ 今天 01:00。
    public static func nextPeakEnd(from now: Date, utcOffsetMinutes: Int? = nil) -> Date {
        _ = utcOffsetMinutes
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        let minutes = calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now)
        if minutes >= startMinutes {
            components.day = (components.day ?? 0) + 1
        }
        components.hour = 1
        components.minute = 0
        components.second = 0
        return calendar.date(from: components) ?? now.addingTimeInterval(3600)
    }
}

// MARK: - 金丝雀级别

/// 金丝雀三级。各级 cadence 不同，各占一个 BGAppRefreshTask identifier
///（见本文件顶部注释：单 identifier 会互相覆盖调度）。
public enum CanaryLevel: String, Codable, Sendable, CaseIterable {
    case level1
    case level2
    case level3

    /// 本级对应的后台任务 identifier。
    public var taskIdentifier: String {
        switch self {
        case .level1: return SchedulerService.canaryLevel1TaskIdentifier
        case .level2: return SchedulerService.canaryLevel2TaskIdentifier
        case .level3: return SchedulerService.canaryLevel3TaskIdentifier
        }
    }

    public var displayName: String {
        switch self {
        case .level1: return "一级"
        case .level2: return "二级"
        case .level3: return "三级"
        }
    }
}

// MARK: - 下次运行时间计算（纯函数，可单元测试）

public enum SchedulerCalculation {

    /// 解析 "HH:mm"，非法返回 nil。
    public static func parseDailyTime(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]), (0...23).contains(hour),
              let minute = Int(parts[1]), (0...59).contains(minute) else {
            return nil
        }
        return (hour, minute)
    }

    /// 下一个每日固定时间点（严格晚于 now；都已过则取明天最早一个）。
    public static func nextDailyTime(from now: Date, dailyTimes: [String], timeZone: TimeZone = .current) -> Date? {
        let parsed = dailyTimes.compactMap(parseDailyTime).sorted { $0.hour * 60 + $0.minute < $1.hour * 60 + $1.minute }
        guard !parsed.isEmpty else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        for time in parsed {
            var components = calendar.dateComponents([.year, .month, .day], from: now)
            components.hour = time.hour
            components.minute = time.minute
            components.second = 0
            if let date = calendar.date(from: components), date > now {
                return date
            }
        }
        // 全部已过 → 明天第一个。
        guard let first = parsed.first else { return nil }
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.day = (components.day ?? 0) + 1
        components.hour = first.hour
        components.minute = first.minute
        components.second = 0
        return calendar.date(from: components)
    }

    /// 金丝雀各级下次运行时间。level3 在高峰期且配置禁用时顺延到高峰结束。
    public static func nextCanaryRuns(from now: Date, config: CanaryConfig) -> (level1: Date?, level2: Date?, level3: Date?) {
        guard config.enabled else { return (nil, nil, nil) }
        let level1 = config.level1IntervalMinutes > 0
            ? now.addingTimeInterval(TimeInterval(config.level1IntervalMinutes * 60)) : nil
        let level2: Date?
        if !config.level2DailyTimes.isEmpty {
            level2 = nextDailyTime(from: now, dailyTimes: config.level2DailyTimes)
        } else if config.level2IntervalMinutes > 0 {
            level2 = now.addingTimeInterval(TimeInterval(config.level2IntervalMinutes * 60))
        } else {
            level2 = nil
        }
        var level3: Date?
        if !config.level3DailyTimes.isEmpty {
            level3 = nextDailyTime(from: now, dailyTimes: config.level3DailyTimes)
        } else if config.level3IntervalMinutes > 0 {
            level3 = now.addingTimeInterval(TimeInterval(config.level3IntervalMinutes * 60))
        }
        if let l3 = level3, config.disableLevel3DuringPeakHours,
           CanaryPeakHours.isPeak(l3, utcOffsetMinutes: config.utcOffsetMinutes) {
            level3 = CanaryPeakHours.nextPeakEnd(from: l3, utcOffsetMinutes: config.utcOffsetMinutes)
        }
        return (level1, level2, level3)
    }

    /// 金丝雀下次运行时间：三级里最早的一级（用于设置页“下次巡检”摘要）。
    public static func nextCanaryRun(from now: Date, config: CanaryConfig) -> (level: CanaryLevel, date: Date)? {
        let runs = nextCanaryRuns(from: now, config: config)
        let dated: [(CanaryLevel, Date?)] = [
            (.level1, runs.level1), (.level2, runs.level2), (.level3, runs.level3),
        ]
        return dated.compactMap { pair in pair.1.map { (pair.0, $0) } }
            .min(by: { $0.1 < $1.1 })
    }
}

// MARK: - 服务

/// 后台任务服务：通用后台刷新机制 + 金丝雀三级后台巡检。
/// 注意：BGAppRefreshTask 由系统择机执行，间隔不保证精确；App 被杀或
/// 长时间未打开时系统可能推迟执行。
///
/// 通用后台刷新（refresh identifier）是 BackgroundTasks 的机制，
/// 不等于通用定时任务功能：定时任务已删除，但该机制保留
///（identifier、注册、onRefreshTask 钩子），当前无定时功能调用它。
/// BGAppRefreshTask 不是 Sendable，不能直接抓进 Task。
/// 盒子在注册回调里同步创建（不跨隔离域），Task 只抓盒子 + @Sendable 回调。
/// 与 LatencyProber 的 NWConnectionBox 同一写法，那个已在构建 #4/#5 通过。
/// 盒子另管两件事：setTaskCompleted 只调一次（正常完成与过期共用守卫），
/// expirationHandler 取消在跑的工作并以失败完成任务。
/// 保留环：box → workTask → box，complete() 里断开（workTask = nil）；
/// expirationHandler 只弱抓 box，避免 task → handler → box → task 的环。
private final class BGTaskBox: @unchecked Sendable {
    let task: BGAppRefreshTask
    private let lock = NSLock()
    private var completed = false
    private var workTask: Task<Void, Never>?

    init(_ task: BGAppRefreshTask) { self.task = task }

    func setWorkTask(_ work: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        workTask = work
    }

    /// 只调一次 setTaskCompleted：正常完成与过期都要走这里。
    /// 完成时断开对工作 Task 的引用（断开 box ↔ workTask 的保留环）。
    func complete(success: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return }
        completed = true
        workTask = nil
        task.setTaskCompleted(success: success)
    }

    /// 过期回调：取消在跑的工作，再以失败完成任务。
    func expire() {
        lock.lock()
        let work = workTask
        lock.unlock()
        work?.cancel()
        complete(success: false)
    }
}

public final class SchedulerService: Sendable {

    /// 通用后台刷新任务 identifier（Info.plist 的
    /// BGTaskSchedulerPermittedIdentifiers 须与之一致）。
    public static let refreshTaskIdentifier = "com.ios.cfst-gui.refresh"
    /// 金丝雀三级后台任务 identifier（Info.plist 的
    /// BGTaskSchedulerPermittedIdentifiers 须与之一致）。
    public static let canaryLevel1TaskIdentifier = "com.ios.cfst-gui.canary-l1"
    public static let canaryLevel2TaskIdentifier = "com.ios.cfst-gui.canary-l2"
    public static let canaryLevel3TaskIdentifier = "com.ios.cfst-gui.canary-l3"

    /// 金丝雀配置的 UserDefaults 键（SettingsView 与 AppState 共用，
    /// 避免两处各写一份字面量漂移）。
    public static let canaryDefaultsKey = "cfst.settings.canaryConfig"

    /// 读 UserDefaults 里的金丝雀配置；无/损坏时返回默认值。
    public static func loadCanaryConfig() -> CanaryConfig {
        guard let data = UserDefaults.standard.data(forKey: canaryDefaultsKey),
              let decoded = try? JSONDecoder().decode(CanaryConfig.self, from: data) else {
            return CanaryConfig()
        }
        return decoded
    }

    /// 通用后台刷新触发时调用，由 App 层注入。
    /// 返回 true 表示本次执行完成。通用定时功能已删除，当前无功能经此回调
    /// 跑测速；回调仅确认完成，不自动重排（无配置可供参考，不编造间隔）。
    public nonisolated(unsafe) var onRefreshTask: (@Sendable () async -> Bool)?

    /// 金丝雀后台任务触发时调用，由 App 层注入（分发到 CanaryService 执行）。
    /// 返回 true 表示本次执行完成，可调度下一次。
    public nonisolated(unsafe) var onCanaryTask: (@Sendable (CanaryLevel) async -> Bool)?

    public init() {}

    /// 同一 identifier 只注册一次：启动时的 .task 可能重跑，重复注册
    /// 会替换已有回调，行为未定；这里按 identifier 去重。
    private static let registrationLock = NSLock()
    // 全部访问都在 registerOnce 里经 registrationLock 保护，标 nonisolated(unsafe)
    // 是实话，不是绕过：锁就是这里的同步机制（见编译器 note 第 3 条）。
    private nonisolated(unsafe) static var registeredIdentifiers = Set<String>()

    private static func registerOnce(
        identifier: String, handler: @escaping (BGTask) -> Void
    ) {
        registrationLock.lock()
        defer { registrationLock.unlock() }
        guard !registeredIdentifiers.contains(identifier) else { return }
        registeredIdentifiers.insert(identifier)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: handler)
    }

    /// 在 App 启动时调用一次：注册通用后台刷新任务。
    public func registerBackgroundTask() {
        Self.registerOnce(identifier: Self.refreshTaskIdentifier) { [weak self] task in
            guard let task = task as? BGAppRefreshTask else { return }
            let box = BGTaskBox(task)
            task.expirationHandler = { [weak box] in box?.expire() }
            let onRefresh = self?.onRefreshTask
            box.setWorkTask(Task { [box, onRefresh] in
                let finished = await onRefresh?() ?? false
                box.complete(success: finished)
            })
        }
    }

    /// 在 App 启动时调用一次：注册三级金丝雀后台任务（各一个 identifier）。
    public func registerCanaryTasks() {
        for level in CanaryLevel.allCases {
            Self.registerOnce(identifier: level.taskIdentifier) { [weak self] task in
                guard let task = task as? BGAppRefreshTask else { return }
                let box = BGTaskBox(task)
                task.expirationHandler = { [weak box] in box?.expire() }
                let onCanary = self?.onCanaryTask
                box.setWorkTask(Task { [box, onCanary, level] in
                    let finished = await onCanary?(level) ?? false
                    box.complete(success: finished)
                })
            }
        }
    }

    /// 按金丝雀配置调度三级下次运行：各级下次时间取自
    /// SchedulerCalculation.nextCanaryRuns（L3 高峰期顺延逻辑已在其中），
    /// 各按自己的 identifier 分别提交；disabled 时取消三个。
    /// 提交失败返回 false（调用方忽略返回值时不告警，见 @discardableResult），
    /// 不再静默吞掉。
    @discardableResult
    public func scheduleCanary(config: CanaryConfig) -> Bool {
        guard config.enabled else {
            for level in CanaryLevel.allCases {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: level.taskIdentifier)
            }
            return true
        }
        let runs = SchedulerCalculation.nextCanaryRuns(from: Date(), config: config)
        let dated: [(CanaryLevel, Date?)] = [
            (.level1, runs.level1), (.level2, runs.level2), (.level3, runs.level3),
        ]
        var ok = true
        for (level, date) in dated {
            guard let date else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: level.taskIdentifier)
                continue
            }
            let request = BGAppRefreshTaskRequest(identifier: level.taskIdentifier)
            request.earliestBeginDate = date
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                // 系统拒绝提交（如已存在相同请求）：记失败，由调用方决定是否重试，
                // 下次启动/配置变更时再调度。
                ok = false
            }
        }
        return ok
    }

    /// 请求本地通知授权（提醒用）。金丝雀启用时调用一次
    ///（L1/L2/L3 巡检结果与手动 L3 结果通知都用本地通知）。
    public func requestNotificationAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

}
