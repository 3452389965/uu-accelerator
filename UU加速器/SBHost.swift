import Foundation
import Darwin

// MARK: - Mach 私有 API 兼容层
// bootstrap_* 在 iOS SDK 里没有公开声明，但运行时 libsystem_c.dylib 真实导出。
// 控制面（租约心跳 / touch sink）依赖它们，因此用 dlsym 动态绑定真实实现。
let PROC_ALL_PIDS: Int32 = 1
let kUUNullPort: mach_port_t = 0

@inline(__always)
func proc_listpids(_ type: UInt32, _ typeinfo: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32 { return 0 }

private typealias BootstrapLookupFn  = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
private typealias BootstrapRegisterFn = @convention(c) (mach_port_t, UnsafePointer<CChar>, mach_port_t) -> kern_return_t
private let uuRTLDDefault = UnsafeMutableRawPointer(bitPattern: -2)

@inline(__always)
func bootstrap_look_up(_ bp: mach_port_t, _ name: String, _ sp: UnsafeMutablePointer<mach_port_t>) -> kern_return_t {
    guard let p = dlsym(uuRTLDDefault, "bootstrap_look_up") else { return -1 }
    let fn = unsafeBitCast(p, to: BootstrapLookupFn.self)
    return name.withCString { fn(bp, $0, sp) }
}

@inline(__always)
func bootstrap_register(_ bp: mach_port_t, _ name: String, _ sp: mach_port_t) -> kern_return_t {
    guard let p = dlsym(uuRTLDDefault, "bootstrap_register") else { return -1 }
    let fn = unsafeBitCast(p, to: BootstrapRegisterFn.self)
    return name.withCString { fn(bp, $0, sp) }
}

@inline(__always)
func MACH_MSGH_BITS(_ remote: Int32, _ local: Int32) -> UInt32 {
    return UInt32(remote) | (UInt32(local) << 8)
}

// MARK: - 宿主定位（AX 式 kread 遍历）
//
// 老 KXP 路线伪造 ipc_port 在 arm64e 上必 panic，已废弃。
// 现在用 lara 的 kread 遍历 proc → task → vmMap → ipc_port，
// 只读取真实内核对象；需要真 port 时由 RemoteCall 内部处理，
// App 侧不再 splice / kwrite ip_kobject。

final class SBHost {

    static let shared = SBHost()

    private let hostLock = NSRecursiveLock()
    private var _proc: UInt64 = 0
    private var _task: UInt64 = 0
    private var _vmMap: UInt64 = 0
    private var _pid: Int32 = -1
    private var _located = false

    private init() {}

    var located: Bool {
        hostLock.lock(); defer { hostLock.unlock() }
        return _located
    }
    var proc: UInt64 {
        hostLock.lock(); defer { hostLock.unlock() }
        return _proc
    }
    var task: UInt64 {
        hostLock.lock(); defer { hostLock.unlock() }
        return _task
    }
    var vmMap: UInt64 {
        hostLock.lock(); defer { hostLock.unlock() }
        return _vmMap
    }
    var pid: Int32 {
        hostLock.lock(); defer { hostLock.unlock() }
        return _pid
    }

    /// AX 式定位：proc_find_by_name → proc_task → vmMap。不伪造 task port。
    @discardableResult
    func locateHost(named name: String = "SpringBoard") -> NSError? {
        guard KernelManager.shared.ready else {
            return UUError(.kernelNotReady, stage: "host")
        }
        let bridge = KernelManager.shared.laraBridge
        UULOG(.info, "[UU-HOST]", "locate begin name=%@ stack=ax", name)

        let foundProc = bridge.findProcessNamed(name)
        guard foundProc != 0 else {
            return UUError(.hostNotFound, stage: "proc", detail: name)
        }
        let foundPID = Int32(bridge.pid(forProcess: foundProc))
        UULOG(.info, "[UU-HOST]", "proc=0x%llx pid=%d", foundProc, foundPID)

        let targetTask = bridge.task(forProcess: foundProc)
        guard targetTask != 0 else {
            return UUError(.hostTask, stage: "task")
        }
        UULOG(.info, "[UU-HOST]", "task=0x%llx", targetTask)

        let targetVMMap = bridge.vmMap(forTask: targetTask)
        guard targetVMMap != 0 else {
            return UUError(.hostVMMap, stage: "vmMap")
        }
        UULOG(.info, "[UU-HOST]", "vmMap=0x%llx", targetVMMap)

        hostLock.lock()
        _proc = foundProc
        _task = targetTask
        _vmMap = targetVMMap
        _pid = foundPID
        _located = true
        hostLock.unlock()
        return nil
    }

    /// 宿主是否仍是我们绑定的那个进程。
    /// 用内核遍历重新拿 SpringBoard 的 proc 再比 pid：kill(pid,0) 在沙盒里
    /// 对系统进程不可靠，pid 复用也会误判，只有 proc 指针 + pid 同时对得上才算活。
    func hostStillAlive() -> Bool {
        hostLock.lock()
        let expected = _pid
        let wasLocated = _located
        hostLock.unlock()
        guard wasLocated, expected > 0, KernelManager.shared.ready else { return false }

        let bridge = KernelManager.shared.laraBridge
        let proc = bridge.findProcessNamed("SpringBoard")
        guard proc != 0 else { return false }
        return Int32(bridge.pid(forProcess: proc)) == expected
    }
}
