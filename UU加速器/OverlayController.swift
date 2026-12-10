import Foundation
import Darwin
import UIKit
import CoreGraphics

// MARK: - 悬浮层控制（AX Pro Max 1.5.3 同款）
//
// 安装链（与 AX「启动应用」一致，一步不省）：
//   ds_run 内核 R/W → RemoteCall(SpringBoard)
//   → AXOverlay 在 SpringBoard 内建野生 UIWindow：
//       sharedApplication → keyWindow → windowScene → alloc UIWindow
//       → initWithWindowScene: → tag 0x585850 → level 10000010.0
//       → canvas + dim + host → 60pt 球（圆角 30 / #12a9b8）+ secure 层
//       → setHidden:NO（不用 makeKeyAndVisible）
//   → pan/tap 手势 target=NSMutableArray、action=addObject:，30ms 轮询
//   → 展开/收起只改 bounds + center（CATransaction 包裹）
//
// 生命周期：
//   心跳 1s（lease mach_msg id=0）+ 每 2s 重挂 step43 延迟自杀看门狗（3s）。
//   teardown：停定时器 → 收起面板 → 0.5s → destroyRemoteCall（必须最后，3s 预算）。
//   全部远程等待都在 rcQueue，不在主线程做。

enum UUOverlayState: Int {
    case idle = 0
    case binding = 1
    case installing = 2
    case running = 3
    case terminating = 4
    case hostDead = 5
}

final class OverlayController {

    static let shared = OverlayController()

    private let overlayLock = NSRecursiveLock()
    private let rcQueue = DispatchQueue(label: "com.yourteam.uuapp.rc", qos: .utility)
    /// 前台判定专用：SBS 是同步 XPC，必须离开 rcQueue，否则会拖死整条远程调用链。
    private let gateQueue = DispatchQueue(label: "com.yourteam.uuapp.gate", qos: .utility)
    private let rcQueueKey = DispatchSpecificKey<UInt8>()

    private var _state: UUOverlayState = .idle
    private var _heartbeatTimer: DispatchSourceTimer?
    private var _pollTimer: DispatchSourceTimer?
    private var _leaseSource: DispatchSourceProtocol?
    private var _leasePort: mach_port_t = kUUNullPort
    private var _hostPIDBeforeTeardown: Int32 = -1
    private var _center: CGPoint = CGPoint(x: 47, y: 127)
    private var _panelExpanded = false
    private var _overlay: AXOverlay?

    // 只在 rcQueue 上访问
    private var _heartbeatTick = 0
    private var _pollTick = 0
    private var _lastDrawBits: UInt32 = .max
    private var _drawPushedBits: UInt32 = .max
    private var _lastInGame = false
    private var _gameGateTick = 0
    private var _gateLogTick = 0
    private var _gateInFlight = false
    private var _tickLogTick = 0
    private var _drawFrames = 0
    private var _lastDrawPushAt: TimeInterval = 0
    /// 端口接近上限时暂停 RemoteCall 往返（兜底，根因在 pac.m）。
    private var _portPressure = false
    /// 闸门兜底：目标进程 CPU 采样（只在 gateQueue 读写）。
    private var _cpuLast: UInt64 = 0
    private var _cpuAdvance = 0
    private var _lastToggleAt: TimeInterval = 0
    private var _panelDemoScheduled = false
    private var _respringRecoveries = 0

    private init() {
        rcQueue.setSpecific(key: rcQueueKey, value: 1)
    }

    private var onRCQueue: Bool {
        DispatchQueue.getSpecific(key: rcQueueKey) != nil
    }

    var state: UUOverlayState {
        overlayLock.lock(); defer { overlayLock.unlock() }
        return _state
    }
    var center: CGPoint {
        overlayLock.lock(); defer { overlayLock.unlock() }
        return _center
    }
    var panelExpanded: Bool {
        overlayLock.lock(); defer { overlayLock.unlock() }
        return _panelExpanded
    }

    // MARK: 安装

    /// AX §2.3 窗口安装算法：RemoteCall → SpringBoard 野生 UIWindow。
    /// RemoteCall 没有内部锁，所有远程调用必须串行在 rcQueue 上。
    func install() -> NSError? {
        if onRCQueue {
            return installOnRC()
        }
        return rcQueue.sync { self.installOnRC() }
    }

    /// 悬浮球菜单「退出HUD」：只收起面板，不 destroyRemoteCall。
    func collapsePanelOnly() {
        if onRCQueue {
            collapsePanelOnRC()
        } else {
            rcQueue.async { [weak self] in self?.collapsePanelOnRC() }
        }
    }

    private func collapsePanelOnRC() {
        overlayLock.lock()
        let overlay = _overlay
        let expanded = _panelExpanded
        overlayLock.unlock()
        guard expanded, let overlay else { return }
        if overlay.applyPanelExpanded(false) {
            overlayLock.lock()
            _panelExpanded = false
            overlayLock.unlock()
        }
    }

