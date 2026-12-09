import Foundation
import UIKit
import ObjectiveC

// MARK: - 加速链驱动（文档 §0A.5 / §27A.6 / §27A.7）
//
// 把六阶段状态机绑定到真实执行链：
//   startingBackend → KernelManager.boot
//   kernelReady     → magic + roundtrip 通过
//   installingOverlay → SBHost.locate + OverlayController.install
//   launchingTargetApp → bundle id / scheme 拉起游戏
//   completed       → 游戏前台 + 球可见
//
// 约束：启动链在后台队列；所有 onStage 回主队列；Running 态禁止重入。
// S4.1 顺序铁律：AX L6 双 IOHID client + BKS callback 必须早于 ds_run，
// 否则内核利用会打死之后注册的 callback（文档 §1.6 / §27A.6 步骤 5.2）。

final class UUChainDriver: ExecutionChainDriving {

    static let shared = UUChainDriver()

    private let workQueue = DispatchQueue(label: "com.yourteam.uuapp.chain", qos: .userInitiated)
    private let lock = NSLock()
    private var runningGames: Set<String> = []
    /// sRegisteredOnce 门控：HID 注册只做一次（文档 §14 / §27A.5 步骤 5.1）。
    private var hidRegisteredOnce = false
    /// 后台/被杀时的安全 teardown 只做一次。
    private var safeTeardownDone = false
    /// 当前已加速目标游戏的进程名（菜单「退出游戏」用），只在工作队列/主线程读写。
    private var currentGameProcName: String?
    /// 当前已加速目标游戏的 bundle id（绘制层前台判定用）。
    private var currentGameBundleID: String?
    /// 本次加速是否走 SpringBoard 自治控制面（自治模式下不走 RC teardown）。
    private var springBoardInjected = false

    /// 绘制层前台判定：目标游戏 bundle id / 进程名（只读快照）。
    var activeGameBundleID: String? {
        lock.lock(); defer { lock.unlock() }
        return currentGameBundleID
    }

    var activeGameProcName: String? {
        lock.lock(); defer { lock.unlock() }
        return currentGameProcName
    }

    // MARK: ExecutionChainDriving

    func start(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void) {
        lock.lock()
        guard !runningGames.contains(game.id) else {
            lock.unlock()
            UULOG(.warn, "[UU-ACCEL]", "reentrant ignored game=%@", game.id)
            return
        }
        runningGames.insert(game.id)
        lock.unlock()
        safeTeardownDone = false
        springBoardInjected = false
        // SpringBoard 自治 HUD 只从 /tmp 读进程名，mach 命名空间隔离下消息不可靠。
        SBHostSharedState.publishSelfProcessName()

        let emit: (AccelStage, String?) -> Void = { stage, message in
            DispatchQueue.main.async { onStage(game, stage, message) }
        }

        // S4.1：先注册 AX L6（双 IOHID client + BKS callback），再进后台跑内核。
        // AX 原序列：两次 IOHIDEventSystemClientCreateSimpleClient(NULL) 强持有
        // → BKSHIDEventRegisterEventCallback → sRegisteredOnce 门控。
        if !hidRegisteredOnce {
            hidRegisteredOnce = true
            // L4 的拖动 writer 默认是 SpringBoard 内的 UIPanGestureRecognizer（AX 原路径）；
            // HID 只做点击/区域判定，避免两条通道同时 setCenter: 造成 2x 位移。
            // 若真机上窗口 hitTest 收不到 pan（老机型/异常场景），用 UU_HID_DRAG=1 切到 HID 拖动兜底。
            let hidDragFallback = ProcessInfo.processInfo.environment["UU_HID_DRAG"] == "1"
            let ok = AXHIDTouch.shared().start(
                centerProvider: { OverlayController.shared.center },
                moveHandler: { point in
                    guard hidDragFallback else { return }
                    OverlayController.shared.move(to: point)
                },
                tapHandler: { OverlayController.shared.togglePanel() },
                regionTestHandler: { point, allowDrag in
                    let center = OverlayController.shared.center
                    let dx = point.x - center.x
                    let dy = point.y - center.y
                    let hit = hypot(dx, dy) < 30.0 // 球半径 60/2
                    if hit { allowDrag.pointee = true }
                    return hit
                },
                tapPointHandler: { point in
                    // 球外点击：AX 交给命中测试继续下发，这里只记录。
                    UULOG(.debug, "[UU-HID]", "tap outside bubble (%.1f,%.1f)",
                          point.x, point.y)
                }
            )
            if ok {
                // 真实状态以 AXHIDTouch 的 REGISTER after 为准；这里只回报一次结果，
                // 不再打印固定常量（旧版本写死 clients=2/ds_run=1，判据自证，已废弃）。
                UULOG(.info, "[UU-HID]", "start ok clients=%d registered=%d",
                      AXHIDTouch.shared().clientCount,
                      AXHIDTouch.shared().callbackRegistered ? 1 : 0)
            } else {
                // 球仍可点（SpringBoard 侧 tap 手势兜底），但拖动会退化为手势路径。
                UULOG(.warn, "[UU-HID]", "start failed clients=%d registered=%d",
                      AXHIDTouch.shared().clientCount,
                      AXHIDTouch.shared().callbackRegistered ? 1 : 0)
            }
        }

        workQueue.async {
            self.runChain(game: game, emit: emit, onStage: onStage)
        }
    }

