// ConfigStore.swift
// 配置持久化：~/Documents/cfst-gui-config.json
//
// 上游语义（只读参考 internal/kernel/appcore/config.go，代码未复制）：
// 信封 { config_snapshot, saved_at, schema_version = "cfst-gui-config-v2" }，
// 缺文件按默认配置处理，写文件 0600、原子写。
//
// 本文件刻意不引用 Engine 的 Config / ProbeConfig / CFIPConfig
// 等具体类型（它们由 Models/Config.swift 定义，本文件
// 若重定义同名 struct 会编译冲突）。快照以 [String: Any] JSON 字典流转，
// 加一个通用 Codable 信封 struct 供需要强类型快照的调用方使用。

import Foundation

/// 配置信封 schema 版本（与上游 contracts.ConfigSchemaVersion 一致）。
public enum ConfigSchema {
    public static let version = "cfst-gui-config-v2"
    public static let fileName = "cfst-gui-config.json"
    public static let draftFileName = "cfst-gui-config.draft.json"
}

/// 通用 Codable 快照信封。Snapshot 由调用方提供具体 Codable 类型；
/// ConfigStore 自身只用 [String: Any] 字典路径，不绑定 Engine 的 Config 类型。
public struct ConfigSnapshotEnvelope<Snapshot: Codable>: Codable {
    public var configSnapshot: Snapshot
    public var savedAt: Date
    public var schemaVersion: String

    public init(configSnapshot: Snapshot, savedAt: Date = Date(), schemaVersion: String = ConfigSchema.version) {
        self.configSnapshot = configSnapshot
        self.savedAt = savedAt
        self.schemaVersion = schemaVersion
    }

    enum CodingKeys: String, CodingKey {
        case configSnapshot = "config_snapshot"
        case savedAt = "saved_at"
        case schemaVersion = "schema_version"
    }
}

public enum ConfigStoreError: Error, LocalizedError {
    case unreadable(Error)
    case malformed(String)
    case writeFailed(Error)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let e): return "配置读取失败：\(e.localizedDescription)"
        case .malformed(let m): return "配置文件格式错误：\(m)"
        case .writeFailed(let e): return "配置写入失败：\(e.localizedDescription)"
        }
    }
}

