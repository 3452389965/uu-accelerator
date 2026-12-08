import Foundation

// MARK: - 错误码与诊断（文档 §22.1 / §27A.1 步骤 0.5）

let UUErrorDomain = "com.yourteam.uuapp.error"

enum UUErrorCode: Int {
    // 内核底座 E1xx
    case kernelOffsets      = 101
    case kernelRun          = 102
    case kernelNotReady     = 103
    case kernelMagic        = 104
    case kernelRoundtrip    = 105
    case kernelInvalidAddr  = 106
    case sandboxEscape      = 107

    // 宿主 E2xx
    case hostNotFound       = 200
    case hostTask           = 201
    case hostTaskPort       = 202
    case hostToken          = 203
    case hostVMMap          = 204

    // 远程调用 E3xx
    case remoteInit         = 300
    case remoteTimeout      = 301
    case remoteDeadHost     = 302

    // 窗口 E4xx（文档 §22.1 缺 401，按 §0A.3A 补齐）
    case windowCreate       = 400
    case windowInstall      = 401
    case setterFailed       = 402

    // HID E5xx
    case hidRegister        = 500
    case hidInvalidEvent    = 501

    // 游戏 E6xx
    case gameNotFound       = 600
    case gameLaunch         = 601
    case accelerateChain    = 602
}

extension UUErrorCode {
    var message: String {
        switch self {
        case .kernelOffsets:     return "内核偏移解析失败"
        case .kernelRun:         return "内核利用执行失败"
        case .kernelNotReady:    return "内核未就绪"
        case .kernelMagic:       return "内核 magic 校验失败"
        case .kernelRoundtrip:   return "内核写入回读不一致"
        case .kernelInvalidAddr: return "内核地址无效"
        case .sandboxEscape:     return "沙盒逃逸失败"
        case .hostNotFound:      return "宿主进程未找到"
        case .hostTask:          return "宿主 task 解析失败"
        case .hostTaskPort:      return "宿主 task port 提取失败"
        case .hostToken:         return "沙盒 token 签发失败"
        case .hostVMMap:         return "宿主 vmMap 解析失败"
        case .remoteInit:        return "RemoteCall 初始化失败"
        case .remoteTimeout:     return "RemoteCall 超时"
        case .remoteDeadHost:    return "宿主已重启"
        case .windowCreate:      return "窗口创建失败"
        case .windowInstall:     return "窗口安装失败"
        case .setterFailed:      return "UI setter 调用失败"
        case .hidRegister:       return "HID 注册失败"
        case .hidInvalidEvent:   return "HID 事件无效"
        case .gameNotFound:      return "目标游戏未安装"
        case .gameLaunch:        return "拉起游戏失败"
        case .accelerateChain:   return "加速链未完成"
        }
    }
}

/// 统一错误构造：userInfo 必须含 NSLocalizedDescriptionKey / stage / trace（文档 §22.1）。
func UUError(_ code: UUErrorCode,
             stage: String,
             detail: String? = nil,
             underlying: Error? = nil) -> NSError {
    var info: [String: Any] = [
        NSLocalizedDescriptionKey: detail.map { "\(code.message) · \($0)" } ?? code.message,
        "stage": stage,
        "trace": UULogger.shared.traceSnapshot()
    ]
    if let underlying = underlying {
        info[NSUnderlyingErrorKey] = underlying
    }
    return NSError(domain: UUErrorDomain, code: code.rawValue, userInfo: info)
}
