import Foundation

/// App → SpringBoard 自治 HUD 的共享状态（跨 bootstrap 命名空间）。
/// SpringBoard 的 HUDSpringBoard.dylib 用 /tmp 文件读进程名，避免 mach lease
/// 消息在不同 bootstrap 命名空间下不可达。
enum SBHostSharedState {
    static let targetProcPath = "/tmp/uu_target_proc"
    static let selfProcPath   = "/tmp/uu_self_proc"

    /// 写进程名（p_comm，最多 15 字符有效）。原子替换避免 SpringBoard 读到半截。
    static func writeProcName(_ name: String, to path: String) {
        guard !name.isEmpty else { return }
        let trimmed = String(name.prefix(15))
        let tmp = path + ".tmp.\(getpid())"
        let data = trimmed + "\n"
        do {
            try data.write(toFile: tmp, atomically: true, encoding: .utf8)
            rename(tmp, path)
        } catch {
            UULOG(.warn, "[UU-SHARED]", "write %@ failed: %@", path, "\(error)")
        }
    }

    /// 当前 App 自身的 p_comm（从 /proc 等价物拿不到，用 Info.plist 的可执行名）。
    static func publishSelfProcessName() {
        let exec = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
            ?? ProcessInfo.processInfo.processName
        writeProcName(exec, to: selfProcPath)
        UULOG(.info, "[UU-SHARED]", "self proc=%@ -> %@", exec, selfProcPath)
    }

    /// 当前加速目标游戏的 p_comm（由 Info.plist UUTargetProcesses 映射得到）。
    static func publishTargetProcessName(_ name: String) {
        writeProcName(name, to: targetProcPath)
        UULOG(.info, "[UU-SHARED]", "target proc=%@ -> %@", name, targetProcPath)
    }
}
