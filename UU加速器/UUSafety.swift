import Foundation

// MARK: - 加速链能力开关（点击「加速」后全自动执行）
//
// 技术栈：AX 同源 lara（DarkSword + TaskRop RemoteCall）。
// 悬浮球 = ds_run 内核 R/W → RemoteCall 接管 SpringBoard
//          → SpringBoard 内野生 UIWindow（initWithWindowScene: / level=10000010.0 / setHidden:NO）
//          → BKS HID callback + pan 手势轮询 → bootstrap 租约心跳 → 拉起游戏。
// 整条链由 UUChainDriver 一次点击串起来，不依赖任何环境变量。
//
// 环境变量只作为异常时二分定位的「关闭口子」：
//   UU_SAFE=1         全局关闭高风险操作（仅排查内核 panic 时用；默认不设）。
//   UU_SBX=1          显式开启 App 自身沙盒逃逸（默认关闭；AX 路线不需要）。
//   UU_RC_MIGBYPASS=1 RemoteCall 使用 MIG filter bypass（默认关闭）。
//   UU_STACK=kxp      A/B 对照用旧 KXP 链（默认 ax，不是最终交付）。

enum UUSafety {

    /// 全局安全模式：只有显式 UU_SAFE=1 才打开。默认关闭。
    static let safe: Bool = {
        if let v = ProcessInfo.processInfo.environment["UU_SAFE"], v == "1" { return true }
        return false
    }()

    /// 当前技术栈：默认 ax（lara）；kxp 仅供 A/B 诊断。
    static let stack: String = {
        if let v = ProcessInfo.processInfo.environment["UU_STACK"], v == "kxp" { return "kxp" }
        return "ax"
    }()

    static var useAXStack: Bool { stack == "ax" }

    /// App 自身沙盒逃逸：AX 路线不需要（RemoteCall 不依赖宿主 dlopen）。
    /// 默认关闭；仅显式 UU_SBX=1 且非 UU_SAFE 时开启（实验用）。
    static let sandboxEscapeEnabled: Bool = {
        if safe { return false }
        if let v = ProcessInfo.processInfo.environment["UU_SBX"], v == "1" { return true }
        return false
    }()

    /// RemoteCall 初始化时是否启用 MIG filter bypass（AX 默认 NO）。
    static let remoteCallMigBypass: Bool = {
        if safe { return false }
        return ProcessInfo.processInfo.environment["UU_RC_MIGBYPASS"] == "1"
    }()

    /// 悬浮层是否启用：AX 路线下由 AXOverlay 完成，安全模式跳过。
    static let overlayEnabled: Bool = !safe

    /// SpringBoard 自治控制面开关。
    ///
    /// 真机通过 `pymobiledevice3 ... launch` / 桌面点击图标启动，两条路径都无法
    /// 注入环境变量，所以开关必须能随包落地：优先环境变量（本地调试/CI），
    /// 其次 Info.plist 的 `UUSBAutonomous`（装机即生效），最后 UserDefaults
    /// （可在设置里临时关掉做 A/B）。
    static let autonomousHUD: Bool = {
        if safe { return false }
        if let v = ProcessInfo.processInfo.environment["UU_SB_AUTONOMOUS"], v == "1" { return true }
        if let v = Bundle.main.object(forInfoDictionaryKey: "UUSBAutonomous") {
            if let b = v as? Bool, b { return true }
            if let s = v as? String, s == "1" || s.lowercased() == "true" { return true }
            if let n = v as? NSNumber, n.boolValue { return true }
        }
        if UserDefaults.standard.object(forKey: "UUSBAutonomous") != nil {
            return UserDefaults.standard.bool(forKey: "UUSBAutonomous")
        }
        return false
    }()

    /// 生成一次启动链的 session id，日志用它把跨模块的阶段串起来。
    static let sessionID: String = {
        let t = UInt64(Date().timeIntervalSince1970 * 1000)
        return String(format: "%llx", t)
    }()
}
