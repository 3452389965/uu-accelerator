import Foundation
import os

// MARK: - 日志系统（文档 §27A.1 步骤 0.3 / §22.2）
//
// 双通道输出：
//   1) os.log —— 真机必须用 `pymobiledevice3 developer dvt oslog` 抓取，
//      syslog live 看不到应用内日志。
//   2) Documents/uu.log —— 落盘，可用 `pymobiledevice3 apps pull` 拉出做阶段判据。
//
// 详细阶段日志受 UU_DEBUG_LOG=1 开关控制（文档 §27.1）。
// 所有日志前缀与 §22.2 对齐：[UU-APP] [UU-KERNEL] [UU-HOST] [UU-RC]
// [UU-WIN] [UU-LIFE] [UU-HID] [UU-ACCEL]。

enum UULogLevel: Int {
    case debug = 0
    case info = 1
    case warn = 2
    case error = 3
}

final class UULogger {

    static let shared = UULogger()

    private let fileHandle: FileHandle?
    private let queue = DispatchQueue(label: "com.yourteam.uuapp.log", qos: .utility)
    private let logger: Logger
    private let detailed: Bool
    private let dateFormatter: DateFormatter
    private let lock = NSLock()

    static var logPath: String {
        let docs = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        return (docs as NSString).appendingPathComponent("uu.log")
    }

    private init() {
        let subsystem = Bundle.main.bundleIdentifier ?? "com.yourteam.uuapp"
        self.logger = Logger(subsystem: subsystem, category: "UU")
        self.detailed = ProcessInfo.processInfo.environment["UU_DEBUG_LOG"] == "1"

        self.dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "HH:mm:ss.SSS"

        let path = UULogger.logPath
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: nil)
        }
        let handle = FileHandle(forWritingAtPath: path)
        handle?.seekToEndOfFile()
        self.fileHandle = handle
    }

    deinit {
        fileHandle?.closeFile()
    }

    /// 详细日志：仅在 UU_DEBUG_LOG=1 时输出。
    func debug(_ prefix: String, _ format: String, _ args: CVarArg...) {
        guard detailed else { return }
        emit(level: .debug, prefix: prefix, message: String(format: format, arguments: args))
    }

    func info(_ prefix: String, _ format: String, _ args: CVarArg...) {
        emit(level: .info, prefix: prefix, message: String(format: format, arguments: args))
    }

    func warn(_ prefix: String, _ format: String, _ args: CVarArg...) {
        emit(level: .warn, prefix: prefix, message: String(format: format, arguments: args))
    }

    func error(_ prefix: String, _ format: String, _ args: CVarArg...) {
        emit(level: .error, prefix: prefix, message: String(format: format, arguments: args))
    }

    private func emit(level: UULogLevel, prefix: String, message: String) {
        let line = "[\(dateFormatter.string(from: Date()))] \(prefix) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        fileHandle?.write(data)
        // §27.2 真机断连/uuid 无法拉盘时，必须同步刷盘，否则最后阶段丢失。
        fileHandle?.synchronizeFile()
        lock.unlock()

        // os.log 隐私规则：插值串里只有标注 .public 的片段可见；
        // prefix 未标注会让整串被判 private（实测 os.log 正文全是 <private>）。
        // 先拼成单一 String 再一次性标 .public，整条正文才可读。
        let publicLine = "\(prefix) \(message)"
        switch level {
        case .debug: logger.debug("\(publicLine, privacy: .public)")
        case .info:  logger.info("\(publicLine, privacy: .public)")
        case .warn:  logger.warning("\(publicLine, privacy: .public)")
        case .error: logger.error("\(publicLine, privacy: .public)")
        }

        // 双写 stderr：os.Logger 的 info 级不进统一日志流（`dvt oslog` 抓不到），
        // Documents/uu.log 又依赖 AFC（Wi-Fi 下 house_arrest 常断）。
        // `dvt launch --stream` 直接读 stderr，是唯一稳定可见的通道，
        // 因此这里再打一遍 NSLog，保证每条阶段日志都能在宿主侧看到。
        NSLog("%@", publicLine)
    }

    /// 读取当前日志快照（错误 userInfo["trace"] 用）。
    func traceSnapshot(limit: Int = 40) -> [String] {
        guard let text = try? String(contentsOfFile: UULogger.logPath, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").suffix(limit).map(String.init)
    }
}

/// 全局快捷函数，调用点写起来接近文档里的 UULOG(level, prefix, fmt, ...)。
func UULOG(_ level: UULogLevel, _ prefix: String, _ format: String, _ args: CVarArg...) {
    let message = String(format: format, arguments: args)
    switch level {
    case .debug: UULogger.shared.debug(prefix, "%@", message)
    case .info:  UULogger.shared.info(prefix, "%@", message)
    case .warn:  UULogger.shared.warn(prefix, "%@", message)
    case .error: UULogger.shared.error(prefix, "%@", message)
    }
}