    private func installOnRC() -> NSError? {
        overlayLock.lock()
        if _state == .running || _state == .installing {
            overlayLock.unlock()
            return nil
        }
        _state = .binding
        overlayLock.unlock()

        UULOG(.info, "[UU-WIN]", "install begin stack=ax")
        guard SBHost.shared.located else {
            return rollback(.hostNotFound, stage: "bind")
        }
        guard UUSafety.overlayEnabled else {
            UULOG(.warn, "[UU-WIN]", "SAFE skip overlay (host=%d)", SBHost.shared.pid)
            overlayLock.lock()
            _state = .running
            overlayLock.unlock()
            return nil
        }

        // 宿主存活预检：14:31 那次 RemoteCall 绑到的 SpringBoard 在 0.1s 后退出，
        // 后续每个调用都等满 10s。绑定前先确认 pid 仍是内核遍历到的那个。
        guard SBHost.shared.hostStillAlive() else {
            UULOG(.error, "[UU-WIN]", "host died before install pid=%d", SBHost.shared.pid)
            return rollback(.hostNotFound, stage: "precheck")
        }

        // 安装窗口把单次远程调用上限收到 2.5s（文档 §7.3 的反向用法）：
        // 宿主在安装中重启/失联时，AXOverlay 的 installChannelOK: 会在第一次
        // 超时后立即中止，而不是 60 个 setter 各等 10s 把两边都拖成半死。
        // 放在建连之前：宿主在 locate 之后死掉时，RemoteCall init 里的
        // getpid/mmap/memset 也不会各等 10s。
        AXOverlay.setRemoteTimeoutCeilingMs(2500)
        defer { AXOverlay.setRemoteTimeoutCeilingMs(0) }

        let overlay = AXOverlay(process: "SpringBoard",
                                migFilterBypass: UUSafety.remoteCallMigBypass)
        guard overlay.ready else {
            return rollback(.remoteInit, stage: "rc", detail: overlay.lastError)
        }
        UULOG(.info, "[UU-WIN]", "RemoteCall ready pid=%d", overlay.remotePid)

        overlayLock.lock()
        _overlay = overlay
        _state = .installing
        _center = CGPoint(x: 47, y: 127)
        _panelExpanded = false
        overlayLock.unlock()

        // 手势回调在 poll（rcQueue）里触发，inline 调远程；不能 sync 回 rcQueue。
        overlay.tapHandler = { [weak self] in self?.togglePanelInline() }
        overlay.panelTapHandler = { [weak self] in self?.collapsePanelInline() }
        overlay.panelActionHandler = { [weak self] action in
            UUChainDriver.shared.handlePanelAction(action)
        }
        // 面板整块点击：SpringBoard 只回传 host 坐标，命中/重绘都在 App 侧。
        // 这段原先只在 installPanelActionHandler() 里设置，而那个方法没有任何
        // 调用点 → panelPointHandler 恒为 nil，面板上的点击全被丢掉
        // （14:01 真机：host tap raw 有日志、Swift 侧一条都没有）。
        overlay.panelPointHandler = { [weak self] point in
            guard let self else { return }
            let run = { [weak self] in
                guard let self else { return }
                self.overlayLock.lock()
                let ov = self._overlay
                self.overlayLock.unlock()
                guard let ov else { return }
                UULOG(.info, "[UU-PANEL]", "tap at %.1f,%.1f", point.x, point.y)
                let hit = UUControlPanel.shared.handleTap(point)
                switch hit {
                case .none:
                    break
                case .exit:
                    UULOG(.info, "[UU-PANEL]", "exit hud tapped")
                    self.collapsePanelInline()
                case .quitGame:
                    UULOG(.info, "[UU-PANEL]", "quit game tapped")
                    self.collapsePanelInline()
                    UUChainDriver.shared.handlePanelAction(4)
                case .quitSelf:
                    UULOG(.info, "[UU-PANEL]", "quit self tapped")
                    UUChainDriver.shared.handlePanelAction(3)
                default:
                    self.pushPanelTexture(ov)
                }
            }
            if self.onRCQueue { run() } else { self.rcQueue.async(execute: run) }
        }

        let level = 10000010.0 // AX 常量 0x100CD5338
        let installT0 = CFAbsoluteTimeGetCurrent()
        guard overlay.install(withBubbleCenter: CGPoint(x: 47, y: 127), level: level) else {
            UULOG(.error, "[UU-WIN]", "install failed after %.3fs rcTimeout=%d consecutive=%d detail=%@",
                  CFAbsoluteTimeGetCurrent() - installT0,
                  overlay.channelTimedOut ? 1 : 0,
                  overlay.consecutiveTimeouts,
                  overlay.lastError)
            return rollback(.windowInstall, stage: "window", detail: overlay.lastError)
        }
        UULOG(.info, "[UU-WIN]", "installed wild window level=%.1f pid=%d elapsed=%.3fs",
              level, SBHost.shared.pid, CFAbsoluteTimeGetCurrent() - installT0)

        // 宿主侧关自动熄屏：App 退后台后自己的 isIdleTimerDisabled 失效，
        // 30s 后整机熄屏 → 球与绘制看不见、截图全黑（04:01 实测）。
        let idleOK = overlay.setSpringBoardIdleTimerDisabled(true)
        UULOG(.info, "[UU-WIN]", "sb idleTimer disabled=%d", idleOK ? 1 : 0)

        guard SBHost.shared.hostStillAlive() else {
            UULOG(.error, "[UU-WIN]", "host died during install pid=%d", SBHost.shared.pid)
            return rollback(.hostNotFound, stage: "postcheck")
        }

        // P3 读写探针：读野生窗口对象头的 isa（SpringBoard 用户态地址），
        // 验证 RemoteCall 双向通道。读内核地址（SBHost.task）在用户态 VM map 里恒为 0，
        // 不能作为判据。
        let probe = overlay.remoteRead64(overlay.windowAddress)
        UULOG(.info, "[UU-RC]", "probe win=0x%llx isa=0x%llx",
              overlay.windowAddress, probe)

        // 租约端口：保留 AX 控制面语义。App 侧 bootstrap_register，
        // 心跳 1s 一次；step43 看门狗兜底（App 被杀后 3s 自动摘窗）。
        let leaseName = "com.yourteam.uuapp.lease"
        // kr=1100 = name already exists：上一实例残留的同名端口会让心跳彻底空转。
        // 注册前先把旧名字清掉，再注册本次端口。
        _ = bootstrap_register(bootstrap_port, leaseName, kUUNullPort)
        var local = mach_port_t()
        var kr = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &local)
        if kr == KERN_SUCCESS {
            kr = mach_port_insert_right(mach_task_self_, local, local,
                                        UInt32(MACH_MSG_TYPE_MAKE_SEND))
            if kr == KERN_SUCCESS {
                kr = bootstrap_register(bootstrap_port, leaseName, local)
            }
        }
        if kr == KERN_SUCCESS {
            overlayLock.lock()
            _leasePort = local
            overlayLock.unlock()
            UULOG(.info, "[UU-LIFE]", "lease registered port=%d", local)

            // 自己持有 RECEIVE 端并排空：心跳是 SEND 到本端口，没人收会填满队列，
            // mach_msg 在队列满时会阻塞 rcQueue。排空后控制面才是可持续的。
            let source = DispatchSource.makeMachReceiveSource(port: local, queue: rcQueue)
            source.setEventHandler { [weak self] in
                self?.drainLease()
            }
            source.setCancelHandler {
                mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_SEND, -1)
                mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_RECEIVE, -1)
            }
            source.resume()
            overlayLock.lock()
            _leaseSource = source
            overlayLock.unlock()
        } else {
            UULOG(.warn, "[UU-LIFE]", "lease register failed kr=%d", kr)
            if local != kUUNullPort {
                mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_SEND, -1)
                mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_RECEIVE, -1)
            }
        }

        startTimers()
        // 调试：从设备磁盘直接 dump 王者 IL2CPP 文件（vnode 重定向，不依赖沙盒逃逸）。
        GameLink.shared.dumpGameFilesIfRequested()

        // 心跳定时器会被 30ms 的 poll 挤在同一串行队列上饿死（实测 tick 不来），
        // 所以安装完成先同步推一次绘制配置，后续由 pollTick 计数兜底。
        syncDraw(force: true)

        overlayLock.lock()
        _state = .running
        overlayLock.unlock()
        UULOG(.info, "[UU-WIN]", "install done ball=(47.0,127.0)")
        return nil
    }

    // MARK: 定时器（心跳 1s / 轮询 30ms）

    private func startTimers() {
        stopTimers()

        let heartbeat = DispatchSource.makeTimerSource(queue: rcQueue)
        heartbeat.schedule(deadline: .now() + 1.0, repeating: 1.0)
        heartbeat.setEventHandler { [weak self] in
            self?.heartbeatTick()
        }
        heartbeat.resume()

        let poll = DispatchSource.makeTimerSource(queue: rcQueue)
        poll.schedule(deadline: .now(), repeating: 0.03)
        poll.setEventHandler { [weak self] in
            self?.pollTick()
        }
        poll.resume()

        overlayLock.lock()
        _heartbeatTimer = heartbeat
        _pollTimer = poll
        _heartbeatTick = 0
        overlayLock.unlock()
        UULOG(.info, "[UU-LIFE]", "timers started heartbeat=1.0s poll=30ms")
    }

    private func stopTimers() {
        overlayLock.lock()
        let heartbeat = _heartbeatTimer
        let poll = _pollTimer
        _heartbeatTimer = nil
        _pollTimer = nil
        overlayLock.unlock()
        heartbeat?.cancel()
        poll?.cancel()
    }

    private func heartbeatTick() {
        _heartbeatTick += 1
        sendLease(id: 0)

        // 宿主存活检查：RemoteCall 绑定的是 SpringBoard 的 pid，SpringBoard 一旦
        // respring（早期是 insertSubview 走 trojan 线程把它打崩），后面所有远程
        // 调用都会返回 0，球/面板/绘制全部静默消失，只剩 App 在后台空转。
        // 1s 一次内核遍历比对 pid，失联就重新 locate + 重装野生窗。
        if !SBHost.shared.hostStillAlive() {
            recoverAfterRespring()
            return
        }

        // SpringBoard 重启后内存态会丢：每 5 拍兜底重发一次（pollTick 另有一路）。
        syncDraw(force: _heartbeatTick % 5 == 0)

        // 看门狗不再走 SpringBoard 主 runloop（那条路要 NSInvocation + 主线程派发，
        // 在锁屏/转场时会拖死整条通道）。存活信号改由 lease 端口下发，
        // 窗口自愈由下一次 install 的 cleanupStaleWindows 兜底。
    }

    /// SpringBoard respring 后的自愈：旧 RemoteCall 的目标进程已经没了，
    /// 不能调 destroyRemoteCall（会等满超时），直接丢弃对象；重新定位宿主后
    /// 走一次完整 install。最多重试 5 次，避免和崩溃循环对打。
    private func recoverAfterRespring() {
        overlayLock.lock()
        let attempts = _respringRecoveries
        let stale = _overlay
        _overlay = nil
        _state = .hostDead
        overlayLock.unlock()
        _ = stale

        guard attempts < 5 else { return }

        overlayLock.lock()
        _respringRecoveries = attempts + 1
        overlayLock.unlock()

        UULOG(.warn, "[UU-WIN]", "SpringBoard respring detected pid=%d attempt=%d, rebind",
              SBHost.shared.pid, attempts + 1)
        stopTimers()
        guard SBHost.shared.locateHost(named: "SpringBoard") == nil else {
            UULOG(.error, "[UU-WIN]", "respring rebind: locate failed")
            startTimers()
            return
        }
        if let err = installOnRC() {
            UULOG(.error, "[UU-WIN]", "respring rebind failed code=%d detail=%@",
                  err.code, err.localizedDescription)
            startTimers()
        }
    }

    /// 退出目标 App：沙盒里 kill(2) 是 EPERM，交给 SpringBoard 侧执行。
    /// 从 rcQueue 内部（菜单回调）调用时不能 sync 回自己，走 inline 分支。
    func killProcess(named name: String) -> Bool {
        if onRCQueue {
            return killProcessOnRC(named: name)
        }
        return rcQueue.sync { self.killProcessOnRC(named: name) }
    }

    /// 退出 App 前的收尾：停掉全部定时器，确保没有远程调用还在飞。
    /// 故意不调 destroyRemoteCall —— 那一步会去恢复 SpringBoard 的 exception port，
    /// 在 App 即将被 SIGKILL 的时刻做只会把宿主拖进半死状态。
    func shutdownBeforeExit() {
        if onRCQueue {
            stopTimers()
        } else {
            rcQueue.sync { self.stopTimers() }
        }
        UULOG(.info, "[UU-APP]", "overlay timers stopped before exit")
    }

    private func killProcessOnRC(named name: String) -> Bool {
        guard KernelManager.shared.ready, !name.isEmpty else { return false }
        let bridge = KernelManager.shared.laraBridge
        let proc = bridge.findProcessNamed(name)
        guard proc != 0 else {
            UULOG(.warn, "[UU-KILL]", "proc not found name=%@", name)
            return false
        }
        let pid = Int32(bridge.pid(forProcess: proc))
        guard pid > 0 else { return false }
        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        guard let overlay else {
            UULOG(.warn, "[UU-KILL]", "no overlay channel for pid=%d", pid)
            return false
        }
        let ok = overlay.remoteKillPid(pid)
        UULOG(.info, "[UU-KILL]", "kill name=%@ pid=%d ok=%d", name, pid, ok ? 1 : 0)
        return ok
    }

    private func pollTick() {
        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        _pollTick += 1
        _gameGateTick += 1
        _tickLogTick += 1

        // RemoteCall 往返是这条队列上最贵的操作：pollPan 每 tick 要读一次
        // UIPanGestureRecognizer.state。30ms 一次会在游戏转场/SpringBoard 忙时
        // 把 rcQueue 堵死（19:01 真机：18:59:40 之后 115s 没有任何 tick 日志，
        // 绘制闸门一次都没跑到）。降到 10Hz，触摸判定仍然够用。
        // 端口压力阀：接近 131072 上限时停掉所有 RemoteCall 往返，保住进程。
        // 泄漏根因已定位到 pac.m 的 thread_create（每次 remotepac 漏一个
        // thread port），这里只是兜底，不替代修复。
        if _pollTick % 30 == 0 {
            _portPressure = portCount() > 110000
            if _portPressure {
                UULOG(.error, "[UU-PORT]", "pressure ports=%d suspend remote calls", portCount())
            }
        }
        if _pollTick % 3 == 0, !_portPressure { overlay?.poll() }

        // 绘制配置/贴图同步：poll 每 30ms 一次，每 6 次（≈180ms）推一帧。
        // 连续推流而不是「等开关变化」——开关不变时贴图里的实体位置仍在变，
        // 只在 bits 变化时推会让整层看起来是死的（用户 19:0x 反馈）。
        // 前台判定：每 30 tick（≈0.9s）一次，且走独立队列 + 超时，绝不在
        // rcQueue 上直接调 SBS（那是同步 XPC，SpringBoard 忙时会挂住整条链）。
        // 回桌面/回 UU App 立即隐藏（用户 18:4x：绘制不能一直挂在 App 上）。
        // 闸门依赖 GameLink 的 task port（CPU 采样），所以即使没进游戏也要
        // 维持 attach；refresh 内部 2s 节流，重复调用无额外开销。
        if _gameGateTick % 30 == 0 { GameLink.shared.refreshAsync() }
        if _gameGateTick % 30 == 0 { syncGameGate() }
        // 调试探针：不依赖前台闸门，直接把 attach / 模块 / metadata 结果落日志。
        // 只在 UU_GAME_PROBE=1 时启用，正常路径零开销。
        if _gameGateTick % 30 == 0,
           ProcessInfo.processInfo.environment["UU_GAME_PROBE"] == "1" {
            GameLink.shared.refreshAsync()
            GameLink.shared.probe()
        }
        if _pollTick % 12 == 0 {
            if !_portPressure { syncDraw(force: false) }
        }
        // 存活心跳：App 退后台后如果被系统挂起，这条日志会断，用来区分
        // 「绘制没数据」和「进程根本没在跑」。
        if _tickLogTick % 300 == 0 { logTick() }
        // SpringBoard 的 idle timer 会被策略层周期性重置，9s 重压一次，
        // 覆盖「App 在后台、整机 30s 自动锁屏」。
        if _tickLogTick % 600 == 0 { reassertIdleTimer() }
    }

    private func logTick() {
        let bits = UUControlPanel.shared.drawBits()
        UULOG(.info, "[UU-TICK]", "alive inGame=%d bits=0x%08x frames=%d ports=%d uni=0x%llx md=0x%llx",
              _lastInGame ? 1 : 0, bits, _drawFrames, portCount(),
              GameLink.shared.unityBase, GameLink.shared.metadataVA)
        UULOG(.info, "[UU-PORT]", "now=%d pressure=%d", portCount(), _portPressure ? 1 : 0)
    }

    /// Mach 端口名数量：RemoteCall 每次往返都会碰端口，泄漏时这条曲线会单调上升。
    /// 19:01 真机 EXC_RESOURCE PORT_SPACE（limit 131072）就是靠它提前发现。
    private func portCount() -> Int {
        var names: mach_port_name_array_t? = nil
        var namesCount: mach_msg_type_number_t = 0
        var types: mach_port_type_array_t? = nil
        var typesCount: mach_msg_type_number_t = 0
        let kr = mach_port_names(mach_task_self_, &names, &namesCount, &types, &typesCount)
        guard kr == KERN_SUCCESS else { return -1 }
        if let names, namesCount > 0 {
            let bytes = vm_size_t(namesCount) * vm_size_t(MemoryLayout<mach_port_name_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: names)), bytes)
        }
        if let types, typesCount > 0 {
            let bytes = vm_size_t(typesCount) * vm_size_t(MemoryLayout<mach_port_type_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: types)), bytes)
        }
        return Int(namesCount)
    }

    private func reassertIdleTimer() {
        overlayLock.lock()
        let ov = _overlay
        overlayLock.unlock()
        _ = ov?.setSpringBoardIdleTimerDisabled(true)
    }

    /// 前台 App 闸门：只有目标游戏在最前时才让绘制层可见。
    private func syncGameGate() {
        if _gateInFlight { return }
        _gateInFlight = true
        let bundle = UUChainDriver.shared.activeGameBundleID
        let proc = UUChainDriver.shared.activeGameProcName
        gateQueue.async { [weak self] in
            guard let self else { return }
            // 同步 XPC 放到独立队列，0.8s 超时；超时当 nil，绝不拖住 rcQueue。
            let raw = GameForeground.frontmostBundle(timeout: 0.8)
            var inGame = GameForeground.isTargetFrontmost(raw: raw, bundle: bundle, proc: proc)
            var source = inGame ? "fbs" : "nil"
            if !inGame {
                // iOS 18 沙盒里 FBSDisplayLayout 的 elements 恒为 0（11:49 实测
                // n=0 到底），只能换判据：目标进程 CPU 还在涨就说明它没被挂起，
                // 前台游戏一定在涨，后台/桌面上的游戏 1~5s 内就停。
                let cpu = GameLink.shared.cpuMicros()
                let advancing = cpu > 0 && self._cpuLast > 0 && cpu > self._cpuLast
                self._cpuLast = cpu
                self._cpuAdvance = advancing ? self._cpuAdvance + 1 : 0
                if self._cpuAdvance >= 2 { inGame = true; source = "cpu" }
            } else {
                self._cpuAdvance = 0
            }
            self.rcQueue.async {
                self._gateInFlight = false
                self.applyGameGate(inGame, raw: raw, bundle: bundle, proc: proc, source: source)
            }
        }
    }

    /// 只在 rcQueue 上调用。
    private func applyGameGate(_ inGame: Bool, raw: String?, bundle: String?,
                               proc: String?, source: String = "-") {
        _gateLogTick += 1
        // 每 4 次（≈3.6s）落一条原始值：闸门不翻转时能直接看到是 nil、
        // 还是 bundle 不匹配，而不是靠猜。
        if _gateLogTick % 4 == 1 {
            UULOG(.info, "[UU-GATE]", "raw=%@ target=%@ proc=%@ inGame=%d src=%@ cpu=%llu adv=%d",
                  raw ?? "nil", bundle ?? "-", proc ?? "-", inGame ? 1 : 0, source,
                  _cpuLast, _cpuAdvance)
        }
        if inGame == _lastInGame { return }
        _lastInGame = inGame
        UULOG(.info, "[UU-DRAW]", "game foreground=%d bundle=%@ proc=%@",
              inGame ? 1 : 0, bundle ?? "-", proc ?? "-")
        if inGame {
            // 回游戏：强制重推一帧，避免用上一局的旧贴图。
            syncDraw(force: true)
        } else {
            overlayLock.lock()
            let ov = _overlay
            overlayLock.unlock()
            ov?.setDrawVisible(false)
            _drawPushedBits = .max
        }
    }

    /// 由 App 启动链注册一次：AXOverlay 的菜单 action 回传到这里。
    func installPanelActionHandler() {
        rcQueue.async { [weak self] in
            guard let self else { return }
            self.overlayLock.lock()
            let overlay = self._overlay
            self.overlayLock.unlock()
            overlay?.panelActionHandler = { [weak self] action in
                guard let self else { return }
                if self.onRCQueue {
                    UUChainDriver.shared.handlePanelAction(action)
                } else {
                    self.rcQueue.async {
                        UUChainDriver.shared.handlePanelAction(action)
                    }
                }
            }
            // AX 1.6.0 同款整块面板：SpringBoard 只回传点击坐标，命中/重绘都在 App 侧。
            overlay?.panelPointHandler = { [weak self] point in
                guard let self else { return }
                let run = { [weak self] in
                    guard let self else { return }
                    self.overlayLock.lock()
                    let ov = self._overlay
                    self.overlayLock.unlock()
                    guard let ov else { return }
                    UULOG(.info, "[UU-PANEL]", "tap at %.1f,%.1f", point.x, point.y)
                    let hit = UUControlPanel.shared.handleTap(point)
                    switch hit {
                    case .none:
                        break
                    case .exit:
                        UULOG(.info, "[UU-PANEL]", "exit hud tapped")
                        self.collapsePanelInline()
                    case .quitGame:
                        UULOG(.info, "[UU-PANEL]", "quit game tapped")
                        self.collapsePanelInline()
                        UUChainDriver.shared.handlePanelAction(4)
                    case .quitSelf:
                        UULOG(.info, "[UU-PANEL]", "quit self tapped")
                        UUChainDriver.shared.handlePanelAction(3)
                    default:
                        self.pushPanelTexture(ov)
                    }
                }
                if self.onRCQueue { run() } else { self.rcQueue.async(execute: run) }
            }
        }
    }

    private func sendLease(id: UInt32) {
        overlayLock.lock()
        let port = _leasePort
        overlayLock.unlock()
        guard port != kUUNullPort else { return }

        var msg = mach_msg_empty_send_t()
        msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0)
        msg.header.msgh_remote_port = port
        msg.header.msgh_id = mach_msg_id_t(id)
        let kr = mach_msg(&msg.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                          UInt32(MemoryLayout<mach_msg_empty_send_t>.size),
                          0, kUUNullPort, 10, kUUNullPort)
        if kr != KERN_SUCCESS && kr != MACH_SEND_TIMED_OUT {
            UULOG(.warn, "[UU-LIFE]", "lease send id=%u failed kr=%d", id, kr)
        }
    }

    /// 带 body 的租约消息（msgh_id=6 绘制配置走这条）。
    private func sendLeaseBody(id: UInt32, body: [UInt8]) {
        overlayLock.lock()
        let port = _leasePort
        overlayLock.unlock()
        guard port != kUUNullPort, !body.isEmpty else { return }

        let headerSize = MemoryLayout<mach_msg_header_t>.size
        let total = headerSize + body.count
        var buf = [UInt8](repeating: 0, count: total)
        buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let h = base.assumingMemoryBound(to: mach_msg_header_t.self)
            h.pointee.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0)
            h.pointee.msgh_remote_port = port
            h.pointee.msgh_local_port = kUUNullPort
            h.pointee.msgh_id = mach_msg_id_t(id)
            h.pointee.msgh_size = mach_msg_size_t(total)
            body.withUnsafeBytes { src in
                if let sp = src.baseAddress {
                    memcpy(base.advanced(by: headerSize), sp, body.count)
                }
            }
        }
        let kr: kern_return_t = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return KERN_FAILURE }
            let p = base.assumingMemoryBound(to: mach_msg_header_t.self)
            return mach_msg(p, MACH_SEND_MSG | MACH_SEND_TIMEOUT, UInt32(total),
                            0, kUUNullPort, 10, kUUNullPort)
        }
        if kr != KERN_SUCCESS && kr != MACH_SEND_TIMED_OUT {
            UULOG(.warn, "[UU-DRAW]", "lease cfg send failed kr=%d", kr)
        }
    }

    /// 绘制配置下发（msgh_id=6，body 由 UUControlPanel 组装成 60 字节 uu_draw_cfg）。
    func pushDrawConfig(_ body: [UInt8], bits: UInt32) {
        sendLeaseBody(id: 6, body: body)
        _lastDrawBits = bits
    }

    /// 自治模式 teardown：只发 lease id=2 让 SpringBoard 摘窗，
    /// 绝不调用 destroyRemoteCall / OverlayController.terminate（那会锁屏）。
    /// 注意：SpringBoard 与 App 在不同 bootstrap 命名空间，lease 端口可能是本进程自己
    /// 注册的接收端；此时发 id=2 只是清理 App 侧状态，SB 侧自治球靠自身租约管理。
    func requestAutonomousTeardown() {
        sendLease(id: 2)
        overlayLock.lock()
        _leaseSource?.cancel()
        _leaseSource = nil
        _leasePort = kUUNullPort
        _state = .idle
        overlayLock.unlock()
        UULOG(.info, "[UU-SB]", "autonomous teardown requested (lease id=2)")
    }

    /// 排空 lease 端口；若未来 SpringBoard 侧回传坐标（id=1），这里就是入口。
    private func drainLease() {
        overlayLock.lock()
        let port = _leasePort
        overlayLock.unlock()
        guard port != kUUNullPort else { return }

        while true {
            var msg = mach_msg_empty_rcv_t()
            let kr = mach_msg(&msg.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                              0, UInt32(MemoryLayout<mach_msg_empty_rcv_t>.size),
                              port, 0, kUUNullPort)
            if kr != KERN_SUCCESS { break }
            if msg.header.msgh_id != 0 {
                UULOG(.debug, "[UU-LIFE]", "lease recv id=%d", msg.header.msgh_id)
            }
        }
    }

    // MARK: 面板（球点击 ↔ dim 点击）

    /// 供 AXHIDTouch 的 tapHandler 调用（HID 回调线程）。
    func togglePanel() {
        rcQueue.async { [weak self] in
            self?.togglePanelInline()
        }
    }

    /// 真机自动化入口：UU_AUTOPANEL 脚本直接派发面板动作，绕开手指点击。
    /// action 0 = 点球（展开/收起）；1..5 = 面板菜单项（与 poll 回传同一条 rcQueue）。
    func firePanelAction(_ action: Int32) {
        rcQueue.async { [weak self] in
            guard let self else { return }
            if action == 0 {
                self.togglePanelInline()
            } else {
                UUChainDriver.shared.handlePanelAction(action)
            }
        }
    }

    /// 渲染当前页并推到 SpringBoard（必须跑在 rcQueue）。
    private func pushPanelTexture(_ overlay: AXOverlay) {
        guard let png = UUControlPanel.shared.renderPNG() else {
            UULOG(.warn, "[UU-PANEL]", "render png failed")
            return
        }
        let ok = overlay.updatePanelTexture(png)
        UULOG(.info, "[UU-PANEL]", "texture push bytes=%d ok=%d", png.count, ok ? 1 : 0)
    }

    /// 绘制层贴图推送（必须跑在 rcQueue）：位图由 AXHUDCanvasImageRenderer 生成，
    /// 走 AXOverlay 的 updateDrawTexture:，和面板贴图同一条 RemoteCall 通路。
    private func syncDraw(force: Bool) {
        guard _lastInGame else {
            overlayLock.lock()
            let ov = _overlay
            overlayLock.unlock()
            ov?.setDrawVisible(false)
            return
        }
        // 每帧都探一次游戏进程（内部 2s 节流）：模块基址 / metadata 只解析一次，
        // 之后 snapshot() 直接按偏移表读实体。
        GameLink.shared.refreshAsync()
        let entities = GameLink.shared.snapshot()
        // 没有真实实体时只维持 0.5Hz 的 HUD 骨架刷新：RemoteCall 每次往返都会
        // 消耗端口，4Hz 空转会在 1 小时内撞 131072 端口上限（19:01 真机已复现）。
        let now = Date().timeIntervalSince1970
        if entities.isEmpty && !force && now - _lastDrawPushAt < 2.0 { return }
        let bits = UUControlPanel.shared.drawBits()
        if force || bits != _lastDrawBits {
            _lastDrawBits = bits
            UUControlPanel.shared.sendDrawConfig()
        }
        // 连续刷新：bits 不变也要重推，贴图里的实体每帧都在动。
        if bits != 0 {
            _lastDrawPushAt = now
            pushDrawTexture(entities: entities)
        }
    }

    private func pushDrawTexture(entities: [AXHUDEntity]) {
        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        guard let overlay else { return }
        // 不在目标游戏前台时不推贴图（避免把绘制挂到桌面/其它 App 上）。
        guard _lastInGame else {
            overlay.setDrawVisible(false)
            return
        }

        let panel = UUControlPanel.shared
        let bits = panel.drawBits() & ~(UInt32(1) << 31)
        // 尺寸必须取 SpringBoard 侧：App 在后台读 UIScreen.main 永远是竖屏
        // 393x852，横屏游戏在前台时只有宿主能看到 852x393（12:28 实测：
        // 用 App 侧尺寸绘制，小地图落到屏幕左下角）。
        let hostSize = overlay.remoteScreenSize()
        let size = (hostSize.width > 1 && hostSize.height > 1)
            ? hostSize : UIScreen.main.bounds.size
        guard bits != 0, size.width > 1 else {
            overlay.setDrawVisible(false)
            return
        }

        let renderer = AXHUDCanvasImageRenderer(size: size)
        AXHUDDrawScene.paint(into: renderer,
                             bits: bits,
                             accent: panel.accentForDraw,
                             size: size,
                             mapSize: panel.values["地图大小"] ?? 124,
                             mapX: panel.values["地图位置"] ?? 42,
                             mapY: panel.values["地图位置"] ?? 42,
                             skillSize: panel.values["技能大小"] ?? 22,
                             skillX: panel.values["技能位置 X"] ?? 246,
                             skillY: panel.values["技能位置 Y"] ?? 36,
                             kill: panel.killPoint,
                             entities: entities)
        // 1x 编码：2x 整屏 PNG 要 59KB、编码 + RemoteCall 往返约 4s，
        // 而 App 在 success 后 ~1.5s 就进后台，来不及推完（10:34 实测）。
        // 1x 后 PNG 约 15KB，整条链路压到 1s 内，前台窗口内能落图。
        guard let png = renderer.png(scale: 1.0) else {
            overlay.setDrawVisible(false)
            return
        }
        let ok = overlay.updateDrawTexture(png, size: size)
        overlay.setDrawVisible(true)
        _drawFrames += 1
        UULOG(.info, "[UU-DRAW]", "texture push bits=0x%08x bytes=%d ok=%d",
              bits, png.count, ok ? 1 : 0)
    }

    /// 必须跑在 rcQueue。手势轮询与 HID 两条来源可能同时命中，250ms 去重。
    private func togglePanelInline() {
        let now = Date().timeIntervalSince1970
        if now - _lastToggleAt < 0.25 {
            UULOG(.debug, "[UU-WIN]", "toggle dedupe")
            return
        }
        _lastToggleAt = now

        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        guard let overlay = overlay else { return }

        let next = !overlay.panelExpanded
        if overlay.applyPanelExpanded(next) {
            overlayLock.lock()
            _panelExpanded = next
            overlayLock.unlock()
            UULOG(.info, "[UU-WIN]", "panel expanded=%d", next ? 1 : 0)
            if next {
                pushPanelTexture(overlay)
                schedulePanelDemoIfNeeded()
            }
        } else {
            UULOG(.warn, "[UU-WIN]", "panel toggle failed expanded=%d", next ? 1 : 0)
        }
    }

    /// 真机自动化：UU_PANEL_DEMO=1 时按固定坐标依次点五个页面与控件，
    /// 每次点击后重推贴图。用于无手指环境下验证命中测试 + 重绘链路。
    /// 跑在 rcQueue；坐标是面板 557x360 本地坐标。
    private func schedulePanelDemoIfNeeded() {
        guard !_panelDemoScheduled else { return }
        let raw = ProcessInfo.processInfo.environment["UU_PANEL_DEMO"] ?? ""
        guard raw != "", raw != "0" else { return }
        _panelDemoScheduled = true

        let taps: [(CGPoint, String)] = [
            (CGPoint(x: 60, y: 128), "nav.advanced"),
            (CGPoint(x: 222, y: 192), "adv.pickPoint"),
            (CGPoint(x: 300, y: 300), "adv.pickAt300x300"),
            (CGPoint(x: 443, y: 28), "adv.tabVision"),
            (CGPoint(x: 60, y: 171), "nav.settings"),
            (CGPoint(x: 300, y: 48), "slider.skillSize"),
            (CGPoint(x: 60, y: 257), "nav.theme"),
            (CGPoint(x: 200, y: 36), "theme.followOff"),
            (CGPoint(x: 200, y: 36), "theme.followOn"),
            (CGPoint(x: 60, y: 85), "nav.draw"),
        ]
        for (i, item) in taps.enumerated() {
            rcQueue.asyncAfter(deadline: .now() + 3.0 * Double(i + 1)) { [weak self] in
                guard let self else { return }
                let hit = UUControlPanel.shared.handleTap(item.0)
                UULOG(.info, "[UU-PANEL]", "demo %@ hit=%@", item.1, String(describing: hit))
                self.overlayLock.lock()
                let ov = self._overlay
                self.overlayLock.unlock()
                if let ov { self.pushPanelTexture(ov) }
            }
        }
    }

    private func collapsePanelInline() {
        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        guard let overlay = overlay, overlay.panelExpanded else { return }
        if overlay.applyPanelExpanded(false) {
            overlayLock.lock()
            _panelExpanded = false
            overlayLock.unlock()
            UULOG(.info, "[UU-WIN]", "panel collapsed by dim tap")
        }
    }

    // MARK: 移动

    /// HID 回调线程调用；实际远程调用切到 rcQueue。
    func move(to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        rcQueue.async { [weak self] in
            guard let self = self else { return }
            self.overlayLock.lock()
            let overlay = self._overlay
            let expanded = self._panelExpanded
            self.overlayLock.unlock()
            guard let overlay = overlay, !expanded else { return }

            if overlay.moveBubble(to: point) {
                let actual = overlay.bubbleCenter
                self.overlayLock.lock()
                self._center = actual
                self.overlayLock.unlock()
            }
        }
    }

    // MARK: teardown（严格顺序，3.0s 预算）

    /// 必须离开主线程：主线程 waitexc 会触发看门狗 SIGKILL。
    func terminate() {
        if onRCQueue {
            terminateOnRC()
        } else {
            rcQueue.async { [weak self] in
                self?.terminateOnRC()
            }
        }
    }

    private func terminateOnRC() {
        overlayLock.lock()
        guard _state == .running || _state == .installing else {
            overlayLock.unlock()
            return
        }
        _state = .terminating
        _hostPIDBeforeTeardown = SBHost.shared.pid
        let overlay = _overlay
        overlayLock.unlock()

        UULOG(.info, "[UU-WIN]", "teardown begin")
        stopTimers()

        // S6.3 控制面收尾（mach_msg id=2）
        sendLease(id: 2)

        // S6.4 收起面板 → compact 几何，球回到 _center。
        if overlay?.applyPanelExpanded(false) == true {
            overlayLock.lock()
            _panelExpanded = false
            overlayLock.unlock()
        }

        // S6.5 远端 runloop 500ms（rcQueue 上等待，不占主线程）
        Thread.sleep(forTimeInterval: 0.5)

        // S6.6 destroyRemoteCall 必须最后；否则假 LR 0x401 会在宿主视图里崩。
        let rc = overlay?.destroy() ?? 0
        UULOG(.info, "[UU-WIN]", "destroyRemoteCall rc=%d", rc)

        overlayLock.lock()
        let leaseSource = _leaseSource
        let leasePort = _leasePort
        _leaseSource = nil
        _leasePort = kUUNullPort
        _overlay = nil
        _drawPushedBits = .max
        let before = _hostPIDBeforeTeardown
        _state = .idle
        overlayLock.unlock()

        if leasePort != kUUNullPort {
            bootstrap_register(bootstrap_port, "com.yourteam.uuapp.lease", kUUNullPort)
        }
        if let source = leaseSource {
            source.cancel() // cancel handler 释放 SEND/RECEIVE
        } else if leasePort != kUUNullPort {
            mach_port_mod_refs(mach_task_self_, leasePort, MACH_PORT_RIGHT_SEND, -1)
            mach_port_mod_refs(mach_task_self_, leasePort, MACH_PORT_RIGHT_RECEIVE, -1)
        }

        if SBHost.shared.pid != before {
            UULOG(.warn, "[UU-WIN]", "host restarted during teardown")
        }
        UULOG(.info, "[UU-WIN]", "teardown done budget=3.0s")
    }

    // MARK: 失败回滚

    private func rollback(_ code: UUErrorCode, stage: String, detail: String? = nil) -> NSError {
        stopTimers()
        overlayLock.lock()
        let overlay = _overlay
        let leaseSource = _leaseSource
        let leasePort = _leasePort
        _overlay = nil
        _leaseSource = nil
        _leasePort = kUUNullPort
        _drawPushedBits = .max
        _panelExpanded = false
        _state = .idle
        overlayLock.unlock()

        if leasePort != kUUNullPort {
            bootstrap_register(bootstrap_port, "com.yourteam.uuapp.lease", kUUNullPort)
        }
        if let source = leaseSource {
            source.cancel()
        } else if leasePort != kUUNullPort {
            mach_port_mod_refs(mach_task_self_, leasePort, MACH_PORT_RIGHT_SEND, -1)
            mach_port_mod_refs(mach_task_self_, leasePort, MACH_PORT_RIGHT_RECEIVE, -1)
        }

        _ = overlay?.destroy()
        UULOG(.error, "[UU-WIN]", "rollback stage=%@ code=%d", stage, code.rawValue)
        return UUError(code, stage: stage, detail: detail)
    }
}

