// ProbeEngine.swift
// CFST-GUI iOS — CFIP 引擎编排
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 流程（CFIP，不含上游 Stage2 Trace 独立阶段）：
//   ① 1034/域名服务检查（必须服务此域名，失败直接剔除，verdict zone1034 /
//      notServingDomain）；② 延迟（默认 w204 热连接）；③ 下载（多流 + 中位数）；
//   ④ 过滤（延迟上限 / 速度下限 / 无下载体保留选项）。
// COLO 从 CF-Ray / /cdn-cgi/trace 响应解析（LatencyProber），不另设 Trace 阶段。
// 并发：TaskGroup 按 CFIPConfig.threads 限流；排序串行执行
//（sortingConcurrency 强制为 1，见 CFIPConfig）。
// 暂停/恢复/取消：Actor 状态机 + CheckedContinuation（暂停等待）+ Task 取消；
// 取消后不计失败（计入 skipped），已完成的各阶段不回滚。

import Foundation

// MARK: - 错误与状态

public enum ProbeEngineError: Error, Sendable {
    case invalidDomain
    case noLastRun
    case addressNotFound(String)
    case cancelled
}

public enum EngineState: String, Sendable {
    case idle
    case running
    case paused
    case finished
    case cancelled
}

// MARK: - 引擎

