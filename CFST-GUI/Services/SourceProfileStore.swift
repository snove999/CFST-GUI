// SourceProfileStore.swift
// CFST-GUI iOS — 来源档案（SourceProfile）持久化。
//
// 工具链：Xcode 26.6 / SDK 26.5 / Swift 6.3 / Swift Language Mode 6，iOS 18.0+
// 只用系统框架（Foundation），无第三方库。
//
// 存储位置：Documents/source-profiles.json，内容为 JSON 数组 [SourceProfile]，
// 原子写 + 0600 权限。文件不存在返回 []；损坏文件改名留档后返回 []。

import Foundation

public enum SourceProfileStoreError: Error, LocalizedError {
    case writeFailed(Error)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let e): return "Profile 保存失败：\(e.localizedDescription)"
        }
    }
}

/// 来源档案存储。actor 保证读写串行。
public actor SourceProfileStore {

    public static let shared = SourceProfileStore()

    public static let fileName = "source-profiles.json"

    private let fileManager = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init() {}

    // MARK: - 路径

    public var fileURL: URL {
        documentsDirectory.appendingPathComponent(Self.fileName)
    }

    private var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // MARK: - 加载 / 保存

    /// 加载全部档案。文件不存在返回 []；文件损坏时改名留档
    /// （source-profiles.json.corrupt-时间戳）后返回 []。
    /// 读不到数据（瞬时 I/O 失败）不隔离文件，只按空返回，下次启动再读；
    /// 只有读到数据但解码失败才算损坏。
    public func load() async -> [SourceProfile] {
        let url = fileURL
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let profiles = try? decoder.decode([SourceProfile].self, from: data) else {
            quarantineCorruptFile(url)
            return []
        }
        return profiles
    }

    /// 保存全部档案：原子写 + 0600 权限。
    public func save(_ profiles: [SourceProfile]) async throws {
        let data: Data
        do {
            data = try encoder.encode(profiles)
        } catch {
            throw SourceProfileStoreError.writeFailed(error)
        }
        do {
            try data.write(to: fileURL, options: [.atomic])
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw SourceProfileStoreError.writeFailed(error)
        }
    }

    // MARK: - AppState 启动入口

    /// AppState 启动时调用的入口：加载已保存的档案，无文件或文件损坏返回 []。
    /// 签名：`static func loadForStartup() async -> [SourceProfile]`。
    /// 用法（AppState 初始化处）：`profiles = await SourceProfileStore.loadForStartup()`。
    public static func loadForStartup() async -> [SourceProfile] {
        await shared.load()
    }

    // MARK: - 内部

    /// 损坏文件改名留档：source-profiles.json.corrupt-yyyyMMdd-HHmmss.SSS
    ///（毫秒戳：同秒内两次损坏不互相覆盖）。
    private func quarantineCorruptFile(_ url: URL) {
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss.SSS"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: Date())
        }()
        let quarantined = url.deletingLastPathComponent()
            .appendingPathComponent("\(Self.fileName).corrupt-\(stamp)")
        try? fileManager.moveItem(at: url, to: quarantined)
    }
}
