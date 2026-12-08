import Foundation
import AVFoundation
import UIKit
import Darwin

// MARK: - 音频保活（文档 §0A.0A / §1.6 S4.6）
//
// AX 样本用 ax-hud-keepalive.wav + UIBackgroundModes:audio 为 HUD 后台存活，
// 本工程沿用该语义：静音循环音频 assertion，保证拉起游戏后 App 仍在后台
// running-active，悬浮球租约心跳持续。Info.plist 已声明 UIBackgroundModes=audio。
//
// 2026-12-07 17:2x 实测：AVAudioPlayer 单条静音循环在游戏抢音频会话后被打断，
// 进程约 1 分钟后被系统回收，HUD 随之消失。根因是「被打断后没有任何恢复路径」：
//   - 没有 AVAudioSession.interruptionNotification 观察者；
//   - 没有周期性自检（player.isPlaying 变 false 后无人重启）；
//   - 单播放器被 deactivate 后不会自己回来。
// 现在改成三层：
//   1. AVAudioEngine + AVAudioSourceNode 输出真静音，isAutoShutdownEnabled=false，
//      引擎不因无声而自动关机；
//   2. interruption / mediaServicesWereReset / routeChange 三类通知全部接管，
//      打断结束立即 setActive + engine.start；
//   3. 3s 看门狗自检 engine.isRunning，掉了就重建（覆盖通知丢失的场景）。

final class UUBackgroundKeepAlive {

    static let shared = UUBackgroundKeepAlive()

