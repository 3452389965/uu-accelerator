import Foundation

// MARK: - 内核底座（AX 同源 lara / DarkSword）
//
// 状态机：NotStarted → Initializing → Ready / Failed。
// ds_run（LaraBridge.runExploit）必须在全局队列、锁外执行；completion 不占主线程等待。
// Failed 后必须显式 resetInitState 才能重试；Ready 态 reset 被内部拒绝。

enum UUKernelState: Int {
    case notStarted = 0
    case initializing = 1
    case ready = 2
    case failed = 3
}

final class KernelManager {

    static let shared = KernelManager()

    private let stateLock = NSRecursiveLock()
    private let workQueue = DispatchQueue(label: "com.yourteam.uuapp.kernel", qos: .userInitiated)

    private var _state: UUKernelState = .notStarted
    private var _kernelBase: UInt64 = 0
    private var _kernelSlide: UInt64 = 0
    private var _lastError: NSError?
    private var _pendingCompletions: [(NSError?) -> Void] = []
    private var _trace: [String] = []
    private var _bootCompletion: ((NSError?) -> Void)?
    /// 独占一个 LaraBridge 实例，避免每次走 dispatch_once shared（C 回调曾递归导致死锁）。
    private let bridge = LaraBridge()

    private init() {
        // 不在 init 阶段解析 kernelcache：
        // 1) 此时离 ds_run 太近，offsets_init 与 pe() 的 socket spray 存在全局偏移竞态；
        // 2) 旧实现走 dlkcache()，缺缓存时会开 HTTPS socket，把 inp_gencnt 推到 0x34，
        //    触发 "looking in search mapping 0/8" panic（12-05 20:08 日志）。
        // 现在改为 ds_run 成功后只解析本地 Documents/kernelcache（见 performBoot）。
        // lara 日志回调在首次 boot 时注册（见 performBoot），避免 init 捕获 self。
    }

    private func installLaraHandlers() {
        UULOG(.info, "[UU-TRACE]", "handlers: 1 shared")
        let bridge = self.bridge
        UULOG(.info, "[UU-TRACE]", "handlers: 2 installDefault")
        bridge.installDefaultHandlersIfNeeded()
        UULOG(.info, "[UU-TRACE]", "handlers: 3 setLogHandler")
        bridge.setLogHandler { [weak self] message in
            guard let self = self else { return }
            let line = String(cString: message)
            self.push("[UU-DS] \(line)")
        }
        UULOG(.info, "[UU-TRACE]", "handlers: 4 setProgressHandler")
        bridge.setProgressHandler { progress in
            UULOG(.debug, "[UU-DS]", "progress=%.2f", progress)
        }
        UULOG(.info, "[UU-TRACE]", "handlers: 5 done")
    }

    // MARK: 状态查询

    var state: UUKernelState {
        stateLock.lock(); defer { stateLock.unlock() }
        return _state
    }

    var ready: Bool { state == .ready }

    /// 供 SBHost 复用同一个 bridge 实例（避免 dispatch_once 递归风险）。
    var laraBridge: LaraBridge { bridge }

