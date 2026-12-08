import SwiftUI
import Foundation

enum Tab: Hashable { case games, profile }

struct ContentView: View {
    @State private var tab: Tab = .games
    @StateObject private var state = AppState()

    var body: some View {
        ZStack(alignment: .bottom) {
            AmbientBackground()

            Group {
                if tab == .games {
                    GamesView(state: state)
                } else {
                    ProfileView(state: state)
                }
            }
            .padding(.bottom, 104)
            .animation(.easeInOut(duration: 0.25), value: tab)

            if let toast = state.toast {
                ToastView(message: toast)
                    .padding(.bottom, 112)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .animation(.easeOut(duration: 0.22), value: state.toast)
            }

            CustomTabBar(tab: $tab)
        }
        .onAppear(perform: consumeAutostartMarker)
    }

    /// 真机自动化测试入口：Documents/uu_autostart 存在时，读取游戏 id
    /// 并自动点一次「加速」，让 CI 安装后的验证不需要人工点按。
    /// 文件内容为空或未知 id 时使用第一张卡；读取后立即删除，避免下次误触发。
    private func consumeAutostartMarker() {
        // 首选环境变量入口：dvt launch --env UU_AUTOSTART=wzry。
        // Wi-Fi 下 house_arrest（apps push/pull）持续 Connection was terminated，
        // 写不进 Documents，所以装机后的自动化必须能从启动环境里拿目标。
        if let env = ProcessInfo.processInfo.environment["UU_AUTOSTART"] {
            let wanted = env.trimmingCharacters(in: .whitespacesAndNewlines)
            if !wanted.isEmpty {
                let game = Game.all.first(where: { $0.id == wanted }) ?? Game.all[0]
                UULOG(.info, "[UU-APP]", "autostart env game=%@", game.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    state.toggle(game)
                }
                return
            }
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let docs = docs else { return }
        let marker = docs.appendingPathComponent("uu_autostart")
        guard let raw = try? String(contentsOf: marker, encoding: .utf8) else { return }
        let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        try? FileManager.default.removeItem(at: marker)
        let game = Game.all.first(where: { $0.id == wanted }) ?? Game.all[0]
        UULOG(.info, "[UU-APP]", "autostart marker game=%@", game.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            state.toggle(game)
        }
    }
}

// MARK: - 背景

struct AmbientBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#fbfdfe"), Color(hex: "#f2f8fa"), Color(hex: "#eaf4f2")],
                startPoint: .top, endPoint: .bottom
            )
            Circle()
                .fill(Color(hex: "#bce9ef").opacity(0.45))
                .frame(width: 380, height: 380)
                .blur(radius: 80)
                .offset(x: -150, y: -260)
            Circle()
                .fill(Color(hex: "#d9f1b0").opacity(0.35))
                .frame(width: 360, height: 360)
                .blur(radius: 80)
                .offset(x: 170, y: 200)
        }
        .ignoresSafeArea()
    }
}

// MARK: - 游戏页

struct GamesView: View {
    @ObservedObject var state: AppState

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("游戏")
                        .font(.system(size: 26, weight: .heavy))
                        .tracking(-0.6)
                        .foregroundColor(Color(hex: "#16232a"))
                    Spacer()
                    Text("常玩的游戏，一键加速")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: "#8b9aa1"))
                }
                .padding(.top, 2)
                .padding(.bottom, 16)

                PromoCarousel()
                    .frame(height: 150)

                HStack(spacing: 6) {
                    Text("常玩游戏")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Color(hex: "#16232a"))
                    Spacer()
                }
                .padding(.top, 22)
                .padding(.bottom, 10)

                VStack(spacing: 0) {
                    ForEach(Array(Game.all.enumerated()), id: \.element.id) { index, game in
                        GameRow(game: game, rank: index + 1, state: state)
                        if index < Game.all.count - 1 {
                            Rectangle()
                                .fill(Color(hex: "#eef3f5"))
                                .frame(height: 0.5)
                                .padding(.leading, 74)
                        }
                    }
                }
                .background(Color.white.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(Color.white, lineWidth: 1)
                )
                .shadow(color: Color(hex: "#0c3146").opacity(0.06), radius: 14, y: 6)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }
}

struct GameRow: View {
    let game: Game
    let rank: Int
    @ObservedObject var state: AppState

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#12a9b8"), Color(hex: "#7fd8c8")],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .frame(width: 20, height: 20)
                Text("\(rank)")
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundColor(.white)
            }

            Image(game.icon)
                .resizable()
                .scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white, lineWidth: 1)
                )
                .shadow(color: Color(hex: "#0c3146").opacity(0.14), radius: 5, y: 2)

            VStack(alignment: .leading, spacing: 6) {
                Text(game.name)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Color(hex: "#16232a"))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    ForEach(game.tags, id: \.self) { tag in
                        Text(tag)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(Color(hex: "#64777f"))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color(hex: "#f0f4f6"))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }

                if state.stage(for: game.id) != .idle {
                    StageProgressView(stage: state.stage(for: game.id))
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            Spacer(minLength: 6)

            Button { state.toggle(game) } label: {
                Text(state.label(for: game.id))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(state.foreground(for: game.id))
                    .frame(width: 64, height: 30)
                    .background(state.background(for: game.id))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(state.isPending(game.id))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - 执行链阶段进度（点击加速后逐段推进）

struct StageProgressView: View {
    let stage: AccelStage

    private var barColor: Color {
        stage == .completed ? Color(hex: "#2e9a55") : Color(hex: "#12a9b8")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(stage.name)
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(barColor)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(stage.progress)%")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(hex: "#64777f"))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(hex: "#eef3f5"))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * CGFloat(stage.progress) / 100.0))
                }
            }
            .frame(height: 3)
        }
        .frame(width: 152)
        .animation(.easeInOut(duration: 0.25), value: stage)
    }
}

