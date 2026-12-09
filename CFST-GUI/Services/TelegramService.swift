// TelegramService.swift
// Telegram Bot 通知：URLSession 调 api.telegram.org/bot<token>/sendMessage。
//
// 全工程 grep 确认此前没有 Telegram 现成服务，本文件为新增。
// Token / Chat ID 经 KeychainService 存取（.telegramBotToken /
// .telegramChatID，与 WebDAV 密码、GitHub PAT 同一 service）。
// Token 只出现在请求 URL 与 Keychain 中，不打日志、不进配置 JSON。

import Foundation

public enum TelegramServiceError: Error, LocalizedError {
    case missingCredentials
    case httpError(Int, String)
    case apiError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .missingCredentials: return "Telegram 未配置：请填写 Bot Token 与 Chat ID"
        case .httpError(let code, let body): return "Telegram 请求失败（HTTP \(code)）：\(body)"
        case .apiError(let m): return "Telegram 返回错误：\(m)"
        case .invalidResponse: return "Telegram 响应无法解析"
        }
    }
}

public enum TelegramService {
    private static let timeout: TimeInterval = 20

    // MARK: - 凭证（KeychainService）

    public static func hasCredentials() -> Bool {
        token() != nil && chatID() != nil
    }

    /// 保存两个凭证：两个都写，任一失败返回 false（不短路，
    /// 否则第一个失败时第二个永远写不上，留下半份凭证）。
    @discardableResult
    public static func saveCredentials(token: String, chatID: String) -> Bool {
        let tokenOK = KeychainService.save(token, for: .telegramBotToken)
        let chatOK = KeychainService.save(chatID, for: .telegramChatID)
        return tokenOK && chatOK
    }

    @discardableResult
    public static func clearCredentials() -> Bool {
        KeychainService.delete(.telegramBotToken) && KeychainService.delete(.telegramChatID)
    }

    // MARK: - 发送

    /// 发送测试消息“CFST-GUI 测试消息”，成功返回真实 message_id。
    @discardableResult
    public static func sendTestMessage() async throws -> Int {
        try await sendMessage("CFST-GUI 测试消息")
    }

    /// 发送一条文本消息，成功返回真实 message_id。
    /// 只供 sendTestMessage 用，不对外公开（全工程无其他调用方）。
    private static func sendMessage(_ text: String) async throws -> Int {
        guard let token = token(), let chatID = chatID(),
              let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else {
            throw TelegramServiceError.missingCredentials
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "chat_id": chatID,
            "text": text,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TelegramServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw TelegramServiceError.httpError(http.statusCode, String(decoding: data.prefix(300), as: UTF8.self))
        }
        guard let decoded = try? JSONDecoder().decode(SendMessageResponse.self, from: data) else {
            throw TelegramServiceError.invalidResponse
        }
        guard decoded.ok, let messageID = decoded.result?.message_id else {
            throw TelegramServiceError.apiError(decoded.description ?? "未知错误")
        }
        return messageID
    }

    private struct SendMessageResponse: Decodable {
        var ok: Bool
        var description: String?
        var result: Result?

        struct Result: Decodable {
            var message_id: Int
        }
    }

    // MARK: - Keychain（经 KeychainService，与其他凭证同一 service）

    private static func token() -> String? { KeychainService.read(.telegramBotToken) }
    private static func chatID() -> String? { KeychainService.read(.telegramChatID) }
}