// MARK: - AX Pro Max 1.6.0 同款控制面板（App 侧渲染 → 贴图推进 SpringBoard）

/// 面板在 App 进程里用 CoreGraphics 画成 2x PNG，再由 AXOverlay 推到
/// SpringBoard 的 host 上显示；点击坐标从 SpringBoard 回传，命中测试在这里做。
/// 这样文字是原生排版（不是 CATextLayer 远程建字符串），不会卡 SpringBoard 主线程。
final class UUControlPanel {
    static let shared = UUControlPanel()
    static let size = CGSize(width: 557, height: 360)

    enum Page: Int, CaseIterable { case draw = 0, advanced, settings, about, theme }

    enum Hit {
        case nav(Page)
        case toggle(String)
        case tab(Int)
        case slider(String, CGFloat)
        case theme(Int)
        case pickPoint
        case capture
        case exit
        case quitGame
        case quitSelf
        case none
    }

    private(set) var page: Page = .draw
    private(set) var advTab = 0
    private(set) var themeIndex = -1
    private(set) var captureOff = true
    private(set) var pickMode = false
    private(set) var killPoint: CGPoint?
    /// 默认跟随 UU 加速器 App 的浅色背景；关掉回 AX 深色。
    private(set) var followsApp = true

    private(set) var toggles: [String: Bool] = [
        "跟随 UU 加速器": true,
        "小地图绘制": true, "小地图血量": true, "小地图回城": true,
        "小地图野怪": true, "小地图兵线": true,
        "召唤师技能": true, "大地图射线": true, "大地图方框": false, "大地图头像": true,
        "斩杀敌人": false,
        "自身视野暴露点(兵线)": false, "自身视野暴露点(敌人)": false, "小地图敌人视野": false,
    ]

    private(set) var values: [String: CGFloat] = [
        "技能大小": 22, "技能位置 X": 246, "技能位置 Y": 36,
        "地图大小": 124, "地图位置": 42,
    ]

    // MARK: 绘制配置下发（→ HUDSpringBoard msgh_id=6）

    /// 13 个绘制开关 → 位图。位序必须与 HUDSpringBoard.m 的 UUDrawBit* 逐位一致。
    func drawBits() -> UInt32 {
        let order: [(String, UInt32)] = [
            ("小地图绘制", 1 << 0), ("小地图血量", 1 << 1), ("小地图回城", 1 << 2),
            ("小地图野怪", 1 << 3), ("小地图兵线", 1 << 4), ("召唤师技能", 1 << 5),
            ("大地图射线", 1 << 6), ("大地图方框", 1 << 7), ("大地图头像", 1 << 8),
            ("斩杀敌人", 1 << 9),
            ("自身视野暴露点(兵线)", 1 << 10), ("自身视野暴露点(敌人)", 1 << 11),
            ("小地图敌人视野", 1 << 12),
        ]
        var bits: UInt32 = 0
        for (name, bit) in order where toggles[name] == true { bits |= bit }
        if bits != 0 { bits |= (1 << 31) }   // 有任一功能即开总开关
        return bits
    }

    /// 组装 60 字节 uu_draw_cfg 并交给 OverlayController 发 mach 消息。
    func sendDrawConfig() {
        var r: CGFloat = 0.07, g: CGFloat = 0.85, b: CGFloat = 1.0, a: CGFloat = 1
        accent.getRed(&r, green: &g, blue: &b, alpha: &a)

        var body = [UInt8](repeating: 0, count: 60)
        func put32(_ v: UInt32, _ o: Int) {
            body[o] = UInt8(v & 0xFF); body[o+1] = UInt8((v >> 8) & 0xFF)
            body[o+2] = UInt8((v >> 16) & 0xFF); body[o+3] = UInt8((v >> 24) & 0xFF)
        }
        func putF(_ v: Float, _ o: Int) { put32(v.bitPattern, o) }

        let bits = drawBits()
        put32(0x5544_5243, 0)                 // 'UDRC'
        put32(bits, 4)
        put32(UInt32(max(0, themeIndex)), 8)
        put32(0, 12)
        putF(Float(r), 16); putF(Float(g), 20); putF(Float(b), 24)
        putF(Float(values["地图大小"] ?? 124), 28)
        putF(Float(values["地图位置"] ?? 42), 32)
        putF(Float(values["地图位置"] ?? 42), 36)
        putF(Float(values["技能大小"] ?? 22), 40)
        putF(Float(values["技能位置 X"] ?? 246), 44)
        putF(Float(values["技能位置 Y"] ?? 36), 48)
        putF(Float(killPoint?.x ?? 0), 52)
        putF(Float(killPoint?.y ?? 0), 56)

        OverlayController.shared.pushDrawConfig(body, bits: bits)
        UULOG(.info, "[UU-DRAW]", "push cfg bits=0x%08x theme=%d", bits, themeIndex)
    }

