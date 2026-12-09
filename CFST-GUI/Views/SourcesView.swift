// SourcesView.swift
// CFST-GUI — Sources：源列表、添加源（URL/文件/手动）、文件选择、
// source-profiles 保存/切换/复制/导入、COLO 过滤、预览、IP 库选择与生成。
// 只用 SwiftUI / Foundation / UIKit（经 DocumentPickerBridge）。
// Entries 的唯一事实来源是 appState.entries；档案经 SourceProfileStore 持久化。

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 添加方式

enum SourceKind: String, CaseIterable, Identifiable {
    case url = "URL"
    case file = "文件"
    case manual = "手动"

    var id: String { rawValue }
}

struct SourcesView: View {
    @EnvironmentObject private var appState: AppState

    // 添加源
    @State private var addKind: SourceKind = .url
    @State private var urlText: String = ""
    @State private var manualText: String = ""
    @State private var showDocumentPicker: Bool = false
    @State private var pickedFileName: String? = nil

    // Profile 编辑
    @State private var profileNameDraft: String = ""
    @State private var showProfileImportPicker: Bool = false
    @State private var didLoadProfiles: Bool = false
    /// 过滤控件是否已从活动 Profile 同步过一次：启动时 Profiles 可能晚于
    /// Sources 出现，首轮没同步到就等档案到了再补一次（见 L1）。
    @State private var didSyncFilters: Bool = false

    // COLO 过滤与 IP 模式（绑定到当前活动 Profile，见 applyFilterSettings）。
    @State private var coloEnabled: Bool = false
    @State private var coloMode: ColoFilterMode = .allow
    @State private var coloText: String = ""
    @State private var ipMode: SourceIPMode = .both

    // 预览
    @State private var previewInput: String = ""
    @State private var previewLines: [String] = []
    @State private var previewSummary: String = ""

    // IP 库生成
    @State private var selectedLibrary: CloudflareIPLibrary = .cloudflareIPv4
    @State private var ipCount: Int = 100
    @State private var genPortOption: SourceParser.PortOption = .any

    // 最近一次操作的结果反馈。
    @State private var statusMessage: String = ""

    private var tcpPort: Int { appState.config.probe.tcpPort }

