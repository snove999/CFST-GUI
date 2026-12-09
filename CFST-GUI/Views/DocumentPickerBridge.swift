// DocumentPickerBridge.swift
// CFST-GUI — UIKit 桥接：UIDocumentPickerViewController（不要 Swift fileImporter），
// 支持导入文本 / IP 列表文件，回调返回 URL；另提供 ShareSheet（UIActivityViewController），
// 用于分享 worker_endpoint.js 与结果 CSV。
// 只用 SwiftUI / UIKit / UniformTypeIdentifiers。

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - DocumentPickerBridge

/// UIDocumentPickerViewController 的 UIViewControllerRepresentable 包装。
/// 用法：.sheet(isPresented:) 弹出，选定文件后 onPick(URL) 回调，取消则 onCancel()。
struct DocumentPickerBridge: UIViewControllerRepresentable {
    var allowedContentTypes: [UTType] = [.plainText, .commaSeparatedText, .data]
    var allowsMultipleSelection: Bool = false
    var onPick: (URL) -> Void
    var onCancel: () -> Void = {}

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // 拷贝模式（asCopy: true）写死在桥接里：系统先把选中的文件拷进
        // App 沙盒再回调本地 URL。自签名下打开模式点文件没反应
        // （delegate 不触发）；FileImportFix 的做法也是把初始化强制成
        // 拷贝模式，这里不用 dylib。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: allowedContentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        // 无需更新。
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            // 对安全作用域资源取访问权，调用方读取后应配对调用 stopAccessingSecurityScopedResource。
            _ = url.startAccessingSecurityScopedResource()
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

// MARK: - ShareSheet

/// UIActivityViewController 的 UIViewControllerRepresentable 包装。
/// 用于分享 worker_endpoint.js 文本与结果 CSV 文本/文件。
struct ShareSheet: UIViewControllerRepresentable {
    var activityItems: [Any]
    var applicationActivities: [UIActivity]? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
        // 无需更新。
    }
}
