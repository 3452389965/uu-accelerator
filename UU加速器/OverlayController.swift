import Foundation
import Darwin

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
    private var _lastToggleAt: TimeInterval = 0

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

        // 看门狗不再走 SpringBoard 主 runloop（那条路要 NSInvocation + 主线程派发，
        // 在锁屏/转场时会拖死整条通道）。存活信号改由 lease 端口下发，
        // 窗口自愈由下一次 install 的 cleanupStaleWindows 兜底。
    }

    private func pollTick() {
        overlayLock.lock()
        let overlay = _overlay
        overlayLock.unlock()
        overlay?.poll()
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
        } else {
            UULOG(.warn, "[UU-WIN]", "panel toggle failed expanded=%d", next ? 1 : 0)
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
