import Foundation
import os

// MARK: - 统一诊断日志（替代原先 5 套各自为政、全部常开的实现）
//
// 原状：dbgLog / grayLog / saveDiag / uitestLog / AnnotationPDFView.diag 五套，
// 全部常开、主线程同步 FileHandle 写 /tmp，热路径（鼠标移动/滚动/光标）持续磁盘 I/O。
// 现状：统一走本文件。
//   · 默认**关闭**（发布版零磁盘 I/O）；
//   · 环境变量 MPDF_LOG=1 或启动参数 --log 打开；
//   · MPDF_LOG=dbg,diag 可只开部分通道；
//   · 落盘目录 ~/Library/Logs/mPDF/（不再污染 /tmp，也不会被系统随时回收）；
//   · 热路径通道（scroll/cursor）额外要求 MPDF_LOG=verbose，避免误开就卡顿。

enum LogChannel: String, CaseIterable {
    case dbg        // 弹窗生命周期 / 点击 / 面板 / CloseGuard
    case gray       // 转黑白引擎
    case save       // 后台保存 / 导出计时
    case uitest     // UITEST / 探针
    case diag       // AnnotationPDFView 黑匣子
    case hot        // 滚动 / 光标跟随等高频路径（需 verbose）
}

enum MLog {
    /// 通道开关表；未列出的通道一律关闭
    private static let enabled: Set<LogChannel> = {
        let env = ProcessInfo.processInfo.environment["MPDF_LOG"]?.lowercased()
        let args = ProcessInfo.processInfo.arguments
        guard env != nil || args.contains("--log") else { return [] }
        let raw = env ?? "all"
        if raw == "all" || raw == "1" || raw == "true" { return Set(LogChannel.allCases.filter { $0 != .hot }) }
        if raw == "verbose" { return Set(LogChannel.allCases) }
        let names = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        return Set(LogChannel.allCases.filter { names.contains($0.rawValue) })
    }()

    static func isEnabled(_ ch: LogChannel) -> Bool { enabled.contains(ch) }

    /// 日志目录：~/Library/Logs/mPDF/（惰性创建）
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("mPDF", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    private static let queue = DispatchQueue(label: "mpdf.log", qos: .utility)
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    /// 单文件行数上限（超出后停写，防止无限膨胀）
    private static let maxLinesPerFile = 200_000
    private static var lineCount: [LogChannel: Int] = [:]
    private static var handles: [LogChannel: FileHandle] = [:]

    private static func url(for ch: LogChannel) -> URL {
        dir.appendingPathComponent("mpdf_\(ch.rawValue).log")
    }

    /// 写一行。**异步**（不在调用线程做磁盘 I/O），热路径安全。
    static func write(_ ch: LogChannel, _ msg: String) {
        guard enabled.contains(ch) else { return }
        let line = fmt.string(from: Date()) + " " + msg + "\n"
        queue.async {
            if lineCount[ch, default: 0] >= maxLinesPerFile { return }
            let f = url(for: ch)
            if handles[ch] == nil {
                if !FileManager.default.fileExists(atPath: f.path) {
                    try? "=== \(ch.rawValue) start \(Date()) ===\n".write(to: f, atomically: true, encoding: .utf8)
                }
                handles[ch] = try? FileHandle(forWritingTo: f)
            }
            guard let fh = handles[ch] else { return }
            fh.seekToEndOfFile()
            fh.write(line.data(using: .utf8) ?? Data())
            lineCount[ch, default: 0] += 1
        }
    }

    static func write(_ ch: LogChannel, _ fmt: String, _ args: CVarArg...) {
        guard enabled.contains(ch) else { return }
        write(ch, String(format: fmt, arguments: args))
    }

    /// 退出前刷盘关闭句柄
    static func shutdown() {
        queue.sync {
            for (_, fh) in handles { fh.closeFile() }
            handles.removeAll()
        }
    }
}

// MARK: - 兼容旧调用点的薄封装（全部默认关闭）

/// 弹窗生命周期 / 点击 / 面板 / CloseGuard
func dbgLog(_ s: String) { MLog.write(.dbg, s) }

/// 转黑白引擎
func grayLog(_ s: String) { MLog.write(.gray, s) }

/// 后台保存 / 导出计时（可在后台线程调用）
func saveDiag(_ s: String) { MLog.write(.save, s) }

/// UITEST / 探针
func uitestLog(_ fmt: String, _ args: CVarArg...) {
    guard MLog.isEnabled(.uitest) else { return }
    MLog.write(.uitest, String(format: fmt, arguments: args))
}

/// UITEST / 探针总开关（保留给各处 if uitestEnabled 判断）
let uitestEnabled: Bool = MLog.isEnabled(.uitest)
