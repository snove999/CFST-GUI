// CSVExporter.swift
// 导出 result.csv 到 Documents/exports/。
//
// 本文件内自足，不依赖他人类型：输入用元组数组。
// CSV：UTF-8 无 BOM；纯字符串拼接，但字段按 RFC 4180 转义
// （含逗号/引号/换行时整体加双引号，内部双引号翻倍）。

import Foundation

/// 测速结果行（CSVExporter 的输入类型，与任何 Models 类型无关）。
public typealias ExportRow = (
    ip: String,
    port: Int,
    colo: String,
    country: String,
    statusCode: Int,
    delayMs: Double,
    downloadMbps: Double,
    receivedBytes: Int64,
    verdict: String
)

public enum CSVExporterError: Error, LocalizedError {
    case writeFailed(Error)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let e): return "导出写入失败：\(e.localizedDescription)"
        }
    }
}

public enum CSVExporter {

    /// result.csv 列顺序（固定，与上游导出列一致）。
    public static let header = "ip,port,colo,country,status_code,delay_ms,download_mbps,received_bytes,verdict"

    public static var exportsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("exports", isDirectory: true)
    }

    // MARK: - result.csv

    /// 生成 result.csv 文本：UTF-8 无 BOM（不写 \u{FEFF}）。
    public static func csvString(rows: [ExportRow]) -> String {
        var lines = [header]
        lines.reserveCapacity(rows.count + 1)
        for row in rows {
            lines.append([
                escape(row.ip),
                String(row.port),
                escape(row.colo),
                escape(row.country),
                String(row.statusCode),
                formatDelay(row.delayMs),
                formatSpeed(row.downloadMbps),
                String(row.receivedBytes),
                escape(row.verdict),
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 写 result.csv 到 Documents/exports/result-<时间戳>-<随机>.csv，返回文件 URL。
    /// 文件名带毫秒时间戳 + 随机串，同一秒内多次导出不互相覆盖；写后清旧文件。
    @discardableResult
    public static func exportCSV(rows: [ExportRow]) throws -> URL {
        let url = try write(text: csvString(rows: rows), fileName: "result-\(timestamp())-\(UUID().uuidString.prefix(8)).csv")
        pruneExportsDirectory()
        return url
    }

    /// 清理 exports/ 目录：只保留最新的 20 个文件，其余删掉。
    /// 各导出入口写完后调用；目录不存在时什么都不做。
    public static func pruneExportsDirectory(keepingLatest count: Int = 20) {
        let dir = exportsDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return }
        let sorted = files.sorted { a, b in
            let dateA = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let dateB = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if dateA != dateB { return dateA > dateB }
            return a.lastPathComponent > b.lastPathComponent
        }
        for url in sorted.dropFirst(max(count, 0)) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - 内部

    /// RFC 4180 转义：字段含逗号、双引号、\n 或 \r 时整体加双引号，内部 " 翻倍。
    public static func escape(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") else {
            return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// 数字一律用 en_US_POSIX 格式化：CSV 的小数点必须是 "."，
    /// 逗号小数点的地区（如德语/法语）下 String(format:) 会写出 "12,34"，
    /// 注入一个多余的 CSV 列。
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private static func formatDelay(_ ms: Double) -> String {
        ms.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", locale: posixLocale, ms)
            : String(format: "%.1f", locale: posixLocale, ms)
    }

    private static func formatSpeed(_ mbps: Double) -> String {
        String(format: "%.2f", locale: posixLocale, mbps)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    private static func write(text: String, fileName: String) throws -> URL {
        let dir = exportsDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(fileName)
            // 显式 UTF-8、无 BOM：String.write(utf8) 不写 BOM。
            try text.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return url
        } catch {
            throw CSVExporterError.writeFailed(error)
        }
    }
}
