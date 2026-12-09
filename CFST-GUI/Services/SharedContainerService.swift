// SharedContainerService.swift
// App Group 共享容器：主 App 与 Share Extension 共享容器。
// Share Extension 把收到的文件/文本写入共享容器，主 App 启动时检查并导入。
//
// 配置组 group.06889f83758db2d2.1 是首选组，不是唯一组：解析时先读
// Bundle.main 里 embedded.mobileprovision 的
// Entitlements.com.apple.security.application-groups，候选组 = provision 组
// + 配置组；可访问组里优先用配置组，否则仅当恰有一个可访问组时用它，
// 否则选不出。这样重签名后组名变了也能跟签名走。
//
// 注意：App Group 需要 App ID 开通 group 能力并签名；未签名
// （unsigned IPA / 本地自签调试）下 containerURL 可能返回 nil，
// 此时本服务各方法仍返回 nil / 空结果、不抛错、不崩溃；解析失败的
// 原因记在 lastResolutionError，供界面/诊断读。

import Foundation

/// App Group 解析失败。文案与 Share Extension 同款。
public enum SharedContainerError: Error, LocalizedError {
    case noAccessibleAppGroup

    public var errorDescription: String? {
        "签名未提供可访问的 App Group。请为主 App 和 Share Extension 授予同一个有效 App Group 后重新签名。"
    }
}

public enum SharedContainerService {

    /// 配置组（首选组）。解析出的 provision 组优先于它，但它始终在候选里。
    public static let groupIdentifier = "group.06889f83758db2d2.1"

    /// 最近一次解析失败的原因；解析成功时清掉。供界面/诊断读。
    nonisolated(unsafe) public static var lastResolutionError: String?

    /// 读 embedded.mobileprovision 里的 App Group 列表；无 provision
    /// 或解析失败时返回 []（配置组仍在候选里）。
    private static func provisionGroups() -> [String] {
        guard let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profile),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    /// 解析并选中一个可访问的共享容器：候选组 = provision 组 + 配置组；
    /// 优先用配置组，否则仅当恰有一个可访问组时用它；选不出时抛错。
    /// 本函数是唯一调用 containerURL(forSecurityApplicationGroupIdentifier:)
    /// 的地方。
    public static func resolveContainer() throws -> (group: String, url: URL) {
        var candidates = provisionGroups()
        if !candidates.contains(groupIdentifier) {
            candidates.append(groupIdentifier)
        }
        let accessible = candidates.compactMap { group -> (String, URL)? in
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
            return (group, url)
        }
        if let selected = accessible.first(where: { $0.0 == groupIdentifier })
            ?? (accessible.count == 1 ? accessible.first : nil) {
            lastResolutionError = nil
            return selected
        }
        let error = SharedContainerError.noAccessibleAppGroup
        lastResolutionError = error.localizedDescription
        throw error
    }

    /// 共享容器根目录。未开通/未签名时返回 nil。
    public static func containerURL() -> URL? {
        try? resolveContainer().url
    }

    /// 共享容器是否可用。
    public static var isAvailable: Bool {
        containerURL() != nil
    }

    /// 列出共享容器根目录下的文件（不含子目录递归）。
    /// 不可用时返回 []。
    public static func listSharedFiles() -> [URL] {
        guard let root = containerURL() else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 读共享容器里指定相对路径的文本。不存在/不可用返回 nil。
    public static func readSharedText(relativePath: String) -> String? {
        guard let root = containerURL() else { return nil }
        let url = root.appendingPathComponent(relativePath)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 读共享容器里指定相对路径的数据。不存在/不可用返回 nil。
    public static func readSharedData(relativePath: String) -> Data? {
        guard let root = containerURL() else { return nil }
        let url = root.appendingPathComponent(relativePath)
        return try? Data(contentsOf: url)
    }

    /// 主 App 启动时检查并导入：读出共享容器内全部文件内容，
    /// 返回 (文件名, 文本内容) 列表；调用方按内容决定如何导入
    /// （如 IP 列表、配置文件），导入成功后自行调用 consumeSharedFile 删除。
    /// 容器不可用时返回 []。
    public static func importPendingSharedFiles() -> [(fileName: String, content: String)] {
        listSharedFiles().compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return (url.lastPathComponent, text)
        }
    }

    /// 导入后删除共享容器里的文件（消费掉，避免重复导入）。
    /// 失败返回 false。
    @discardableResult
    public static func consumeSharedFile(fileName: String) -> Bool {
        guard let root = containerURL() else { return false }
        let url = root.appendingPathComponent(fileName)
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    /// 写入共享容器（供调试/主 App 回写场景；正常由 Share Extension 写）。
    /// 容器不可用返回 false。
    @discardableResult
    public static func writeSharedText(_ text: String, relativePath: String) -> Bool {
        guard let root = containerURL() else { return false }
        let url = root.appendingPathComponent(relativePath)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }
}
