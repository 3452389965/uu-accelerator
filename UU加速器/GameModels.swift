import Foundation
import SwiftUI

// MARK: - 游戏数据

struct Game: Identifiable, Equatable {
    let id: String
    let name: String
    let promoTitle: String
    let subtitle: String
    let tags: [String]
    let icon: String
    let promo: String

    static let all: [Game] = [
        .init(id: "wzry", name: "王者荣耀", promoTitle: "王者荣耀",
              subtitle: "月照长安 · S45 新赛季开启", tags: ["国服", "MOBA", "竞技"],
              icon: "wzry", promo: "promo_wzry"),
        .init(id: "hpjy", name: "和平精英", promoTitle: "和平精英",
              subtitle: "战术竞技，百人空降", tags: ["国服", "射击", "竞技"],
              icon: "hpjy", promo: "promo_hpjy"),
        .init(id: "sjxd", name: "三角洲", promoTitle: "三角洲行动",
              subtitle: "战术射击，硬核出击", tags: ["国服", "射击", "战术"],
              icon: "sjxd", promo: "promo_sjxd"),
        .init(id: "wwqy", name: "无畏契约", promoTitle: "无畏契约：源能行动",
              subtitle: "潮流射击，一瞬即炸", tags: ["国服", "射击", "竞技"],
              icon: "wwqy", promo: "promo_wwqy")
    ]
}

// MARK: - 执行链阶段（对齐《UU加速器_执行逻辑与技术栈.md》§2）

/// 加速按钮按下后的六阶段状态机。进度绑定真实回调，不是定时器动画。
enum AccelStage: Int, CaseIterable {
    case idle = 0
    case startingBackend = 1       // 8%
    case kernelReady = 2           // 45%
    case installingOverlay = 3     // 62%
    case launchingTargetApp = 4    // 86%
    case completed = 5             // 100%

    /// 对应执行链的进度百分比。
    var progress: Int {
        switch self {
        case .idle:              return 0
        case .startingBackend:   return 8
        case .kernelReady:       return 45
        case .installingOverlay: return 62
        case .launchingTargetApp: return 86
        case .completed:         return 100
        }
    }

    /// 阶段名，与文档状态枚举一一对应。
    var name: String {
        switch self {
        case .idle:               return "Idle"
        case .startingBackend:    return "StartingBackend"
        case .kernelReady:        return "KernelReady"
        case .installingOverlay:  return "InstallingOverlay"
        case .launchingTargetApp: return "LaunchingTargetApp"
        case .completed:          return "Completed"
        }
    }

    /// 连接中：内核初始化到拉起游戏之间，按钮不可重复点击。
    var isConnecting: Bool {
        self == .startingBackend || self == .kernelReady ||
        self == .installingOverlay || self == .launchingTargetApp
    }
}

// MARK: - 执行链驱动协议

/// 加速按钮的驱动源。UI 只认这个协议，接真实内核时替换实现即可，不动 UI。
protocol ExecutionChainDriving: AnyObject {
    /// 启动一条加速链，每个阶段通过 onStage 回调 (game, stage, 可选提示)。
    func start(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void)
    /// 停止/回滚一条加速链。
    func stop(game: Game)
}

// MARK: - 模拟驱动（当前默认）

/// 用六阶段时序替代原来的单点 0.5s 定时器，让 UI 提前跑在真实状态机上。
/// 将来接入内核时，换成 KernelChainDriver 即可，AppState 与 UI 无需改动。
final class SimulatedChainDriver: ExecutionChainDriving {
    private var works: [String: [DispatchWorkItem]] = [:]

    /// (阶段, 相对启动时刻的延迟秒数, 该阶段 toast 提示)
    private let schedule: [(AccelStage, TimeInterval, String?)] = [
        (.startingBackend,   0.05, nil),
        (.kernelReady,       0.25, "内核就绪"),
        (.installingOverlay, 0.45, "悬浮层已挂载"),
        (.launchingTargetApp,0.65, "正在拉起游戏"),
        (.completed,         0.85, nil)
    ]