    // MARK: 悬浮球菜单动作

    /// action 由 AXOverlay 在 rcQueue 的 poll 中回调；这里只做派发，
    /// 任何 kill/远程 teardown 都不在 poll 线程直接执行。
    func handlePanelAction(_ action: Int32) {
        UULOG(.info, "[UU-MENU]", "panel action=%d", action)
        switch action {
        case 1:
            // 绘制功能：主题/色卡/过直播设置卡已在面板内显示；
            // 这里记录一次事件，后续接 SpaceX 游戏覆盖层渲染器。
            UULOG(.info, "[UU-MENU]", "draw menu visible (AX theme card)")
        case 2:
            UULOG(.info, "[UU-MENU]", "capture toggle requested")
        case 3:
            // 退出自身：窗口在 SpringBoard 里，App 退出不会带走球；先停定时器
            // 让远程调用停下来，再自杀，避免 trojan 线程等一个已死的 reply。
            UULOG(.info, "[UU-MENU]", "quit self: stop timers then exit")
            OverlayController.shared.shutdownBeforeExit()
            ProcessTerminator.terminateSelfAfterReturn()
        case 4:
            let name = currentGameProcName ?? ""
            guard !name.isEmpty else {
                UULOG(.warn, "[UU-MENU]", "quit game: no target proc")
                return
            }
            // App 沙盒 kill 别的 App 是 EPERM；改由 SpringBoard 侧调 kill(2)。
            let ok = OverlayController.shared.killProcess(named: name)
            if !ok {
                UULOG(.warn, "[UU-MENU]", "quit game failed name=%@", name)
            }
        case 5:
            OverlayController.shared.collapsePanelOnly()
        default:
            break
        }
    }

    func stop(game: Game) {
        lock.lock()
        runningGames.remove(game.id)
        let autonomous = springBoardInjected
        lock.unlock()

        // §0A.3：点「加速中」→ driver.stop → 回 idle + Toast。
        if autonomous {
            // 自治模式：发 lease id=2 让 SpringBoard 摘窗，绝不走 destroyRemoteCall。
            OverlayController.shared.requestAutonomousTeardown()
        } else {
            // terminate 内部会切到 rcQueue，不在主线程做远程等待（§0A.3A）。
            OverlayController.shared.terminate()
        }
        AXHIDTouch.shared().stop()
        hidRegisteredOnce = false
        UUBackgroundKeepAlive.shared.stop()
        UULOG(.info, "[UU-ACCEL]", "stop game=%@", game.id)
    }

    /// App 退到后台/即将终止时调用：主动收起 RemoteCall 窗口并销毁通道。
    /// 这是后台被杀场景的止血，球会随之消失；保球方案需要 SpringBoard 自治控制面。
    func safeTeardownForBackground() {
        lock.lock()
        let shouldTeardown = !safeTeardownDone
        safeTeardownDone = true
        let autonomous = springBoardInjected
        lock.unlock()
        guard shouldTeardown else { return }
        if autonomous {
            // 自治模式：App 即将终止，球/菜单由 SpringBoard 继续持有，**不摘球**。
            // 只停 App 侧资源，避免 destroyRemoteCall 把锁屏风险带回。
            UULOG(.info, "[UU-SB]", "safe teardown: keep autonomous HUD alive")
            AXHIDTouch.shared().stop()
            UUBackgroundKeepAlive.shared.stop()
            return
        }
        UULOG(.info, "[UU-ACCEL]", "safe teardown on background (AX stack)")
        OverlayController.shared.terminate()
        AXHIDTouch.shared().stop()
        UUBackgroundKeepAlive.shared.stop()
    }