    private let navNames = ["绘制功能", "进阶功能", "设置功能", "版本说明", "主题设置"]
    private let section1 = ["小地图绘制", "小地图血量", "小地图回城", "小地图野怪", "小地图兵线"]
    private let section2 = ["召唤师技能", "大地图射线", "大地图方框", "大地图头像"]
    private let sliderNames = ["技能大小", "技能位置 X", "技能位置 Y", "地图大小", "地图位置"]
    private let themeNames = ["蓝", "紫", "青", "绿", "橙", "红", "粉"]

    // 版面常量（按 AX 1.6.0 截图同比例换算到 557x360）
    private let W: CGFloat = 557
    private let H: CGFloat = 360
    private let sideW: CGFloat = 120
    private let cx: CGFloat = 132
    private let cw: CGFloat = 413
    private let barY: CGFloat = 334

    private let themeColors: [UIColor] = [
        UIColor(red: 0.235, green: 0.470, blue: 1.0, alpha: 1),
        UIColor(red: 0.549, green: 0.353, blue: 1.0, alpha: 1),
        UIColor(red: 0.071, green: 0.663, blue: 0.722, alpha: 1),
        UIColor(red: 0.275, green: 0.784, blue: 0.510, alpha: 1),
        UIColor(red: 0.941, green: 0.588, blue: 0.235, alpha: 1),
        UIColor(red: 0.922, green: 0.314, blue: 0.353, alpha: 1),
        UIColor(red: 0.941, green: 0.470, blue: 0.745, alpha: 1),
    ]

    // MARK: 调色板

    private struct Palette {
        let bgTop: UIColor
        let bgMid: UIColor
        let bgBottom: UIColor
        let glowTeal: UIColor
        let glowGreen: UIColor
        let side: UIColor
        let card: UIColor
        let cardBd: UIColor
        let border: UIColor
        let pill: UIColor
        let pillBd: UIColor
        let pillBdOff: UIColor
        let text: UIColor
        let sub: UIColor
        let faint: UIColor
        let acc: UIColor
        let navOn: UIColor
        let red: UIColor
        let redBd: UIColor
        let tab: UIColor
        let btn: UIColor
        let btnBd: UIColor
        let exitBg: UIColor
        let exitBd: UIColor
        let field: UIColor
        let fieldBd: UIColor
        let checkFill: UIColor
        let checkBd: UIColor
        let knob: UIColor
        let track: UIColor
    }

    /// 与 ContentView.AmbientBackground 同源：浅色纵向渐变 + 青/绿两团柔光。
    private static let uuPalette = Palette(
        bgTop: UIColor(red: 0.984, green: 0.992, blue: 0.996, alpha: 1),
        bgMid: UIColor(red: 0.949, green: 0.973, blue: 0.980, alpha: 1),
        bgBottom: UIColor(red: 0.918, green: 0.957, blue: 0.949, alpha: 1),
        glowTeal: UIColor(red: 0.737, green: 0.914, blue: 0.937, alpha: 1),
        glowGreen: UIColor(red: 0.851, green: 0.945, blue: 0.690, alpha: 1),
        side: UIColor(red: 1, green: 1, blue: 1, alpha: 0.80),
        card: UIColor(red: 1, green: 1, blue: 1, alpha: 0.90),
        cardBd: UIColor(red: 0.886, green: 0.929, blue: 0.941, alpha: 1),
        border: UIColor(red: 0.835, green: 0.898, blue: 0.914, alpha: 1),
        pill: UIColor(red: 1, green: 1, blue: 1, alpha: 0.95),
        pillBd: UIColor(red: 0.071, green: 0.663, blue: 0.722, alpha: 1),
        pillBdOff: UIColor(red: 0.851, green: 0.902, blue: 0.918, alpha: 1),
        text: UIColor(red: 0.086, green: 0.137, blue: 0.165, alpha: 1),
        sub: UIColor(red: 0.392, green: 0.467, blue: 0.498, alpha: 1),
        faint: UIColor(red: 0.545, green: 0.604, blue: 0.631, alpha: 1),
        acc: UIColor(red: 0.071, green: 0.663, blue: 0.722, alpha: 1),
        navOn: UIColor(red: 0.882, green: 0.957, blue: 0.965, alpha: 1),
        red: UIColor(red: 0.784, green: 0.259, blue: 0.353, alpha: 1),
        redBd: UIColor(red: 0.941, green: 0.788, blue: 0.812, alpha: 1),
        tab: UIColor(red: 0.937, green: 0.961, blue: 0.965, alpha: 1),
        btn: UIColor(red: 0.953, green: 0.973, blue: 0.976, alpha: 1),
        btnBd: UIColor(red: 0.847, green: 0.902, blue: 0.918, alpha: 1),
        exitBg: UIColor(red: 0.992, green: 0.933, blue: 0.945, alpha: 1),
        exitBd: UIColor(red: 0.949, green: 0.776, blue: 0.804, alpha: 1),
        field: UIColor(red: 0.969, green: 0.980, blue: 0.984, alpha: 1),
        fieldBd: UIColor(red: 0.863, green: 0.910, blue: 0.922, alpha: 1),
        checkFill: UIColor(red: 0.071, green: 0.663, blue: 0.722, alpha: 1),
        checkBd: UIColor(red: 0.686, green: 0.765, blue: 0.788, alpha: 1),
        knob: UIColor.white,
        track: UIColor(red: 0.863, green: 0.914, blue: 0.925, alpha: 1)
    )

