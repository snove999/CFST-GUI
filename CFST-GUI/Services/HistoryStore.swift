// HistoryStore.swift
// 测速历史记录存储：~/Documents/result-history.json
//
// 上游语义（只读参考 internal/kernel/appcore/result_history.go、
// history/records.go，代码未复制）：保留 30 天、上限 12000 条、
// 坏文件改名 .corrupt-时间戳 留档后重建、按 address+batchId 去重取最新。
//
// 本文件定义自己的 StoredHistoryRecord，不重定义 Models 里的类型。

import Foundation

/// 历史文件信封版本。
public enum HistorySchema {
    public static let version = "result-history-v1"
    public static let fileName = "result-history.json"
    public static let retentionDays = 30
    public static let maxRecords = 12000
    /// 上游对超大历史文件的字节上限由读路径处理；这里只做记录数上限。
    public static let maxFileBytes = 32 * 1024 * 1024
}

/// 单条历史记录。本文件自有类型（StoredHistoryRecord），不与 Models 冲突。
public struct StoredHistoryRecord: Codable, Sendable, Equatable {
    /// 测速结果地址，格式 ip:port。
    public var address: String
    /// 所属批次 ID。
    public var batchId: String
    /// 测速时间，毫秒时间戳。
    public var timestamp: Int64
    public var ip: String
    public var port: Int
    public var colo: String
    public var country: String
    public var statusCode: Int
    public var delayMs: Double
    public var downloadMbps: Double
    public var receivedBytes: Int64
    public var verdict: String

    public init(
        address: String, batchId: String, timestamp: Int64,
        ip: String, port: Int, colo: String = "", country: String = "",
        statusCode: Int = 0, delayMs: Double = 0, downloadMbps: Double = 0,
        receivedBytes: Int64 = 0, verdict: String = ""
    ) {
        self.address = address
        self.batchId = batchId
        self.timestamp = timestamp
        self.ip = ip
        self.port = port
        self.colo = colo
        self.country = country
        self.statusCode = statusCode
        self.delayMs = delayMs
        self.downloadMbps = downloadMbps
        self.receivedBytes = receivedBytes
        self.verdict = verdict
    }

    enum CodingKeys: String, CodingKey {
        case address
        case batchId = "batch_id"
        case timestamp
        case ip, port, colo, country
        case statusCode = "status_code"
        case delayMs = "delay_ms"
        case downloadMbps = "download_mbps"
        case receivedBytes = "received_bytes"
        case verdict
    }

    /// 去重键：address + batchId（与上游 history.RecordKey 一致）。
    public var dedupeKey: String { "\(address)|\(batchId)" }
}

/// 历史文件信封。
public struct HistoryFile: Codable {
    public var records: [StoredHistoryRecord]
    public var schemaVersion: String
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case records
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
    }
}

public enum HistoryStoreError: Error, LocalizedError {
    case unreadable(Error)
    case writeFailed(Error)
    case quarantineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let e): return "历史读取失败：\(e.localizedDescription)"
        case .writeFailed(let e): return "历史写入失败：\(e.localizedDescription)"
        case .quarantineFailed(let m): return "坏历史文件留档失败：\(m)"
        }
    }
}