    // MARK: 执行链

    private func runChain(game: Game,
                          emit: @escaping (AccelStage, String?) -> Void,
                          onStage: @escaping (Game, AccelStage, String?) -> Void) {
        let sid = UUSafety.sessionID
        emit(.startingBackend, nil)
        UULOG(.info, "[UU-ACCEL]", "sid=%@ accelerate tap game=%@ stack=%@ safe=%d sbx=%d",
              sid, game.id, UUSafety.stack, UUSafety.safe ? 1 : 0,
              UUSafety.sandboxEscapeEnabled ? 1 : 0)

        // 安装窗口保活必须早于 kernel.begin：14:22 实测用户切走后 App 被挂起，
        // 安装链里 scene→screen 直接卡满 10s，SpringBoard 侧调用无人回收。
        // 音频 assertion 负责长期存活，beginBackgroundTask 兜住安装这几秒。
        let audioOK = UUBackgroundKeepAlive.shared.startBlocking()
        let bgTask = UUBackgroundTask.begin("uu.install")
        defer { UUBackgroundTask.end(bgTask) }
        UULOG(.info, "[UU-ACCEL]", "sid=%@ keepalive audio=%d bgTask=%d",
              sid, audioOK ? 1 : 0, bgTask != .invalid ? 1 : 0)

        // S0 内核底座。Failed 后按 §0A.3A 显式 reset，允许重试；Ready 态 reset 被内部拒绝。
        let state = KernelManager.shared.state
        if state == .failed {
            KernelManager.shared.resetInitState()
        }
        UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=kernel.begin", sid)
        let kernelError = KernelManager.shared.bootSync()
        if let err = kernelError {
            UULOG(.error, "[UU-ACCEL]", "sid=%@ stage=kernel.fail code=%d", sid, err.code)
            finishFailed(game: game, error: err, onStage: onStage)
            return
        }
        UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=kernel.ok", sid)
        emit(.kernelReady, String(format: "内核就绪 slide=0x%llx", KernelManager.shared.kernelSlide))

        // SpringBoard 自治控制面（治本路线）：内核 R/W 就绪后尝试 bootstrap KXP
        // 并把 HUDSpringBoard.dylib 注入 SpringBoard。成功则球/菜单/绘制/退出
        // 全在 SB 内自治，不依赖 UU App 的 RemoteCall exception handler，
        // 从根上规避「进程被杀 → CoverSheet 无人 reply → 锁屏」。
        // 前提不成立（KXP bootstrap 失败，如当前设备 elevate 阶段 Bad address）
        // 时回退现有 AX stack，保证加速链照常可用。
        if UUSafety.autonomousHUD {
            let kxp = KXPClient.shared
            if kxp.available {
                let bootRC = kxp.bootstrap()
                UULOG(.info, "[UU-SB]", "kxp bootstrap rc=%d base=0x%llx",
                      bootRC, kxp.base())
                if bootRC == 0 {
                    let dylib = Bundle.main.bundlePath + "/Frameworks/HUDSpringBoard.dylib"
                    let rc = kxp.inject(processName: "SpringBoard", dylibPath: dylib)
                    springBoardInjected = (rc == 0)
                    UULOG(.info, "[UU-SB]", "inject rc=%d injected=%d err=%@",
                          rc, springBoardInjected ? 1 : 0, kxp.errorMessage ?? "-")
                }
            } else {
                UULOG(.warn, "[UU-SB]", "KXP dylib unavailable, fallback AX stack")
            }
        }

        // AX：pe() 会重置 BKS 注册状态，ds_run 成功后必须再 start 一次（只重置状态，
        // 二次注册静默）。放在 host/overlay 之前，保证 L6 先于 UI 通道恢复。
        AXHIDTouch.shared().kernelExploitDone = true
        AXHIDTouch.shared().restartAfterKernelExploit()
        UULOG(.info, "[UU-HID]", "restartAfterKernelExploit done")

        if springBoardInjected {
            // SpringBoard 自治：球由 dylib constructor 建，App 不再持有 UI 控制通道。
            UULOG(.info, "[UU-SB]", "sid=%@ stage=autonomous overlay active", sid)
            emit(.installingOverlay, "悬浮层已挂载（SpringBoard 自治）")
        } else {
            // S2 宿主建连（内核 R/W 已就绪，纯本地调用，不触碰 UI，留在本队列）。
            UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=host.begin", sid)
            if let err = SBHost.shared.locateHost(named: "SpringBoard") {
                UULOG(.error, "[UU-ACCEL]", "sid=%@ stage=host.fail code=%d", sid, err.code)
                finishFailed(game: game, error: err, onStage: onStage)
                return
            }
            UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=host.ok pid=%d", sid, SBHost.shared.pid)

            // S2.5–S2.8 悬浮层挂载：RemoteCall → SpringBoard 内野生 UIWindow。
            UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=overlay.begin", sid)
            if let err = OverlayController.shared.install() {
                UULOG(.error, "[UU-ACCEL]", "sid=%@ stage=overlay.fail code=%d", sid, err.code)
                finishFailed(game: game, error: err, onStage: onStage)
                return
            }
            UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=overlay.ok", sid)
            emit(.installingOverlay, "悬浮层已挂载")

            guard SBHost.shared.hostStillAlive() else {
                UULOG(.error, "[UU-ACCEL]", "sid=%@ stage=overlay.hostGone pid=%d", sid, SBHost.shared.pid)
                finishFailed(game: game,
                             error: UUError(.hostNotFound, stage: "overlay", detail: "SpringBoard"),
                             onStage: onStage)
                return
            }
        }

        // S4.6 拉起目标 App。
        emit(.launchingTargetApp, "正在拉起游戏")
        let targetProcs = Bundle.main.infoDictionary?["UUTargetProcesses"] as? [String: String]
        // 只能写 p_comm：game.name 是「王者荣耀」这类中文显示名，写进共享状态后
        // SB 侧永远匹配不到进程，退出游戏会静默失败。映射缺失就留空并告警。
        let procName = targetProcs?[game.id] ?? ""
        currentGameProcName = procName.isEmpty ? nil : procName
        let targetBundles = Bundle.main.infoDictionary?["UUTargetBundles"] as? [String: String]
        let bundleID = targetBundles?[game.id] ?? ""
        currentGameBundleID = bundleID.isEmpty ? nil : bundleID
        SBHostSharedState.publishTargetProcessName(procName)
        if procName.isEmpty {
            UULOG(.warn, "[UU-ACCEL]", "sid=%@ no p_comm mapping for game=%@", sid, game.id)
        }
        // AX：AudioSession 在切前台过程中激活，不是等 openURL 返回之后再补。
        // 先激活，游戏起来时我们的会话已经 mixable，不会因为「后激活」被顶掉。
        UUBackgroundKeepAlive.shared.start()
        UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=launch.begin game=%@", sid, game.id)
        let launched = Self.launch(game: game)
        guard launched else {
            UULOG(.error, "[UU-ACCEL]", "sid=%@ stage=launch.fail", sid)
            finishFailed(game: game,
                         error: UUError(.gameNotFound, stage: "game", detail: game.name),
                         onStage: onStage)
            return
        }
        UULOG(.info, "[UU-ACCEL]", "sid=%@ stage=launch.ok", sid)

        // 完成：保持音频 assertion，切后台仍能维持 HUD 心跳（§1.6 S4.6 / §27A.6 6.6）。
        UUBackgroundKeepAlive.shared.start()
        emit(.completed, nil)
        UULOG(.info, "[UU-ACCEL]", "sid=%@ success game=%@", sid, game.name)
        scheduleAutoPanelIfRequested()
        lock.lock()
        runningGames.remove(game.id)
        lock.unlock()
    }