    private static let axPalette = Palette(
        bgTop: UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1),
        bgMid: UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1),
        bgBottom: UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1),
        glowTeal: UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1),
        glowGreen: UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1),
        side: UIColor(red: 0.063, green: 0.063, blue: 0.094, alpha: 1),
        card: UIColor(red: 0.086, green: 0.086, blue: 0.122, alpha: 1),
        cardBd: UIColor(red: 0.165, green: 0.165, blue: 0.227, alpha: 1),
        border: UIColor(red: 0.227, green: 0.227, blue: 0.306, alpha: 1),
        pill: UIColor(red: 0.118, green: 0.102, blue: 0.173, alpha: 1),
        pillBd: UIColor(red: 0.376, green: 0.282, blue: 0.784, alpha: 1),
        pillBdOff: UIColor(red: 0.235, green: 0.220, blue: 0.314, alpha: 1),
        text: UIColor(red: 0.910, green: 0.910, blue: 0.949, alpha: 1),
        sub: UIColor(red: 0.588, green: 0.588, blue: 0.667, alpha: 1),
        faint: UIColor(red: 0.431, green: 0.431, blue: 0.510, alpha: 1),
        acc: UIColor(red: 0.486, green: 0.361, blue: 1.0, alpha: 1),
        navOn: UIColor(red: 0.227, green: 0.165, blue: 0.470, alpha: 1),
        red: UIColor(red: 1.0, green: 0.302, blue: 0.416, alpha: 1),
        redBd: UIColor(red: 0.431, green: 0.235, blue: 0.275, alpha: 1),
        tab: UIColor(red: 0.102, green: 0.102, blue: 0.141, alpha: 1),
        btn: UIColor(red: 0.133, green: 0.133, blue: 0.180, alpha: 1),
        btnBd: UIColor(red: 0.275, green: 0.275, blue: 0.361, alpha: 1),
        exitBg: UIColor(red: 0.157, green: 0.071, blue: 0.102, alpha: 1),
        exitBd: UIColor(red: 0.471, green: 0.157, blue: 0.235, alpha: 1),
        field: UIColor(red: 0.094, green: 0.094, blue: 0.133, alpha: 1),
        fieldBd: UIColor(red: 0.235, green: 0.235, blue: 0.306, alpha: 1),
        checkFill: UIColor(red: 0.275, green: 0.204, blue: 0.588, alpha: 1),
        checkBd: UIColor(red: 0.353, green: 0.353, blue: 0.431, alpha: 1),
        knob: UIColor(red: 0.941, green: 0.941, blue: 1, alpha: 1),
        track: UIColor(red: 0.173, green: 0.157, blue: 0.259, alpha: 1)
    )

    private var pal: Palette { followsApp ? Self.uuPalette : Self.axPalette }
    private var accent: UIColor {
        (themeIndex >= 0 && themeIndex < themeColors.count) ? themeColors[themeIndex] : pal.acc
    }

    /// 绘制层取色口（accent 是 private，OverlayController 需要读它做位图渲染）。
    var accentForDraw: UIColor { accent }

    // MARK: 命中测试

    /// 返回本次命中的控件；调用方按 .exit / .capture 做副作用，其余按需重绘。
    func handleTap(_ p: CGPoint) -> Hit {
        // 设置坐标：进入拾取态后，下一次点击落在面板任意位置即记录。
        if pickMode {
            pickMode = false
            killPoint = CGPoint(x: p.x.rounded(), y: p.y.rounded())
            UULOG(.info, "[UU-PANEL]", "kill point set %.0f,%.0f", p.x, p.y)
            sendDrawConfig()
            return .pickPoint
        }
        let h = hit(p)
        switch h {
        case .nav(let target):
            guard target != page else { return .none }
            page = target
        case .toggle(let key):
            guard let v = toggles[key] else { return .none }
            toggles[key] = !v
            if key == "跟随 UU 加速器" {
                followsApp = toggles[key] == true
                UULOG(.info, "[UU-PANEL]", "follow app = %d", followsApp ? 1 : 0)
            }
            UULOG(.info, "[UU-PANEL]", "toggle %@ = %d", key, toggles[key] == true ? 1 : 0)
            sendDrawConfig()
        case .tab(let i):
            guard advTab != i else { return .none }
            advTab = i
        case .theme(let i):
            themeIndex = i
            UULOG(.info, "[UU-PANEL]", "theme index=%d", i)
            sendDrawConfig()
        case .pickPoint:
            pickMode = true
            UULOG(.info, "[UU-PANEL]", "pick point armed")
        case .slider(let key, let ratio):
            guard let old = values[key] else { return .none }
            let nv = (ratio * valueSpan(key)).rounded()
            values[key] = nv
            UULOG(.info, "[UU-PANEL]", "slider %@ %.2f -> %.0f (old %.0f)", key, ratio, nv, old)
            sendDrawConfig()
        case .capture:
            captureOff.toggle()
            UULOG(.info, "[UU-PANEL]", "capture off=%d", captureOff ? 1 : 0)
        case .exit, .quitGame, .quitSelf, .none:
            return h
        }
        return h
    }

    private func hit(_ p: CGPoint) -> Hit {
        // 侧栏
        for i in 0..<navNames.count {
            let y = 69 + CGFloat(i) * 43
            if CGRect(x: 8, y: y, width: 104, height: 32).contains(p) {
                return .nav(Page(rawValue: i) ?? .draw)
            }
        }
        // 底栏
        if CGRect(x: 398, y: 337, width: 88, height: 20).contains(p) { return .capture }
        if CGRect(x: 494, y: 337, width: 51, height: 20).contains(p) { return .exit }

        switch page {
        case .draw:
            if let k = pillHit(p, names: section1, y0: 46) { return .toggle(k) }
            if let k = pillHit(p, names: section2, y0: 210) { return .toggle(k) }
        case .advanced:
            if CGRect(x: cx, y: 12, width: 204, height: 32).contains(p) { return .tab(0) }
            if CGRect(x: cx + 209, y: 12, width: 204, height: 32).contains(p) { return .tab(1) }
            if advTab == 0 {
                if CGRect(x: cx, y: 56, width: cw, height: 64).contains(p) { return .toggle("斩杀敌人") }
                if CGRect(x: 156, y: 180, width: 132, height: 24).contains(p) { return .pickPoint }
            } else {
                let names = ["自身视野暴露点(兵线)", "自身视野暴露点(敌人)"]
                for (i, n) in names.enumerated() {
                    let x = cx + CGFloat(i) * 213
                    if CGRect(x: x, y: 56, width: 200, height: 76).contains(p) { return .toggle(n) }
                }
                if CGRect(x: cx, y: 144, width: cw, height: 80).contains(p) { return .toggle("小地图敌人视野") }
            }
        case .settings:
            for (i, name) in sliderNames.enumerated() {
                let y = 12 + CGFloat(i) * 62
                if CGRect(x: 144, y: y + 32, width: 340, height: 18).contains(p) {
                    return .slider(name, max(0, min(1, (p.x - 144) / 340)))
                }
            }
        case .theme:
            if CGRect(x: 144, y: 24, width: 300, height: 26).contains(p) {
                return .toggle("跟随 UU 加速器")
            }
            for i in 0..<themeNames.count {
                let x = 144 + CGFloat(i % 4) * 96
                let y = 98 + CGFloat(i / 4) * 32
                if CGRect(x: x, y: y, width: 84, height: 26).contains(p) {
                    return .theme(i)
                }
            }
            let rows: [(String, CGFloat)] = [("色相", 160), ("饱和度", 192), ("亮度", 224)]
            for (name, y) in rows where CGRect(x: 144, y: y + 16, width: 352, height: 18).contains(p) {
                return .slider(name, max(0, min(1, (p.x - 144) / 352)))
            }
            if CGRect(x: 144, y: 262, width: 172, height: 26).contains(p) { return .theme(-1) }
        case .about:
            if CGRect(x: 144, y: 128, width: 140, height: 26).contains(p) { return .tab(3) }
            // 退出动作挂在版本页下方：AX 1.5.3 把「退出HUD」放在工具区，
            // 这里补两个更彻底的动作，避免用户只能杀 App 才能退出。
            if CGRect(x: 144, y: 176, width: 168, height: 30).contains(p) { return .quitGame }
            if CGRect(x: 324, y: 176, width: 168, height: 30).contains(p) { return .quitSelf }
        }
        return .none
    }

    private func pillHit(_ p: CGPoint, names: [String], y0: CGFloat) -> String? {
        for (i, name) in names.enumerated() {
            let col = i % 2, row = i / 2
            let r = CGRect(x: 144 + CGFloat(col) * 199, y: y0 + CGFloat(row) * 32,
                           width: 190, height: 26)
            if r.contains(p) { return name }
        }
        return nil
    }

    // MARK: 渲染

    func renderPNG() -> Data? {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 2
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: UUControlPanel.size, format: fmt)
        let image = renderer.image { ctx in
            draw(in: ctx.cgContext)
        }
        return image.pngData()
    }

    private func draw(in cg: CGContext) {
        let p = pal
        cg.setShouldAntialias(true)

        // 背景：跟随 App 时用 AmbientBackground 同款渐变 + 柔光
        if followsApp {
            ambientBackground(cg)
        } else {
            fill(cg, CGRect(x: 0, y: 0, width: W, height: H), radius: 14, color: p.bgTop)
        }
        stroke(cg, CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), radius: 14, color: p.border)

        // 侧栏（左圆角）
        let side = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: sideW, height: H),
                                byRoundingCorners: [.topLeft, .bottomLeft],
                                cornerRadii: CGSize(width: 14, height: 14))
        p.side.setFill()
        side.fill()
        if followsApp {
            cg.setStrokeColor(p.border.cgColor)
            cg.setLineWidth(0.5)
            cg.move(to: CGPoint(x: sideW, y: 14))
            cg.addLine(to: CGPoint(x: sideW, y: H - 14))
            cg.strokePath()
        }

        // logo
        fill(cg, CGRect(x: 12, y: 12, width: 44, height: 44), radius: 11, color: p.acc)
        text(cg, "UU", CGPoint(x: 34, y: 34), 14, .white, bold: true, center: true, centerY: true)
        text(cg, "UU 加速器", CGPoint(x: 64, y: 17), 11, p.text, bold: true)
        text(cg, "CONTROL", CGPoint(x: 64, y: 35), 7, p.sub)

        // 导航
        for (i, name) in navNames.enumerated() {
            let y = 69 + CGFloat(i) * 43
            let on = i == page.rawValue
            let tint = on ? (followsApp ? accent : p.text) : p.sub
            if on {
                fill(cg, CGRect(x: 8, y: y, width: 104, height: 32), radius: 8, color: p.navOn)
                stroke(cg, CGRect(x: 8.5, y: y + 0.5, width: 103, height: 31), radius: 8, color: accent)
                fill(cg, CGRect(x: 8, y: y + 7, width: 3, height: 18), radius: 1.5, color: accent)
            }
            fill(cg, CGRect(x: 14, y: y + 4, width: 24, height: 24), radius: 7,
                 color: on ? p.navOn : p.card)
            stroke(cg, CGRect(x: 14.5, y: y + 4.5, width: 23, height: 23), radius: 7,
                   color: on ? accent : p.cardBd)
            navIcon(cg, i, 20, y + 16, tint)
            text(cg, name, CGPoint(x: 46, y: y + 16), 9.5, tint, bold: on, centerY: true)
        }
        text(cg, "VERSION 1.6.0", CGPoint(x: 14, y: 340), 7, p.faint)

        // 底栏（只在内容区，侧栏贯通到底）
        cg.setFillColor(p.side.cgColor)
        cg.fill(CGRect(x: sideW, y: barY, width: W - sideW, height: H - barY))
        cg.setStrokeColor(p.border.cgColor)
        cg.setLineWidth(0.5)
        cg.move(to: CGPoint(x: sideW, y: barY))
        cg.addLine(to: CGPoint(x: W, y: barY))
        cg.strokePath()

        text(cg, "UU 加速器 · CONTROL PANEL", CGPoint(x: cx, y: 347), 7.5, p.sub, centerY: true)
        fill(cg, CGRect(x: 398, y: 337, width: 88, height: 20), radius: 5, color: p.btn)
        stroke(cg, CGRect(x: 398.5, y: 337.5, width: 87, height: 19), radius: 5, color: p.btnBd)
        text(cg, captureOff ? "过直播-关" : "过直播-开",
             CGPoint(x: 442, y: 347), 8, p.text, center: true, centerY: true)
        fill(cg, CGRect(x: 494, y: 337, width: 51, height: 20), radius: 5, color: p.exitBg)
        stroke(cg, CGRect(x: 494.5, y: 337.5, width: 50, height: 19), radius: 5, color: p.exitBd)
        text(cg, "退出 HUD", CGPoint(x: 519.5, y: 347), 8, p.red, center: true, centerY: true)

        switch page {
        case .draw:     drawDrawPage(cg)
        case .advanced: drawAdvancedPage(cg)
        case .settings: drawSettingsPage(cg)
        case .about:    drawAboutPage(cg)
        case .theme:    drawThemePage(cg)
        }
    }

    /// 与 ContentView.AmbientBackground 一致：三色纵向渐变 + 左上青、右下绿两团柔光。
    private func ambientBackground(_ cg: CGContext) {
        let p = pal
        let space = CGColorSpaceCreateDeviceRGB()
        let clip = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: W, height: H), cornerRadius: 14)
        cg.saveGState()
        clip.addClip()
        if let g = CGGradient(colorsSpace: space,
                              colors: [p.bgTop.cgColor, p.bgMid.cgColor, p.bgBottom.cgColor] as CFArray,
                              locations: [0, 0.55, 1]) {
            cg.drawLinearGradient(g, start: CGPoint(x: 0, y: 0),
                                  end: CGPoint(x: 0, y: H), options: [])
        }
        radialGlow(cg, center: CGPoint(x: 30, y: -30), radius: 210, color: p.glowTeal, alpha: 0.55)
        radialGlow(cg, center: CGPoint(x: 520, y: 390), radius: 200, color: p.glowGreen, alpha: 0.45)
        cg.restoreGState()
    }

    private func radialGlow(_ cg: CGContext, center: CGPoint, radius: CGFloat,
                            color: UIColor, alpha: CGFloat) {
        let space = CGColorSpaceCreateDeviceRGB()
        let c0 = color.withAlphaComponent(alpha).cgColor
        let c1 = color.withAlphaComponent(0).cgColor
        guard let g = CGGradient(colorsSpace: space, colors: [c0, c1] as CFArray,
                                 locations: [0, 1]) else { return }
        cg.drawRadialGradient(g, startCenter: center, startRadius: 0,
                              endCenter: center, endRadius: radius, options: [])
    }

    private func drawDrawPage(_ cg: CGContext) {
        section(cg, CGRect(x: cx, y: 12, width: cw, height: 152), "小地图")
        for (i, name) in section1.enumerated() {
            pill(cg, 144 + CGFloat(i % 2) * 199, 46 + CGFloat(i / 2) * 32, name)
        }
        section(cg, CGRect(x: cx, y: 176, width: cw, height: 124), "大地图 / 其它")
        for (i, name) in section2.enumerated() {
            pill(cg, 144 + CGFloat(i % 2) * 199, 210 + CGFloat(i / 2) * 32, name)
        }
    }

    private func drawAdvancedPage(_ cg: CGContext) {
        let p = pal
        let tabs = ["自动功能", "人物视野"]
        for i in 0..<2 {
            let x = cx + CGFloat(i) * 209
            fill(cg, CGRect(x: x, y: 12, width: 204, height: 32), radius: 8,
                 color: advTab == i ? accent : p.tab)
            if advTab != i {
                stroke(cg, CGRect(x: x + 0.5, y: 12.5, width: 203, height: 31), radius: 8, color: p.cardBd)
            }
            text(cg, tabs[i], CGPoint(x: x + 102, y: 28), 9.5,
                 advTab == i ? .white : p.sub, bold: advTab == i, center: true, centerY: true)
        }

        if advTab == 0 {
            fill(cg, CGRect(x: cx, y: 56, width: cw, height: 64), radius: 10, color: p.card)
            stroke(cg, CGRect(x: cx + 0.5, y: 56.5, width: cw - 1, height: 63), radius: 10, color: p.redBd)
            checkbox(cg, CGPoint(x: 146, y: 72), toggles["斩杀敌人"] == true)
            text(cg, "斩杀敌人", CGPoint(x: 168, y: 72), 10, p.text, bold: true)
            text(cg, "精准自动计算血量并给敌人最终一击", CGPoint(x: 168, y: 92), 8, p.sub)

            fill(cg, CGRect(x: cx, y: 132, width: cw, height: 100), radius: 10, color: p.card)
            stroke(cg, CGRect(x: cx + 0.5, y: 132.5, width: cw - 1, height: 99), radius: 10, color: p.cardBd)
            fill(cg, CGRect(x: cx + 10, y: 146, width: 3, height: 18), radius: 1.5, color: accent)
            text(cg, "斩杀坐标设置", CGPoint(x: 168, y: 144), 10, p.text, bold: true)
            text(cg, "点击屏幕记录终结位置", CGPoint(x: 168, y: 162), 8, p.sub)
            fill(cg, CGRect(x: 156, y: 180, width: 132, height: 24), radius: 6,
                 color: pickMode ? p.red : accent)
            text(cg, pickMode ? "请点击屏幕…" : "设置坐标",
                 CGPoint(x: 222, y: 192), 9, .white, bold: true, center: true, centerY: true)
            fill(cg, CGRect(x: 296, y: 180, width: 236, height: 24), radius: 6, color: p.field)
            stroke(cg, CGRect(x: 296.5, y: 180.5, width: 235, height: 23), radius: 6, color: p.fieldBd)
            let val = killPoint.map { String(format: "%.0f, %.0f", $0.x, $0.y) } ?? "未设置"
            text(cg, val, CGPoint(x: 414, y: 192), 9, killPoint == nil ? p.sub : p.text,
                 center: true, centerY: true)
        } else {
            let items = [("自身视野暴露点(兵线)", "自身暴露给敌方兵线"),
                         ("自身视野暴露点(敌人)", "自身暴露给敌方英雄")]
            for (i, item) in items.enumerated() {
                let x = cx + CGFloat(i) * 213
                fill(cg, CGRect(x: x, y: 56, width: 200, height: 76), radius: 8, color: p.card)
                stroke(cg, CGRect(x: x + 0.5, y: 56.5, width: 199, height: 75), radius: 8, color: p.cardBd)
                checkbox(cg, CGPoint(x: x + 12, y: 70), toggles[item.0] == true)
                text(cg, item.0, CGPoint(x: x + 34, y: 70), 9, p.text)
                text(cg, item.1, CGPoint(x: x + 12, y: 104), 7.5, p.sub)
            }
            fill(cg, CGRect(x: cx, y: 144, width: cw, height: 80), radius: 8, color: p.card)
            stroke(cg, CGRect(x: cx + 0.5, y: 144.5, width: cw - 1, height: 79), radius: 8, color: p.cardBd)
            checkbox(cg, CGPoint(x: 144, y: 158), toggles["小地图敌人视野"] == true)
            text(cg, "小地图敌人视野", CGPoint(x: 166, y: 158), 10, p.text, bold: true)
            infoIcon(cg, CGPoint(x: 146, y: 188), accent)
            text(cg, "头像亮表示暴露视野，头像暗表示处于视野盲区", CGPoint(x: 162, y: 183), 8, p.sub)
        }
    }

    private func drawSettingsPage(_ cg: CGContext) {
        let p = pal
        for (i, name) in sliderNames.enumerated() {
            let y = 12 + CGFloat(i) * 62
            fill(cg, CGRect(x: cx, y: y, width: cw, height: 54), radius: 9, color: p.card)
            stroke(cg, CGRect(x: cx + 0.5, y: y + 0.5, width: cw - 1, height: 53), radius: 9, color: p.cardBd)
            text(cg, name, CGPoint(x: 144, y: y + 9), 9.5, p.text, bold: true)
            fill(cg, CGRect(x: 496, y: y + 8, width: 36, height: 18), radius: 5, color: p.pill)
            stroke(cg, CGRect(x: 496.5, y: y + 8.5, width: 35, height: 17), radius: 5, color: p.pillBd)
            text(cg, String(format: "%.0f", values[name] ?? 0),
                 CGPoint(x: 514, y: y + 17), 8.5, p.text, center: true, centerY: true)
            slider(cg, x: 144, y: y + 36, w: 340, ratio: ratio(for: name))
        }
    }

    private func drawAboutPage(_ cg: CGContext) {
        let p = pal
        fill(cg, CGRect(x: cx, y: 12, width: cw, height: 300), radius: 10, color: p.card)
        stroke(cg, CGRect(x: cx + 0.5, y: 12.5, width: cw - 1, height: 299), radius: 10, color: p.cardBd)
        text(cg, "UU 加速器  v1.6.0", CGPoint(x: 144, y: 28), 11, p.text, bold: true)
        let lines = ["本版本采用独立卡密认证", "请输入有效卡密完成激活",
                     "首次激活后开始计算有效期", "一张卡密仅限一台设备使用"]
        for (i, line) in lines.enumerated() {
            text(cg, line, CGPoint(x: 144, y: 54 + CGFloat(i) * 16), 9, p.sub)
        }
        fill(cg, CGRect(x: 144, y: 128, width: 140, height: 26), radius: 7, color: accent)
        text(cg, "我已了解", CGPoint(x: 214, y: 141), 9, .white, bold: true, center: true, centerY: true)

        // 退出动作：游戏由 SpringBoard 侧 kill(2)（App 沙盒 EPERM），
        // 自身直接 SIGKILL；两者都不走 destroyRemoteCall，避免把宿主拖死。
        fill(cg, CGRect(x: 144, y: 176, width: 168, height: 30), radius: 8, color: p.btn)
        stroke(cg, CGRect(x: 144.5, y: 176.5, width: 167, height: 29), radius: 8, color: p.btnBd)
        text(cg, "退出当前游戏", CGPoint(x: 228, y: 191), 9.5, p.text, bold: true, center: true, centerY: true)

        fill(cg, CGRect(x: 324, y: 176, width: 168, height: 30), radius: 8, color: p.exitBg)
        stroke(cg, CGRect(x: 324.5, y: 176.5, width: 167, height: 29), radius: 8, color: p.exitBd)
        text(cg, "退出 UU 加速器", CGPoint(x: 408, y: 191), 9.5, p.red, bold: true, center: true, centerY: true)
    }

    private func drawThemePage(_ cg: CGContext) {
        let p = pal
        fill(cg, CGRect(x: cx, y: 12, width: cw, height: 300), radius: 10, color: p.card)
        stroke(cg, CGRect(x: cx + 0.5, y: 12.5, width: cw - 1, height: 299), radius: 10, color: p.cardBd)

        // 跟随 App 开关
        checkbox(cg, CGPoint(x: 146, y: 28), followsApp)
        text(cg, "跟随 UU 加速器", CGPoint(x: 168, y: 28), 10, p.text, bold: true)
        text(cg, "面板配色与 App 背景保持一致", CGPoint(x: 168, y: 48), 8, p.sub)

        cg.setStrokeColor(p.cardBd.cgColor)
        cg.setLineWidth(0.5)
        cg.move(to: CGPoint(x: 144, y: 70))
        cg.addLine(to: CGPoint(x: 533, y: 70))
        cg.strokePath()

        text(cg, "菜单主题", CGPoint(x: 144, y: 80), 10.5, p.text, bold: true)
        for (i, name) in themeNames.enumerated() {
            let x = 144 + CGFloat(i % 4) * 96
            let y = 98 + CGFloat(i / 4) * 32
            fill(cg, CGRect(x: x, y: y, width: 84, height: 26), radius: 7, color: themeColors[i])
            if i == themeIndex {
                stroke(cg, CGRect(x: x + 1, y: y + 1, width: 82, height: 24), radius: 6, color: .white, width: 1.5)
            }
            text(cg, name, CGPoint(x: x + 42, y: y + 13), 9, .white, bold: true, center: true, centerY: true)
        }
        let rows: [(String, String, CGFloat)] = [("色相", "230°", 0.64), ("饱和度", "60%", 0.60), ("亮度", "95%", 0.95)]
        for (i, row) in rows.enumerated() {
            let y = 160 + CGFloat(i) * 32
            text(cg, row.0, CGPoint(x: 144, y: y + 4), 9, p.text)
            text(cg, row.1, CGPoint(x: 216, y: y + 4), 8.5, p.sub)
            slider(cg, x: 144, y: y + 20, w: 352, ratio: row.2)
        }
        fill(cg, CGRect(x: 144, y: 262, width: 172, height: 26), radius: 7, color: p.pill)
        stroke(cg, CGRect(x: 144.5, y: 262.5, width: 171, height: 25), radius: 7, color: p.pillBd)
        text(cg, "恢复默认", CGPoint(x: 230, y: 275), 9, p.text, center: true, centerY: true)
    }

    private func valueSpan(_ name: String) -> CGFloat {
        switch name {
        case "技能大小": return 60
        case "技能位置 X": return 400
        case "技能位置 Y": return 200
        case "地图大小": return 200
        case "地图位置": return 200
        default: return 100
        }
    }

    private func ratio(for name: String) -> CGFloat {
        let v = values[name] ?? 0
        return max(0, min(1, v / valueSpan(name)))
    }

    // MARK: 绘制原语

    private func fill(_ cg: CGContext, _ r: CGRect, radius: CGFloat, color: UIColor) {
        let p = UIBezierPath(roundedRect: r, cornerRadius: radius)
        color.setFill()
        p.fill()
    }

    private func stroke(_ cg: CGContext, _ r: CGRect, radius: CGFloat, color: UIColor, width: CGFloat = 1) {
        let p = UIBezierPath(roundedRect: r, cornerRadius: radius)
        color.setStroke()
        p.lineWidth = width
        p.stroke()
    }

    private func text(_ cg: CGContext, _ s: String, _ p: CGPoint, _ size: CGFloat, _ color: UIColor,
                      bold: Bool = false, center: Bool = false, centerY: Bool = false) {
        let font = bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let str = s as NSString
        let sz = str.size(withAttributes: attrs)
        var pt = p
        if center { pt.x -= sz.width / 2 }
        if centerY { pt.y -= sz.height / 2 }
        str.draw(at: pt, withAttributes: attrs)
    }

    private func section(_ cg: CGContext, _ r: CGRect, _ title: String) {
        fill(cg, r, radius: 10, color: pal.card)
        stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 10, color: pal.cardBd)
        text(cg, title, CGPoint(x: r.minX + 12, y: r.minY + 10), 10.5, pal.text, bold: true)
    }

    private func pill(_ cg: CGContext, _ x: CGFloat, _ y: CGFloat, _ name: String) {
        let p = pal
        let on = toggles[name] == true
        fill(cg, CGRect(x: x, y: y, width: 190, height: 26), radius: 7, color: p.pill)
        stroke(cg, CGRect(x: x + 0.5, y: y + 0.5, width: 189, height: 25), radius: 7,
               color: on ? accent : p.pillBdOff)
        checkbox(cg, CGPoint(x: x + 8, y: y + 6), on)
        text(cg, name, CGPoint(x: x + 28, y: y + 13), 9, p.text, centerY: true)
    }

    private func checkbox(_ cg: CGContext, _ p: CGPoint, _ on: Bool) {
        let r = CGRect(x: p.x, y: p.y, width: 14, height: 14)
        if on {
            fill(cg, r, radius: 3, color: pal.checkFill)
            stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 3, color: accent)
            let check = UIBezierPath()
            check.move(to: CGPoint(x: p.x + 3, y: p.y + 7))
            check.addLine(to: CGPoint(x: p.x + 6, y: p.y + 10.5))
            check.addLine(to: CGPoint(x: p.x + 11, y: p.y + 4))
            UIColor.white.setStroke()
            check.lineWidth = 1.6
            check.stroke()
        } else {
            stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 3, color: pal.checkBd)
        }
    }

    private func slider(_ cg: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, ratio: CGFloat) {
        fill(cg, CGRect(x: x, y: y, width: w, height: 5), radius: 2.5, color: pal.track)
        fill(cg, CGRect(x: x, y: y, width: max(5, w * ratio), height: 5), radius: 2.5, color: accent)
        let cx = x + w * ratio
        let knob = CGRect(x: cx - 6.5, y: y - 4, width: 13, height: 13)
        pal.knob.setFill()
        UIBezierPath(ovalIn: knob).fill()
        if followsApp {
            stroke(cg, knob, radius: 6.5, color: pal.border, width: 0.8)
        }
    }

    private func infoIcon(_ cg: CGContext, _ p: CGPoint, _ color: UIColor) {
        color.setFill()
        UIBezierPath(ovalIn: CGRect(x: p.x, y: p.y - 5, width: 10, height: 10)).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.boldSystemFont(ofSize: 7.5),
            .foregroundColor: UIColor.white,
        ]
        ("i" as NSString).draw(at: CGPoint(x: p.x + 3.8, y: p.y - 4.8), withAttributes: attrs)
    }

    private func navIcon(_ cg: CGContext, _ index: Int, _ x: CGFloat, _ y: CGFloat, _ color: UIColor) {
        color.setStroke()
        color.setFill()
        switch index {
        case 0:
            for k in 0..<3 {
                let p = UIBezierPath()
                let yy = y - 5 + CGFloat(k) * 4.5
                p.move(to: CGPoint(x: x, y: yy))
                p.addLine(to: CGPoint(x: x + 6, y: yy - 3.5))
                p.addLine(to: CGPoint(x: x + 12, y: yy))
                p.lineWidth = 1.3
                p.stroke()
            }
        case 1:
            let p = UIBezierPath()
            p.move(to: CGPoint(x: x + 7.5, y: y - 8))
            p.addLine(to: CGPoint(x: x + 1.5, y: y + 0.5))
            p.addLine(to: CGPoint(x: x + 6, y: y + 0.5))
            p.addLine(to: CGPoint(x: x + 4.5, y: y + 8))
            p.addLine(to: CGPoint(x: x + 10.5, y: y - 0.5))
            p.addLine(to: CGPoint(x: x + 6, y: y - 0.5))
            p.close()
            p.fill()
        case 2:
            for k in 0..<3 {
                let yy = y - 5 + CGFloat(k) * 5
                let p = UIBezierPath()
                p.move(to: CGPoint(x: x, y: yy))
                p.addLine(to: CGPoint(x: x + 12, y: yy))
                p.lineWidth = 1.2
                p.stroke()
                let kx = x + (k == 1 ? 3.5 : 8)
                UIBezierPath(ovalIn: CGRect(x: kx, y: yy - 1.6, width: 3.2, height: 3.2)).fill()
            }
        case 3:
            let c = UIBezierPath(ovalIn: CGRect(x: x, y: y - 7, width: 14, height: 14))
            c.lineWidth = 1.2
            c.stroke()
            UIBezierPath(ovalIn: CGRect(x: x + 6.2, y: y - 4.2, width: 1.8, height: 1.8)).fill()
            let stem = UIBezierPath()
            stem.move(to: CGPoint(x: x + 7, y: y - 1))
            stem.addLine(to: CGPoint(x: x + 7, y: y + 4))
            stem.lineWidth = 1.4
            stem.stroke()
        default:
            let c = UIBezierPath(ovalIn: CGRect(x: x, y: y - 7, width: 14, height: 14))
            c.lineWidth = 1.2
            c.stroke()
            for k in 0..<3 {
                let a = CGFloat(k) * 2.094 + 0.6
                let px = x + 7 + cos(a) * 4.2
                let py = y + sin(a) * 4.2
                UIBezierPath(ovalIn: CGRect(x: px - 1, y: py - 1, width: 2, height: 2)).fill()
            }
        }
    }
}

