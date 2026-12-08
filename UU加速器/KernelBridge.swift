import Foundation
import UIKit
import ObjectiveC
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - libKXP.dylib C ABI
// KXP.h 里这些函数全部在 extern "C" 块内导出，因此 Swift 侧用 dlopen/dlsym
// 动态绑定即可，不需要把 ObjC/C 源文件塞进 Swift target，也不改 pbxproj。

private typealias KXPNoArgIntFn  = @convention(c) () -> Int32
private typealias KXPLastErrorFn = @convention(c) () -> UnsafePointer<CChar>?
private typealias KXPU64Fn       = @convention(c) () -> UInt64

/// 真实内核桥接：动态加载 libKXP.dylib，把 KXP C API 接到六阶段状态机。
///
/// 行为：
/// - dylib 存在且导出 bootstrap → 走真实链（bootstrap → 权限/悬浮层 → 拉起游戏）。
/// - dylib 缺失或绑定失败 → isAvailable=false，AppState 自动回退 SimulatedChainDriver，
///   UI 不会卡在「连接中」。
/// - 加载路径优先级：KXP_DYLIB_PATH 环境变量 → App Bundle/Frameworks → /usr/lib。
final class DynamicKernelBridge: KernelBridging {

    private var handle: UnsafeMutableRawPointer?

    private let bootstrapFn: KXPNoArgIntFn?
    private let lastErrorFn: KXPLastErrorFn?
    private let escapeSandboxFn: KXPNoArgIntFn?
    private let elevateRootFn: KXPNoArgIntFn?
    private let amfiAllowFn: KXPNoArgIntFn?
    private let slideFn: KXPU64Fn?

    var isAvailable: Bool { handle != nil && bootstrapFn != nil }

    init() {
        for path in Self.dylibCandidates() {
            guard let opened = dlopen(path, RTLD_NOW) else { continue }
            handle = opened
            break
        }
        bootstrapFn     = Self.symbol("kxp_bootstrap", from: handle)
        lastErrorFn     = Self.symbol("kxp_last_error", from: handle)
        escapeSandboxFn = Self.symbol("kxp_escape_sandbox", from: handle)
        elevateRootFn   = Self.symbol("kxp_elevate_root", from: handle)
        amfiAllowFn     = Self.symbol("kxp_amfi_allow_self", from: handle)
        slideFn         = Self.symbol("kxp_kslide", from: handle)
    }

    deinit {
        if let handle = handle { dlclose(handle) }
    }

    private static func dylibCandidates() -> [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["KXP_DYLIB_PATH"], !env.isEmpty {
            paths.append(env)
        }
        paths.append(Bundle.main.bundlePath + "/Frameworks/libKXP.dylib")
        paths.append("/usr/lib/libKXP.dylib")
        paths.append("/Library/Frameworks/libKXP.framework/libKXP")
        return paths
    }

    private static func symbol<T>(_ name: String, from handle: UnsafeMutableRawPointer?) -> T? {
        guard let handle = handle, let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    private func errorMessage() -> String? {
        guard let lastErrorFn = lastErrorFn, let cString = lastErrorFn() else { return nil }
        let message = String(cString: cString)
        return message.isEmpty ? nil : message
    }

    // MARK: - KernelBridging

    func bootstrap(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void) {
        guard isAvailable, let bootstrapFn = bootstrapFn else {
            DispatchQueue.main.async {
                onStage(game, .completed, "内核未就绪，已回退模拟加速")
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let emit: (AccelStage, String?) -> Void = { stage, message in
                DispatchQueue.main.async { onStage(game, stage, message) }
            }

            emit(.startingBackend, nil)

            let rc = bootstrapFn()
            guard rc == 0 else {
                emit(.completed, self.errorMessage() ?? "内核启动失败(\(rc))")
                return
            }

            let slide = self.slideFn?() ?? 0
            emit(.kernelReady, String(format: "内核就绪 · slide 0x%llx", slide))

            // 权限与悬浮层：每一项失败都记录，但不中断链路（真机联调时按提示定位）。
            var notes: [String] = []
            if let escape = self.escapeSandboxFn, escape() != 0 { notes.append("沙盒逃逸失败") }
            if let root = self.elevateRootFn, root() != 0 { notes.append("root 提升失败") }
            if let amfi = self.amfiAllowFn, amfi() == 0 { notes.append("AMFI label 未释放") }
            emit(.installingOverlay, notes.isEmpty ? "悬浮层已挂载" : notes.joined(separator: "、"))

            emit(.launchingTargetApp, "正在拉起游戏")
            Self.launch(game: game) { launched in
                DispatchQueue.main.async {
                    onStage(game, .completed, launched ? nil : "目标 App scheme 未配置")
                }
            }
        }
    }

    func terminate(game: Game) {
        // KXP 内核态不维护 per-game 会话；保留接口供后续注入回滚使用。
    }

    // MARK: - 目标 App 拉起

    /// 拉起目标游戏：优先用 bundle ID（LSApplicationWorkspace，越狱环境可用，
    /// 不依赖容易失效的 URL scheme），失败时回退到 Info.plist 里的 scheme。
    /// UIApplication.open 在 Swift 并发检查下是 main-actor async API，
    /// 因此用 completionHandler 重载 + MainActor Task 调用。
    private static func launch(game: Game, completion: @escaping (Bool) -> Void) {
        let bundles = Bundle.main.object(forInfoDictionaryKey: "UUTargetBundles") as? [String: String]
        let schemes = Bundle.main.object(forInfoDictionaryKey: "UUTargetSchemes") as? [String: String]
        let bundleID = bundles?[game.id]
        let schemeRaw = schemes?[game.id]

        // 真机走 bundle ID：动态取 LSApplicationWorkspace，避免编译期私有头文件依赖。
        if let bundleID = bundleID,
           let wsClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
           let workspace = wsClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject {
            let sel = NSSelectorFromString("openApplicationWithBundleID:")
            let method = class_getInstanceMethod(type(of: workspace), sel)
            if let method = method {
                let imp = method_getImplementation(method)
                typealias OpenBundle = @convention(c) (AnyObject, Selector, NSString?) -> Bool
                let fn = unsafeBitCast(imp, to: OpenBundle.self)
                if fn(workspace, sel, bundleID as NSString) {
                    completion(true)
                    return
                }
            }
        }

        // 回退：URL scheme。
        guard let raw = schemeRaw, let url = URL(string: raw) else {
            completion(false)
            return
        }
        Task { @MainActor in
            UIApplication.shared.open(url, options: [:], completionHandler: completion)
        }
    }
}
