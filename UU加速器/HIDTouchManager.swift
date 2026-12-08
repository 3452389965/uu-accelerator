import Foundation
import UIKit
import Darwin

// 宿主 → App 的触摸坐标消息（与 HUDSpringBoard.m 的 uu_touch_msg 对齐）。
private struct UUTouchMsg {
    var header: mach_msg_header_t
    var phase: UInt32
    var x: Double
    var y: Double
}

// MARK: - 触摸交互（文档 §14 / §15 / §27A.5）
//
// iOS 常规 App 无法注册 BKSHIDEventRegisterEventCallback（私有 API + entitlement 门槛），
// 本工程采用文档允许的简化路径：
//   SpringBoard 侧手势桥（RemoteCall 安装）接收真实手指事件，
//   坐标来自 UIKit finger 路径，等价于 finger-child 取坐标；
//   App 侧本管理器维护 DOWN→Tracking→Dragging→UP 状态机与阈值判定，
//   moveHandler/tapHandler 在主线程直连窗口移动与面板切换。
//
// 关键握手（原实现缺失，导致真手指事件永远到不了 App）：
//   1) App 先 allocate RECEIVE right 并 bootstrap_register 为 "touch.sink"；
//   2) 宿主 dylib 构造 phase=0/1/2 消息发到该 sink；
//   3) App 侧 DispatchSource.makeMachReceiveSource 在主队列消费。
//
// 阈值严格按 §14.2：tap 半径 28pt、死区 3pt、tap slop 10pt、长按 0.5s。

enum UUTouchPhase {
    case idle, tracking, dragging
}

final class HIDTouchManager {

    static let shared = HIDTouchManager()

    private let kTapRadius: CGFloat = 28.0
    private let kDragDeadzone: CGFloat = 3.0
    private let kTapSlop: CGFloat = 10.0
    private let kLongPress: TimeInterval = 0.5

    private let touchQueue = DispatchQueue(label: "com.yourteam.uuapp.hid.touch", qos: .userInteractive)

    private var phase: UUTouchPhase = .idle
    private var downPoint: CGPoint = .zero
    private var downTime: TimeInterval = 0
    private var currentPoint: CGPoint = .zero
    private var pointerWatchdog: DispatchWorkItem?

    private var sinkPort: mach_port_t = kUUNullPort
    private var touchSource: DispatchSourceMachReceive?

    private var centerProvider: (() -> CGPoint)?
    private var moveHandler: ((CGPoint) -> Void)?
    private var tapHandler: (() -> Void)?

    private var registeredOnce = false

    private init() {}

    var running: Bool { centerProvider != nil }

    /// §15 start 接口。返回 YES 仅表示注册流程完成，不代表收到有效事件。
    @discardableResult
    func start(centerProvider: @escaping () -> CGPoint,
               moveHandler: @escaping (CGPoint) -> Void,
               tapHandler: @escaping () -> Void) -> Bool {
        self.centerProvider = centerProvider
        self.moveHandler = moveHandler
        self.tapHandler = tapHandler

        if !registeredOnce {
            registeredOnce = true
            installSinkPort()
            UULOG(.info, "[UU-HID]", "REGISTER gen=1 once=1 rereg=0")
        } else {
            UULOG(.debug, "[UU-HID]", "REGISTER skipped sRegisteredOnce=1")
        }
        return true
    }

    func stop() {
        centerProvider = nil
        moveHandler = nil
        tapHandler = nil
        phase = .idle
        pointerWatchdog?.cancel()
        pointerWatchdog = nil
        touchSource?.cancel()
        touchSource = nil
        if sinkPort != kUUNullPort {
            bootstrap_register(bootstrap_port, "com.yourteam.uuapp.touch.sink", kUUNullPort)
            // RECEIVE right 由 touchSource 的 cancelHandler 释放，避免重复 decrement。
            sinkPort = kUUNullPort
        }
    }

    // MARK: - Mach sink 端口注册