// MARK: - AXHUDCanvasRenderer 的位图后端
//
// RemoteCall 通道每次建窗/交互只有 ~200 次调用额度（AXOverlay.m 里有实测注释），
// 逐条 addRect/addLine 走远程会把通道打哑；SpringBoard 内 dylib（HUDSpringBoard）
// 又依赖 KXP 注入，本机 iOS 18.1 上会在 elevate 阶段掉线。
// 因此这里把同一套 6 条原语实现成「画进位图」的后端：App 侧用 CoreGraphics 画，
// 一帧只推一张 PNG（1 次 remote_write + 3 次远程调用），和面板贴图同一条通路。
//
// 方法签名与 AXHUDCoreAnimationRenderer 一一对应，调用方（场景构建）完全共用。

final class AXHUDCanvasImageRenderer {
    private let size: CGSize
    private var ops: [(CGContext) -> Void] = []

    init(size: CGSize) { self.size = size }

    /// addLineFrom:to:color:thickness:
    func addLine(from: CGPoint, to: CGPoint, color: UIColor, thickness: CGFloat) {
        ops.append { ctx in
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(thickness)
            ctx.setLineCap(.round)
            ctx.move(to: from)
            ctx.addLine(to: to)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    /// addRect:color:rounding:flags:thickness:   flags bit0 = 填充
    func addRect(_ rect: CGRect, color: UIColor, rounding: CGFloat,
                 flags: UInt, thickness: CGFloat) {
        ops.append { ctx in
            let path = UIBezierPath(roundedRect: rect, cornerRadius: rounding).cgPath
            ctx.saveGState()
            if flags & 1 != 0 {
                ctx.setFillColor(color.cgColor)
                ctx.addPath(path)
                ctx.fillPath()
            } else {
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(thickness)
                ctx.addPath(path)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
    }

    /// addCircleAt:radius:color:filled:thickness:
    func addCircle(at center: CGPoint, radius: CGFloat, color: UIColor,
                   filled: Bool, thickness: CGFloat) {
        ops.append { ctx in
            let box = CGRect(x: center.x - radius, y: center.y - radius,
                             width: radius * 2, height: radius * 2)
            ctx.saveGState()
            if filled {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: box)
            } else {
                ctx.setStrokeColor(color.cgColor)
                ctx.setLineWidth(thickness)
                ctx.strokeEllipse(in: box)
            }
            ctx.restoreGState()
        }
    }

    /// addArcAt:radius:startAngle:endAngle:color:thickness:
    func addArc(at center: CGPoint, radius: CGFloat, startAngle: CGFloat,
                endAngle: CGFloat, color: UIColor, thickness: CGFloat) {
        ops.append { ctx in
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(thickness)
            ctx.setLineCap(.round)
            ctx.addArc(center: center, radius: radius, startAngle: startAngle,
                       endAngle: endAngle, clockwise: false)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    /// addText:position:fontSize:color:
    func addText(_ text: String, position: CGPoint, fontSize: CGFloat, color: UIColor) {
        ops.append { _ in
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: color,
            ]
            let s = text as NSString
            let box = s.size(withAttributes: attrs)
            s.draw(at: CGPoint(x: position.x - box.width / 2,
                               y: position.y - box.height / 2),
                   withAttributes: attrs)
        }
    }

    /// 出 PNG；没有命令时返回 nil（上层据此收层）。
    func png(scale: CGFloat = 2.0) -> Data? {
        guard !ops.isEmpty else { return nil }
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = scale
        fmt.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: fmt)
        let image = renderer.image { rc in
            for op in ops { op(rc.cgContext) }
        }
        return image.pngData()
    }
}

/// 场景构建：与 HUDSpringBoard.m 的 uu_render_draw_frame 逐条对齐，
/// 只是把「6 条 CA 原语」换成「6 条位图原语」。
///
/// 数据来源：entities 由 GameLink 从 smoba 进程内存读出（屏幕坐标 + 小地图 UV）。
/// 空数组 = 当前没有真实数据，只画 HUD 骨架，不画任何演示敌人——
/// 绘制层不能是「死的」，也不能拿假坐标糊弄。
struct AXHUDEntity {
    var screen: CGPoint
    var mapUV: CGPoint
    var hp: CGFloat
    var heroId: Int
    var team: Int          // 1 = 敌方英雄, 2 = 野怪, 0 = 自己
    var visible: Bool
}

enum AXHUDDrawScene {
    static let designW: CGFloat = 557
    static let designH: CGFloat = 360

    static func paint(into r: AXHUDCanvasImageRenderer,
                      bits: UInt32,
                      accent: UIColor,
                      size: CGSize,
                      mapSize: CGFloat, mapX: CGFloat, mapY: CGFloat,
                      skillSize: CGFloat, skillX: CGFloat, skillY: CGFloat,
                      kill: CGPoint?,
                      entities: [AXHUDEntity] = []) {
        let w = size.width, h = size.height
        let c = accent.withAlphaComponent(0.95)
        let cd = accent.withAlphaComponent(0.45)
        let warn = UIColor(red: 1.0, green: 0.36, blue: 0.30, alpha: 0.95)
        let hpGood = UIColor(red: 0.35, green: 0.95, blue: 0.45, alpha: 0.95)

        func dx(_ v: CGFloat) -> CGFloat { v / designW * w }
        func dy(_ v: CGFloat) -> CGFloat { v / designH * h }
        func dp(_ p: CGPoint) -> CGPoint { CGPoint(x: dx(p.x), y: dy(p.y)) }

        let enemies = entities.filter { $0.team == 1 && $0.visible }
        let monsters = entities.filter { $0.team == 2 }

        let ms = dx(mapSize > 0 ? mapSize : 124)
        let mo = dp(CGPoint(x: mapX, y: mapY))
        let mr = CGRect(x: mo.x, y: mo.y, width: ms, height: ms)

        // 小地图框 + 三分格：HUD 骨架，无数据时也画。
        if bits & (1 << 0) != 0 {
            r.addRect(mr, color: c, rounding: 4, flags: 0, thickness: 1.5)
            for i in 1..<3 {
                let t = mr.minX + ms * CGFloat(i) / 3
                let u = mr.minY + ms * CGFloat(i) / 3
                r.addLine(from: CGPoint(x: t, y: mr.minY),
                          to: CGPoint(x: t, y: mr.maxY), color: cd, thickness: 0.8)
                r.addLine(from: CGPoint(x: mr.minX, y: u),
                          to: CGPoint(x: mr.maxX, y: u), color: cd, thickness: 0.8)
            }
            r.addLine(from: CGPoint(x: mr.minX, y: mr.maxY),
                      to: CGPoint(x: mr.maxX, y: mr.minY), color: cd, thickness: 1.0)
        }

        // 野怪点：只有读到野怪实体才画。
        if bits & (1 << 3) != 0 {
            for m in monsters {
                let p = CGPoint(x: mr.minX + ms * m.mapUV.x, y: mr.minY + ms * m.mapUV.y)
                r.addCircle(at: p, radius: ms * 0.035,
                            color: UIColor(red: 0.65, green: 0.90, blue: 0.45, alpha: 0.9),
                            filled: false, thickness: 1.2)
            }
        }

        // 敌方视野弧：真实敌人。
        if bits & (1 << 12) != 0 {
            for e in enemies {
                let p = CGPoint(x: mr.minX + ms * e.mapUV.x, y: mr.minY + ms * e.mapUV.y)
                r.addArc(at: p, radius: ms * 0.10, startAngle: 0,
                         endAngle: .pi, color: warn, thickness: 1.2)
            }
        }

        // 回城指示：只有读到实体才画（没有数据时不摆假弧）。
        if bits & (1 << 2) != 0 && !entities.isEmpty {
            let p = CGPoint(x: mr.midX, y: mr.midY)
            r.addArc(at: p, radius: ms * 0.12, startAngle: -.pi / 2,
                     endAngle: .pi / 2,
                     color: UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 0.95),
                     thickness: 2.0)
        }

        // 小地图敌人点 + 血条：真实数据。
        for e in enemies {
            let p = CGPoint(x: mr.minX + ms * e.mapUV.x, y: mr.minY + ms * e.mapUV.y)
            if bits & (1 << 0) != 0 {
                r.addCircle(at: p, radius: ms * 0.030, color: warn,
                            filled: true, thickness: 0)
            }
            if bits & (1 << 1) != 0 {
                let bw = ms * 0.16, bh: CGFloat = 2.5
                let bg = CGRect(x: p.x - bw / 2, y: p.y - ms * 0.075, width: bw, height: bh)
                r.addRect(bg, color: UIColor(white: 0.15, alpha: 0.85),
                          rounding: 1, flags: 1, thickness: 0)
                let ratio = max(0, min(1, e.hp))
                let fg = CGRect(x: bg.minX, y: bg.minY, width: bw * ratio, height: bh)
                r.addRect(fg, color: hpGood, rounding: 1, flags: 1, thickness: 0)
            }
        }

        // 召唤师技能位：HUD 骨架（AX 的固定槽位），与游戏数据无关。
        if bits & (1 << 5) != 0 {
            let rad = dx(skillSize) / 2
            let base = dp(CGPoint(x: skillX, y: skillY))
            for i in 0..<2 {
                let p = CGPoint(x: base.x + CGFloat(i) * (rad * 2.4 + 8), y: base.y)
                r.addCircle(at: p, radius: rad, color: c, filled: false, thickness: 1.5)
                r.addText(i == 0 ? "F" : "S", position: p,
                          fontSize: rad * 0.9, color: c)
            }
        }

        // 大地图：射线 / 方框 / 头像全部按实体屏幕坐标画。
        let center = CGPoint(x: w / 2, y: h * 0.62)
        for (i, e) in enemies.enumerated() {
            let p = e.screen
            if bits & (1 << 6) != 0 {
                r.addLine(from: center, to: p, color: cd, thickness: 1.0)
            }
            if bits & (1 << 7) != 0 {
                r.addRect(CGRect(x: p.x - 23, y: p.y - 46, width: 46, height: 92),
                          color: warn, rounding: 3, flags: 0, thickness: 1.6)
            }
            if bits & (1 << 8) != 0 {
                let ap = CGPoint(x: p.x, y: p.y - 58)
                r.addCircle(at: ap, radius: 14, color: c, filled: false, thickness: 1.2)
                r.addText("\(i + 1)", position: ap, fontSize: 11, color: c)
            }
        }

        // 斩杀框：用户在小地图上点选的目标点（真实输入，不是演示常量）。
        if bits & (1 << 9) != 0, let k = kill, k.x > 0 || k.y > 0 {
            let kp = dp(k)
            r.addRect(CGRect(x: kp.x - 26, y: kp.y - 52, width: 52, height: 104),
                      color: warn, rounding: 2, flags: 0, thickness: 2.0)
            r.addText("斩杀", position: CGPoint(x: kp.x, y: kp.y - 62),
                      fontSize: 12, color: warn)
        }
    }
}

// MARK: - 游戏内存数据源（实时绘制）

/// smoba（王者荣耀）进程的数据源门面。
/// 已完成：进程 attach → UnityFramework 模块基址 → global-metadata 定位。
/// 实体读取等偏移表校准后接在 snapshot()（流程见 docs/GAME_DATA_PIPELINE.md）。
final class GameLink {
    static let shared = GameLink()

    private(set) var attached = false
    private(set) var unityBase: UInt64 = 0
    private(set) var metadataVA: UInt64 = 0
    private(set) var metadataSize: UInt64 = 0
    private(set) var regionCount = 0

    private var proc: UInt64 = 0
    private var task: UInt64 = 0
    private var taskPort: UInt32 = 0
    private var taskPortTried = false
    private var lastTry: TimeInterval = 0
    private var lastModuleTry: TimeInterval = 0
    private var lastFullScan: TimeInterval = 0
    private var lastLog: TimeInterval = 0
    private var logged = false
    private var metadataFileSize: UInt64 = 0
    private var lastVfsLog: TimeInterval = 0
    private var lastCpuLog: TimeInterval = 0
    private var lastMagicScan: TimeInterval = 0
    private var pmapLogged = false
    private var pmapLogged2 = false

    // 扫描专用串行队列。mach_vm_read_overwrite 读一个已被压缩的后台进程
    // 页面时会一直等 page-in（14:13 实测卡了三分钟以上），跑在主线程就是
    // 整 App 假死：日志停在 task port 那一行，心跳和 poll 全停。
    private let scanQueue = DispatchQueue(label: "uu.gamelink.scan", qos: .utility)
    private var scanning = false

    private init() {}

    /// 异步版 refresh：扫描丢到 scanQueue，主线程只读结果。
    func refreshAsync() {
        guard !scanning else { return }
        scanning = true
        scanQueue.async { [weak self] in
            self?.refresh()
            self?.scanning = false
        }
    }

    /// 2s 节流；模块基址与 metadata 只解析一次，进程重启后自动重来。
    func refresh(force: Bool = false) {
        guard KernelManager.shared.ready else {
            attached = false
            return
        }
        // UU 自己在前台 = 游戏在后台，页大概率被压缩，读它就是拿阻塞换数据。
        // 直接跳过，等用户切回游戏（UU 转后台）再扫。
        // pmap 就绪时前台也扫：physical_read 只读页表，不等目标 page-in、不写 vm_map。
        if !force && UIApplication.shared.applicationState == .active
            && !KernelManager.shared.laraBridge.pmapReady() {
            return
        }
        let now = Date().timeIntervalSince1970
        if !force && now - lastTry < 2.0 { return }
        lastTry = now

        let bridge = KernelManager.shared.laraBridge
        let p = bridge.findProcessNamed("smoba")
        guard p != 0 else {
            if attached { UULOG(.info, "[UU-GAME]", "detach: smoba gone") }
            proc = 0; task = 0; attached = false; unityBase = 0
            metadataVA = 0; metadataSize = 0; logged = false
            return
        }
        if p != proc {
            if taskPort != 0 {
                KernelManager.shared.laraBridge.destroyTaskPort(taskPort)
                taskPort = 0
                taskPortTried = false
            }
            proc = p
            task = bridge.task(forProcess: p)
            unityBase = 0; metadataVA = 0; metadataSize = 0
            logged = false
        }
        if task == 0 { task = bridge.task(forProcess: proc) }
        guard task != 0 else { return }
        if !pmapLogged && bridge.pmapReady() {
            pmapLogged = true
            UULOG(.info, "[UU-PMAP]", "%@", bridge.pmapDescribe())
        }

        // 伪造 task port 与 attach 解耦：模块扫描、metadata 读、实体读都优先走它
        // （mach_vm_read_overwrite 不会像 copyRemotePage 那样每次 patch 内核 vmmapentry）。
        if taskPort == 0 && !taskPortTried {
            taskPortTried = true
            if bridge.pmapReady() {
                UULOG(.info, "[UU-GAME]", "pmap ready, skip task port task=0x%llx", task)
            } else {
                taskPort = bridge.createTaskPort(forTask: task)
                UULOG(.info, "[UU-GAME]", "task port=%u task=0x%llx", taskPort, task)
            }
        }

        if unityBase == 0 && now - lastModuleTry >= 6.0 {
            lastModuleTry = now
            unityBase = findUnityBase(bridge)
            if unityBase == 0 {
                let alt = bridge.findModuleBase(inTask: task, port: taskPort, matching: "UnityFramework")
                if alt != 0 {
                    unityBase = alt
                    UULOG(.info, "[UU-GAME]", "unity base via vmmap scan=0x%llx", alt)
                }
            }
            // r-x 过滤可能被 prot 字段误读挡掉，30s 补一次全区间扫描。
            // 全量扫描（1200+ region）每轮都要给每个 vmmapentry 走一次
            // vmmapremotepage，游戏加载期就是拿它和 mmap/munmap 赛跑。
            // 默认关，只有显式 UU_SCAN_ALL=1 才跑。
            if unityBase == 0 && now - lastFullScan >= 30.0,
               ProcessInfo.processInfo.environment["UU_SCAN_ALL"] == "1" {
                lastFullScan = now
                unityBase = findUnityBase(bridge, includeAll: true)
            }
        }
        attached = unityBase != 0
        if attached && !pmapLogged2 {
            pmapLogged2 = true
            let pa = bridge.pmapTranslate(task: task, address: unityBase)
            UULOG(.info, "[UU-PMAP]", "unity va=0x%llx pa=0x%llx", unityBase, pa)
        }
        if attached && metadataVA == 0 {
            locateMetadataBySize(bridge)
            if metadataVA == 0 { locateMetadataByMagic(bridge) }
        }
        if attached {
            probeTaskPortIfRequested(bridge)
            probeIfNeeded()
        }
        dumpGameFilesIfRequested()
        if attached { dumpUnityImageIfRequested(bridge) }

        if !logged || now - lastLog > 10 {
            logged = true
            lastLog = now
            UULOG(.info, "[UU-GAME]", "attach proc=0x%llx task=0x%llx uni=0x%llx md=0x%llx size=%llu regions=%d",
                  proc, task, unityBase, metadataVA, metadataSize, regionCount)
        }
    }

    /// 只扫 r-x 区（vmmapentry.protection 含 VM_PROT_EXECUTE），读每区首页判
    /// MH_MAGIC_64 + LC_ID_DYLIB 是否含 UnityFramework。游戏进程有一万多个
    /// vmmap 区，逐区 copyRemotePage 会把内核 vmmapentry 改烂（每页一次），
    /// 所以必须按 protection 收窄到几十个可执行区。
    private func findUnityBase(_ bridge: LaraBridge, includeAll: Bool = false) -> UInt64 {
        let regions = bridge.regions(forTask: task)
        regionCount = regions.count
        var scanned = 0, readOK = 0, magicOK = 0
        var samples: [String] = []
        var dylibs: [String] = []
        var mainCount = 0
        for r in regions {
            guard let start = r["start"]?.uint64Value,
                  let prot = r["prot"]?.intValue else { continue }
            if !includeAll && (prot & 4) == 0 { continue }
            // vm_map 遍历不加锁，游戏加载时条目会被并发释放；只接受
            // 用户态、页对齐、范围合理的条目，垃圾条目直接丢。
            if start < 0x10000 || start >= 0x0000800000000000 { continue }
            if (start & 0xFFF) != 0 { continue }
            if let e = r["end"]?.uint64Value, e <= start { continue }
            scanned += 1
            guard let d = strictRead(bridge, address: start, size: 0x1000), d.count >= 0x1000 else {
                if samples.count < 3 { samples.append(String(format: "0x%llx:fail", start)) }
                continue
            }
            readOK += 1
            let magic = d.withUnsafeBytes { $0.load(as: UInt32.self) }
            if magic == 0xfeedfacf { magicOK += 1 }
            if samples.count < 3 {
                samples.append(String(format: "0x%llx:m=%08x", start, magic))
            }
            guard magic == 0xfeedfacf else { continue }
            let filetype: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: 12, as: UInt32.self) }
            if filetype == 2 { mainCount += 1 }
            let ncmds: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) }
            let sizeofcmds: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: 20, as: UInt32.self) }
            let limit = min(Int(sizeofcmds) + 32, d.count)
            var off = 32
            for _ in 0..<min(ncmds, 512) {
                guard off + 8 <= limit else { break }
                let cmd: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: off, as: UInt32.self) }
                let size: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: off + 4, as: UInt32.self) }
                guard size >= 8, off + Int(size) <= limit else { break }
                if cmd == 0xd {   // LC_ID_DYLIB
                    let nameOff: UInt32 = d.withUnsafeBytes { $0.load(fromByteOffset: off + 8, as: UInt32.self) }
                    if nameOff >= 8 && nameOff < size {
                        let s = d.subdata(in: (off + Int(nameOff))..<(off + Int(size)))
                        if var name = String(data: s, encoding: .utf8) {
                            if let z = name.firstIndex(of: "\0") { name = String(name[..<z]) }
                            let short = (name as NSString).lastPathComponent
                            if dylibs.count < 40, !short.isEmpty { dylibs.append(short) }
                            if name.contains("UnityFramework") {
                                UULOG(.info, "[UU-GAME]", "unity base=0x%llx scanned=%d/%d all=%d",
                                      start, scanned, regions.count, includeAll ? 1 : 0)
                                return start
                            }
                        }
                    }
                }
                off += Int(size)
            }
        }
        UULOG(.info, "[UU-GAME]", "unity scan r-x=%d readOK=%d magicOK=%d regions=%d all=%d main=%d dylibs=%d [%@] %@",
              scanned, readOK, magicOK, regions.count, includeAll ? 1 : 0, mainCount, dylibs.count,
              dylibs.joined(separator: ","), samples.joined(separator: ","))
        return 0
    }

    /// 只走伪造 task port 的读；失败返回 nil（区别于 readRemote 的补零语义），
    /// 这样扫描时能把「读不到」和「读到但不是 Mach-O」分开。
    /// 不依赖 vfs/文件大小：直接扫内存找 global-metadata.dat 头。
    /// Il2CppGlobalMetadataHeader: sanity=0xFAB11BAF, version 16..40。
    private func locateMetadataByMagic(_ bridge: LaraBridge) {
        let now = Date().timeIntervalSince1970
        if now - lastMagicScan < 60 { return }
        lastMagicScan = now
        let regions = bridge.regions(forTask: task)
        for r in regions {
            guard let s = r["start"]?.uint64Value,
                  let e = r["end"]?.uint64Value, e > s else { continue }
            let sz = e - s
            // global-metadata.dat 是 30~80MB 的 mmap，只在这个尺寸段里找，
            // 别把 1200 个区全扫一遍（每页一次 vmmapremotepage）。
            if sz < 0x800000 || sz > 0x10000000 { continue }
            guard let d = strictRead(bridge, address: s, size: 0x1000), d.count >= 0x40 else { continue }
            let sanity = d.withUnsafeBytes { $0.load(as: UInt32.self) }
            guard sanity == 0xFAB11BAF else { continue }
            let ver = d.withUnsafeBytes { $0.load(fromByteOffset: 4, as: Int32.self) }
            guard ver >= 16 && ver <= 40 else { continue }
            metadataVA = s
            metadataSize = sz
            UULOG(.info, "[UU-GAME]", "metadata by magic va=0x%llx size=%llu ver=%d", s, sz, ver)
            return
        }
        UULOG(.info, "[UU-GAME]", "metadata magic scan miss regions=%d", regions.count)
    }

    private func strictRead(_ bridge: LaraBridge, address: UInt64, size: Int) -> Data? {
        // 1) AX physical_read：task->pmap->papt 页表遍历，只读页表，不碰目标 vm_map。
        if bridge.pmapReady(),
           let d = bridge.pmapRead(task: task, address: address, size: UInt64(size)),
           d.count == size {
            return d
        }
        // 有伪 task port 时只走 mach_vm_read_overwrite（纯读）。
        // 绝不退回 vmmapremotepage：那条路每次都要给目标 vm_object 加引用、
        // 把伪造 vmmapentry 写进内核 zone，游戏加载时 vm_map 正在高频
        // mmap/munmap，写内核结构就是 panic 来源。
        if taskPort != 0 {
            var out = Data(count: size)
            var got = 0
            let ok: Bool = out.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var off = 0
                while off < size {
                    let n = min(0x1000, size - off)
                    if let d = bridge.read(taskPort: taskPort,
                                           address: address + UInt64(off),
                                           size: UInt64(n)), d.count == n {
                        (d as NSData).getBytes(base.advanced(by: off), length: n)
                        got += 1
                    }
                    off += 0x1000
                }
                return true
            }
            return (ok && got > 0) ? out : nil
        }
        // 最后手段：vmmapremotepage 会写内核 vmmapentry，只在显式 UU_SCAN_ALL=1 时允许。
        guard ProcessInfo.processInfo.environment["UU_SCAN_ALL"] == "1" else { return nil }
        var out = Data(count: size)
        var got = 0
        let ok: Bool = out.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var off = 0
            while off < size {
                if bridge.copyRemotePage(address + UInt64(off), task: task,
                                         into: base.advanced(by: off)) { got += 1 }
                off += 0x1000
            }
            return true
        }
        return (ok && got > 0) ? out : nil
    }

    /// global-metadata.dat 是 mmap 的只读文件页，区间大小等于文件大小按页取整。
    /// 文件已经通过 vnode 通道落盘，直接按 size 匹配区间，不再逐区读首页。
    private func locateMetadataBySize(_ bridge: LaraBridge) {
        guard metadataFileSize > 0 else { return }
        let regions = bridge.regions(forTask: task)
        regionCount = regions.count
        for r in regions {
            guard let s = r["start"]?.uint64Value,
                  let e = r["end"]?.uint64Value, e > s else { continue }
            let sz = e - s
            if sz >= metadataFileSize && sz <= metadataFileSize + 0x4000 {
                metadataVA = s
                metadataSize = sz
                UULOG(.info, "[UU-GAME]", "metadata region va=0x%llx size=%llu file=%llu",
                      s, sz, metadataFileSize)
                return
            }
        }
        UULOG(.warn, "[UU-GAME]", "metadata region not found file=%llu regions=%d",
              metadataFileSize, regions.count)
    }

    private var probed = false
    private var dumpedMetadata = false
    private var dumpedModule = false
    private var dumpedGameFiles = false

    /// UU_DUMP_GAME=1：在内核 vnode 通道就绪后，把 smoba.app 里的
    /// global-metadata.dat / UnityFramework / smoba 主程序复制到本 App 的 Documents。
    /// 这样主机可以直接 `apps pull`，不用从 60MB 的 mmap 区间逐页读。
    func dumpGameFilesIfRequested() {
        guard !dumpedGameFiles,
              ProcessInfo.processInfo.environment["UU_DUMP_GAME"] == "1",
              KernelManager.shared.ready else { return }
        let bridge = KernelManager.shared.laraBridge
        guard bridge.prepareVFS() else {
            // vfs_init 可能在内核刚就绪时失败，prepareVFS 内部有重试；这里不置位。
            if Date().timeIntervalSince1970 - lastVfsLog > 10 {
                lastVfsLog = Date().timeIntervalSince1970
                UULOG(.warn, "[UU-GAME]", "vfs not ready, retry later")
            }
            return
        }
        dumpedGameFiles = true
        // 优先用宿主传进来的绝对路径（UU_SMOBA_BUNDLE）：vfs_listdir 在
        // /private/var/containers/Bundle/Application 上返回 0 条（11:48 实测），
        // 逐层列举这条路走不通。
        var bundle: String? = ProcessInfo.processInfo.environment["UU_SMOBA_BUNDLE"]
        if bundle?.isEmpty == true { bundle = nil }
        if bundle == nil {
            let root = "/private/var/containers/Bundle/Application"
            let entries = bridge.vfsListDir(root)
            UULOG(.info, "[UU-GAME]", "vfs list %@ entries=%d", root, entries.count)
            for e in entries {
                let dir = root + "/" + e
                let names = bridge.vfsListDir(dir)
                if names.contains("smoba.app") {
                    bundle = dir + "/smoba.app"
                    break
                }
            }
        }
        guard let bundle else {
            UULOG(.warn, "[UU-GAME]", "smoba.app not found (no UU_SMOBA_BUNDLE, vfs list empty)")
            return
        }
        UULOG(.info, "[UU-GAME]", "smoba bundle=%@", bundle)

        let docs = NSHomeDirectory() + "/Documents"
        let jobs: [(String, String)] = [
            (bundle + "/Data/Managed/Metadata/global-metadata.dat", docs + "/global-metadata.dat"),
            (bundle + "/Frameworks/UnityFramework.framework/UnityFramework", docs + "/UnityFramework"),
            (bundle + "/smoba", docs + "/smoba-main"),
        ]
        for (from, to) in jobs {
            var bytes: UInt64 = 0
            let t0 = Date()
            let ok = bridge.dumpFile(viaRedirect: from, to: to, bytes: &bytes)
            UULOG(.info, "[UU-GAME]", "vfs dump %@ ok=%d bytes=%llu sec=%.1f",
                  (from as NSString).lastPathComponent, ok ? 1 : 0, bytes,
                  Date().timeIntervalSince(t0))
            if ok, to.hasSuffix("global-metadata.dat") {
                metadataFileSize = bytes
            }
        }
    }

    /// 一次性探针：模块基址 + metadata 头 + 段表。用于离线校准偏移。
    func probe() {
        probeIfNeeded()
    }

    private func probeIfNeeded() {
        guard !probed, attached, metadataVA != 0 else { return }
        probed = true
        let bridge = KernelManager.shared.laraBridge
        let headData = strictRead(bridge, address: metadataVA, size: 64) ?? Data()
        let ok = headData.count == 64
        let head = [UInt8](headData)
        if ok {
            let magic = String(format: "%02x%02x%02x%02x",
                               head[0], head[1], head[2], head[3])
            UULOG(.info, "[UU-GAME]", "metadata head magic=%@ va=0x%llx size=%llu",
                  magic, metadataVA, metadataSize)
        }
        probeTaskPortIfRequested(bridge)
        dumpModuleHeaderIfRequested(bridge)
        dumpMetadataIfRequested(bridge)
    }

    /// UU_TASKPORT=1：验证伪造 task port 能否读匿名堆页（实体对象所在页）。
    private func probeTaskPortIfRequested(_ bridge: LaraBridge) {
        guard !taskPortTried,
              ProcessInfo.processInfo.environment["UU_TASKPORT"] == "1",
              attached else { return }
        taskPortTried = true
        taskPort = bridge.createTaskPort(forTask: task)
        guard taskPort != 0 else {
            UULOG(.warn, "[UU-GAME]", "task port create failed task=0x%llx", task)
            return
        }
        if let data = bridge.read(taskPort: taskPort, address: unityBase, size: 0x1000),
           data.count >= 4 {
            let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }
            UULOG(.info, "[UU-GAME]", "task port read ok magic=0x%08x port=%u",
                  magic, taskPort)
        } else {
            UULOG(.warn, "[UU-GAME]", "task port read failed port=%u", taskPort)
        }
    }

    /// 把 UnityFramework 的 Mach-O 头 + 段表落盘/落日志：后续按 __TEXT 区间
    /// 从游戏进程 dump 代码段，交给 Il2CppDumper。
    private func dumpModuleHeaderIfRequested(_ bridge: LaraBridge) {
        guard !dumpedModule,
              ProcessInfo.processInfo.environment["UU_DUMP_MODULE"] == "1",
              unityBase != 0 else { return }
        dumpedModule = true
        let headData = strictRead(bridge, address: unityBase, size: 0x4000) ?? Data()
        let head = [UInt8](headData)
        let ok = head.count == 0x4000
        guard ok else {
            UULOG(.warn, "[UU-GAME]", "module header read failed base=0x%llx", unityBase)
            return
        }
        let path = NSHomeDirectory() + "/Documents/unity-header.bin"
        try? Data(head).write(to: URL(fileURLWithPath: path))
        UULOG(.info, "[UU-GAME]", "module header saved base=0x%llx path=%@", unityBase, path)

        // 解析 LC_SEGMENT_64，打印每个段的 vmaddr/vmsize/fileoff/filesize。
        let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard magic == 0xfeedfacf else {
            UULOG(.warn, "[UU-GAME]", "module header magic=0x%08x not MH_MAGIC_64", magic)
            return
        }
        let ncmds: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) }
        var off = 32
        for _ in 0..<min(ncmds, 256) {
            guard off + 8 <= head.count else { break }
            let cmd: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: off, as: UInt32.self) }
            let size: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 4, as: UInt32.self) }
            guard size >= 8, off + Int(size) <= head.count else { break }
            if cmd == 0x19 { // LC_SEGMENT_64
                let name = String(bytes: head[(off + 8)..<(off + 24)], encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? "?"
                let vmaddr: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 24, as: UInt64.self) }
                let vmsize: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 32, as: UInt64.self) }
                let fileoff: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 40, as: UInt64.self) }
                let filesize: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 48, as: UInt64.self) }
                UULOG(.info, "[UU-SEG]", "%@ vm=0x%llx+0x%llx file=0x%llx+0x%llx",
                      name, vmaddr, vmsize, fileoff, filesize)
            }
            off += Int(size)
        }
    }

    // MARK: - 内存镜像 dump（绕过 FairPlay）

    /// 优先走伪造 task port 一次读大块；失败再退回逐页 copyRemotePage。
    /// 返回的 Data 长度始终等于 size（失败页补 0），调用方按段回填文件。
    private func readRemote(_ bridge: LaraBridge, address: UInt64, size: Int) -> Data? {
        guard size > 0 else { return Data() }
        if size <= 0x40000, bridge.pmapReady(),
           let d = bridge.pmapRead(task: task, address: address, size: UInt64(size)),
           d.count == size {
            return d
        }
        if taskPort != 0 {
            // 只走 task port 纯读，失败就补 0，不回退 vmmapremotepage。
            var out = Data(count: size)
            var got = 0
            let ok: Bool = out.withUnsafeMutableBytes { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var off = 0
                while off < size {
                    let n = min(0x1000, size - off)
                    if let d = bridge.read(taskPort: taskPort,
                                           address: address + UInt64(off),
                                           size: UInt64(n)), d.count == n {
                        (d as NSData).getBytes(base.advanced(by: off), length: n)
                        got += 1
                    }
                    off += 0x1000
                }
                return true
            }
            return (ok && got > 0) ? out : nil
        }
        var out = Data(count: size)
        let ok: Bool = out.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            var off = 0
            while off < size {
                let p = base.advanced(by: off)
                let n = min(0x1000, size - off)
                if !bridge.copyRemotePage(address + UInt64(off), task: task, into: p) {
                    memset(p, 0, n)
                }
                off += 0x1000
            }
            return true
        }
        return ok ? out : nil
    }

    private var dumpedUnityImage = false

    /// UU_DUMP_UNITY=1：把已解密的 UnityFramework 从游戏进程内存整段落盘。
    /// App Store 包在磁盘上 __TEXT 是 FairPlay 加密的（cryptid=1），只有内存镜像
    /// 可读；这里按 LC_SEGMENT_64 的 fileoff 逐段回填，产出可直接喂 Il2CppDumper
    /// 的 Mach-O。文件落 Documents/UnityFramework.mem。
    func dumpUnityImageIfRequested(_ bridge: LaraBridge) {
        guard !dumpedUnityImage,
              ProcessInfo.processInfo.environment["UU_DUMP_UNITY"] == "1",
              attached, unityBase != 0 else { return }
        dumpedUnityImage = true
        if taskPort == 0 { taskPort = bridge.createTaskPort(forTask: task) }

        guard let head = readRemote(bridge, address: unityBase, size: 0x4000),
              head.count == 0x4000 else {
            UULOG(.warn, "[UU-GAME]", "unity image: header read failed base=0x%llx", unityBase)
            return
        }
        let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard magic == 0xfeedfacf else {
            UULOG(.warn, "[UU-GAME]", "unity image: magic=0x%08x not MH_MAGIC_64", magic)
            return
        }
        let ncmds: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) }
        var segs: [(String, UInt64, UInt64, UInt64)] = [] // name, vmaddr, fileoff, filesize
        var off = 32
        for _ in 0..<min(ncmds, 256) {
            guard off + 8 <= head.count else { break }
            let cmd: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: off, as: UInt32.self) }
            let size: UInt32 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 4, as: UInt32.self) }
            guard size >= 8, off + Int(size) <= head.count else { break }
            if cmd == 0x19 {
                let name = String(bytes: head[(off + 8)..<(off + 24)], encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? "?"
                let vmaddr: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 24, as: UInt64.self) }
                let fileoff: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 40, as: UInt64.self) }
                let filesize: UInt64 = head.withUnsafeBytes { $0.load(fromByteOffset: off + 48, as: UInt64.self) }
                segs.append((name, vmaddr, fileoff, filesize))
            }
            off += Int(size)
        }
        guard !segs.isEmpty else {
            UULOG(.warn, "[UU-GAME]", "unity image: no segments")
            return
        }
        let total = segs.map { $0.2 + $0.3 }.max() ?? 0
        guard total > 0x1000, total < (1 << 31) else {
            UULOG(.warn, "[UU-GAME]", "unity image: bad total=%llu", total)
            return
        }
        let path = NSHomeDirectory() + "/Documents/UnityFramework.mem"
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: path) else {
            UULOG(.warn, "[UU-GAME]", "unity image: open failed %@", path)
            return
        }
        fh.truncateFile(atOffset: total)
        let t0 = Date()
        for (name, vmaddr, fileoff, filesize) in segs where filesize > 0 {
            var done: UInt64 = 0
            var badChunks = 0
            while done < filesize {
                let chunk = min(UInt64(4 << 20), filesize - done)
                guard let d = readRemote(bridge, address: unityBase + vmaddr + done, size: Int(chunk)) else {
                    badChunks += 1
                    done += chunk
                    continue
                }
                fh.seek(toFileOffset: fileoff + done)
                fh.write(d)
                done += chunk
            }
            UULOG(.info, "[UU-GAME]", "unity image seg %@ file=0x%llx+0x%llx bad=%d",
                  name, fileoff, filesize, badChunks)
        }
        fh.closeFile()
        UULOG(.info, "[UU-GAME]", "unity image saved path=%@ size=%llu sec=%.1f",
              path, total, Date().timeIntervalSince(t0))
    }

    /// 把 global-metadata.dat 从游戏进程的 mmap 区间逐页落到 App 的 Documents。
    /// 60MB / 4KB ≈ 1.5 万页，会占用 rcQueue 一段时间；只在 UU_DUMP_META=1 时执行。
    private func dumpMetadataIfRequested(_ bridge: LaraBridge) {
        guard !dumpedMetadata,
              ProcessInfo.processInfo.environment["UU_DUMP_META"] == "1",
              metadataVA != 0, metadataSize > 0 else { return }
        dumpedMetadata = true
        let path = NSHomeDirectory() + "/Documents/global-metadata.dat"
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: path) else {
            UULOG(.warn, "[UU-GAME]", "metadata dump open failed path=%@", path)
            return
        }
        let t0 = Date()
        var off: UInt64 = 0
        var page = [UInt8](repeating: 0, count: 0x1000)
        var okPages = 0
        while off < metadataSize {
            let va = metadataVA + off
            var ok = false
            if let d = strictRead(bridge, address: va, size: 0x1000), d.count == 0x1000 {
                page.withUnsafeMutableBytes { dst in
                    (d as NSData).getBytes(dst.baseAddress!, length: 0x1000)
                }
                ok = true
            }
            if ok { okPages += 1; fh.write(Data(page)) }
            else { fh.write(Data(count: 0x1000)) }
            off += 0x1000
            if off % (0x1000 * 2048) == 0 {
                UULOG(.info, "[UU-GAME]", "metadata dump %.1f%% okPages=%d",
                      Double(off) / Double(metadataSize) * 100.0, okPages)
            }
        }
        fh.closeFile()
        UULOG(.info, "[UU-GAME]", "metadata dumped path=%@ size=%llu okPages=%d sec=%.1f",
              path, metadataSize, okPages, Date().timeIntervalSince(t0))
    }

    /// 真实实体快照。偏移表未校准时返回空数组：绘制层只画 HUD 骨架，
    /// 不画演示敌人。校准后在这里读 UnityFramework 的实体数组并换算屏幕坐标。
    func snapshot() -> [AXHUDEntity] {
        return []
    }

    /// 目标进程累计 CPU 时间（微秒）。iOS 把后台 App 挂起后线程不再调度，
    /// CPU 时间就停止增长 —— 比 p_stat / suspend_count 都可靠，也不需要
    /// 额外内核偏移。闸门在 FBS 拿不到元素时用它兜底。
    func cpuMicros() -> UInt64 {
        guard taskPort != 0 else { return 0 }
        var info = task_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { q in
                task_info(task_port_t(taskPort), task_flavor_t(TASK_BASIC_INFO), q, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            let now = Date().timeIntervalSince1970
            if now - lastCpuLog > 10 {
                lastCpuLog = now
                UULOG(.warn, "[UU-GAME]", "cpu task_info failed kr=%d port=%u", kr, taskPort)
            }
            return 0
        }
        let sec = UInt64(max(0, info.user_time.seconds)) + UInt64(max(0, info.system_time.seconds))
        let usec = UInt64(max(0, info.user_time.microseconds)) + UInt64(max(0, info.system_time.microseconds))
        return sec * 1_000_000 + usec
    }
}