    var body: some View {
        ZStack {
            AppTheme.backgroundGradient.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GradientTitleText(text: "输入源", font: .title2)
                    if !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.secondaryText)
                    }
                    sourcesSection
                    addSourceSection
                    profilesSection
                    coloFilterSection
                    previewSection
                    ipLibrarySection
                }
                .padding()
            }
        }
        .sheet(isPresented: $showDocumentPicker) {
            DocumentPickerBridge(
                // .txt / .csv / 无后缀文件都接受：.data 兜底无后缀文件，
                // 读到非 UTF-8 文本时 importSourceFile 会报错（见 M25）。
                allowedContentTypes: [.plainText, .commaSeparatedText, .data],
                onPick: { url in importSourceFile(url) },
                onCancel: { }
            )
        }
        .sheet(isPresented: $showProfileImportPicker) {
            DocumentPickerBridge(
                allowedContentTypes: [.plainText, .commaSeparatedText, .data],
                onPick: { url in importProfileFile(url) },
                onCancel: { }
            )
        }
        .task {
            guard !didLoadProfiles else { return }
            didLoadProfiles = true
            // Profiles 由 AppState.loadInitialState() 在分享导入之前加载；
            // 此处不再从磁盘补读，只同步过滤控件。
            if let active = appState.profiles.first(where: { $0.id == appState.activeProfileID }) {
                syncFilterControls(from: active)
                didSyncFilters = true
            }
        }
        .onChange(of: appState.profiles) { _, _ in
            // 档案晚于本页出现：首轮没同步到过滤控件，等档案到了补一次；
            // 同步过就不再动，避免覆盖用户刚改的控件值。
            guard !didSyncFilters,
                  let active = appState.profiles.first(where: { $0.id == appState.activeProfileID }) else { return }
            syncFilterControls(from: active)
            didSyncFilters = true
        }
        .onChange(of: appState.entries) { _, _ in syncActiveProfileSources() }
        .onChange(of: appState.lastShareImportSummary) { _, new in
            if let new { statusMessage = "分享导入：\(new)" }
        }
        .onChange(of: coloEnabled) { _, _ in applyFilterSettings() }
        .onChange(of: coloMode) { _, _ in applyFilterSettings() }
        .onChange(of: coloText) { _, _ in applyFilterSettings() }
        .onChange(of: ipMode) { _, _ in applyFilterSettings() }
    }

    // MARK: - 档案持久化

    private func persistProfiles() {
        let profiles = appState.profiles
        Task { try? await SourceProfileStore.shared.save(profiles) }
    }

    /// 活动档案 ID 同步写 UserDefaults；无活动档案时清掉该键。
    /// 与 AppState.loadInitialState() 的恢复逻辑共用同一键。
    private func persistActiveProfileID() {
        if let id = appState.activeProfileID {
            UserDefaults.standard.set(id.uuidString, forKey: AppState.activeProfileIDDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: AppState.activeProfileIDDefaultsKey)
        }
    }

    /// 当前 entries 写回活动 Profile 的 sources 并持久化。
    private func syncActiveProfileSources() {
        guard let activeID = appState.activeProfileID,
              let index = appState.profiles.firstIndex(where: { $0.id == activeID }) else { return }
        appState.profiles[index].sources = appState.entries
        appState.profiles[index].updatedAt = Date()
        persistProfiles()
    }

    /// COLO / IP 模式控件写回活动 Profile 并持久化；无活动 Profile 时只保留本地值。
    private func applyFilterSettings() {
        guard let activeID = appState.activeProfileID,
              let index = appState.profiles.firstIndex(where: { $0.id == activeID }) else { return }
        let filter = coloEnabled ? coloText.trimmingCharacters(in: .whitespaces).nilIfEmpty : nil
        appState.profiles[index].coloFilter = filter
        appState.profiles[index].coloFilterMode = coloMode
        appState.profiles[index].ipMode = ipMode
        appState.profiles[index].updatedAt = Date()
        persistProfiles()
    }

    private func syncFilterControls(from profile: SourceProfile) {
        coloEnabled = profile.coloFilter != nil
        coloMode = profile.coloFilterMode
        coloText = profile.coloFilter ?? ""
        ipMode = profile.ipMode
    }

    // MARK: - 源列表

    private var sourcesSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("源列表").font(.headline).foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Text("\(appState.entries.count) 条")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                    if !appState.entries.isEmpty {
                        Button("清空") {
                            appState.entries.removeAll()
                            pickedFileName = nil
                        }
                            .buttonStyle(.bordered)
                            .tint(AppTheme.accentEnd)
                    }
                }
                if appState.entries.isEmpty {
                    Text("暂无输入源，请添加 URL、文件、手动输入，或从 IP 库生成。")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryText)
                } else {
                    ForEach(appState.entries) { entry in
                        HStack {
                            Text(entry.address(defaultPort: tcpPort))
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.primaryText)
                            Spacer()
                            if let origin = entry.origin {
                                Text(origin)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryText)
                            }
                            Button(role: .destructive) { removeEntry(entry) } label: {
                                Image(systemName: "trash")
                            }
                        }
                        Divider().background(AppTheme.cardBorder)
                    }
                }
            }
        }
    }

    private func removeEntry(_ entry: SourceEntry) {
        appState.entries.removeAll { $0.id == entry.id }
    }

    /// 合并新条目（按 ip + 生效端口去重），返回实际追加数。
    /// 去重同时看已存在条目和本批前面已收的条目（见 B16）。
    @discardableResult
    private func appendEntries(_ new: [SourceEntry]) -> Int {
        var seen = Set(appState.entries.map { $0.dedupKey(defaultPort: tcpPort) })
        var fresh: [SourceEntry] = []
        for entry in new {
            let key = entry.dedupKey(defaultPort: tcpPort)
            if seen.insert(key).inserted { fresh.append(entry) }
        }
        appState.entries.append(contentsOf: fresh)
        return fresh.count
    }

    private func parseSummary(_ result: SourceParseResult, added: Int) -> String {
        "提取 \(result.valid.count) 条，成功导入 \(added) 条"
    }

    // MARK: - 添加源

    private var addSourceSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("添加源").font(.headline).foregroundStyle(AppTheme.primaryText)
                Picker("添加方式", selection: $addKind) {
                    ForEach(SourceKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                switch addKind {
                case .url:
                    TextField("源 URL（取 host 解析）", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    Button("添加 URL") { addURLSource() }
                        .buttonStyle(PrimaryGradientButtonStyle(isEnabled: !urlText.isEmpty))
                        .disabled(urlText.isEmpty)
                case .file:
                    Button("选择文件") { showDocumentPicker = true }
                        .buttonStyle(.bordered)
                        .tint(AppTheme.accentEnd)
                    if let pickedFileName {
                        Text("已选：\(pickedFileName)")
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryText)
                    }
                    Text("选择后立即读取并解析，解析结果追加到源列表。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                case .manual:
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $manualText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                            .foregroundStyle(AppTheme.primaryText)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 120)
                        if manualText.isEmpty {
                            Text("一行一个，粘贴任意内容，只提取 IP 和端口")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.secondaryText)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .background(Color.black.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppTheme.cardBorder, lineWidth: 1))
                    Text("一行一个；支持 IP、ip:port、链接、任意文本，不带端口默认 \(tcpPort)，无效行跳过。")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                    Button("粘贴剪贴板") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            manualText = manualText.isEmpty ? text : manualText + "\n" + text
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.accentEnd)
                    Button("添加") { addManualSource() }
                        .buttonStyle(PrimaryGradientButtonStyle(isEnabled: !manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                        .disabled(manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func addURLSource() {
        let text = urlText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        Task {
            let result = await SourceParser.parse(text, defaultPort: tcpPort, origin: "url")
            let added = appendEntries(result.valid)
            statusMessage = parseSummary(result, added: added)
            urlText = ""
            pickedFileName = nil
        }
    }

    private func addManualSource() {
        let text = manualText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Task {
            let result = await SourceParser.parse(text, defaultPort: tcpPort, origin: "manual")
            let added = appendEntries(result.valid)
            statusMessage = parseSummary(result, added: added)
            pickedFileName = nil
            if added > 0 { manualText = "" }
        }
    }

    /// 文件导入：读到文本后调 SourceParser.parse，解析结果写进 appState.entries。
    private func importSourceFile(_ url: URL) {
        pickedFileName = url.lastPathComponent
        Task {
            defer { url.stopAccessingSecurityScopedResource() }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                statusMessage = "读取文件失败：\(url.lastPathComponent)"
                return
            }
            let result = await SourceParser.parse(text, defaultPort: tcpPort, origin: "file")
            let added = appendEntries(result.valid)
            statusMessage = "文件导入：\(parseSummary(result, added: added))"
        }
    }

    // MARK: - source-profiles

    private var profilesSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Source Profiles").font(.headline).foregroundStyle(AppTheme.primaryText)
                Text("已加载 \(appState.profiles.count) 个档案，活动档案：\(appState.profiles.first(where: { $0.id == appState.activeProfileID })?.name ?? "无")")
                    .font(.caption).foregroundStyle(AppTheme.secondaryText)
                TextField("Profile 名称", text: $profileNameDraft)
                    .textFieldStyle(.roundedBorder)
                Button("保存当前源为 Profile") { saveProfile() }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: !profileNameDraft.isEmpty))
                    .disabled(profileNameDraft.isEmpty)
                if appState.profiles.isEmpty {
                    Text("暂无已保存的 Profile。")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryText)
                } else {
                    ForEach(appState.profiles) { profile in
                        HStack {
                            Button(action: { switchProfile(profile) }) {
                                Text("\(profile.name)（\(profile.sources.count) 条）")
                                    .foregroundStyle(appState.activeProfileID == profile.id ? AppTheme.accentEnd : AppTheme.primaryText)
                                    .fontWeight(appState.activeProfileID == profile.id ? .bold : .regular)
                            }
                            Spacer()
                            Button("复制") { duplicateProfile(profile) }
                                .buttonStyle(.bordered)
                                .tint(AppTheme.accentEnd)
                            Button(role: .destructive) { deleteProfile(profile) } label: {
                                Image(systemName: "trash")
                            }
                        }
                    }
                }
                Button("从文件导入 Profile") { showProfileImportPicker = true }
                    .buttonStyle(.bordered)
                    .tint(AppTheme.accentEnd)
            }
        }
    }

    private func currentFilter() -> String? {
        coloEnabled ? coloText.trimmingCharacters(in: .whitespaces).nilIfEmpty : nil
    }

    private func saveProfile() {
        let name = profileNameDraft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let profile = SourceProfile(
            name: name,
            ipMode: ipMode,
            coloFilter: currentFilter(),
            coloFilterMode: coloMode,
            sources: appState.entries
        )
        appState.profiles.append(profile)
        appState.activeProfileID = profile.id
        persistActiveProfileID()
        profileNameDraft = ""
        persistProfiles()
        statusMessage = "已保存 Profile「\(name)」，\(profile.sources.count) 条源。"
    }

    /// 切换活动 Profile：把该 profile 的 sources 写进 appState.entries 并置 activeProfileID。
    private func switchProfile(_ profile: SourceProfile) {
        appState.entries = profile.sources
        appState.activeProfileID = profile.id
        persistActiveProfileID()
        syncFilterControls(from: profile)
        statusMessage = "已切换到 Profile「\(profile.name)」，\(profile.sources.count) 条源。"
    }

    private func duplicateProfile(_ profile: SourceProfile) {
        let copy = SourceProfile(
            name: profile.name + " 副本",
            ipMode: profile.ipMode,
            coloFilter: profile.coloFilter,
            coloFilterMode: profile.coloFilterMode,
            sources: profile.sources
        )
        appState.profiles.append(copy)
        persistProfiles()
        statusMessage = "已复制 Profile「\(copy.name)」。"
    }

    private func deleteProfile(_ profile: SourceProfile) {
        let wasActive = appState.activeProfileID == profile.id
        appState.profiles.removeAll { $0.id == profile.id }
        if wasActive {
            appState.activeProfileID = nil
            persistActiveProfileID()
        }
        persistProfiles()
        // 删的是活动档案：源列表保留在界面上，但已无关联档案，
        // 之后修改不再自动保存——后果写进提示，不静默丢关联（见 B18）。
        statusMessage = wasActive
            ? "已删除活动 Profile「\(profile.name)」。源列表保留在界面上，但已无关联档案，之后修改不再自动保存；点“保存当前源为 Profile”可重新关联。"
            : "已删除 Profile「\(profile.name)」。"
    }

    /// 导入文件解析后新建 Profile：文件名（去扩展名）作档案名，解析结果为其 sources。
    private func importProfileFile(_ url: URL) {
        Task {
            defer { url.stopAccessingSecurityScopedResource() }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                statusMessage = "读取文件失败：\(url.lastPathComponent)"
                return
            }
            let result = await SourceParser.parse(text, defaultPort: tcpPort, origin: "file")
            let name = url.deletingPathExtension().lastPathComponent
            // 批内先去重再存档：报的数是实际存入数，不再是解析数（见 B17）。
            var seenKeys = Set<String>()
            var deduped: [SourceEntry] = []
            for entry in result.valid {
                let key = entry.dedupKey(defaultPort: tcpPort)
                if seenKeys.insert(key).inserted { deduped.append(entry) }
            }
            let profile = SourceProfile(
                name: name.isEmpty ? "导入的 Profile" : name,
                ipMode: ipMode,
                coloFilter: currentFilter(),
                coloFilterMode: coloMode,
                sources: deduped
            )
            appState.profiles.append(profile)
            appState.activeProfileID = profile.id
            persistActiveProfileID()
            appState.entries = profile.sources
            syncFilterControls(from: profile)
            persistProfiles()
            statusMessage = "已从 \(url.lastPathComponent) 导入 Profile「\(profile.name)」：\(parseSummary(result, added: deduped.count))"
        }
    }

    // MARK: - COLO 过滤与 IP 模式

    private var coloFilterSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("COLO 过滤").font(.headline).foregroundStyle(AppTheme.primaryText)
                Toggle("启用 COLO 过滤", isOn: $coloEnabled)
                    .foregroundStyle(AppTheme.primaryText)
                Picker("模式", selection: $coloMode) {
                    Text("只包含").tag(ColoFilterMode.allow)
                    Text("排除").tag(ColoFilterMode.deny)
                }
                .pickerStyle(.segmented)
                .disabled(!coloEnabled)
                TextField("COLO 值（逗号分隔，如 SJC,LAX）", text: $coloText)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .disabled(!coloEnabled)
                Picker("IP 模式", selection: $ipMode) {
                    Text("IPv4").tag(SourceIPMode.v4)
                    Text("IPv6").tag(SourceIPMode.v6)
                    Text("双栈").tag(SourceIPMode.both)
                }
                .pickerStyle(.segmented)
                Text("COLO 过滤与 IP 模式保存到当前活动 Profile；无活动 Profile 时随下次保存 Profile 一起保存。")
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
            }
        }
    }

    // MARK: - 预览

    private var previewSection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("预览").font(.headline).foregroundStyle(AppTheme.primaryText)
                TextField("粘贴源文本预览（留空则预览当前源列表）", text: $previewInput, axis: .vertical)
                    .lineLimit(3...)
                    .textFieldStyle(.roundedBorder)
                Button("预览") { previewSources() }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: !appState.entries.isEmpty || !previewInput.isEmpty))
                    .disabled(appState.entries.isEmpty && previewInput.isEmpty)
                if !previewSummary.isEmpty {
                    Text(previewSummary)
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.primaryText)
                }
                if !previewLines.isEmpty {
                    ForEach(previewLines, id: \.self) { line in
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryText)
                    }
                }
            }
        }
    }

    /// 对当前 entries 或输入的源文本调 SourceParser.parse，展示前 20 行与 valid/invalid 计数。
    private func previewSources() {
        let text = previewInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? appState.entries.map { $0.address(defaultPort: tcpPort) }.joined(separator: "\n")
            : previewInput
        Task {
            let result = await SourceParser.parse(text, defaultPort: tcpPort, origin: "preview")
            previewLines = Array(result.valid.prefix(20)).map { $0.address(defaultPort: tcpPort) }
            var summary = "有效 \(result.valid.count) 条，无效 \(result.invalid.count) 条"
            if result.valid.count > 20 { summary += "（仅展示前 20 行）" }
            if !result.invalid.isEmpty {
                summary += "\n无效：\(result.invalid.prefix(10).joined(separator: "、"))"
            }
            if !result.warnings.isEmpty {
                summary += "\n\(result.warnings.joined(separator: "；"))"
            }
            previewSummary = summary
        }
    }

    // MARK: - IP 库选择与生成

    private var ipLibrarySection: some View {
        CardView {
            VStack(alignment: .leading, spacing: 10) {
                Text("IP 库").font(.headline).foregroundStyle(AppTheme.primaryText)
                Picker("IP 库", selection: $selectedLibrary) {
                    ForEach(CloudflareIPLibrary.allCases) { library in
                        Text(library.displayName).tag(library)
                    }
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("数量").foregroundStyle(AppTheme.primaryText)
                    Spacer()
                    Stepper("\(ipCount)", value: $ipCount, in: 1...10000, step: 10)
                        .foregroundStyle(AppTheme.primaryText)
                }
                Picker("端口", selection: $genPortOption) {
                    ForEach(SourceParser.PortOption.all, id: \.label) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.menu)
                Button("生成 IP 列表") { generateIPList() }
                    .buttonStyle(PrimaryGradientButtonStyle(isEnabled: true))
            }
        }
    }

    /// 选库、数量、端口，调 CloudflareIPLibrary.sample，生成结果写进 appState.entries。
    private func generateIPList() {
        let sample = CloudflareIPLibraryStore.sampleDetailed(
            library: selectedLibrary,
            count: ipCount,
            port: genPortOption.portNumber
        )
        let added = appendEntries(sample.entries)
        var message = "已从 \(selectedLibrary.displayName) 生成 \(sample.entries.count) 个 IP，追加 \(added) 条到源列表"
        if let note = sample.note { message += "；\(note)" }
        statusMessage = message
        pickedFileName = nil
    }
}

// MARK: - 小工具

private extension String {
    /// 空白串转 nil。
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

#Preview {
    SourcesView().environmentObject(AppState())
}
