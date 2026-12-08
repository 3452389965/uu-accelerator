import Foundation
import Darwin

// MARK: - libKXP.dylib C ABI 统一客户端
//
// 文档 §18.2 指定的 lara/TaskRop vendor 在本机不存在（无 _re/darksword_source），
// 因此内核底座改用本机已有的 KXP 实现（Kernel/Vendor/KXP，libKXP.dylib）。
// 本文件把 dlopen/dlsym 集中到一处，向上层四个模块提供纯 Swift 接口。
//
// 加载路径优先级：
//   KXP_DYLIB_PATH 环境变量 → App Bundle/Frameworks → /usr/lib → /Library/Frameworks

private typealias FnNoArgInt    = @convention(c) () -> Int32
private typealias FnLastError   = @convention(c) () -> UnsafePointer<CChar>?
private typealias FnU64         = @convention(c) () -> UInt64
private typealias FnU64Arg      = @convention(c) (UInt64) -> UInt64
private typealias FnU32Arg      = @convention(c) (UInt64) -> UInt32
private typealias FnRead        = @convention(c) (UInt64, UnsafeMutableRawPointer?, Int) -> Void
private typealias FnWrite64     = @convention(c) (UInt64, UInt64) -> Void
private typealias FnWrite       = @convention(c) (UInt64, UnsafeRawPointer?, Int) -> Void
private typealias FnProcFind    = @convention(c) (Int32) -> UInt64
private typealias FnProcName    = @convention(c) (UnsafePointer<CChar>?) -> UInt64
private typealias FnProcTask    = @convention(c) (UInt64) -> UInt64
private typealias FnProcPid     = @convention(c) (UInt64) -> Int32
private typealias FnTaskPort    = @convention(c) (Int32) -> mach_port_t
private typealias FnRemoteRW    = @convention(c) (Int32, UInt64, UnsafeMutableRawPointer?, Int) -> Int32
private typealias FnRemoteWrite = @convention(c) (Int32, UInt64, UnsafeRawPointer?, Int) -> Int32
private typealias FnInject      = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
private typealias FnPidInt      = @convention(c) (Int32) -> Int32

final class KXPClient {

    static let shared = KXPClient()

    private var handle: UnsafeMutableRawPointer?

    // 函数指针统一加 fn 前缀，避免与方法同名导致 invalid redeclaration。
    private let fnBootstrap: FnNoArgInt?
    private let fnLastError: FnLastError?
    private let fnKbase: FnU64?
    private let fnKslide: FnU64?

    private let fnRead64: FnU64Arg?
    private let fnRead32: FnU32Arg?
    private let fnReadBuf: FnRead?
    private let fnWrite64: FnWrite64?
    private let fnWriteBuf: FnWrite?

    private let fnProcSelf: FnU64?
    private let fnProcFind: FnProcFind?
    private let fnProcFindName: FnProcName?
    private let fnProcTask: FnProcTask?
    private let fnProcPid: FnProcPid?

    private let fnTaskPortForPID: FnTaskPort?
    private let fnProcRead: FnRemoteRW?
    private let fnProcWrite: FnRemoteWrite?

    private let fnEscapeSandbox: FnNoArgInt?
    private let fnElevateRoot: FnNoArgInt?
    private let fnAmfiAllowSelf: FnNoArgInt?
    private let fnAmfiAllowPID: FnPidInt?

    private let fnInjectName: FnInject?
    private let fnXpfInit: FnNoArgInt?
    private let fnKcallGadget: FnU64?

    var available: Bool { handle != nil && fnBootstrap != nil }

    private init() {
        var opened: UnsafeMutableRawPointer?
        for path in Self.candidates() {
            if let h = dlopen(path, RTLD_NOW) {
                opened = h
                UULOG(.info, "[UU-APP]", "KXP dylib loaded: %@", path)
                break
            } else {
                // dlopen 失败必须落 dlerror：真机上 `available=false` 只有这一处
                // 能区分「文件不在」/「签名被拒」/「依赖缺失」，否则整条自治链
                // 只能看到一句 "KXP dylib unavailable"，无法定位。
                let err = dlerror().map { String(cString: $0) } ?? "unknown"
                let exists = FileManager.default.fileExists(atPath: path)
                UULOG(.error, "[UU-APP]", "KXP dlopen fail path=%@ exists=%d err=%@",
                      path, exists ? 1 : 0, err)
            }
        }
        self.handle = opened

        func sym<T>(_ name: String) -> T? {
            guard let h = opened, let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }

        fnBootstrap    = sym("kxp_bootstrap")
        fnLastError    = sym("kxp_last_error")
        fnKbase        = sym("kxp_kbase")
        fnKslide       = sym("kxp_kslide")

        fnRead64       = sym("kxp_kread64")
        fnRead32       = sym("kxp_kread32")
        fnReadBuf      = sym("kxp_kread")
        fnWrite64      = sym("kxp_kwrite64")
        fnWriteBuf     = sym("kxp_kwrite")

        fnProcSelf     = sym("kxp_proc_self")
        fnProcFind     = sym("kxp_proc_find")
        fnProcFindName = sym("kxp_proc_find_name")
        fnProcTask     = sym("kxp_proc_task")
        fnProcPid      = sym("kxp_proc_pid")

        fnTaskPortForPID = sym("kxp_task_port_for_pid")
        fnProcRead     = sym("kxp_proc_read")
        fnProcWrite    = sym("kxp_proc_write")

        fnEscapeSandbox = sym("kxp_escape_sandbox")
        fnElevateRoot   = sym("kxp_elevate_root")
        fnAmfiAllowSelf = sym("kxp_amfi_allow_self")
        fnAmfiAllowPID  = sym("kxp_amfi_allow_pid")

        fnInjectName   = sym("kxp_sb_inject_name")
        fnXpfInit      = sym("kxp_xpf_init")
        fnKcallGadget  = sym("kxp_kcall_gadget")
    }

