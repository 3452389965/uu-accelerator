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
            // AX 1.6.0 同款整块面板：SpringBoard 只回传点击坐标，命中/重绘都在 App 侧。
            overlay?.panelPointHandler = { [weak self] point in
                guard let self else { return }
                let run = { [weak self] in
                    guard let self else { return }
                    self.overlayLock.lock()
                    let ov = self._overlay
                    self.overlayLock.unlock()
                    guard let ov else { return }
                    let hit = UUControlPanel.shared.handleTap(point)
                    switch hit {
                    case .none:
                        break
                    case .exit:
                        UULOG(.info, "[UU-PANEL]", "exit hud tapped")
                        self.collapsePanelInline()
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
            if next { pushPanelTexture(overlay) }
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
        case capture
        case exit
        case none
    }

    private(set) var page: Page = .draw
    private(set) var advTab = 0
    private(set) var themeIndex = 0
    private(set) var captureOff = true

    private(set) var toggles: [String: Bool] = [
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

    private let navNames = ["绘制功能", "进阶功能", "设置功能", "版本说明", "主题设置"]
    private let section1 = ["小地图绘制", "小地图血量", "小地图回城", "小地图野怪", "小地图兵线"]
    private let section2 = ["召唤师技能", "大地图射线", "大地图方框", "大地图头像"]
    private let sliderNames = ["技能大小", "技能位置 X", "技能位置 Y", "地图大小", "地图位置"]
    private let themeNames = ["蓝", "紫", "青", "绿", "橙", "红", "粉"]

    // 配色（与 AX 1.6.0 截图取色一致）
    private let cBg = UIColor(red: 0.051, green: 0.051, blue: 0.071, alpha: 1)
    private let cSide = UIColor(red: 0.063, green: 0.063, blue: 0.094, alpha: 1)
    private let cCard = UIColor(red: 0.086, green: 0.086, blue: 0.122, alpha: 1)
    private let cCardBd = UIColor(red: 0.165, green: 0.165, blue: 0.227, alpha: 1)
    private let cPill = UIColor(red: 0.118, green: 0.102, blue: 0.173, alpha: 1)
    private let cPillBd = UIColor(red: 0.376, green: 0.282, blue: 0.784, alpha: 1)
    private let cText = UIColor(red: 0.910, green: 0.910, blue: 0.949, alpha: 1)
    private let cSub = UIColor(red: 0.588, green: 0.588, blue: 0.667, alpha: 1)
    private let cAcc = UIColor(red: 0.486, green: 0.361, blue: 1.0, alpha: 1)
    private let cRed = UIColor(red: 1.0, green: 0.302, blue: 0.416, alpha: 1)
    private let themeColors: [UIColor] = [
        UIColor(red: 0.235, green: 0.470, blue: 1.0, alpha: 1),
        UIColor(red: 0.549, green: 0.353, blue: 1.0, alpha: 1),
        UIColor(red: 0.235, green: 0.784, blue: 0.863, alpha: 1),
        UIColor(red: 0.275, green: 0.784, blue: 0.510, alpha: 1),
        UIColor(red: 0.941, green: 0.588, blue: 0.235, alpha: 1),
        UIColor(red: 0.922, green: 0.314, blue: 0.353, alpha: 1),
        UIColor(red: 0.941, green: 0.470, blue: 0.745, alpha: 1),
    ]

    // MARK: 命中测试

    /// 返回本次命中的控件；调用方按 .exit / .capture 做副作用，其余按需重绘。
    func handleTap(_ p: CGPoint) -> Hit {
        let h = hit(p)
        switch h {
        case .nav(let target):
            guard target != page else { return .none }
            page = target
        case .toggle(let key):
            guard let v = toggles[key] else { return .none }
            toggles[key] = !v
            UULOG(.info, "[UU-PANEL]", "toggle %@ = %d", key, toggles[key] == true ? 1 : 0)
        case .tab(let i):
            guard advTab != i else { return .none }
            advTab = i
        case .theme(let i):
            themeIndex = i
        case .slider(let key, let ratio):
            guard let old = values[key] else { return .none }
            let span: CGFloat = key.hasPrefix("技能位置") ? 400 : (key == "地图大小" ? 200 : 60)
            let nv = (ratio * span).rounded()
            values[key] = nv
            UULOG(.info, "[UU-PANEL]", "slider %@ %.2f -> %.0f (old %.0f)", key, ratio, nv, old)
        case .capture:
            captureOff.toggle()
            UULOG(.info, "[UU-PANEL]", "capture off=%d", captureOff ? 1 : 0)
        case .exit, .none:
            return h
        }
        return h
    }

    private func hit(_ p: CGPoint) -> Hit {
        // 侧栏
        for i in 0..<navNames.count {
            let y = 78 + CGFloat(i) * 38
            if CGRect(x: 8, y: y, width: 90, height: 30).contains(p) {
                return .nav(Page(rawValue: i) ?? .draw)
            }
        }
        // 底栏
        if CGRect(x: 390, y: 322, width: 90, height: 28).contains(p) { return .capture }
        if CGRect(x: 488, y: 322, width: 58, height: 28).contains(p) { return .exit }

        switch page {
        case .draw:
            if let k = pillHit(p, names: section1, y0: 44) { return .toggle(k) }
            if let k = pillHit(p, names: section2, y0: 220) { return .toggle(k) }
        case .advanced:
            if CGRect(x: 116, y: 12, width: 214, height: 32).contains(p) { return .tab(0) }
            if CGRect(x: 332, y: 12, width: 214, height: 32).contains(p) { return .tab(1) }
            if CGRect(x: 128, y: 70, width: 400, height: 34).contains(p) { return .toggle("斩杀敌人") }
            if CGRect(x: 150, y: 176, width: 140, height: 28).contains(p) { return .tab(2) }
        case .settings:
            for (i, name) in sliderNames.enumerated() {
                let y = 18 + CGFloat(i) * 58
                if CGRect(x: 128, y: y + 26, width: 362, height: 16).contains(p) {
                    return .slider(name, max(0, min(1, (p.x - 128) / 362)))
                }
            }
        case .theme:
            for i in 0..<themeNames.count {
                let x = 128 + CGFloat(i % 4) * 100
                let y = 40 + CGFloat(i / 4) * 34
                if CGRect(x: x, y: y, width: 88, height: 28).contains(p) {
                    return .theme(i)
                }
            }
            let rows: [(String, CGFloat)] = [("色相", 120), ("饱和度", 166), ("亮度", 212)]
            for (name, y) in rows where CGRect(x: 128, y: y + 22, width: 372, height: 16).contains(p) {
                return .slider(name, max(0, min(1, (p.x - 128) / 372)))
            }
        case .about:
            if CGRect(x: 128, y: 128, width: 140, height: 28).contains(p) { return .tab(3) }
        }
        return .none
    }

    private func pillHit(_ p: CGPoint, names: [String], y0: CGFloat) -> String? {
        for (i, name) in names.enumerated() {
            let col = i % 2, row = i / 2
            let r = CGRect(x: 128 + CGFloat(col) * 212, y: y0 + CGFloat(row) * 34, width: 200, height: 28)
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
        let W: CGFloat = 557, H: CGFloat = 360
        cg.setShouldAntialias(true)

        // 外框
        fill(cg, CGRect(x: 0, y: 0, width: W, height: H), radius: 14, color: cBg)
        stroke(cg, CGRect(x: 0.5, y: 0.5, width: W - 1, height: H - 1), radius: 14, color: UIColor(red: 0.227, green: 0.227, blue: 0.306, alpha: 1))

        // 侧栏
        let side = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 106, height: H), byRoundingCorners: [.topLeft, .bottomLeft], cornerRadii: CGSize(width: 14, height: 14))
        cSide.setFill(); side.fill()

        // logo
        fill(cg, CGRect(x: 14, y: 14, width: 40, height: 40), radius: 10, color: cAcc)
        text(cg, "UU", CGPoint(x: 34, y: 34), 13, .white, bold: true, center: true)
        text(cg, "UU 加速器", CGPoint(x: 62, y: 16), 11, cText, bold: true)
        text(cg, "CONTROL", CGPoint(x: 62, y: 33), 7, cSub)

        // 导航
        for (i, name) in navNames.enumerated() {
            let y = 78 + CGFloat(i) * 38
            let on = i == page.rawValue
            if on {
                fill(cg, CGRect(x: 8, y: y, width: 90, height: 30), radius: 8, color: UIColor(red: 0.227, green: 0.165, blue: 0.470, alpha: 1))
                stroke(cg, CGRect(x: 8.5, y: y + 0.5, width: 89, height: 29), radius: 8, color: cPillBd)
                fill(cg, CGRect(x: 8, y: y + 6, width: 3, height: 18), radius: 1.5, color: cAcc)
            }
            text(cg, name, CGPoint(x: 26, y: y + 15), 9.5, on ? cText : cSub, bold: on, centerY: true)
        }
        text(cg, "VERSION 1.6.0", CGPoint(x: 14, y: 330), 7, UIColor(red: 0.431, green: 0.431, blue: 0.510, alpha: 1))

        // 底栏
        cg.setFillColor(UIColor(red: 0.063, green: 0.063, blue: 0.094, alpha: 1).cgColor)
        cg.fill(CGRect(x: 0, y: 312, width: W, height: H - 312))
        cg.setStrokeColor(UIColor(red: 0.157, green: 0.157, blue: 0.220, alpha: 1).cgColor)
        cg.setLineWidth(0.5)
        cg.move(to: CGPoint(x: 0, y: 312)); cg.addLine(to: CGPoint(x: W, y: 312)); cg.strokePath()
        text(cg, "UU 加速器 · CONTROL PANEL", CGPoint(x: 14, y: 336), 7.5, cSub, centerY: true)
        fill(cg, CGRect(x: 390, y: 322, width: 90, height: 28), radius: 6, color: UIColor(red: 0.133, green: 0.133, blue: 0.180, alpha: 1))
        stroke(cg, CGRect(x: 390.5, y: 322.5, width: 89, height: 27), radius: 6, color: UIColor(red: 0.275, green: 0.275, blue: 0.361, alpha: 1))
        text(cg, captureOff ? "过直播-关" : "过直播-开", CGPoint(x: 435, y: 336), 9, cText, center: true, centerY: true)
        fill(cg, CGRect(x: 488, y: 322, width: 58, height: 28), radius: 6, color: UIColor(red: 0.157, green: 0.071, blue: 0.102, alpha: 1))
        stroke(cg, CGRect(x: 488.5, y: 322.5, width: 57, height: 27), radius: 6, color: UIColor(red: 0.471, green: 0.157, blue: 0.235, alpha: 1))
        text(cg, "退出 HUD", CGPoint(x: 517, y: 336), 9, cRed, center: true, centerY: true)

        switch page {
        case .draw:     drawDrawPage(cg)
        case .advanced: drawAdvancedPage(cg)
        case .settings: drawSettingsPage(cg)
        case .about:    drawAboutPage(cg)
        case .theme:    drawThemePage(cg)
        }
    }

    private func drawDrawPage(_ cg: CGContext) {
        section(cg, CGRect(x: 116, y: 12, width: 430, height: 164), "小地图")
        for (i, name) in section1.enumerated() {
            pill(cg, 128 + CGFloat(i % 2) * 212, 44 + CGFloat(i / 2) * 34, name)
        }
        section(cg, CGRect(x: 116, y: 188, width: 430, height: 112), "大地图 / 其它")
        for (i, name) in section2.enumerated() {
            pill(cg, 128 + CGFloat(i % 2) * 212, 220 + CGFloat(i / 2) * 34, name)
        }
    }

    private func drawAdvancedPage(_ cg: CGContext) {
        let tabs = ["自动功能", "人物视野"]
        for i in 0..<2 {
            let x = 116 + CGFloat(i) * 216
            fill(cg, CGRect(x: x, y: 12, width: 214, height: 32), radius: 8, color: advTab == i ? cAcc : UIColor(red: 0.102, green: 0.102, blue: 0.141, alpha: 1))
            if advTab != i { stroke(cg, CGRect(x: x + 0.5, y: 12.5, width: 213, height: 31), radius: 8, color: UIColor(red: 0.196, green: 0.196, blue: 0.259, alpha: 1)) }
            text(cg, tabs[i], CGPoint(x: x + 107, y: 28), 9.5, advTab == i ? .white : cSub, bold: advTab == i, center: true, centerY: true)
        }
        if advTab == 0 {
            fill(cg, CGRect(x: 116, y: 56, width: 430, height: 60), radius: 10, color: cCard)
            stroke(cg, CGRect(x: 116.5, y: 56.5, width: 429, height: 59), radius: 10, color: UIColor(red: 0.431, green: 0.235, blue: 0.275, alpha: 1))
            checkbox(cg, CGPoint(x: 128, y: 70), toggles["斩杀敌人"] == true)
            text(cg, "斩杀敌人", CGPoint(x: 150, y: 70), 10, cText, bold: true)
            text(cg, "精准自动计算血量并给敌人最终一击", CGPoint(x: 150, y: 88), 8, cSub)
            fill(cg, CGRect(x: 116, y: 128, width: 430, height: 92), radius: 10, color: cCard)
            stroke(cg, CGRect(x: 116.5, y: 128.5, width: 429, height: 91), radius: 10, color: cCardBd)
            text(cg, "斩杀坐标设置", CGPoint(x: 150, y: 142), 10, cText, bold: true)
            text(cg, "点击屏幕记录终结位置", CGPoint(x: 150, y: 160), 8, cSub)
            fill(cg, CGRect(x: 150, y: 176, width: 140, height: 28), radius: 7, color: cAcc)
            text(cg, "设置坐标", CGPoint(x: 220, y: 190), 9, .white, bold: true, center: true, centerY: true)
            fill(cg, CGRect(x: 296, y: 176, width: 234, height: 28), radius: 7, color: UIColor(red: 0.094, green: 0.094, blue: 0.133, alpha: 1))
            stroke(cg, CGRect(x: 296.5, y: 176.5, width: 233, height: 27), radius: 7, color: UIColor(red: 0.235, green: 0.235, blue: 0.306, alpha: 1))
            text(cg, "未设置", CGPoint(x: 413, y: 190), 9, cSub, center: true, centerY: true)
        } else {
            let items = ["自身视野暴露点(兵线)", "自身视野暴露点(敌人)"]
            for (i, name) in items.enumerated() {
                let x = 128 + CGFloat(i) * 216
                fill(cg, CGRect(x: x, y: 60, width: 200, height: 44), radius: 8, color: cCard)
                stroke(cg, CGRect(x: x + 0.5, y: 60.5, width: 199, height: 43), radius: 8, color: cCardBd)
                checkbox(cg, CGPoint(x: x + 10, y: 72), toggles[name] == true)
                text(cg, name, CGPoint(x: x + 32, y: 72), 9, cText)
            }
            fill(cg, CGRect(x: 116, y: 128, width: 430, height: 92), radius: 10, color: cCard)
            stroke(cg, CGRect(x: 116.5, y: 128.5, width: 429, height: 91), radius: 10, color: cCardBd)
            checkbox(cg, CGPoint(x: 128, y: 142), toggles["小地图敌人视野"] == true)
            text(cg, "小地图敌人视野", CGPoint(x: 150, y: 142), 10, cText, bold: true)
            text(cg, "头像亮表示暴露视野，头像暗表示处于视野盲区", CGPoint(x: 150, y: 168), 8, cSub)
        }
    }

    private func drawSettingsPage(_ cg: CGContext) {
        for (i, name) in sliderNames.enumerated() {
            let y = 18 + CGFloat(i) * 58
            fill(cg, CGRect(x: 116, y: y, width: 430, height: 50), radius: 9, color: cCard)
            stroke(cg, CGRect(x: 116.5, y: y + 0.5, width: 429, height: 49), radius: 9, color: cCardBd)
            text(cg, name, CGPoint(x: 128, y: y + 10), 9.5, cText, bold: true)
            fill(cg, CGRect(x: 500, y: y + 8, width: 36, height: 18), radius: 5, color: UIColor(red: 0.133, green: 0.118, blue: 0.212, alpha: 1))
            stroke(cg, CGRect(x: 500.5, y: y + 8.5, width: 35, height: 17), radius: 5, color: cPillBd)
            text(cg, String(format: "%.0f", values[name] ?? 0), CGPoint(x: 518, y: y + 17), 8.5, cText, center: true, centerY: true)
            slider(cg, x: 128, y: y + 34, w: 362, ratio: ratio(for: name))
        }
    }

    private func drawAboutPage(_ cg: CGContext) {
        fill(cg, CGRect(x: 116, y: 12, width: 430, height: 288), radius: 10, color: cCard)
        stroke(cg, CGRect(x: 116.5, y: 12.5, width: 429, height: 287), radius: 10, color: cCardBd)
        text(cg, "UU 加速器  v1.6.0", CGPoint(x: 128, y: 28), 11, cText, bold: true)
        let lines = ["本版本采用独立卡密认证", "请输入有效卡密完成激活", "首次激活后开始计算有效期", "一张卡密仅限一台设备使用"]
        for (i, line) in lines.enumerated() {
            text(cg, line, CGPoint(x: 128, y: 52 + CGFloat(i) * 16), 9, cSub)
        }
        fill(cg, CGRect(x: 128, y: 128, width: 140, height: 28), radius: 7, color: cAcc)
        text(cg, "我已了解", CGPoint(x: 198, y: 142), 9, .white, bold: true, center: true, centerY: true)
    }

    private func drawThemePage(_ cg: CGContext) {
        fill(cg, CGRect(x: 116, y: 12, width: 430, height: 288), radius: 10, color: cCard)
        stroke(cg, CGRect(x: 116.5, y: 12.5, width: 429, height: 287), radius: 10, color: cCardBd)
        text(cg, "菜单主题", CGPoint(x: 128, y: 22), 10.5, cText, bold: true)
        for (i, name) in themeNames.enumerated() {
            let x = 128 + CGFloat(i % 4) * 100
            let y = 40 + CGFloat(i / 4) * 34
            fill(cg, CGRect(x: x, y: y, width: 88, height: 28), radius: 7, color: themeColors[i])
            if i == themeIndex {
                stroke(cg, CGRect(x: x + 1, y: y + 1, width: 86, height: 26), radius: 6, color: .white, width: 1.5)
            }
            text(cg, name, CGPoint(x: x + 44, y: y + 14), 9, .white, bold: true, center: true, centerY: true)
        }
        let rows: [(String, String, CGFloat)] = [("色相", "230°", 0.64), ("饱和度", "60%", 0.60), ("亮度", "95%", 0.95)]
        for (i, row) in rows.enumerated() {
            let y = 120 + CGFloat(i) * 46
            text(cg, row.0, CGPoint(x: 128, y: y + 6), 9, cText)
            text(cg, row.1, CGPoint(x: 200, y: y + 6), 8.5, cSub)
            slider(cg, x: 128, y: y + 26, w: 372, ratio: row.2)
        }
        fill(cg, CGRect(x: 128, y: 262, width: 172, height: 28), radius: 7, color: UIColor(red: 0.133, green: 0.118, blue: 0.212, alpha: 1))
        stroke(cg, CGRect(x: 128.5, y: 262.5, width: 171, height: 27), radius: 7, color: cPillBd)
        text(cg, "恢复默认蓝色", CGPoint(x: 214, y: 276), 9, cText, center: true, centerY: true)
    }

    private func ratio(for name: String) -> CGFloat {
        let v = values[name] ?? 0
        let span: CGFloat = name.hasPrefix("技能位置") ? 400 : (name == "地图大小" ? 200 : 60)
        return max(0, min(1, v / span))
    }

    // MARK: 绘制原语

    private func fill(_ cg: CGContext, _ r: CGRect, radius: CGFloat, color: UIColor) {
        let p = UIBezierPath(roundedRect: r, cornerRadius: radius)
        color.setFill(); p.fill()
    }

    private func stroke(_ cg: CGContext, _ r: CGRect, radius: CGFloat, color: UIColor, width: CGFloat = 1) {
        let p = UIBezierPath(roundedRect: r, cornerRadius: radius)
        color.setStroke(); p.lineWidth = width; p.stroke()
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
        fill(cg, r, radius: 10, color: cCard)
        stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 10, color: cCardBd)
        text(cg, title, CGPoint(x: r.minX + 12, y: r.minY + 10), 10.5, cText, bold: true)
    }

    private func pill(_ cg: CGContext, _ x: CGFloat, _ y: CGFloat, _ name: String) {
        let on = toggles[name] == true
        fill(cg, CGRect(x: x, y: y, width: 200, height: 28), radius: 7, color: cPill)
        stroke(cg, CGRect(x: x + 0.5, y: y + 0.5, width: 199, height: 27), radius: 7,
               color: on ? cPillBd : UIColor(red: 0.235, green: 0.220, blue: 0.314, alpha: 1))
        checkbox(cg, CGPoint(x: x + 8, y: y + 7), on)
        text(cg, name, CGPoint(x: x + 28, y: y + 14), 9, cText, centerY: true)
    }

    private func checkbox(_ cg: CGContext, _ p: CGPoint, _ on: Bool) {
        let r = CGRect(x: p.x, y: p.y, width: 14, height: 14)
        if on {
            fill(cg, r, radius: 3, color: UIColor(red: 0.275, green: 0.204, blue: 0.588, alpha: 1))
            stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 3, color: cAcc)
            let check = UIBezierPath()
            check.move(to: CGPoint(x: p.x + 3, y: p.y + 7))
            check.addLine(to: CGPoint(x: p.x + 6, y: p.y + 10.5))
            check.addLine(to: CGPoint(x: p.x + 11, y: p.y + 4))
            UIColor.white.setStroke(); check.lineWidth = 1.6; check.stroke()
        } else {
            stroke(cg, r.insetBy(dx: 0.5, dy: 0.5), radius: 3, color: UIColor(red: 0.353, green: 0.353, blue: 0.431, alpha: 1))
        }
    }

    private func slider(_ cg: CGContext, x: CGFloat, y: CGFloat, w: CGFloat, ratio: CGFloat) {
        fill(cg, CGRect(x: x, y: y, width: w, height: 4), radius: 2, color: UIColor(red: 0.173, green: 0.157, blue: 0.259, alpha: 1))
        fill(cg, CGRect(x: x, y: y, width: max(4, w * ratio), height: 4), radius: 2, color: cAcc)
        let cx = x + w * ratio
        let knob = CGRect(x: cx - 6, y: y - 5, width: 12, height: 12)
        UIColor(red: 0.941, green: 0.941, blue: 1, alpha: 1).setFill()
        UIBezierPath(ovalIn: knob).fill()
    }
}