    /// 真机自动化：UU_AUTOPANEL=0,1,5 → 加速完成后每 3s 依次派发面板动作。
    /// 0 = 点球展开面板；1 = 绘制功能；2 = 过直播；3 = 退出自身；4 = 退出游戏；5 = 退出HUD。
    /// 用于无 HID 注入通道（Wi-Fi + 无 idb）时验证菜单链路，不改变正常点击路径。
    private func scheduleAutoPanelIfRequested() {
        guard let raw = ProcessInfo.processInfo.environment["UU_AUTOPANEL"], !raw.isEmpty else { return }
        let actions = raw.split(separator: ",").compactMap {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard !actions.isEmpty else { return }
        UULOG(.info, "[UU-MENU]", "autopanel script=%@ count=%d", raw, actions.count)
        for (idx, action) in actions.enumerated() {
            let delay = 3.0 + Double(idx) * 3.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                UULOG(.info, "[UU-MENU]", "autopanel fire action=%d delay=%.1fs", action, delay)
                OverlayController.shared.firePanelAction(Int32(action))
            }
        }
    }

    private func finishFailed(game: Game, error: NSError, onStage: @escaping (Game, AccelStage, String?) -> Void) {
        // §0A.3：按钮回 idle、Toast 显示失败原因、可重试。
        UULOG(.error, "[UU-ACCEL]", "fail game=%@ code=%d stage=%@",
              game.id, error.code, error.userInfo["stage"] as? String ?? "?")
        DispatchQueue.main.async {
            // 错误文案里的 detail 可能已带游戏名（如 launch 失败传 game.name），
            // 这里先去掉尾部重复的「· 游戏名」，让 AppState 统一追加一次。
            var msg = error.localizedDescription
            let suffix = " · \(game.name)"
            if msg.hasSuffix(suffix) {
                msg.removeLast(suffix.count)
            }
            onStage(game, .idle, msg)
            // 失败不再销毁悬浮层。
            // teardown 会拆掉 SpringBoard 侧的 RemoteCall，拆链瞬间 exception handler
            // 失去 reply 端，CoverSheet 转场卡死 → 整机锁屏（真机 03:44 / 03:49 两次复现）。
            // 球留给用户手动关闭（面板「退出」），失败只把按钮打回 idle。
        }
        lock.lock()
        runningGames.remove(game.id)
        lock.unlock()
    }