/// CFIP 引擎。Actor 隔离全部可变状态；LatencyProber / DownloadProber
/// 由引擎独占持有（不跨 Actor 共享）。
public actor ProbeEngine {
    private let latency = LatencyProber()
    private let download = DownloadProber()

    private(set) var state: EngineState = .idle
    private var paused = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var runTask: Task<Void, Never>?
    private var eventContinuation: AsyncStream<ProbeEvent>.Continuation?
    /// 运行代次：旧轮取消后仍可能残留事件，用代次过滤，不污染新轮。
    private var runGeneration = 0

    /// 上次运行的上下文（供 rerunSingle 使用）。
    private struct LastRun: Sendable {
        var domain: String
        var entries: [SourceEntry]
        var probe: ProbeConfig
        var cfip: CFIPConfig
    }
    private var lastRun: LastRun?

    public init() {}

    // MARK: 运行入口

    /// 开始一轮探测，返回进度事件流。
    /// domain 为空或非法时流内只发出一个 .failed 事件后结束。
    /// 同一时间只跑一轮：已有运行在进行时，先取消旧轮再启动新轮。
    public func run(
        domain: String,
        entries: [SourceEntry],
        probe: ProbeConfig,
        cfip: CFIPConfig
    ) -> AsyncStream<ProbeEvent> {
        let normalizedProbe = probe.normalized()
        let normalizedCFIP = cfip.normalized()
        let (stream, continuation) = AsyncStream<ProbeEvent>.makeStream()
        eventContinuation = continuation
        runTask?.cancel()
        resumeAllWaiters()
        paused = false
        runGeneration += 1
        let generation = runGeneration
        let task = Task {
            await self.execute(
                domain: domain, entries: entries,
                probe: normalizedProbe, cfip: normalizedCFIP, generation: generation
            )
        }
        runTask = task
        return stream
    }

    /// 暂停：正在进行的单项探测跑完当前阶段后挂起；新阶段开始前检查。
    public func pause() {
        guard state == .running else { return }
        paused = true
        state = .paused
    }

    /// 恢复。
    public func resume() {
        guard state == .paused else { return }
        paused = false
        state = .running
        resumeAllWaiters()
    }

    /// 取消：取消运行任务并唤醒暂停等待者；取消后不计失败。
    public func cancel() {
        state = .cancelled
        runTask?.cancel()
        resumeAllWaiters()
    }

    // MARK: 执行

    private func execute(
        domain: String,
        entries: [SourceEntry],
        probe: ProbeConfig,
        cfip: CFIPConfig,
        generation: Int
    ) async {
        state = .running
        lastRun = LastRun(domain: domain, entries: entries, probe: probe, cfip: cfip)
        // 捕获本轮的事件流：defer 只结束本轮的流，不碰新轮的。
        let myContinuation = eventContinuation
        defer {
            myContinuation?.finish()
            // 只有仍是本轮时才清理共享状态，避免覆盖新轮。
            if generation == runGeneration {
                eventContinuation = nil
                runTask = nil
                if state == .running || state == .paused { state = .finished }
            }
        }

        guard cfip.isDomainValid else {
            emit(.failed(message: "域名未配置或不合法，请先填写待测域名。"), generation: generation)
            return
        }
        guard !entries.isEmpty else {
            emit(.completed(rows: [], summary: ProbeSummary(total: 0)), generation: generation)
            return
        }

        let total = entries.count
        var rows: [ProbeRow] = []
        var skipped = 0
        var completed = 0
        emit(.progress(completed: 0, total: total), generation: generation)

        let threads = max(1, cfip.threads)
        await withTaskGroup(of: ProbeRow?.self) { group in
            var index = 0
            var active = 0
            while index < entries.count || active > 0 {
                if Task.isCancelled { break }
                while active < threads, index < entries.count {
                    let entry = entries[index]
                    index += 1
                    active += 1
                    group.addTask {
                        await self.probeOne(
                            entry: entry, domain: domain, probe: probe, cfip: cfip,
                            generation: generation
                        )
                    }
                }
                guard let row = await group.next() else { break }
                active -= 1
                completed += 1
                if let row {
                    rows.append(row)
                    emit(.rowCompleted(row), generation: generation)
                } else {
                    skipped += 1
                }
                emit(.progress(completed: completed, total: total), generation: generation)
            }
            group.cancelAll()
        }

        if Task.isCancelled || state == .cancelled {
            emit(.cancelled, generation: generation)
            return
        }

        // 排序：串行执行（sortingConcurrency 强制为 1）。
        let sorted = sortRows(rows, by: cfip.sortBy)
        let summary = ProbeSummary.summarize(sortedRows: sorted, total: total, skipped: skipped)
        emit(.completed(rows: sorted, summary: summary), generation: generation)
        state = .finished
    }

    /// 串行排序（CFIP：排序模式线程数固定 1）。
    private func sortRows(_ rows: [ProbeRow], by order: ProbeSortOrder) -> [ProbeRow] {
        switch order {
        case .speed:
            return rows.sorted {
                let leftSpeed = $0.downloadMbps ?? -1
                let rightSpeed = $1.downloadMbps ?? -1
                if leftSpeed != rightSpeed { return leftSpeed > rightSpeed }
                let leftDelay = $0.delayMs ?? .greatestFiniteMagnitude
                let rightDelay = $1.delayMs ?? .greatestFiniteMagnitude
                if leftDelay != rightDelay { return leftDelay < rightDelay }
                return $0.ip < $1.ip
            }
        case .delay:
            return rows.sorted {
                let leftDelay = $0.delayMs ?? .greatestFiniteMagnitude
                let rightDelay = $1.delayMs ?? .greatestFiniteMagnitude
                if leftDelay != rightDelay { return leftDelay < rightDelay }
                let leftSpeed = $0.downloadMbps ?? -1
                let rightSpeed = $1.downloadMbps ?? -1
                if leftSpeed != rightSpeed { return leftSpeed > rightSpeed }
                return $0.ip < $1.ip
            }
        }
    }

    // MARK: 单地址探测

    /// 探测一个地址。返回 nil 表示本项因取消而跳过（不计失败）。
    private func probeOne(
        entry: SourceEntry,
        domain: String,
        probe: ProbeConfig,
        cfip: CFIPConfig,
        generation: Int
    ) async -> ProbeRow? {
        let port = entry.port ?? probe.tcpPort
        do {
            try await waitIfPaused()
            try Task.checkCancellation()

            // ① 1034 / 域名服务检查。
            emit(.stage(.checkingDomain, address: entry.address(defaultPort: probe.tcpPort)), generation: generation)
            let check = try await latency.checkServesDomain(
                ip: entry.ip, port: port, domain: domain, timeoutMs: probe.traceTimeoutMs
            )
            if check.isZone1034 {
                return ProbeRow(
                    ip: entry.ip, port: port, colo: check.colo, country: check.country,
                    statusCode: check.statusCode, verdict: .zone1034
                )
            }
            if !check.servesDomain {
                return ProbeRow(
                    ip: entry.ip, port: port, colo: check.colo, country: check.country,
                    statusCode: check.statusCode, verdict: .notServingDomain
                )
            }

            // ② 延迟。
            try await waitIfPaused()
            try Task.checkCancellation()
            emit(.stage(.latency, address: entry.address(defaultPort: probe.tcpPort)), generation: generation)
            let latencyResult: LatencyResult
            do {
                latencyResult = try await latency.measureLatency(
                    ip: entry.ip, port: port, domain: domain,
                    mode: cfip.delayMode, pingTimes: probe.pingTimes,
                    timeoutMs: cfip.delayMode == .tcp ? probe.tcpConnectTimeoutMs : cfip.timeoutMs
                )
            } catch LatencyError.zone1034 {
                return ProbeRow(
                    ip: entry.ip, port: port, colo: check.colo, country: check.country,
                    verdict: .zone1034
                )
            } catch {
                // 连接失败 / 超时统一按超时计。
                return ProbeRow(
                    ip: entry.ip, port: port, colo: check.colo, country: check.country,
                    verdict: .timeout,
                    traceLatencyMs: nil, tcpLatencyMs: nil,
                    note: errorMessage(error)
                )
            }
            if latencyResult.endpointMissing {
                // w204 端点缺失已回落 TLS，在第 ④ 步备注中说明。
            }
            let colo = latencyResult.colo ?? check.colo
            let country = latencyResult.country ?? check.country

            // ③ 下载（fast 策略跳过）。
            var downloadMbps: Double?
            var maxDownloadMbps: Double?
            var receivedBytes: Int64 = 0
            if probe.strategy == .full {
                try await waitIfPaused()
                try Task.checkCancellation()
                emit(.stage(.download, address: entry.address(defaultPort: probe.tcpPort)), generation: generation)
                do {
                    let result = try await download.measure(
                        ip: entry.ip, port: port, domain: domain, config: cfip
                    )
                    downloadMbps = result.mbps
                    maxDownloadMbps = result.maxMbps
                    receivedBytes = result.bytes
                    emit(.speed(address: entry.address(defaultPort: probe.tcpPort), mbps: result.mbps), generation: generation)
                } catch {
                    // 下载失败不直接判失败：按无下载体处理，由第 ④ 步过滤决定。
                    downloadMbps = nil
                    receivedBytes = 0
                }
            }

            // ④ 过滤。
            emit(.stage(.filtering, address: entry.address(defaultPort: probe.tcpPort)), generation: generation)
            var verdict: ProbeVerdictReason = .ok
            var note: String?
            if latencyResult.endpointMissing {
                note = "无 /__gen204 端点，已回落 TLS 延迟"
            }
            if latencyResult.delayMs > Double(probe.maxDelayMs) {
                verdict = .delayExceeded
            } else if probe.strategy == .full,
                      let speed = downloadMbps, speed < probe.minSpeedMbps {
                verdict = .speedInsufficient
            } else if probe.strategy == .full,
                      receivedBytes == 0, !cfip.allowNoDownloadBody {
                verdict = .noDownloadBody
            }

            return ProbeRow(
                ip: entry.ip, port: port, colo: colo, country: country,
                statusCode: latencyResult.statusCode ?? check.statusCode,
                delayMs: latencyResult.delayMs, downloadMbps: downloadMbps,
                maxDownloadMbps: maxDownloadMbps, receivedBytes: receivedBytes,
                verdict: verdict,
                traceLatencyMs: latencyResult.traceLatencyMs,
                tcpLatencyMs: latencyResult.tcpLatencyMs,
                note: note
            )
        } catch is CancellationError {
            return nil
        } catch {
            return ProbeRow(ip: entry.ip, port: port, verdict: .timeout, note: errorMessage(error))
        }
    }

    // MARK: 单地址重测

    /// 对上次运行中的一个地址重测，返回新结果行。
    public func rerunSingle(address: String) async throws -> ProbeRow {
        guard let last = lastRun else { throw ProbeEngineError.noLastRun }
        let needle = address.trimmingCharacters(in: .whitespaces)
        guard let entry = last.entries.first(where: {
            $0.address(defaultPort: last.probe.tcpPort) == needle || $0.ip == needle
        }) else {
            throw ProbeEngineError.addressNotFound(address)
        }
        guard let row = await probeOne(
            entry: entry, domain: last.domain, probe: last.probe, cfip: last.cfip,
            generation: runGeneration
        ) else {
            throw ProbeEngineError.cancelled
        }
        return row
    }

    // MARK: 暂停等待与事件

    /// 暂停时挂起，直到 resume()/cancel() 唤醒；唤醒后复查取消。
    private func waitIfPaused() async throws {
        if Task.isCancelled { throw CancellationError() }
        guard paused else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pauseWaiters.append(continuation)
        }
        try Task.checkCancellation()
    }

    private func resumeAllWaiters() {
        let waiters = pauseWaiters
        pauseWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// 只向当前代次的事件流发事件；旧轮残留调用直接丢弃。
    private func emit(_ event: ProbeEvent, generation: Int) {
        guard generation == runGeneration else { return }
        eventContinuation?.yield(event)
    }

    private func errorMessage(_ error: Error) -> String {
        if let latencyError = error as? LatencyError {
            switch latencyError {
            case .timeout: return "超时"
            case .connectionFailed(let message): return message
            case .tlsFailed(let message): return message
            case .httpFailed(let code): return "HTTP \(code)"
            case .endpointMissing: return "端点缺失"
            case .zone1034: return "1034"
            case .invalidInput(let message): return message
            case .cancelled: return "已取消"
            }
        }
        if let downloadError = error as? DownloadError {
            switch downloadError {
            case .timeout: return "超时"
            case .unacceptableStatus(let code): return "HTTP \(code)"
            case .noData: return "无下载体"
            case .invalidURL(let url): return "无效 URL \(url)"
            case .cancelled: return "已取消"
            }
        }
        return error.localizedDescription
    }
}
