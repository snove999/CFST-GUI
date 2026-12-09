// KeychainService.swift
// Security 框架 Keychain 存取：WebDAV 密码、GitHub PAT。
// kSecClassGenericPassword，synchronizable false，读取失败返回 nil。
//
// 范围变更：不存 Cloudflare Token（DNS 功能整体砍掉），
// 不存 edgetunnel 管理密码（edgetunnel 回写砍掉）。

import Foundation
import Security

public enum KeychainItem: String, Sendable, CaseIterable {
    /// WebDAV 密码。
    case webdavPassword = "webdav-password"
    /// GitHub Personal Access Token。
    case githubPAT = "github-pat"
    /// Telegram Bot Token。
    case telegramBotToken = "telegram-bot-token"
    /// Telegram Chat ID。
    case telegramChatID = "telegram-chat-id"

    var account: String { rawValue }
}

public enum KeychainService {
    private static let service = "com.ios.cfst-gui"

    /// 保存（已存在则更新）。返回是否成功。
    /// 注意：SecItemUpdate 的 attributes 里不能放 kSecAttrSynchronizable
    ///（它只允许出现在查询条件和新增条目里，放更新属性里会报 -50，
    /// 导致已存在条目永远更新失败）；新增时才带它。另显式指定
    /// kSecAttrAccessibleAfterFirstUnlock，否则默认可访问性在设备锁定
    /// 时读不到凭证，后台巡检会失败。
    @discardableResult
    public static func save(_ value: String, for item: KeychainItem) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrSynchronizable as String] = false
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    /// 读取。失败（不存在/权限问题等）返回 nil，不抛错、不打日志。
    public static func read(_ item: KeychainItem) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// 删除。返回是否成功（不存在也视为成功）。
    @discardableResult
    public static func delete(_ item: KeychainItem) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 是否已保存该项。
    public static func exists(_ item: KeychainItem) -> Bool {
        read(item) != nil
    }
}
