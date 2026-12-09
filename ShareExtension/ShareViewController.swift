import UIKit
import UniformTypeIdentifiers

/// Share Extension：接收其它 App 分享来的 IP 清单文件 / 文本，
/// 写入 App Group 共享容器，供主 App 读取。
///
/// 配置组 group.06889f83758db2d2.1 是首选组，不是唯一组：解析时先读
/// Bundle.main 里 embedded.mobileprovision 的
/// Entitlements.com.apple.security.application-groups，候选组 = provision 组
/// + 配置组；可访问组里优先用配置组，否则仅当恰有一个可访问组时用它。
/// 未签名安装时 App Group 可能不生效，选不出可用组时在界面上显示
/// 明确报错，不静默丢弃。本文件不引用主 App 的任何类型。
/// 导入计数：loadItem 回调在任意线程执行，用锁保护。
/// 放文件作用域（不嵌进 ShareViewController），避免继承 @MainActor 隔离。
private final class ShareImportCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var importedValue = 0
    private var failedValue = 0
    func addImported() { lock.lock(); defer { lock.unlock() }; importedValue += 1 }
    func addFailed() { lock.lock(); defer { lock.unlock() }; failedValue += 1 }
    func snapshot() -> (imported: Int, failed: Int) {
        lock.lock(); defer { lock.unlock() }
        return (importedValue, failedValue)
    }
}

final class ShareViewController: UIViewController {

    private let appGroupID = "group.06889f83758db2d2.1"
    private let inboxFolder = "Inbox"

    private let statusLabel: UILabel = {
        let label = UILabel()
        label.text = "正在导入到 CFST-GUI…"
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
        importSharedItems()
    }

    // MARK: - 导入

    private func importSharedItems() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
            finish(message: "没有可导入的内容")
            return
        }

        let inboxURL: URL
        do {
            inboxURL = try sharedInboxURL()
        } catch ShareInboxError.noAccessibleAppGroup {
            finish(message: "签名未提供可访问的 App Group。请为主 App 和 Share Extension 授予同一个有效 App Group 后重新签名。")
            return
        } catch ShareInboxError.createDirectoryFailed(let error) {
            finish(message: "创建收件箱目录失败：\(error.localizedDescription)")
            return
        } catch {
            finish(message: "共享容器不可用（\(error.localizedDescription)）")
            return
        }

        let group = DispatchGroup()
        let counts = ShareImportCounts()

        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] data, _ in
                        defer { group.leave() }
                        guard let self, let url = data as? URL else { counts.addFailed(); return }
                        if self.copyFile(at: url, to: inboxURL) { counts.addImported() } else { counts.addFailed() }
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { [weak self] data, _ in
                        defer { group.leave() }
                        guard let self, let text = data as? String else { counts.addFailed(); return }
                        if self.saveText(text, to: inboxURL) { counts.addImported() } else { counts.addFailed() }
                    }
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            let (imported, failed) = counts.snapshot()
            self?.finish(message: "已导入 \(imported) 项" + (failed > 0 ? "，失败 \(failed) 项" : ""))
        }
    }

    // MARK: - 共享容器

    /// 共享容器解析失败的两种情况：无可用组 / 目录创建失败。
    private enum ShareInboxError: Error {
        case noAccessibleAppGroup
        case createDirectoryFailed(Error)
    }

    /// 读 embedded.mobileprovision 里的 App Group 列表；无 provision
    /// 或解析失败时返回 []（配置组仍在候选里）。
    private func provisionGroups() -> [String] {
        guard let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profile),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    /// 解析并选中一个可访问的共享容器：候选组 = provision 组 + 配置组
    /// （appGroupID）；优先用配置组，否则仅当恰有一个可访问组时用它；
    /// 选不出时抛 noAccessibleAppGroup。本函数是唯一调用
    /// containerURL(forSecurityApplicationGroupIdentifier:) 的地方。
    private func resolveContainer() throws -> (group: String, url: URL) {
        var candidates = provisionGroups()
        if !candidates.contains(appGroupID) {
            candidates.append(appGroupID)
        }
        let accessible = candidates.compactMap { group -> (String, URL)? in
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
            return (group, url)
        }
        if let selected = accessible.first(where: { $0.0 == appGroupID })
            ?? (accessible.count == 1 ? accessible.first : nil) {
            return selected
        }
        throw ShareInboxError.noAccessibleAppGroup
    }

    private func sharedInboxURL() throws -> URL {
        let container = try resolveContainer().url
        let inbox = container.appendingPathComponent(inboxFolder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            return inbox
        } catch {
            throw ShareInboxError.createDirectoryFailed(error)
        }
    }

    /// 纯文件操作，不碰 UI，标 nonisolated 供 loadItem 回调直接调用。
    private nonisolated func copyFile(at sourceURL: URL, to inboxURL: URL) -> Bool {
        // 分享进来的文件 URL 可能是安全作用域资源，先进入作用域再复制。
        let needsScope = sourceURL.startAccessingSecurityScopedResource()
        defer { if needsScope { sourceURL.stopAccessingSecurityScopedResource() } }
        let destination = inboxURL.appendingPathComponent(sourceURL.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destination)
            return true
        } catch {
            return false
        }
    }

    /// 纯文件操作，不碰 UI，标 nonisolated 供 loadItem 回调直接调用。
    private nonisolated func saveText(_ text: String, to inboxURL: URL) -> Bool {
        let fileName = "shared-\(Int(Date().timeIntervalSince1970)).txt"
        let destination = inboxURL.appendingPathComponent(fileName)
        do {
            try text.write(to: destination, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 完成

    private func finish(message: String) {
        statusLabel.text = message
        // 短暂展示结果后关闭扩展。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }
}