    /// App 侧建立 RECEIVE right、生成 SEND right 并注册到 bootstrap。
    /// SpringBoard 侧手势桥会 bootstrap_look_up 该名字拿到 send right 并回传坐标。
    private func installSinkPort() {
        guard sinkPort == kUUNullPort else { return }

        var local = mach_port_t()
        var kr = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &local)
        guard kr == KERN_SUCCESS else {
            UULOG(.error, "[UU-HID]", "sink allocate failed kr=%d", kr)
            return
        }
        // 在本 task 内 send right 与 receive right 同名；MAKE_SEND 后注册 local 即可。
        kr = mach_port_insert_right(mach_task_self_, local, local, UInt32(MACH_MSG_TYPE_MAKE_SEND))
        guard kr == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_RECEIVE, -1)
            UULOG(.error, "[UU-HID]", "sink insert_right failed kr=%d", kr)
            return
        }
        kr = bootstrap_register(bootstrap_port, "com.yourteam.uuapp.touch.sink", local)
        guard kr == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_RECEIVE, -1)
            UULOG(.error, "[UU-HID]", "sink bootstrap_register failed kr=%d", kr)
            return
        }
        sinkPort = local

        let source = DispatchSource.makeMachReceiveSource(port: local, queue: touchQueue)
        source.setEventHandler { [weak self] in
            self?.drainMessages()
        }
        source.setCancelHandler {
            _ = mach_port_mod_refs(mach_task_self_, local, MACH_PORT_RIGHT_RECEIVE, -1)
        }
        source.resume()
        touchSource = source
        UULOG(.info, "[UU-HID]", "touch sink registered port=%d", local)
    }

    /// 一次唤醒可能对应多条消息，循环收干净；非 blocking（MACH_RCV_TIMEOUT=0）。
    private func drainMessages() {
        while true {
            var msg = UUTouchMsg(header: mach_msg_header_t(), phase: 0, x: 0, y: 0)
            let kr = withUnsafeMutablePointer(to: &msg) { ptr in
                ptr.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { hdr in
                    mach_msg(hdr, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                             UInt32(MemoryLayout<UUTouchMsg>.size), sinkPort, 0, kUUNullPort)
                }
            }
            guard kr == KERN_SUCCESS else { return }

            let point = CGPoint(x: msg.x, y: msg.y)
            switch msg.phase {
            case 0: DispatchQueue.main.async { self.handleDown(point) }
            case 1: DispatchQueue.main.async { self.handleMove(point) }
            case 2: DispatchQueue.main.async { self.handleUp(point) }
            default: break
            }
        }
    }

    // MARK: - 事件入口（由宿主手势桥接或测试调用）

    /// DOWN：命中球心半径才进入 Tracking。
    func handleDown(_ point: CGPoint) {
        guard point.isFinite else { return }
        let center = centerProvider?() ?? .zero
        let dx = point.x - center.x, dy = point.y - center.y
        guard hypot(dx, dy) < kTapRadius else {
            UULOG(.debug, "[UU-HID]", "DOWN outside radius pt=(%.1f,%.1f) center=(%.1f,%.1f)",
                  point.x, point.y, center.x, center.y)
            return
        }

        downPoint = point
        currentPoint = point
        downTime = Date().timeIntervalSince1970
        phase = .tracking
        UULOG(.debug, "[UU-HID]", "DOWN pt=(%.1f,%.1f)", point.x, point.y)

        // 0.3s watchdog：未配对 UP 强制结束（§14.3）。
        pointerWatchdog?.cancel()
        let watch = DispatchWorkItem { [weak self] in
            guard let self = self, self.phase != .idle else { return }
            UULOG(.warn, "[UU-HID]", "watchdog force end")
            self.phase = .idle
        }
        pointerWatchdog = watch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: watch)
    }

    /// MOVE：位移 > 3pt 进入 Dragging。
    func handleMove(_ point: CGPoint) {
        guard point.isFinite else { return }
        currentPoint = point
        guard phase != .idle else { return }

        let dx = point.x - downPoint.x, dy = point.y - downPoint.y
        if phase == .tracking && hypot(dx, dy) > kDragDeadzone {
            phase = .dragging
            pointerWatchdog?.cancel()
            UULOG(.debug, "[UU-HID]", "MOVE -> dragging")
        }
        if phase == .dragging {
            moveHandler?(point)
        }
    }

    /// UP：短按且位移小 → tap；长按忽略。无坐标回退 downPoint（§14.3）。
    func handleUp(_ point: CGPoint?) {
        pointerWatchdog?.cancel()
        guard phase != .idle else { return }
        let up = (point?.isFinite == true) ? point! : downPoint
        let elapsed = Date().timeIntervalSince1970 - downTime
        let dx = up.x - downPoint.x, dy = up.y - downPoint.y
        let distance = hypot(dx, dy)

        if phase == .tracking && elapsed < kLongPress && distance < kTapSlop {
            UULOG(.info, "[UU-HID]", "UP tap=1 dt=%.3f dist=%.1f", elapsed, distance)
            tapHandler?()
        } else {
            UULOG(.debug, "[UU-HID]", "UP tap=0 phase=%d dt=%.3f dist=%.1f",
                  phase == .idle ? 0 : (phase == .tracking ? 1 : 2), elapsed, distance)
        }
        phase = .idle
    }
}

private extension CGPoint {
    var isFinite: Bool { x.isFinite && y.isFinite }
}