/// 配置存储。actor 保证读写串行；快照为 JSON 字典，缺失字段补默认值、
/// 未知顶层字段丢弃（白名单见 knownTopLevelKeys）。
public actor ConfigStore {

    public static let shared = ConfigStore()

    private let fileManager = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public init() {}

    // MARK: - 路径

    public var configURL: URL {
        documentsDirectory.appendingPathComponent(ConfigSchema.fileName)
    }

    public var draftURL: URL {
        documentsDirectory.appendingPathComponent(ConfigSchema.draftFileName)
    }

    private var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: - 默认值与白名单

    /// 已知顶层键。保存时只保留这些键，未知字段丢弃；
    /// 加载时缺失的键用 defaultSnapshot() 的值补齐。
    /// 键名与上游 config_snapshot 的顶层键保持一致。
    public static let knownTopLevelKeys: Set<String> = [
        "probe", "cfip", "sources", "scheduler", "canary",
        "github", "webdav", "ui", "colo"
    ]

    /// 默认快照。只给顶层默认值，具体子字段默认值由各模块自行补齐。
    public static func defaultSnapshot() -> [String: Any] {
        [
            "probe": [:] as [String: Any],
            "cfip": [:] as [String: Any],
            "sources": [] as [[String: Any]],
            "scheduler": ["enabled": false] as [String: Any],
            "canary": ["enabled": false] as [String: Any],
            "github": [:] as [String: Any],
            "webdav": [:] as [String: Any],
            "ui": [:] as [String: Any],
            "colo": [:] as [String: Any],
        ]
    }

    /// 归一化：缺失字段补默认、未知字段丢弃。
    public static func normalized(_ snapshot: [String: Any]) -> [String: Any] {
        var out = defaultSnapshot()
        for key in knownTopLevelKeys where snapshot[key] != nil {
            out[key] = snapshot[key]
        }
        return out
    }

    // MARK: - 加载 / 保存（字典路径）

    /// 加载配置。文件不存在返回默认快照（existed = false）；
    /// 信封 schema_version 不是 cfst-gui-config-v2 时按格式错误抛出。
    public func load() throws -> (snapshot: [String: Any], existed: Bool) {
        let url = configURL
        guard fileManager.fileExists(atPath: url.path) else {
            return (Self.defaultSnapshot(), false)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ConfigStoreError.unreadable(error)
        }
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let snapshot = json["config_snapshot"] as? [String: Any]
        else {
            throw ConfigStoreError.malformed("缺少 config_snapshot 或 JSON 不是对象")
        }
        if let version = json["schema_version"] as? String,
           version != ConfigSchema.version {
            throw ConfigStoreError.malformed("schema_version 为 \(version)，期望 \(ConfigSchema.version)")
        }
        return (Self.normalized(snapshot), true)
    }

    /// 保存配置：归一化后写信封，原子写 + 0600 权限。
    @discardableResult
    public func save(_ snapshot: [String: Any]) throws -> [String: Any] {
        let normalized = Self.normalized(snapshot)
        let envelope: [String: Any] = [
            "config_snapshot": normalized,
            "saved_at": ISO8601DateFormatter().string(from: Date()),
            "schema_version": ConfigSchema.version,
        ]
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: envelope,
                options: [.prettyPrinted, .sortedKeys]
            )
        } catch {
            throw ConfigStoreError.writeFailed(error)
        }
        try writeAtomically(data: data, to: configURL)
        return normalized
    }

    // MARK: - 加载 / 保存（通用 Codable 路径）

    /// 强类型快照加载：调用方自带 Snapshot: Codable 类型。
    public func loadTyped<Snapshot: Codable>(_: Snapshot.Type) throws -> (snapshot: Snapshot, existed: Bool) {
        let url = configURL
        guard fileManager.fileExists(atPath: url.path) else {
            throw ConfigStoreError.malformed("配置文件不存在，无法解码强类型快照")
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let envelope = try decoder.decode(ConfigSnapshotEnvelope<Snapshot>.self, from: data)
            guard envelope.schemaVersion == ConfigSchema.version else {
                throw ConfigStoreError.malformed("schema_version 为 \(envelope.schemaVersion)")
            }
            return (envelope.configSnapshot, true)
        } catch let e as ConfigStoreError {
            throw e
        } catch {
            throw ConfigStoreError.malformed(error.localizedDescription)
        }
    }

    /// 强类型快照保存。
    public func saveTyped<Snapshot: Codable>(_ snapshot: Snapshot) throws {
        let envelope = ConfigSnapshotEnvelope(configSnapshot: snapshot)
        let data = try encoder.encode(envelope)
        try writeAtomically(data: data, to: configURL)
    }

    // MARK: - 草稿

    /// 草稿保存（未确认的编辑，不动正式配置）。
    public func saveDraft(_ snapshot: [String: Any]) throws {
        let envelope: [String: Any] = [
            "config_snapshot": Self.normalized(snapshot),
            "saved_at": ISO8601DateFormatter().string(from: Date()),
            "schema_version": ConfigSchema.version,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys]
        )
        try writeAtomically(data: data, to: draftURL)
    }

    /// 草稿加载；无草稿返回 nil。
    public func loadDraft() throws -> [String: Any]? {
        let url = draftURL
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let snapshot = json["config_snapshot"] as? [String: Any]
        else {
            throw ConfigStoreError.malformed("草稿缺少 config_snapshot")
        }
        return Self.normalized(snapshot)
    }

    /// 丢弃草稿（正式保存成功后调用）。
    public func discardDraft() throws {
        guard fileManager.fileExists(atPath: draftURL.path) else { return }
        try fileManager.removeItem(at: draftURL)
    }

    public var hasDraft: Bool {
        fileManager.fileExists(atPath: draftURL.path)
    }

    // MARK: - 导出

    /// 导出配置 JSON（Documents/exports/cfst-gui-config-<时间戳>.json）。
    /// 调用方拿到 URL 后用 UIActivityViewController / ShareLink 分享。
    public func exportJSON() throws -> URL {
        let (snapshot, _) = try load()
        let envelope: [String: Any] = [
            "config_snapshot": snapshot,
            "saved_at": ISO8601DateFormatter().string(from: Date()),
            "schema_version": ConfigSchema.version,
        ]
        let data = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys]
        )
        let dir = documentsDirectory.appendingPathComponent("exports", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = fileTimestamp()
        let url = dir.appendingPathComponent("cfst-gui-config-\(stamp).json")
        try writeAtomically(data: data, to: url)
        return url
    }

    /// 导出配置 ZIP（单个 JSON 文件的 stored ZIP，无第三方库）。
    ///
    /// 说明：系统 Compression 框架只提供 deflate 流，不直接生成 ZIP 容器；
    /// 这里用纯 Foundation 手写 ZIP 容器（method 0 = stored，不压缩，
    /// 配置文件小，不压缩没有实际损失），标准解压工具均可打开。
    /// 入口名固定为 cfst-gui-config.json。
    public func exportZIP() throws -> URL {
        let jsonURL = try exportJSON()
        let payload = try Data(contentsOf: jsonURL)
        let zipData = makeStoredZIP(entryName: "cfst-gui-config.json", payload: payload)
        let dir = documentsDirectory.appendingPathComponent("exports", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cfst-gui-config-\(fileTimestamp()).zip")
        try writeAtomically(data: zipData, to: url)
        return url
    }

    // MARK: - 内部

    /// 原子写 + 0600。Data.write(.atomic) 先写临时文件再替换，
    /// 之后再把权限设为 0600（atomic 替换会继承临时文件的默认权限，
    /// 所以必须写完后显式修正）。
    private func writeAtomically(data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: [.atomic])
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            throw ConfigStoreError.writeFailed(error)
        }
    }

    private func fileTimestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    // MARK: - ZIP（stored，纯 Foundation）

    private func crc32(_ data: Data) -> UInt32 {
        // CRC-32 / ISO 3309，查表法。
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1
            }
            table[i] = c
        }
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    private func makeStoredZIP(entryName: String, payload: Data) -> Data {
        var out = Data()
        func u16(_ v: UInt16) {
            var v = v.littleEndian
            out.append(Data(bytes: &v, count: 2))
        }
        func u32(_ v: UInt32) {
            var v = v.littleEndian
            out.append(Data(bytes: &v, count: 4))
        }
        let name = Data(entryName.utf8)
        let crc = crc32(payload)
        let size = UInt32(payload.count)

        // Local file header
        u32(0x04034b50); u16(20); u16(0x0800); u16(0) // 版本 / 标志 UTF-8 / method stored
        u16(0); u16(0)                                // 时间 / 日期（0 = 1980-01-01，可接受）
        u32(crc); u32(size); u32(size)
        u16(UInt16(name.count)); u16(0)
        out.append(name)
        out.append(payload)
        let centralOffset = UInt32(out.count)

        // Central directory
        u32(0x02014b50); u16(20); u16(20); u16(0x0800); u16(0)
        u16(0); u16(0)
        u32(crc); u32(size); u32(size)
        u16(UInt16(name.count)); u16(0); u16(0); u16(0); u16(0)
        u32(0); u32(0)
        out.append(name)

        // End of central directory
        u32(0x06054b50); u16(0); u16(0); u16(1); u16(1)
        u32(UInt32(out.count) - centralOffset)
        u32(centralOffset); u16(0)
        return out
    }
}