// MARK: - 推广轮播（卡片覆盖在 TabView 之外，避免被分页裁剪）

struct PromoCarousel: View {
    @State private var index = 0
    @State private var timer: Timer?
    private let count = Game.all.count

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $index) {
                ForEach(Array(Game.all.enumerated()), id: \.element.id) { i, game in
                    ZStack {
                        Image(game.promo)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                        LinearGradient(
                            colors: [Color.black.opacity(0.62), Color.black.opacity(0.08)],
                            startPoint: .leading, endPoint: .trailing
                        )
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            HStack {
                HStack(spacing: 8) {
                    Image(Game.all[index].icon)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Game.all[index].promoTitle)
                            .font(.system(size: 11, weight: .heavy))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Text(Game.all[index].subtitle)
                            .font(.system(size: 9))
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                .padding(8)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                Spacer()
            }
            .padding(.leading, 14)
            .padding(.bottom, 30)

            HStack(spacing: 5) {
                ForEach(0..<count, id: \.self) { i in
                    Capsule()
                        .fill(i == index ? Color.white : Color.white.opacity(0.5))
                        .frame(width: i == index ? 14 : 5, height: 5)
                        .animation(.easeInOut(duration: 0.25), value: index)
                }
            }
            .padding(.bottom, 10)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .shadow(color: Color(hex: "#1e3c5a").opacity(0.16), radius: 14, y: 6)
        .onAppear(perform: start)
        .onDisappear { timer?.invalidate() }
    }

    private func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: true) { _ in
            withAnimation(.easeInOut(duration: 0.5)) { index = (index + 1) % count }
        }
    }
}

// MARK: - 我的页

struct ProfileView: View {
    @ObservedObject var state: AppState

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("我的")
                        .font(.system(size: 26, weight: .heavy))
                        .tracking(-0.6)
                        .foregroundColor(Color(hex: "#16232a"))
                    Spacer()
                    Text("账号与设置")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Color(hex: "#8b9aa1"))
                }
                .padding(.top, 2)
                .padding(.bottom, 16)

                HStack(spacing: 14) {
                    ZStack(alignment: .bottomTrailing) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(
                                    LinearGradient(
                                        colors: [Color(hex: "#0c3146"), Color(hex: "#1d6a80")],
                                        startPoint: .topLeading, endPoint: .bottomTrailing
                                    )
                                )
                                .frame(width: 58, height: 58)
                            Text("U")
                                .font(.system(size: 22, weight: .heavy))
                                .foregroundColor(Color(hex: "#7de2e6"))
                        }
                        Circle()
                            .fill(Color(hex: "#7bd35a"))
                            .frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .offset(x: 2, y: 2)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text("游戏玩家")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(Color(hex: "#16232a"))
                        Text("本地演示账户")
                            .font(.system(size: 11))
                            .foregroundColor(Color(hex: "#8b9aa1"))
                    }

                    Spacer()

                    Button { state.showToast("演示账户无需登录") } label: {
                        Text("编辑")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color(hex: "#12a9b8"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .overlay(
                                Capsule().stroke(Color(hex: "#12a9b8").opacity(0.25), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
                .background(Color.white.opacity(0.8))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(Color.white, lineWidth: 1)
                )
                .shadow(color: Color(hex: "#0c3146").opacity(0.06), radius: 12, y: 4)

                Text("设置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(hex: "#8b9aa1"))
                    .padding(.top, 22)
                    .padding(.bottom, 8)
                    .padding(.leading, 4)

                VStack(spacing: 0) {
                    profileRow(icon: "bolt.fill", title: "账户与安全", detail: "本地演示")
                    Divider().padding(.leading, 58)
                    profileRow(icon: "gearshape.fill", title: "偏好设置", detail: "默认")
                    Divider().padding(.leading, 58)
                    profileRow(icon: "info.circle.fill", title: "关于 UU加速器", detail: "1.0")
                }
                .background(Color.white.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(Color.white, lineWidth: 1)
                )
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func profileRow(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(hex: "#e4f7f8"))
                    .frame(width: 30, height: 30)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Color(hex: "#12a9b8"))
            }
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(hex: "#16232a"))
            Spacer()
            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(Color(hex: "#8b9aa1"))
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(hex: "#b5c3c8"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }
}

// MARK: - 底部导航（居中窄胶囊）

struct CustomTabBar: View {
    @Binding var tab: Tab

    var body: some View {
        HStack(spacing: 8) {
            item(.games, title: "游戏", icon: "gamecontroller")
            item(.profile, title: "我的", icon: "person")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(width: 280)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.9), lineWidth: 1))
        .shadow(color: Color(hex: "#0c3146").opacity(0.12), radius: 18, y: 8)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private func item(_ target: Tab, title: String, icon: String) -> some View {
        Button { tab = target } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: tab == target ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 10, weight: .bold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundColor(tab == target ? Color(hex: "#12a9b8") : Color(hex: "#9aabb2"))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

// MARK: - Toast

struct ToastView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color(hex: "#0c3146").opacity(0.92))
            .clipShape(Capsule())
            .shadow(color: Color(hex: "#0c3146").opacity(0.22), radius: 14, y: 8)
    }
}

// MARK: - 颜色

extension Color {
    init(hex: String) {
        let raw = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: raw).scanHexInt64(&value)
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            opacity: 1
        )
    }
}