// MARK: - 前台 App 判定（绘制层只在游戏里可见）

/// SpringBoardServices 的 SBSCopyFrontmostApplicationDisplayIdentifier 是
/// AX 同款数据源：取当前最前台 App 的 bundle id，不需要注入、不需要私有 entitlement。
/// 取不到（私有符号被裁/沙盒拒绝）时退化为「目标进程是否存在」。
enum GameForeground {
    private typealias FrontmostFn = @convention(c) () -> Unmanaged<CFString>?

    private static let frontmostFn: FrontmostFn? = {
        let path = "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices"
        guard let handle = dlopen(path, RTLD_NOW) else { return nil }
        guard let sym = dlsym(handle, "SBSCopyFrontmostApplicationDisplayIdentifier") else { return nil }
        return unsafeBitCast(sym, to: FrontmostFn.self)
    }()

    private static let busyLock = NSLock()
    private static var busy = false

    /// 带超时的前台查询：函数本身是同步 XPC，SpringBoard 忙的时候会长时间
    /// 不返回。放到全局队列 + 信号量超时，超时返回 nil，调用方继续跑。
    static func frontmostBundle(timeout: TimeInterval = 0.8) -> String? {
        // iOS 18：SBS 符号还在但 XPC 返回 nil，必须靠 FBS 布局监视兜底。
        LaraBridge.uu_startLayoutMonitor()
        if let fn = frontmostFn {
            busyLock.lock()
            if !busy {
                busy = true
                busyLock.unlock()
                let sem = DispatchSemaphore(value: 0)
                var result: String?
                DispatchQueue.global(qos: .utility).async {
                    if let value = fn() {
                        result = value.takeRetainedValue() as String
                    }
                    busyLock.lock()
                    busy = false
                    busyLock.unlock()
                    sem.signal()
                }
                if sem.wait(timeout: .now() + timeout) != .timedOut,
                   let raw = result, !raw.isEmpty {
                    return raw
                }
            } else {
                busyLock.unlock()
            }
        }
        if let fbs = LaraBridge.uu_frontBundleFromLayout(), !fbs.isEmpty {
            return fbs
        }
        return nil
    }

    /// 只认原始前台 bundle。取不到时默认 false —— 不能用「进程存在」兜底，
    /// 否则用户退回桌面、游戏被挂起但进程还在，绘制会挂到桌面上。
    static func isTargetFrontmost(raw: String?, bundle: String?, proc: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        // bundle 允许写成逗号分隔的多值：同一款游戏在不同渠道/版本下 bundle id
        // 不一样（王者荣耀本机是 com.tencent.smoba，App Store 版是
        // com.tencent.tmgp.sgame），只认一个值会让闸门永远打不开。
        if let bundle, !bundle.isEmpty {
            for one in bundle.split(separator: ",") {
                if raw == one.trimmingCharacters(in: .whitespaces) { return true }
            }
        }
        // 少数系统版本返回的是 display name / 进程名，按进程名再比一次。
        if let proc, !proc.isEmpty, raw == proc { return true }
        return false
    }
}
