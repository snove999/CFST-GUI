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

    /// 写 result.csv 到 Documents/exports/result-<时间戳>.csv，返回文件 URL。
    @discardableResult
    public static func exportCSV(rows: [ExportRow]) throws -> URL {
        try write(text: csvString(rows: rows), fileName: "result-\(timestamp()).csv")
    }

    // MARK: - 内部

    /// RFC 4180 转义：字段含逗号、双引号、\n 或 \r 时整体加双引号，内部 " 翻倍。
    public static func escape(_ field: String) -> String {
        guard field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") else {
            return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func formatDelay(_ ms: Double) -> String {
        ms.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", ms)
            : String(format: "%.1f", ms)
    }

    private static func formatSpeed(_ mbps: Double) -> String {
        String(format: "%.2f", mbps)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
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
            return url
        } catch {
            throw CSVExporterError.writeFailed(error)
        }
    }
}
