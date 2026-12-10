import SwiftUI
import Combine
import UIKit

@main
struct UU加速器App: App {
    init() {
        UULOG(.info, "[UU-APP]", "boot")
        // debug: UU_TAP="x,y,delay[;x,y,delay...]" -> synthesize taps at given delays
        if let tap = ProcessInfo.processInfo.environment["UU_TAP"], !tap.isEmpty {
            for item in tap.split(separator: ";") {
                let parts = item.split(separator: ",")
                guard parts.count >= 3,
                      let tx = Double(parts[0]), let ty = Double(parts[1]),
                      let delay = Double(parts[2]) else { continue }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    let ok = AXHIDTapAt(tx, ty)
                    UULOG(.info, "[UU-TAP]", "inject (%.0f,%.0f) ok=%d at %.0fs",
                          tx, ty, ok ? 1 : 0, delay)
                }
            }
        }
        // 音频 assertion 在加速链完成时启动（UUChainDriver.runChain），
        // 避免未加速时常驻播放；Info.plist 已声明 UIBackgroundModes=audio。
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    // 进后台：缩短远程调用下限到 500ms，并把上限收到 1.2s
                    //（文档 §7.3 / §27A.6 6.6）。旧实现只写 UserDefaults，
                    // RemoteCall 从不读取，等于没生效。
                    AXOverlay.setRemoteTimeoutFloorMs(500)
                    AXOverlay.setRemoteTimeoutCeilingMs(1200)
                    UULOG(.info, "[UU-APP]", "phase=background")
                    // 切后台不 teardown：拉起游戏后 UU 必然退后台，球必须留着。
                    // 真正的锁屏红线是「进程被杀」，交给 willTerminate 处理。
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    // App 即将终止：SpringBoard 侧 RemoteCall exception handler
                    // 依赖本进程 reply，进程一死 CoverSheet 转场会卡死 → 锁屏。
                    // 这里同步销毁通道，避免把悬空 RC 留给 SpringBoard。
                    UULOG(.info, "[UU-APP]", "willTerminate safe teardown")
                    UUChainDriver.shared.safeTeardownForBackground()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    // 回前台：恢复 10s 下限；安装窗口内不要清掉 OverlayController
                    // 设的 2.5s 上限，否则宿主失联又会退回逐个 10s 超时。
                    AXOverlay.setRemoteTimeoutFloorMs(10000)
                    // 加速器前台常亮：默认 30s 自动锁屏会在 kernel/overlay 阶段把屏熄掉，
                    // 截图全黑、看不到球与绘制，误判成「安装失败」。
                    UIApplication.shared.isIdleTimerDisabled = true
                    let state = OverlayController.shared.state
                    if state != .binding && state != .installing {
                        AXOverlay.setRemoteTimeoutCeilingMs(0)
                    }
                    UULOG(.info, "[UU-APP]", "phase=active")
                }
        }
    }
}