    func start(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void) {
        stop(game: game)
        var items: [DispatchWorkItem] = []
        for (stage, delay, message) in schedule {
            let work = DispatchWorkItem { onStage(game, stage, message) }
            items.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        works[game.id] = items
    }

    func stop(game: Game) {
        works[game.id]?.forEach { $0.cancel() }
        works.removeValue(forKey: game.id)
    }
}

// MARK: - 内核桥接协议（预留接口，待 ObjC 桥接目标纳入工程）

/// Objective-C 侧 KXPBridge 需要实现的接口。当前工程尚未引入该桥接目标，
/// 因此 AppState 默认用 SimulatedChainDriver；桥接就绪后注入 KernelChainDriver 即可。
protocol KernelBridging: AnyObject {
    var isAvailable: Bool { get }
    func bootstrap(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void)
    func terminate(game: Game)
}

/// 真实内核驱动：把六阶段状态机交给 ObjC 侧的 KXPBridge 驱动。
/// 阶段映射：StartingBackend/KernelReady→bootstrap，InstallingOverlay→挂悬浮层，
/// LaunchingTargetApp→openURL 拉起游戏，Completed→服务就绪。
final class KernelChainDriver: ExecutionChainDriving {
    private let bridge: KernelBridging

    init(bridge: KernelBridging) {
        self.bridge = bridge
    }

    func start(game: Game, onStage: @escaping (Game, AccelStage, String?) -> Void) {
        bridge.bootstrap(game: game, onStage: onStage)
    }

    func stop(game: Game) {
        bridge.terminate(game: game)
    }
}

// MARK: - 全局状态

final class AppState: ObservableObject {
    @Published private(set) var stages: [String: AccelStage] = [:]
    @Published private(set) var toast: String? = nil
    /// 当前驱动源是否为真实内核（UI 可据此显示「内核加速」标识）。
    @Published private(set) var isKernelBacked: Bool = false

    private var driver: ExecutionChainDriving
    private var toastWork: DispatchWorkItem?

    init(driver: ExecutionChainDriving? = nil) {
        if let driver = driver {
            self.driver = driver
        } else {
            // AX 技术栈：lara 源码已静态编入 App，无需动态 dylib 探测。
            // 只有显式 UU_SIMULATE=1 时才回退模拟链（UI 演示用）。
            let simulate = ProcessInfo.processInfo.environment["UU_SIMULATE"] == "1"
            self.driver = simulate ? SimulatedChainDriver() : UUChainDriver()
        }
        self.isKernelBacked = (self.driver as? UUChainDriver) != nil
    }

    /// 注入真实内核驱动；调用后加速按钮改由内核链驱动。
    func useKernelDriver(_ chainDriver: ExecutionChainDriving) {
        driver = chainDriver
        isKernelBacked = true
    }

    // MARK: UI 取值（保持原接口，ContentView 无需改动）

    func stage(for id: String) -> AccelStage {
        stages[id] ?? .idle
    }

    func progress(for id: String) -> Int {
        stage(for: id).progress
    }

    func isPending(_ id: String) -> Bool {
        stage(for: id).isConnecting
    }

    func label(for id: String) -> String {
        switch stage(for: id) {
        case .idle:      return "加速"
        case .completed: return "加速中"
        default:         return "连接中"
        }
    }

    func foreground(for id: String) -> Color {
        switch stage(for: id) {
        case .idle:      return Color(hex: "#12a9b8")
        case .completed: return Color(hex: "#2e9a55")
        default:         return Color(hex: "#8b9aa1")
        }
    }

    func background(for id: String) -> Color {
        switch stage(for: id) {
        case .idle:      return Color(hex: "#e4f7f8")
        case .completed: return Color(hex: "#e5f7ea")
        default:         return Color(hex: "#f0f4f6")
        }
    }

    // MARK: 交互

    func toggle(_ game: Game) {
        let current = stage(for: game.id)
        if current == .idle {
            driver.start(game: game) { [weak self] game, stage, message in
                guard let self = self else { return }
                self.stages[game.id] = stage
                if let message = message {
                    // 执行链给出的 message 不含游戏名；统一在这里追加一次。
                    self.showToast("\(message) · \(game.name)")
                } else if stage == .startingBackend {
                    self.showToast("正在连接 · \(game.name)")
                } else if stage == .completed {
                    self.showToast("加速已就绪 · \(game.name)")
                }
            }
        } else {
            driver.stop(game: game)
            stages[game.id] = .idle
            showToast("已停止加速 · \(game.name)")
        }
    }

    func showToast(_ message: String) {
        toast = message
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}