    // MARK: 目标 App 拉起（文档 §0A.4 scheme 顺序：设备绑定 → 本地常量 → fallback）

    /// AX「启动应用」preflight：安装 → 驻留 → scheme 可解析，三步结果全部落日志。
    /// 不满足「驻留」不阻断（本工程允许冷启动），但必须留下 resident=0 的证据，
    /// 否则「点了加速没反应」时无法区分是没装、没驻留还是 scheme 不认。
    private struct LaunchPreflight {
        let bundleID: String?
        let installed: Bool
        let procName: String?
        let resident: Bool
    }

    private static func preflight(game: Game) -> LaunchPreflight {
        let plist = Bundle.main.infoDictionary
        let bundleID = (plist?["UUTargetBundles"] as? [String: String])?[game.id]
        let procName = (plist?["UUTargetProcesses"] as? [String: String])?[game.id]

        var installed = false
        if let bundleID = bundleID {
            installed = isInstalled(bundleID: bundleID)
        }

        var resident = false
        if let procName = procName, KernelManager.shared.ready {
            // 内核遍历取 proc；进程名与 bundle id 不是一回事（王者=sgame / smoba）。
            resident = KernelManager.shared.laraBridge.findProcessNamed(procName) != 0
        }

        UULOG(.info, "[UU-ACCEL]", "preflight bundle=%@ installed=%d proc=%@ resident=%d",
              bundleID ?? "-", installed ? 1 : 0, procName ?? "-", resident ? 1 : 0)
        return LaunchPreflight(bundleID: bundleID, installed: installed,
                               procName: procName, resident: resident)
    }

    /// LSApplicationWorkspace 判定是否安装；私有 API 走 IMP 直调，不依赖头文件。
    private static func isInstalled(bundleID: String) -> Bool {
        guard let wsClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = wsClass.perform(NSSelectorFromString("defaultWorkspace"))?
                .takeUnretainedValue() as? NSObject else { return false }

        // 1) 单查：iOS 17 及以前可用；iOS 18 对非系统 App 常返回 nil（真机实测
        //    com.tencent.smoba 已装仍 installed=0）。
        let sel = NSSelectorFromString("applicationForBundleIdentifier:")
        if let method = class_getInstanceMethod(type(of: workspace), sel) {
            typealias Lookup = @convention(c) (AnyObject, Selector, NSString?) -> AnyObject?
            let fn = unsafeBitCast(method_getImplementation(method), to: Lookup.self)
            if fn(workspace, sel, bundleID as NSString) != nil { return true }
        }

        // 2) 全量遍历兜底：allInstalledApplications 在沙盒内仍返回完整列表。
        let allSel = NSSelectorFromString("allInstalledApplications")
        guard let m2 = class_getInstanceMethod(type(of: workspace), allSel) else { return false }
        typealias AllApps = @convention(c) (AnyObject, Selector) -> NSArray?
        let fn2 = unsafeBitCast(method_getImplementation(m2), to: AllApps.self)
        guard let list = fn2(workspace, allSel) else { return false }
        for case let proxy as NSObject in list {
            let bidSel = NSSelectorFromString("bundleIdentifier")
            guard let m3 = class_getInstanceMethod(type(of: proxy), bidSel) else { continue }
            typealias Bid = @convention(c) (AnyObject, Selector) -> NSString?
            let fn3 = unsafeBitCast(method_getImplementation(m3), to: Bid.self)
            if (fn3(proxy, bidSel) as String?) == bundleID { return true }
        }
        return false
    }