    var kernelBase: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _kernelBase
    }

    var kernelSlide: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _kernelSlide
    }

    var lastError: NSError? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _lastError
    }

    var trace: [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return _trace
    }

    private func push(_ line: String) {
        stateLock.lock()
        _trace.append(line)
        if _trace.count > 200 { _trace.removeFirst(_trace.count - 200) }
        stateLock.unlock()
        UULOG(.info, "[UU-KERNEL]", "%@", line)
    }

    // MARK: 启动

    /// 任意线程可调用；实际工作在 workQueue。已在后台队列时同步回调，避免死锁。
    func boot(completion: ((NSError?) -> Void)? = nil) {
        stateLock.lock()
        if let c = completion {
            if _bootCompletion == nil || _state != .initializing {
                _bootCompletion = c
            } else {
                _pendingCompletions.append(c)
            }
        }
        switch _state {
        case .ready:
            _bootCompletion = nil
            stateLock.unlock()
            if Thread.current.isMainThread {
                DispatchQueue.main.async { completion?(nil) }
            } else {
                completion?(nil)
            }
            return
        case .failed:
            let err = _lastError ?? UUError(.kernelRun, stage: "boot")
            _bootCompletion = nil
            stateLock.unlock()
            if Thread.current.isMainThread {
                DispatchQueue.main.async { completion?(err) }
            } else {
                completion?(err)
            }
            return
        case .initializing:
            stateLock.unlock()
            return
        case .notStarted:
            _state = .initializing
            stateLock.unlock()
        }

        workQueue.async {
            self.performBoot()
        }
    }

    /// ds_run 可能耗时数十秒；30s 超时避免 UI 永久停在 8%。
    func bootSync(timeout: TimeInterval = 30.0) -> NSError? {
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: NSError?
        var finished = false

        boot { err in
            lock.lock()
            if !finished {
                finished = true
                result = err
                semaphore.signal()
            }
            lock.unlock()
        }

        let waited = semaphore.wait(timeout: .now() + timeout)
        if waited == .timedOut {
            lock.lock()
            let wasFinished = finished
            finished = true
            lock.unlock()
            if wasFinished {
                lock.lock(); let r = result; lock.unlock()
                return r
            }
            UULOG(.error, "[UU-KERNEL]", "bootSync timeout after %.0fs", timeout)
            return UUError(.kernelRun, stage: "boot.timeout", detail: "ds_run 超过 \(Int(timeout))s 未完成")
        }
        lock.lock(); let r = result; lock.unlock()
        return r
    }

    private func performBoot() {
        guard UUSafety.useAXStack else {
            // A/B 对照旧 KXP 链：本版本不再内置 KXP client，明确失败，避免误走伪造 task port。
            fail(.kernelOffsets, stage: "stack", detail: "UU_STACK=kxp 在本次迁移中不可用")
            return
        }

        push("[UU-KERNEL] boot begin stack=ax")
        UULOG(.info, "[UU-TRACE]", "before installLaraHandlers")
        installLaraHandlers()
        UULOG(.info, "[UU-TRACE]", "after installLaraHandlers")
        let bridge = self.bridge
        UULOG(.info, "[UU-TRACE]", "before runExploit")
        let rc = bridge.runExploit()
        UULOG(.info, "[UU-TRACE]", "after runExploit rc=\(rc)")
        push(String(format: "[UU-KERNEL] ds_run rc=%d", rc))
        guard rc == 0, bridge.ready() else {
            fail(.kernelRun, stage: "ds_run", detail: bridge.lastLaraLog)
            return
        }

        // ds_run 成功后解析本地 kernelcache（只读文件，不联网），供 SBHost 的
        // proc_find_by_name 使用。缺文件时在这里显式失败，不再拖到 host 阶段。
        if !bridge.offsetsReady {
            let ok = bridge.prepareOffsets()
            push("[UU-KERNEL] prepareOffsets(after ds_run)=\(ok ? 1 : 0)")
            UULOG(.info, "[UU-KERNEL]", "prepareOffsets(after ds_run)=%d", ok ? 1 : 0)
            guard ok else {
                fail(.kernelOffsets, stage: "kernelcache",
                     detail: "Documents/kernelcache 缺失或 XPF 解析失败")
                return
            }
        }

        let kbase = bridge.kernelBase()
        let kslide = bridge.kernelSlide()
        guard kbase != 0 else {
            fail(.kernelNotReady, stage: "kbase")
            return
        }
        push(String(format: "[UU-KERNEL] kernel_base=0x%llx slide=0x%llx", kbase, kslide))

        let magic = bridge.read64(kbase)
        guard magic == 0x100000cfeedfacf else {
            fail(.kernelMagic, stage: "magic", detail: String(format: "got 0x%llx", magic))
            return
        }

        // roundtrip 默认跳过：ds_kwrite64 底层与旧 KXP 一样是 32 字节覆写，
        // 对 kernel_base 首 0x20 虽合法但无必要；AX 路线不需要 App 自身逃逸。
        if UUSafety.sandboxEscapeEnabled {
            bridge.write64(kbase, value: magic)
            guard bridge.read64(kbase) == magic else {
                fail(.kernelRoundtrip, stage: "roundtrip")
                return
            }
        } else {
            push("[UU-KERNEL] SAFE skip roundtrip write")
        }

        stateLock.lock()
        _kernelBase = kbase
        _kernelSlide = kslide
        _state = .ready
        let pending = _pendingCompletions
        let main = _bootCompletion
        _pendingCompletions.removeAll()
        _bootCompletion = nil
        stateLock.unlock()

        push(String(format: "[UU-KERNEL] READY kbase=0x%llx slide=0x%llx", kbase, kslide))
        if Thread.current.isMainThread {
            main?(nil)
            pending.forEach { $0(nil) }
        } else {
            main?(nil)
            pending.forEach { $0(nil) }
        }
    }

    private func fail(_ code: UUErrorCode, stage: String, detail: String? = nil) {
        let err = UUError(code, stage: stage, detail: detail)
        push("[UU-KERNEL] FAIL \(code.rawValue) @\(stage)")
        stateLock.lock()
        _lastError = err
        _state = .failed
        let pending = _pendingCompletions
        let main = _bootCompletion
        _pendingCompletions.removeAll()
        _bootCompletion = nil
        stateLock.unlock()
        if Thread.current.isMainThread {
            main?(err)
            pending.forEach { $0(err) }
        } else {
            main?(err)
            pending.forEach { $0(err) }
        }
    }

    func resetInitState() {
        stateLock.lock()
        if _state == .ready {
            stateLock.unlock()
            return
        }
        _state = .notStarted
        _lastError = nil
        _trace.removeAll()
        _bootCompletion = nil
        stateLock.unlock()
        push("[UU-KERNEL] state reset")
    }

    // MARK: 读写（必须 state == Ready）

    func read64(_ address: UInt64) -> UInt64 {
        guard ready else { return 0 }
        return bridge.read64(address)
    }

    func read32(_ address: UInt64) -> UInt32 {
        guard ready else { return 0 }
        return bridge.read32(address)
    }

    func readBuffer(_ address: UInt64, into buffer: UnsafeMutableRawPointer, length: UInt64) {
        guard ready else { return }
        _ = bridge.readBytes(address, into: buffer, length: length)
    }

    @discardableResult
    func write64(_ address: UInt64, value: UInt64) -> Bool {
        guard ready else { return false }
        bridge.write64(address, value: value)
        return true
    }
}