    private var player: AVAudioPlayer?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var watchdog: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "com.yourteam.uuapp.audio", qos: .utility)
    private let stateLock = NSLock()
    private var running = false
    private var restartCount = 0

    private init() {}

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    /// 异步启动（原有语义）。
    func start() {
        queue.async { self.startLocked() }
    }

    /// 同步启动：等 AVAudioSession 真正 active、player 真正开始播放再返回。
    /// 加速链必须在 kernel.begin 之前拿到音频 assertion：用户切走 App 后
    /// 进程一旦被挂起，安装链里的 RemoteCall 往返会全部超时（14:22 实测）。
    @discardableResult
    func startBlocking(timeout: TimeInterval = 3.0) -> Bool {
        if isRunning { return true }
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            self.startLocked()
            sem.signal()
        }
        let finished = sem.wait(timeout: .now() + timeout) == .success
        if !finished {
            UULOG(.warn, "[UU-APP]", "audio keepalive start timeout %.1fs", timeout)
        }
        return finished && isRunning
    }

    /// 生成 1 秒静音 WAV 并循环播放；失败只记日志，不阻断启动链。
    private func startLocked() {
        guard !isRunning else { return }
        activateSession(reason: "start")
        let engineOK = startEngine()
        let playerOK = startPlayer()
        guard engineOK || playerOK else {
            UULOG(.warn, "[UU-APP]", "audio keepalive failed engine=%d player=%d",
                  engineOK ? 1 : 0, playerOK ? 1 : 0)
            return
        }
        stateLock.lock(); running = true; stateLock.unlock()
        installObservers()
        startWatchdog()
        UULOG(.info, "[UU-APP]", "audio keepalive started engine=%d player=%d",
              engineOK ? 1 : 0, playerOK ? 1 : 0)
    }

    /// 会话激活：先 playback+mixWithOthers（可与游戏共存），失败退 ambient。
    @discardableResult
    private func activateSession(reason: String) -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            return true
        } catch {
            UULOG(.warn, "[UU-APP]", "audio session playback failed (%@): %@",
                  reason, "\(error)")
        }
        do {
            // ambient 天生 mixable，不会被其他 App 的会话打断；静音开关只影响输出音量。
            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            UULOG(.info, "[UU-APP]", "audio session ambient ok (%@)", reason)
            return true
        } catch {
            UULOG(.warn, "[UU-APP]", "audio session ambient failed (%@): %@",
                  reason, "\(error)")
            return false
        }
    }

    /// 引擎路径：真静音源节点 + 关闭自动关机，最抗打断。
    private func startEngine() -> Bool {
        if let e = engine, e.isRunning { return true }
        engine?.stop()
        engine = nil
        sourceNode = nil

        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1) else {
            return false
        }
        let engine = AVAudioEngine()
        let node = AVAudioSourceNode(format: fmt) { _, _, frameCount, audioBufferList -> OSStatus in
            // 输出真 0，不产生任何可听内容；frameCount 必须按引擎要求填满。
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buf in abl {
                if let p = buf.mData {
                    memset(p, 0, Int(buf.mDataByteSize))
                }
            }
            _ = frameCount
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        engine.mainMixerNode.outputVolume = 0
        // 关键：无声时引擎默认会自动关机，关掉它才能长期持有 audio assertion。
        if #available(iOS 13.0, *) {
            engine.isAutoShutdownEnabled = false
        }
        engine.prepare()
        do {
            try engine.start()
            self.engine = engine
            self.sourceNode = node
            return true
        } catch {
            UULOG(.warn, "[UU-APP]", "audio engine start failed: %@", "\(error)")
            return false
        }
    }

    /// 播放器路径：引擎不可用时的兜底，1s 静音 WAV 无限循环。
    private func startPlayer() -> Bool {
        if let p = player, p.isPlaying { return true }
        do {
            let url = try Self.writeSilentWAV()
            let p = try AVAudioPlayer(contentsOf: url)
            p.numberOfLoops = -1
            p.volume = 0
            p.prepareToPlay()
            p.play()
            self.player = p
            return true
        } catch {
            UULOG(.warn, "[UU-APP]", "audio player failed: %@", "\(error)")
            return false
        }
    }

    // MARK: 恢复路径

    private func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let onInterruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session, queue: nil) { [weak self] note in
                guard let self = self else { return }
                let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
                let type = AVAudioSession.InterruptionType(rawValue: raw)
                if type == .began {
                    UULOG(.info, "[UU-APP]", "audio interrupted")
                    return
                }
                // .ended（或未知）：无条件尝试恢复，选项只影响「是否该恢复」的判断，
                // 这里我们永远要恢复——HUD 的心跳靠它。
                UULOG(.info, "[UU-APP]", "audio interruption ended -> resume")
                self.queue.async { self.resumeLocked(reason: "interruption") }
            }

        let onReset = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session, queue: nil) { [weak self] _ in
                guard let self = self else { return }
                UULOG(.warn, "[UU-APP]", "audio services reset -> rebuild")
                self.queue.async {
                    self.engine?.stop()
                    self.engine = nil
                    self.sourceNode = nil
                    self.player = nil
                    self.resumeLocked(reason: "servicesReset")
                }
            }

        let onRoute = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session, queue: nil) { [weak self] _ in
                guard let self = self else { return }
                self.queue.async { self.resumeLocked(reason: "routeChange") }
            }

        observers = [onInterruption, onReset, onRoute]
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for o in observers { center.removeObserver(o) }
        observers.removeAll()
    }

    private func startWatchdog() {
        watchdog?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3.0, repeating: 3.0)
        t.setEventHandler { [weak self] in
            guard let self = self, self.isRunning else { return }
            let engineAlive = self.engine?.isRunning ?? false
            let playerAlive = self.player?.isPlaying ?? false
            if !engineAlive && !playerAlive {
                UULOG(.warn, "[UU-APP]", "audio keepalive dead -> restart")
                self.resumeLocked(reason: "watchdog")
            }
        }
        t.resume()
        watchdog = t
    }

    /// 统一恢复入口：必须在 queue 上。
    private func resumeLocked(reason: String) {
        guard isRunning else { return }
        restartCount += 1
        activateSession(reason: reason)
        let engineOK = startEngine()
        let playerOK = startPlayer()
        UULOG(.info, "[UU-APP]", "audio resume reason=%@ n=%d engine=%d player=%d",
              reason, restartCount, engineOK ? 1 : 0, playerOK ? 1 : 0)
    }

    func stop() {
        queue.async {
            self.watchdog?.cancel()
            self.watchdog = nil
            self.removeObservers()
            self.engine?.stop()
            self.engine = nil
            self.sourceNode = nil
            self.player?.stop()
            self.player = nil
            self.stateLock.lock(); self.running = false; self.stateLock.unlock()
            try? AVAudioSession.sharedInstance().setActive(false)
            UULOG(.info, "[UU-APP]", "audio keepalive stopped")
        }
    }

    /// 44.1kHz / 16bit / mono 静音 WAV，写到 tmp 目录。
    private static func writeSilentWAV() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("uu_silence.wav")
        let sampleRate: UInt32 = 44100
        let dataBytes: UInt32 = sampleRate * 2  // 1 秒 * 16bit
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(le32(36 + dataBytes))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(le32(16))
        data.append(le16(1))                   // PCM
        data.append(le16(1))                   // mono
        data.append(le32(sampleRate))
        data.append(le32(sampleRate * 2))      // byte rate
        data.append(le16(2))                   // block align
        data.append(le16(16))                  // bits
        data.append(contentsOf: "data".utf8)
        data.append(le32(dataBytes))
        data.append(Data(repeating: 0, count: Int(dataBytes)))
        try data.write(to: url)
        return url
    }

    private static func le16(_ v: UInt16) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 2)
    }
    private static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 4)
    }
}

// MARK: - 安装窗口后台任务兜底
//
// 音频 assertion 是长期保活手段；beginBackgroundTask 是安装这几秒的额外保险：
// 即使音频会话被别的 App 抢走，iOS 仍给约 30s 完成安装，不会在 RemoteCall
// 往返中途把进程挂起。

enum UUBackgroundTask {

    static func begin(_ name: String) -> UIBackgroundTaskIdentifier {
        var task: UIBackgroundTaskIdentifier = .invalid
        let start = {
            task = UIApplication.shared.beginBackgroundTask(withName: name) {
                UULOG(.warn, "[UU-APP]", "background task expiring name=%@", name)
                UIApplication.shared.endBackgroundTask(task)
            }
        }
        if Thread.isMainThread {
            start()
        } else {
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                start()
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.0)
        }
        return task
    }

    static func end(_ task: UIBackgroundTaskIdentifier) {
        guard task != .invalid else { return }
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(task)
        } else {
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }
}