    /// openURL 之后确认「真的切走了」：本 App 进 background 才说明目标到了前台。
    /// AX 的判据是 Logical Activate + 前台确认，这里用 applicationState 等价实现。
    private static func confirmForeground(timeout: TimeInterval = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var state: UIApplication.State = .active
            DispatchQueue.main.sync { state = UIApplication.shared.applicationState }
            if state == .background { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    /// 优先级：bundle id（LSApplicationWorkspace）→ 设备绑定 scheme → 本地常量 → fallback。
    /// canOpenURL 必须在 Info.plist 声明 LSApplicationQueriesSchemes，否则恒 NO。
    private static func launch(game: Game) -> Bool {
        let pf = preflight(game: game)
        let plist = Bundle.main.infoDictionary
        let bundles = plist?["UUTargetBundles"] as? [String: String]
        let schemes = plist?["UUTargetSchemes"] as? [String: String]
        let fallbacks = plist?["UUFallbackSchemes"] as? [String: String]

        // 0) 目标进程已在运行：直接 attach，不再拉起。
        // 王者荣耀在这台设备上是 com.tencent.smoba，bundle 查询在 iOS 18 返回 nil，
        // 但内核侧 proc 名（smoba）一直能命中；resident 优先是 AX「启动应用」的等价行为。
        // 不做这一步会出现：installed=0 → scheme 全 rejected → launch.fail → teardown → CoverSheet 卡死锁屏。
        if pf.resident {
            UULOG(.info, "[UU-ACCEL]", "target resident proc=%@, attach without launch", pf.procName ?? "-")
            return true
        }

        // 1) bundle id：越狱环境可用，不依赖 scheme 声明。
        if let bundleID = pf.bundleID ?? bundles?[game.id],
           let wsClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
           let workspace = wsClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject {
            let sel = NSSelectorFromString("openApplicationWithBundleID:")
            if let method = class_getInstanceMethod(type(of: workspace), sel) {
                let imp = method_getImplementation(method)
                typealias OpenBundle = @convention(c) (AnyObject, Selector, NSString?) -> Bool
                let fn = unsafeBitCast(imp, to: OpenBundle.self)
                if fn(workspace, sel, bundleID as NSString) {
                    let fg = confirmForeground()
                    UULOG(.info, "[UU-ACCEL]", "launched by bundle=%@ foreground=%d",
                          bundleID, fg ? 1 : 0)
                    return true
                }
            }
        }

        // 2) scheme 依次尝试：设备绑定 → 本地常量 → fallback。
        var candidates: [String] = []
        if let s = schemes?[game.id] { candidates.append(s) }
        if let f = fallbacks?[game.id] { candidates.append(f) }

        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            // canOpenURL / open 都是 main-actor API。用异步派发 + 信号等待，
            // 避免 DispatchQueue.main.sync 与主线程其他等待互锁；整个判定在主线程一次完成。
            final class ResultBox { var ok = false; var canOpen = false }
            let box = ResultBox()
            let semaphore = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                guard UIApplication.shared.canOpenURL(url) else {
                    semaphore.signal()
                    return
                }
                box.canOpen = true
                UIApplication.shared.open(url, options: [:]) { success in
                    box.ok = success
                    semaphore.signal()
                }
            }
            _ = semaphore.wait(timeout: .now() + 3.0)
            if box.ok {
                let fg = confirmForeground()
                UULOG(.info, "[UU-ACCEL]", "launched by scheme=%@ foreground=%d", raw, fg ? 1 : 0)
                return true
            }
            UULOG(.warn, "[UU-ACCEL]", "scheme rejected scheme=%@ canOpen=%d open=%d",
                  raw, box.canOpen ? 1 : 0, box.ok ? 1 : 0)
        }
        UULOG(.error, "[UU-ACCEL]", "launch failed installed=%d resident=%d tried=%lu",
              pf.installed ? 1 : 0, pf.resident ? 1 : 0, UInt(candidates.count))
        return false
    }
}
