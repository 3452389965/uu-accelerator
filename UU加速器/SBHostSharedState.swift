import Foundation
import Darwin

/// App → SpringBoard 自治 HUD 的共享状态（跨 bootstrap 命名空间）。
///
/// 落点必须在本 App 的数据容器里：App 是沙盒进程，写 `/tmp` 会被直接拒绝
/// （实测 NSPOSIXErrorDomain Code=1 "Operation not permitted"）。
/// SpringBoard 不受沙盒限制，会遍历
/// `/var/mobile/Containers/Data/Application/*/tmp/uu_hud_state` 找到这个文件。
///
/// 文件格式（每行一个 key=value，UTF-8）：
///   target=ShadowTrackerExtra
///   self=UU加速器
enum SBHostSharedState {
    static let stateFileName = "uu_hud_state"

    static var stateFilePath: String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent(stateFileName)
    }

    /// 读旧值，合并新值后原子写回，避免 target 与 self 互相覆盖。
    private static func merge(_ updates: [String: String]) {
        var dict: [String: String] = [:]
        if let text = try? String(contentsOfFile: stateFilePath, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                let k = String(line[line.startIndex..<eq])
                let v = String(line[line.index(after: eq)...])
                if !k.isEmpty && !v.isEmpty { dict[k] = v }
            }
        }
        for (k, v) in updates where !v.isEmpty { dict[k] = v }
        let body = dict.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n") + "\n"
        let tmp = stateFilePath + ".tmp.\(getpid())"
        do {
            try body.write(toFile: tmp, atomically: true, encoding: .utf8)
            if rename(tmp, stateFilePath) != 0 {
                UULOG(.warn, "[UU-SHARED]", "rename %@ failed errno=%d", stateFilePath, errno)
            }
        } catch {
            UULOG(.warn, "[UU-SHARED]", "write %@ failed: %@", stateFilePath, "\(error)")
        }
    }

    /// 当前 App 自身的 p_comm（Info.plist 的可执行名）。
    static func publishSelfProcessName() {
        let exec = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String
            ?? ProcessInfo.processInfo.processName
        merge(["self": exec])
        UULOG(.info, "[UU-SHARED]", "self proc=%@ -> %@", exec, stateFilePath)
    }

    /// 当前加速目标游戏的 p_comm（由 Info.plist UUTargetProcesses 映射得到）。
    /// 传空串表示清除，SB 侧会跳过该动作而不是去匹配错误的名字。
    static func publishTargetProcessName(_ name: String) {
        merge(["target": name])
        UULOG(.info, "[UU-SHARED]", "target proc=%@ -> %@", name, stateFilePath)
    }
}
