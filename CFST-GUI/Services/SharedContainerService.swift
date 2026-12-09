// SharedContainerService.swift
// App Group 共享容器：主 App 与 Share Extension 共享容器。
// Share Extension 把收到的文件/文本写入共享容器，主 App 启动时检查并导入。
//
// 证书无关：不依赖写死的组名。解析时读 Bundle.main 里
// embedded.mobileprovision 的 Entitlements.com.apple.security.application-groups，
// 候选组 = provision 组 + entitlements 文件里声明的配置组；排好序后取第一个
// 可访问的组。主 App 与 Share Extension 用同一条规则，两边落在同一个组上，
// 换证书（组名变了）不用改代码。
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

    /// entitlements 文件里声明的组；只是候选之一，不再优先。
    /// 运行时选中的组由 resolveContainer 按排序后的第一个可访问组决定。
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

    /// 解析并选中一个可访问的共享容器：候选组 = provision 组 + 配置组，
    /// 排好序后取第一个可访问的组（配置组只是候选之一，不优先）。
    /// 主 App 与 Share Extension 用同一条规则，两边落在同一个组上。
    /// 本函数是唯一调用 containerURL(forSecurityApplicationGroupIdentifier:)
    /// 的地方。
    public static func resolveContainer() throws -> (group: String, url: URL) {
        var candidates = provisionGroups()
        if !candidates.contains(groupIdentifier) {
            candidates.append(groupIdentifier)
        }
        for group in candidates.sorted() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                lastResolutionError = nil
                return (group, url)
            }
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

    /// 列出共享容器根目录与 Inbox/ 子目录下的文件（不含子目录递归）。
    /// Share Extension 把收到的文件写进 Inbox/，只列根目录会把 Inbox 文件夹
    /// 本身当成一个条目，读目录文本失败被丢掉，分享导入永远读不到
    ///（2026-12-10 实测：扩展已写进 Inbox，主 App 启动导入一直是 0 条）。
    /// 不可用时返回 []。
    public static func listSharedFiles() -> [URL] {
        guard let root = containerURL() else { return [] }
        let rootFiles = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        let inboxFiles = (try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        let files = (rootFiles + inboxFiles).filter { !$0.hasDirectoryPath }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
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
    public static func importPendingSharedFiles() -> [(fileName: String, relativePath: String, content: String)] {
        guard let root = containerURL() else { return [] }
        return listSharedFiles().compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let relativePath = url.path.hasPrefix(root.path + "/")
                ? String(url.path.dropFirst(root.path.count + 1))
                : url.lastPathComponent
            return (url.lastPathComponent, relativePath, text)
        }
    }

    /// 导入后删除共享容器里的文件（消费掉，避免重复导入）。
    /// relativePath 为 importPendingSharedFiles 返回的容器内相对路径
    ///（根目录文件是文件名，Inbox 文件是 "Inbox/文件名"）。
    /// 失败返回 false。
    @discardableResult
    public static func consumeSharedFile(relativePath: String) -> Bool {
        guard let root = containerURL() else { return false }
        let url = root.appendingPathComponent(relativePath)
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