    deinit {
        if let h = handle { dlclose(h) }
    }

    private static func candidates() -> [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["KXP_DYLIB_PATH"], !env.isEmpty {
            paths.append(env)
        }
        paths.append(Bundle.main.bundlePath + "/Frameworks/libKXP.dylib")
        paths.append("/usr/lib/libKXP.dylib")
        paths.append("/Library/Frameworks/libKXP.framework/libKXP")
        return paths
    }

    // MARK: - 对外接口

    var errorMessage: String? {
        guard let fn = fnLastError, let c = fn() else { return nil }
        let s = String(cString: c)
        return s.isEmpty ? nil : s
    }

    @discardableResult
    func bootstrap() -> Int32 { fnBootstrap?() ?? -1 }

    func base() -> UInt64 { fnKbase?() ?? 0 }
    func slide() -> UInt64 { fnKslide?() ?? 0 }

    func read64(_ address: UInt64) -> UInt64 { fnRead64?(address) ?? 0 }
    func read32(_ address: UInt64) -> UInt32 { fnRead32?(address) ?? 0 }
    func read(_ address: UInt64, into buffer: UnsafeMutableRawPointer, length: Int) {
        fnReadBuf?(address, buffer, length)
    }

    /// 安全的内核缓冲区读取：逐 8 字节走 kxp_kread64（exploit 的 socket-PCB 读原语），
    /// 避免 kxp_kread/kreadbuf 在部分构建里直接 memmove 内核地址导致用户态 SIGSEGV。
    /// 非法（非内核态）地址直接返回 false，由调用方走 fallback。
    func readKernelBuffer(_ address: UInt64, into buffer: UnsafeMutableRawPointer, length: Int) -> Bool {
        guard let kread64 = fnRead64, length > 0 else { return false }
        var offset = 0
        while offset < length {
            let chunk = min(8, length - offset)
            let addr = address &+ UInt64(offset)
            // 内核地址必须高位为 0xfffff...（与 krw.m 的 is_kaddr_valid 一致）。
            guard (addr & 0xfffff00000000000) == 0xfffff00000000000 else { return false }
            let value = kread64(addr)
            var word = value.littleEndian
            withUnsafeBytes(of: &word) { raw in
                for i in 0..<chunk {
                    buffer.advanced(by: offset + i).storeBytes(of: raw[i], as: UInt8.self)
                }
            }
            offset += chunk
        }
        return true
    }
    func write64(_ address: UInt64, value: UInt64) { fnWrite64?(address, value) }
    func write(_ address: UInt64, from buffer: UnsafeRawPointer, length: Int) {
        fnWriteBuf?(address, buffer, length)
    }

    func selfProc() -> UInt64 { fnProcSelf?() ?? 0 }
    func proc(forPID pid: Int32) -> UInt64 { fnProcFind?(pid) ?? 0 }
    func proc(named name: String) -> UInt64 {
        name.withCString { fnProcFindName?($0) ?? 0 }
    }
    func task(forProc proc: UInt64) -> UInt64 { fnProcTask?(proc) ?? 0 }
    func pid(forProc proc: UInt64) -> Int32 { fnProcPid?(proc) ?? -1 }
    func taskPort(forPID pid: Int32) -> mach_port_t { fnTaskPortForPID?(pid) ?? 0 }

    func readRemote(pid: Int32, address: UInt64, into buffer: UnsafeMutableRawPointer, length: Int) -> Bool {
        (fnProcRead?(pid, address, buffer, length) ?? -1) == 0
    }
    func writeRemote(pid: Int32, address: UInt64, from buffer: UnsafeRawPointer, length: Int) -> Bool {
        (fnProcWrite?(pid, address, buffer, length) ?? -1) == 0
    }

    @discardableResult
    func escapeSandbox() -> Int32 { fnEscapeSandbox?() ?? -1 }
    @discardableResult
    func elevateRoot() -> Int32 { fnElevateRoot?() ?? -1 }
    @discardableResult
    func amfiAllowSelf() -> Int32 { fnAmfiAllowSelf?() ?? -1 }
    @discardableResult
    func amfiAllow(pid: Int32) -> Int32 { fnAmfiAllowPID?(pid) ?? -1 }

    @discardableResult
    func inject(processName: String, dylibPath: String) -> Int32 {
        processName.withCString { n in
            dylibPath.withCString { p in
                fnInjectName?(n, p) ?? -1
            }
        }
    }

    @discardableResult
    func xpfInit() -> Int32 { fnXpfInit?() ?? -1 }
    func kcallGadget() -> UInt64 { fnKcallGadget?() ?? 0 }
}