/// 历史记录存储。actor 保证合并读写串行。
public actor HistoryStore {

    public static let shared = HistoryStore()

    private let fileManager = FileManager.default

    public init() {}

    public var historyURL: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(HistorySchema.fileName)
    }

    // MARK: - 查询（无副作用：过期只在写入时清理，坏文件只按空历史返回）

    /// 返回保留期（30 天）内的全部记录，按时间倒序。
    public func query() -> [StoredHistoryRecord] {
        let stored = (try? load(quarantine: false)) ?? []
        let cutoff = cutoffMillis()
        return stored.filter { $0.timestamp >= cutoff }
            .sorted { $0.timestamp > $1.timestamp }
    }

    // MARK: - 合并写入（唯一写入实现）

    /// 合并一批记录：按 address+batchId 去重取最新（只有内容不同且
    /// 测速时间不更旧的记录才替换已存记录，迟到的旧快照不覆盖新结果），
    /// 再清过期、截断到 12000 条（留最新），原子写回。
    /// 返回 (mergedCount, warning)：mergedCount 是本次实际并入的新/更新
    /// 记录数（不是写回后的总条数）；warning 用于告知“原文件已留档重建”。
    @discardableResult
    public func merge(_ incoming: [StoredHistoryRecord]) throws -> (mergedCount: Int, warning: String?) {
        let (stored, warning) = try loadWithWarning(quarantine: true)
        var byKey = [String: StoredHistoryRecord]()
        // 已存记录按时间升序填表，后写的覆盖先写的，去重取最新。
        for record in stored.sorted(by: { $0.timestamp < $1.timestamp }) {
            byKey[record.dedupeKey] = record
        }
        var changed = false
        var mergedCount = 0
        for record in incoming {
            guard isValid(record) else { continue }
            if let existing = byKey[record.dedupeKey] {
                // 只有更新、且时间不更旧时才替换。
                if record.timestamp >= existing.timestamp && record != existing {
                    byKey[record.dedupeKey] = record
                    changed = true
                    mergedCount += 1
                }
            } else {
                byKey[record.dedupeKey] = record
                changed = true
                mergedCount += 1
            }
        }
        var all = Array(byKey.values)
        let (dropped, pruned) = Self.prune(all, now: Date())
        all = pruned
        if dropped > 0 { changed = true }
        if changed || warning != nil {
            try write(all)
        }
        return (mergedCount, warning)
    }

    // MARK: - 清理规则

    /// 过期（30 天前）清理 + 超量（12000 条）留最新。
    public static func prune(_ records: [StoredHistoryRecord], now: Date) -> (dropped: Int, kept: [StoredHistoryRecord]) {
        let cutoff = Int64(now.addingTimeInterval(TimeInterval(-HistorySchema.retentionDays * 24 * 3600)).timeIntervalSince1970 * 1000)
        let fresh = records.filter { $0.timestamp >= cutoff }
        let sorted = fresh.sorted { $0.timestamp > $1.timestamp }
        let kept = Array(sorted.prefix(HistorySchema.maxRecords))
        return (records.count - kept.count, kept)
    }

    // MARK: - 内部

    private func cutoffMillis() -> Int64 {
        Int64(Date().addingTimeInterval(TimeInterval(-HistorySchema.retentionDays * 24 * 3600)).timeIntervalSince1970 * 1000)
    }

    private func isValid(_ record: StoredHistoryRecord) -> Bool {
        !record.address.isEmpty && !record.batchId.isEmpty && record.timestamp > 0 && !record.ip.isEmpty
    }

    /// 读并归一化。quarantine = true 时坏文件/超大文件改名留档后按空历史重建；
    /// false 时只按空历史返回，不动文件（查询路径）。
    private func load(quarantine: Bool) throws -> [StoredHistoryRecord] {
        try loadWithWarning(quarantine: quarantine).records
    }

    private func loadWithWarning(quarantine: Bool) throws -> (records: [StoredHistoryRecord], warning: String?) {
        let url = historyURL
        guard fileManager.fileExists(atPath: url.path) else {
            return ([], nil)
        }
        if let size = try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int,
           size > HistorySchema.maxFileBytes {
            if !quarantine { return ([], nil) }
            let warning = try quarantineFile(reason: "历史文件超过 \(HistorySchema.maxFileBytes) 字节上限")
            return ([], warning)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw HistoryStoreError.unreadable(error)
        }
        let decoder = JSONDecoder()
        do {
            let file = try decoder.decode(HistoryFile.self, from: data)
            return (file.records.filter(isValid), nil)
        } catch {
            // 兼容上游可能的老格式：顶层直接是记录数组。
            if let records = try? decoder.decode([StoredHistoryRecord].self, from: data) {
                return (records.filter(isValid), nil)
            }
            if !quarantine { return ([], nil) }
            let warning = try quarantineFile(reason: "历史文件 JSON 损坏（\(error.localizedDescription)）")
            return ([], warning)
        }
    }

    /// 坏文件改名留档：result-history.json.corrupt-yyyyMMdd-HHmmss.SSS。
    /// 改名失败时抛出，调用方不得覆盖原文件。
    private func quarantineFile(reason: String) throws -> String {
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss.SSS"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: Date())
        }()
        let backupURL = historyURL.appendingPathExtension("corrupt-\(stamp)")
        do {
            try fileManager.moveItem(at: historyURL, to: backupURL)
        } catch {
            throw HistoryStoreError.quarantineFailed("\(reason)，留档失败：\(error.localizedDescription)")
        }
        return "历史文件已损坏（\(reason)），已留档为 \(backupURL.lastPathComponent) 并重建。"
    }

    private func write(_ records: [StoredHistoryRecord]) throws {
        let file = HistoryFile(
            records: records.sorted { $0.timestamp > $1.timestamp },
            schemaVersion: HistorySchema.version,
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(file)
        } catch {
            throw HistoryStoreError.writeFailed(error)
        }
        do {
            try data.write(to: historyURL, options: [.atomic])
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyURL.path)
        } catch {
            throw HistoryStoreError.writeFailed(error)
        }
    }
}
