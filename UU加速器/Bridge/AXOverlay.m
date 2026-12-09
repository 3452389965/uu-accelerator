//
//  AXOverlay.m
//  UU加速器
//
//  AX Pro Max 1.5.3 的 HUD 载体，逐项对齐：
//    L3  sharedApplication → keyWindow → windowScene → alloc UIWindow
//        → initWithWindowScene: → tag 0x585850 → windowLevel 10000010.0
//        → setHidden:NO（不用 makeKeyAndVisible）
//    L4  UIPanGestureRecognizer（initWithTarget:action:）+ locationInView:
//    L5  compact ↔ full 只改 bounds/center，CATransaction 包裹
//    L8  UITextField.secureTextEntry = YES + UIScreen.isCaptured
//    L9  canvas / dim / host 三层，dim 点击用 NSMutableArray + addObject: 轮询
//    L10 无主线程派发：结构体/浮点参数走 NSInvocation ABI 编码，invoke 留在 trojan 线程
//
//  所有 UIKit 对象都在 SpringBoard 进程内创建；App 侧只持有远程地址。
//

#import "AXOverlay.h"
#import "AXHIDTouch.h"   // AXBridgeLog：Bridge 层与 UULogger 共用 Documents/uu.log
#import "uu_ball_icon_ax.h"
#import "uu_panel_texture_ax.h"
#import "RemoteCall.h"
#import "darksword.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <math.h>
#import <string.h>
#import <sys/sysctl.h>
#import <signal.h>
#import <unistd.h>

int UUKillProcessNamed(const char *name) {
    if (!name || name[0] == '\0') return -1;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return -2;
    void *buf = malloc(size);
    if (!buf) return -3;
    if (sysctl(mib, 4, buf, &size, NULL, 0) != 0) {
        free(buf);
        return -4;
    }
    size_t count = size / sizeof(struct kinfo_proc);
    struct kinfo_proc *procs = (struct kinfo_proc *)buf;
    int result = -5;
    pid_t self = getpid();
    for (size_t i = 0; i < count; i++) {
        const char *pname = procs[i].kp_proc.p_comm;
        // p_comm 只有 MAXCOMLEN(16) 字节，长名字被内核截断成 15 字符；
        // 按 p_comm 实际长度做前缀比较，否则 ShadowTrackerExtra 这类名字永远不命中。
        size_t cl = strnlen(pname, MAXCOMLEN);
        if (cl > 0 && strlen(name) >= cl && strncmp(pname, name, cl) == 0) {
            pid_t pid = procs[i].kp_proc.p_pid;
            if (pid == self) { result = -7; break; }   // 绝不杀自己
            // 注意：App 受沙盒限制，kill 其他 App 大概率返回 EPERM(-6)；
            // 真正的退出动作走 SpringBoard 自治侧（HUDSpringBoard 内 kill）。
            result = kill(pid, SIGKILL) == 0 ? 0 : -6;
            break;
        }
    }
    free(buf);
    return result;
}

static const NSInteger kAXHUDWindowTag   = 0x585850;      // 'AXP'
static const double    kAXHUDWindowLevel = 10000010.0;    // 0x100CD5338
static const CGFloat   kAXHUDBubbleSide  = 60.0;
// NSInvocation 的参数/返回值暂存区：写在 trojanMem 页内高处，
// 避开 remote_alloc_str 从 0 向上的分配，也避开 stack fallback 的栈活动区。
static const uint64_t  kAXArgScratch = 0x3000;
static const uint64_t  kAXRetScratch = 0x3100;
// 名字缓冲：sel_registerName / objc_getClass 的入参。
// 不用 lara 的 remote_alloc_str —— 那条路要在 SpringBoard 里 malloc/free，
// 实测偶发整条通道卡死 5s（probe window.1 cls=0x0 timeout=1）。
static const uint64_t  kAXNameScratch = 0x3200;
// CGColor 的 4 个 CGFloat 分量（32 字节）。
static const uint64_t  kAXColorScratch = 0x3300;
// 动态字符串缓冲：给 stringWithUTF8String: 用，避开 kAXNameScratch 被
// selFor:/clsFor: 覆盖的时序问题。
static const uint64_t  kAXStrScratch   = 0x3400;
// AppIcon blob：96x96 PNG 2,132 B，写在 0x3500，避开上面所有 scratch。
static const uint64_t  kAXIconScratch = 0x3500;

@interface AXOverlay ()
@property (nonatomic, copy, readwrite) NSString *lastError;
@property (nonatomic, readwrite) BOOL panelExpanded;
- (uint64_t)newInvocationFor:(uint64_t)target
                    selector:(const char *)name
                     sigHost:(uint64_t)sigHost;
- (BOOL)callMainNoWait:(uint64_t)target
              selector:(const char *)name
                values:(const void * const *)vals
                 sizes:(const size_t *)sizes
                 count:(NSUInteger)cnt
               sigHost:(uint64_t)sigHost;
- (BOOL)installUnsafeWithBubbleCenter:(CGPoint)bubbleCenter level:(double)level;
@end

@implementation AXOverlay {
    RemoteCall *_rc;
    NSMutableDictionary<NSString *, NSNumber *> *_selCache;
    NSMutableDictionary<NSString *, NSNumber *> *_clsCache;

    uint64_t _app;
    uint64_t _scene;
    uint64_t _sceneHostWin;   // 取 scene 时用的那个真实 UIWindow，仅用于取方法签名
    uint64_t _screen;
    uint64_t _win;
    uint64_t _ball;
    uint64_t _canvas;
    uint64_t _dim;
    uint64_t _host;
    uint64_t _pan;
    uint64_t _tap;
    uint64_t _dimTap;
    uint64_t _panelTextureArray;
    uint64_t _panelIV;        // 面板贴图视图（App 推 PNG，运行时创建）
    uint64_t _drawIV;         // 绘制层贴图视图（App 推整屏 PNG，运行时创建）
uint64_t _hostTap;        // 面板整块 tap
uint64_t _hostTapArray;
uint64_t _winTap;         // 窗口级 tap：兜底面板块手势（带坐标，App 侧判命中）
uint64_t _winTapArray;
    uint64_t _action1Array;
    uint64_t _action2Array;
    uint64_t _action3Array;
    uint64_t _action4Array;
    uint64_t _action5Array;
    uint64_t _shield;
    uint64_t _captureArray;
    uint64_t _panArray;
    uint64_t _tapArray;
    uint64_t _dimTapArray;

    CGRect   _screenBounds;
    CGPoint  _center;
    CGPoint  _lastScreen;
    CGPoint  _lastHostPoint;  // 触摸在面板设计坐标里的最后位置（Began/Changed 时记录）
    CGPoint  _pendingTap;     // 面板展开时待派发的 tap 落点
    BOOL     _hasPendingTap;
    CGFloat  _hudRotation;    // 场景→屏幕的反向自转角（横屏 = ±π/2）
    CGSize   _drawSize;       // 当前绘制贴图的点尺寸（横竖屏切换后重算）
    CGFloat  _dragDistance;
    BOOL     _dragging;
    BOOL     _captured;
    BOOL     _captureNotify;
    NSUInteger _pollTick;
    NSUInteger _rcCalls;      // 远程调用计数：定位通道在第几次调用后失效
    const char *_stage;       // 最近一次远程调用/安装阶段，异常时用来定位
    CFAbsoluteTime _tapSuppressUntil; // dim 收起后窗口级 tap 会迟到，短窗内忽略
}

+ (void)setRemoteTimeoutFloorMs:(int)ms {
    RemoteCallSetTimeoutFloorMs(ms);
}

+ (void)setRemoteTimeoutCeilingMs:(int)ms {
    RemoteCallSetTimeoutCeilingMs(ms);
}

- (BOOL)channelTimedOut {
    return _rc ? _rc.lastCallTimedOut : YES;
}

- (int)consecutiveTimeouts {
    return _rc ? _rc.consecutiveTimeouts : 0;
}

- (void)resetChannelHealth {
    [_rc resetCallHealth];
}

/// 安装链 fail-fast：任一阶段出现远程调用超时立即中止。
/// 旧行为是忽略超时继续逐个 setter 等下一个 10s，宿主已死时会把
/// SpringBoard 主线程和 App 的 rcQueue 一起拖进长时间半死状态。
- (BOOL)installChannelOK:(const char *)stage {
    if (_rc && !_rc.lastCallTimedOut) return YES;
    _lastError = [NSString stringWithFormat:@"RemoteCall timeout at stage %s (pid=%d consecutive=%d)",
                  stage, _rc ? _rc.pid : -1, _rc ? _rc.consecutiveTimeouts : 0];
    AXBridgeLog(@"[UU-WIN]", @"install abort stage=%s rcTimeout=1 pid=%d consecutive=%d",
                stage, _rc ? _rc.pid : -1, _rc ? _rc.consecutiveTimeouts : 0);
    return NO;
}

#pragma mark - 生命周期

- (instancetype)initWithProcess:(NSString *)process
                migFilterBypass:(BOOL)bypass {
    self = [super init];
    if (!self) return nil;

    _lastError = @"";
    _selCache = [NSMutableDictionary dictionary];
    _clsCache = [NSMutableDictionary dictionary];
    _screenBounds = CGRectMake(0, 0, 390, 844);
    _center = CGPointMake(47, 127);

    if (!ds_is_ready()) {
        _lastError = @"kernel not ready (ds_is_ready=0)";
        return self;
    }

    _rc = [[RemoteCall alloc] initWithProcess:process useMigFilterBypass:bypass];
    if (!_rc) {
        _lastError = [RemoteCall lastInitError] ?: @"RemoteCall init failed";
    }
    return self;
}

- (void)dealloc {
    if (_rc) {
        [self destroy];
    }
}

- (BOOL)ready   { return _rc != nil; }
- (pid_t)remotePid { return _rc ? _rc.pid : -1; }
- (uint64_t)windowAddress { return _win; }
- (uint64_t)ballAddress   { return _ball; }
- (uint64_t)canvasAddress { return _canvas; }
- (CGPoint)bubbleCenter   { return _center; }

- (uint64_t)remoteRead64:(uint64_t)address {
    return _rc ? [_rc remoteRead64From:address] : 0;
}

#pragma mark - 远程调用辅助

/// 把 C 字符串写进 trojanMem 的名字缓冲，返回远端地址（不 malloc）。
- (uint64_t)remoteCString:(const char *)s {
    if (!_rc || !s) return 0;
    size_t n = strlen(s) + 1;
    if (n > 512) return 0;
    uint64_t where = _rc.trojanMem + kAXNameScratch;
    if (![_rc remote_write:where from:s size:n]) return 0;
    return where;
}

- (uint64_t)selFor:(const char *)name {
    NSString *key = [NSString stringWithUTF8String:name];
    NSNumber *cached = _selCache[key];
    if (cached) return cached.unsignedLongLongValue;
    uint64_t p = [self remoteCString:name];
    uint64_t s = p ? RemoteArbCall(_rc, sel_registerName, p) : 0;
    if (s) _selCache[key] = @(s);
    return s;
}

- (uint64_t)clsFor:(const char *)name {
    NSString *key = [NSString stringWithUTF8String:name];
    NSNumber *cached = _clsCache[key];
    if (cached) return cached.unsignedLongLongValue;
    uint64_t p = [self remoteCString:name];
    uint64_t c = p ? RemoteArbCall(_rc, objc_getClass, p) : 0;
    if (c) _clsCache[key] = @(c);
    return c;
}

/// 读远端进程里导出的全局对象（如 UIScreenCapturedDidChangeNotification）。
/// dlsym(RTLD_DEFAULT, name) 拿到变量地址，再读 8 字节拿对象指针。
/// 不走 remote_NSString / remote_alloc_str —— 那条路要在 SpringBoard 里
/// malloc/free，实测偶发把整条通道卡死 5s。
- (uint64_t)remoteGlobalObject:(const char *)symbolName {
    uint64_t p = [self remoteCString:symbolName];
    if (!p) return 0;
    uint64_t addr = RemoteArbCall(_rc, dlsym, (uint64_t)-2 /* RTLD_DEFAULT */, p);
    if (!addr) return 0;
    return [_rc remoteRead64From:addr];
}

/// 在远端进程里造一个 NSString。
/// 不能用 remoteGlobalObject 读 UIScreenCapturedDidChangeNotification：
/// 该符号在 dyld shared cache 的 __DATA 里，vmmapremotepage 走的是
/// vme_object_or_delta 解包，shared cache 页解出来不是内核地址
/// （实测 0x1bfffff718），set_target_kaddr 直接抛 dsexception。
/// NSNotificationCenter 按 isEqual: 匹配名字，等值字符串就够。
- (uint64_t)remoteString:(const char *)utf8 {
    if (!_rc || !utf8) return 0;
    uint64_t cls = [self clsFor:"NSString"];
    uint64_t sel = [self selFor:"stringWithUTF8String:"];
    if (!cls || !sel) return 0;
    size_t n = strlen(utf8) + 1;
    if (n > 256) return 0;
    uint64_t where = _rc.trojanMem + kAXStrScratch;
    if (![_rc remote_write:where from:utf8 size:n]) return 0;
    return [self msg:cls sel:"stringWithUTF8String:" a0:where a1:0 a2:0 a3:0];
}

- (uint64_t)msg:(uint64_t)obj sel:(const char *)name
             a0:(uint64_t)a0 a1:(uint64_t)a1 a2:(uint64_t)a2 a3:(uint64_t)a3 {
    if (!_rc || !obj) return 0;
    _stage = name;
    _rcCalls++;
    return remote_msg(_rc, obj, [self selFor:name], a0, a1, a2, a3);
}

#pragma mark - ABI 参数传递（AX §2.2：NSInvocation + 主线程 invoke）

// 两条硬约束（真机实测）：
//   1) CGRect / CGPoint / CGFloat / BOOL 走 d0-d3 与 x2 低位，remote_msg 只能填
//      x0-x7 的整字，直接 objc_msgSend 会把参数丢光；
//   2) -alloc 和 UIKit 的构造/属性写入必须在 SpringBoard 主线程做。trojan 线程
//      调 [UIView alloc] 会让 SpringBoard SIGABRT respring（probe 证据：
//      probe views.1 → 1.1s 后 phase=background → SpringBoard pid 变化）。
// 所以统一走 AX 的做法：trojan 线程上建 NSInvocation 并填参，
// performSelectorOnMainThread:@selector(invoke) waitUntilDone:YES 在主线程执行，
// 返回后再用 getReturnValue: 读回。
- (uint64_t)newInvocationFor:(uint64_t)target selector:(const char *)name {
    return [self newInvocationFor:target selector:name sigHost:0];
}

/// sigHost：从已有实例取方法签名，避免向类对象发消息触发 +initialize。
/// UIWindow 的 +initialize 在 trojan 线程上不可控，签名从现成窗口借。
- (uint64_t)newInvocationFor:(uint64_t)target selector:(const char *)name sigHost:(uint64_t)sigHost {
    if (!_rc || !target) return 0;
    uint64_t sel = [self selFor:name];
    if (!sel) return 0;
    uint64_t sig = sigHost ? [self msg:sigHost sel:"methodSignatureForSelector:" a0:sel a1:0 a2:0 a3:0] : 0;
    if (!sig) {
        sig = [self msg:target sel:"methodSignatureForSelector:" a0:sel a1:0 a2:0 a3:0];
    }
    if (!sig) {
        AXBridgeLog(@"[UU-WIN]", @"invocation %s: no signature", name);
        return 0;
    }
    uint64_t inv = [self msg:[self clsFor:"NSInvocation"]
                         sel:"invocationWithMethodSignature:" a0:sig a1:0 a2:0 a3:0];
    if (!inv) {
        AXBridgeLog(@"[UU-WIN]", @"invocation %s: factory nil", name);
        return 0;
    }
    [self msg:inv sel:"setTarget:" a0:target a1:0 a2:0 a3:0];
    [self msg:inv sel:"setSelector:" a0:sel a1:0 a2:0 a3:0];
    return inv;
}

- (BOOL)setArgOn:(uint64_t)inv index:(NSUInteger)idx bytes:(const void *)p size:(size_t)sz {
    uint64_t where = _rc.trojanMem + kAXArgScratch;
    if (![_rc remote_write:where from:p size:sz]) {
        AXBridgeLog(@"[UU-WIN]", @"setArg idx=%lu size=%lu: remote_write failed",
                    (unsigned long)idx, (unsigned long)sz);
        return NO;
    }
    [self msg:inv sel:"setArgument:atIndex:" a0:where a1:(uint64_t)idx a2:0 a3:0];
    return !_rc.lastCallTimedOut;
}

/// 唯一的远程调用出口：建 invocation → 主线程 invoke → 读回返回值。
- (BOOL)callMain:(uint64_t)target
        selector:(const char *)name
          values:(const void * const *)vals
           sizes:(const size_t *)sizes
           count:(NSUInteger)cnt
             ret:(void *)ret
         retSize:(size_t)retSize {
    if (!_rc || !target) return NO;
    uint64_t inv = [self newInvocationFor:target selector:name];
    if (!inv) return NO;
    for (NSUInteger i = 0; i < cnt; i++) {
        if (![self setArgOn:inv index:i + 2 bytes:vals[i] size:sizes[i]]) return NO;
    }
    uint64_t selPerform = [self selFor:"performSelectorOnMainThread:withObject:waitUntilDone:"];
    uint64_t selInvoke  = [self selFor:"invoke"];
    if (!selPerform || !selInvoke) return NO;
    // waitUntilDone:YES —— trojan 线程在这里等主线程跑完，返回后对象/返回值都已就绪。
    remote_msg(_rc, inv, selPerform, selInvoke, 0, 1, 0);
    if (_rc.lastCallTimedOut) {
        AXBridgeLog(@"[UU-WIN]", @"callMain %s: invoke on main timed out", name);
        return NO;
    }
    if (ret && retSize > 0) {
        uint64_t where = _rc.trojanMem + kAXRetScratch;
        [self msg:inv sel:"getReturnValue:" a0:where a1:0 a2:0 a3:0];
        [_rc remoteRead:where to:ret size:retSize];
    }
    return YES;
}

// 参数个数固定的简写：UIKit 的 mutation 一律走主线程，避免 trojan 线程直接改视图树。
- (void)main0:(uint64_t)obj sel:(const char *)name {
    [self callMain:obj selector:name values:NULL sizes:NULL count:0 ret:NULL retSize:0];
}

- (BOOL)main1:(uint64_t)obj sel:(const char *)name a0:(uint64_t)a0 {
    const void *vals[1] = { &a0 };
    size_t sizes[1] = { sizeof(a0) };
    return [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

/// 两个整字参数（insertSubview:atIndex: 这类）。与 main1: 一样必须走主线程。
- (BOOL)main2:(uint64_t)obj sel:(const char *)name a0:(uint64_t)a0 a1:(uint64_t)a1 {
    const void *vals[2] = { &a0, &a1 };
    size_t sizes[2] = { sizeof(a0), sizeof(a1) };
    return [self callMain:obj selector:name values:vals sizes:sizes count:2 ret:NULL retSize:0];
}

- (void)main4:(uint64_t)obj sel:(const char *)name
            a0:(uint64_t)a0 a1:(uint64_t)a1 a2:(uint64_t)a2 a3:(uint64_t)a3 {
    const void *vals[4] = { &a0, &a1, &a2, &a3 };
    size_t sizes[4] = { sizeof(a0), sizeof(a1), sizeof(a2), sizeof(a3) };
    [self callMain:obj selector:name values:vals sizes:sizes count:4 ret:NULL retSize:0];
}

/// 不等待版本：只入队不阻塞。主线程的 perform 队列是 FIFO，
/// 后续的 setFrame:/setHidden: 一定排在它之后，顺序仍然成立。
- (BOOL)callMainNoWait:(uint64_t)target
              selector:(const char *)name
                values:(const void * const *)vals
                 sizes:(const size_t *)sizes
                 count:(NSUInteger)cnt {
    return [self callMainNoWait:target selector:name values:vals sizes:sizes count:cnt sigHost:0];
}

- (BOOL)callMainNoWait:(uint64_t)target
              selector:(const char *)name
                values:(const void * const *)vals
                 sizes:(const size_t *)sizes
                 count:(NSUInteger)cnt
               sigHost:(uint64_t)sigHost {
    if (!_rc || !target) return NO;
    uint64_t inv = [self newInvocationFor:target selector:name sigHost:sigHost];
    if (!inv) return NO;
    for (NSUInteger i = 0; i < cnt; i++) {
        if (![self setArgOn:inv index:i + 2 bytes:vals[i] size:sizes[i]]) return NO;
    }
    uint64_t selPerform = [self selFor:"performSelectorOnMainThread:withObject:waitUntilDone:"];
    uint64_t selInvoke  = [self selFor:"invoke"];
    if (!selPerform || !selInvoke) return NO;
    remote_msg(_rc, inv, selPerform, selInvoke, 0, 0, 0);
    return !_rc.lastCallTimedOut;
}


- (uint64_t)allocInit:(const char *)clsName {
    uint64_t cls = [self clsFor:clsName];
    if (!cls) return 0;
    uint64_t obj = 0;
    if (![self callMain:cls selector:"alloc" values:NULL sizes:NULL count:0
                    ret:&obj retSize:sizeof(obj)]) return 0;
    if (!obj) return 0;
    [self callMain:obj selector:"init" values:NULL sizes:NULL count:0 ret:NULL retSize:0];
    return obj;
}

- (uint64_t)allocWindowWithScene {
    uint64_t cls = [self clsFor:"UIWindow"];
    AXBridgeLog(@"[UU-WIN]", @"probe window.1 cls=0x%llx timeout=%d calls=%lu",
                cls, _rc.lastCallTimedOut, (unsigned long)_rcCalls);
    if (!cls) return 0;
    // 分配走 libobjc 的 C 接口 class_createInstance：
    //   - 不发 ObjC 消息，不触发 UIWindow +initialize（+initialize 若在
    //     非主线程跑 UIKit 初始化，会把 trojan 线程连同通道一起卡死）；
    //   - 不经过 +alloc 的 UIKit 断言。
    uint64_t obj = RemoteArbCall(_rc, class_createInstance, cls, 0);
    AXBridgeLog(@"[UU-WIN]", @"probe window.2 createInstance=0x%llx timeout=%d calls=%lu",
                obj, _rc.lastCallTimedOut, (unsigned long)_rcCalls);
    if (!obj) {
        // 回退：主线程 +alloc（class_createInstance 不可用时）
        [self callMain:cls selector:"alloc" values:NULL sizes:NULL count:0
                    ret:&obj retSize:sizeof(obj)];
        AXBridgeLog(@"[UU-WIN]", @"probe window.2b alloc=0x%llx timeout=%d",
                    obj, _rc.lastCallTimedOut);
    }
    if (!obj) {
        AXBridgeLog(@"[UU-WIN]", @"window alloc failed timeout=%d", _rc.lastCallTimedOut);
        return 0;
    }

    uint64_t scene = _scene;
    const void *vals[1] = { &scene };
    size_t sizes[1] = { sizeof(scene) };
    // initWithWindowScene: 会让 SpringBoard 在 scene 注册里回调主队列；
    // 用 waitUntilDone:YES 会把自己锁在主队列外面等自己 → 5s 超时。
    // 这里只入队不等待：init 返回 self，obj 不变；后续 setFrame:/setHidden:
    // 排在同一个 FIFO 队列后面，顺序天然成立。
    BOOL ok = [self callMainNoWait:obj selector:"initWithWindowScene:"
                            values:vals sizes:sizes count:1 sigHost:_sceneHostWin];
    AXBridgeLog(@"[UU-WIN]", @"probe window.3 initWithWindowScene queued ok=%d timeout=%d",
                ok ? 1 : 0, _rc.lastCallTimedOut);
    if (!ok) return 0;
    return obj;
}

- (uint64_t)newArray {
    // NSMutableArray 是 class cluster：+alloc 返回占位对象，-init 返回真正实例。
    // 旧的 allocInit 只读 +alloc 的返回值，拿到的是占位对象，addObject: 会炸。
    // +new = alloc + init，一次调用拿到最终对象，且在主线程执行。
    uint64_t cls = [self clsFor:"NSMutableArray"];
    if (!cls) return 0;
    uint64_t arr = 0;
    if (![self callMain:cls selector:"new" values:NULL sizes:NULL count:0
                    ret:&arr retSize:sizeof(arr)]) return 0;
    return arr;
}

- (uint64_t)newViewWithFrame:(CGRect)frame {
    uint64_t v = [self allocInit:"UIView"];
    AXBridgeLog(@"[UU-WIN]", @"probe view.alloc v=0x%llx timeout=%d", v, _rc.lastCallTimedOut);
    if (v) [self setRect:frame on:v selector:"setFrame:"];
    AXBridgeLog(@"[UU-WIN]", @"probe view.frame v=0x%llx timeout=%d", v, _rc.lastCallTimedOut);
    return v;
}

/// 在 SpringBoard 内用 NSData/UIImage 解码内嵌的 UU AppIcon。
/// PNG 2,132 B，写在 trojanMem 0x3500；不依赖 App bundle 路径，也不 malloc。
- (void)installBallIconOn:(uint64_t)ball {
    if (!_rc || !ball) return;
    if (uu_ball_icon_ax_png_len > 0x0B00) {
        AXBridgeLog(@"[UU-WIN]", @"ball icon skipped: %llu > scratch",
                    (unsigned long long)uu_ball_icon_ax_png_len);
        return;
    }
    if (![_rc remote_write:_rc.trojanMem + kAXIconScratch
                     from:uu_ball_icon_ax_png
                     size:uu_ball_icon_ax_png_len]) {
        AXBridgeLog(@"[UU-WIN]", @"ball icon write failed");
        return;
    }
    uint64_t data = [self msg:[self clsFor:"NSData"]
                          sel:"dataWithBytes:length:"
                           a0:_rc.trojanMem + kAXIconScratch
                           a1:uu_ball_icon_ax_png_len
                           a2:0 a3:0];
    if (!data) {
        AXBridgeLog(@"[UU-WIN]", @"ball icon NSData failed");
        return;
    }
    uint64_t image = [self msg:[self clsFor:"UIImage"]
                           sel:"imageWithData:"
                            a0:data a1:0 a2:0 a3:0];
    if (!image) {
        AXBridgeLog(@"[UU-WIN]", @"ball icon UIImage failed");
        return;
    }
    [self msg:image sel:"retain" a0:0 a1:0 a2:0 a3:0];
    uint64_t iv = [self allocInit:"UIImageView"];
    if (!iv) {
        AXBridgeLog(@"[UU-WIN]", @"ball icon UIImageView failed");
        return;
    }
    [self setRect:CGRectMake(0, 0, kAXHUDBubbleSide, kAXHUDBubbleSide)
               on:iv selector:"setFrame:"];
    [self setBool:NO on:iv selector:"setUserInteractionEnabled:"];
    [self setInteger:UIViewContentModeScaleAspectFill on:iv selector:"setContentMode:"];
    [self main1:iv sel:"setImage:" a0:image];
    [self main1:ball sel:"addSubview:" a0:iv];
    AXBridgeLog(@"[UU-WIN]", @"ball icon installed data=0x%llx image=0x%llx iv=0x%llx",
                (unsigned long long)data, (unsigned long long)image,
                (unsigned long long)iv);
}

- (uint64_t)newGesture:(const char *)clsName target:(uint64_t)target {
    uint64_t g = [self allocInit:clsName];
    if (!g) return 0;
    // addTarget:action: 两个参数都是 id，走 callMain 保证在主线程注册。
    uint64_t action = [self selFor:"addObject:"];
    const void *vals[2] = { &target, &action };
    size_t sizes[2] = { sizeof(uint64_t), sizeof(uint64_t) };
    [self callMain:g selector:"addTarget:action:" values:vals sizes:sizes count:2
                ret:NULL retSize:0];
    return g;
}

- (void)setRect:(CGRect)r on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    const void *vals[1] = { &r };
    size_t sizes[1] = { sizeof(r) };
    if (![self callMain:obj selector:name values:vals sizes:sizes count:1
                    ret:NULL retSize:0]) {
        AXBridgeLog(@"[UU-WIN]", @"setRect %s failed obj=0x%llx", name, obj);
    }
}

- (void)setPoint:(CGPoint)p on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    const void *vals[1] = { &p };
    size_t sizes[1] = { sizeof(p) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

/// 结构体 setter：setTransform:（CGAffineTransform 48 字节）。
/// 横屏下 SpringBoard 的窗口整体被 UIKit 旋转，内容必须反向自转才能正立。
- (void)setAffine:(CGAffineTransform)t on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    const void *vals[1] = { &t };
    size_t sizes[1] = { sizeof(t) };
    if (![self callMain:obj selector:name values:vals sizes:sizes count:1
                    ret:NULL retSize:0]) {
        AXBridgeLog(@"[UU-WIN]", @"setAffine %s failed obj=0x%llx", name, obj);
    }
}

/// 反向自转角：SpringBoard 的场景坐标恒为竖屏（20:02 实测
/// UIScreen.bounds=393x852 时 scene 也是竖屏、windowScene.interfaceOrientation
/// 恒为 1，convertPoint:toCoordinateSpace: 探针同样给 identity——旋转发生在
/// 显示层，不在视图树里）。唯一可靠的两个数据源：
///   · UIScreen.bounds：跟着前台 App 的界面朝向走，横屏时是 852x393 → 定幅度；
///   · UIDevice.orientation：跟着物理姿态走 → 定方向。
///
/// 方向推导（20:03 真机截图：面板文字竖排、内容被转 -90°，需 +90° 回正）：
///   设备顺时针转 90°（Home 键在左）= UIInterfaceOrientationLandscapeLeft(3)
///   = UIDeviceOrientationLandscapeRight(4) → 内容被转 -90° → 自转 +90°。
/// 故 device 4 → +π/2，device 3 → -π/2。
- (CGFloat)hudCounterRotation {
    // 调试口：UU_HUD_ROT=0|90|-90|180 直接钉死自转角。
    // 真机上方向源打架时用它一次定位（不用为每个角度重新打包）。
    const char *rotOverride = getenv("UU_HUD_ROT");
    if (rotOverride && rotOverride[0]) {
        int deg = atoi(rotOverride);
        return (CGFloat)deg * M_PI / 180.0;
    }

    CGRect scr = [self screenBounds];
    BOOL screenLandscape = scr.size.width > scr.size.height;

    // 方向源按可靠性排序（AX 1.6.0 的 synchronizeActiveOrientation 同源）：
    //   1) UIApplication.statusBarOrientation：SpringBoard 跟随前台 App 的界面朝向，
    //      AX 用 application:didChangeStatusBarOrientation: 同步的就是它；
    //   2) keyWindow.windowScene.interfaceOrientation：场景层朝向；
    //   3) UIDevice.orientation：物理姿态，在 SpringBoard 里经常是 0（不可靠）。
    // 14:2x 用户反馈「横屏时缺口不朝上」= 只靠 device 兜底时方向猜反 180°。
    int64_t so = 0;
    uint64_t appCls = [self clsFor:"UIApplication"];
    uint64_t app = appCls ? [self msg:appCls sel:"sharedApplication" a0:0 a1:0 a2:0 a3:0] : 0;
    if (app) {
        [self callMain:app selector:"statusBarOrientation" values:NULL sizes:NULL count:0
                    ret:&so retSize:sizeof(so)];
    }
    int64_t ifo = 0;
    if (app) {
        uint64_t kw = [self msg:app sel:"keyWindow" a0:0 a1:0 a2:0 a3:0];
        uint64_t scene = kw ? [self msg:kw sel:"windowScene" a0:0 a1:0 a2:0 a3:0] : 0;
        if (scene) {
            [self callMain:scene selector:"interfaceOrientation" values:NULL sizes:NULL count:0
                        ret:&ifo retSize:sizeof(ifo)];
        }
    }
    int64_t dev = 0;
    uint64_t clsDev = [self clsFor:"UIDevice"];
    uint64_t curDev = clsDev ? [self msg:clsDev sel:"currentDevice" a0:0 a1:0 a2:0 a3:0] : 0;
    if (curDev) dev = (int64_t)[self msg:curDev sel:"orientation" a0:0 a1:0 a2:0 a3:0];

    CGFloat a = 0.0;
    if (screenLandscape) {
        // 20:03 真机实测：interfaceOrientation=3 时内容被转 -90°（图标缺口朝左）
        // → 自转 +90° 回正。interface 3 与 device 4 是同一个物理姿态。
        if (so == 3) a = M_PI_2;
        else if (so == 4) a = -M_PI_2;
        else if (ifo == 3) a = M_PI_2;
        else if (ifo == 4) a = -M_PI_2;
        else a = (dev == 3) ? -M_PI_2 : M_PI_2;
    } else if (dev == 2) {
        a = M_PI;
    }
    static int64_t sLastDev = -1;
    static int64_t sLastSo = -1;
    static int64_t sLastIfo = -1;
    static int sLastLand = -1;
    int land = screenLandscape ? 1 : 0;
    if (dev != sLastDev || so != sLastSo || ifo != sLastIfo || land != sLastLand) {
        sLastDev = dev;
        sLastSo = so;
        sLastIfo = ifo;
        sLastLand = land;
        AXBridgeLog(@"[UU-WIN]",
                    @"rotation screen=%.0fx%.0f land=%d sb=%lld scene=%lld device=%lld counter=%.3f",
                    scr.size.width, scr.size.height, land, so, ifo, dev, a);
    }
    return a;
}

- (void)setDouble:(double)v on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    const void *vals[1] = { &v };
    size_t sizes[1] = { sizeof(v) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

/// BOOL setter：setHidden: / setOpaque: / setUserInteractionEnabled: /
/// setSecureTextEntry: / setMasksToBounds: / setDisableActions:。
/// NSInvocation 的 setArgument: 会校验字节数，BOOL 必须正好 1 字节。
- (void)setBool:(BOOL)v on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    uint8_t b = v ? 1 : 0;
    const void *vals[1] = { &b };
    size_t sizes[1] = { sizeof(b) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

/// NSInteger setter（setTag: 等），8 字节。
- (void)setInteger:(int64_t)v on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    int64_t iv = v;
    const void *vals[1] = { &iv };
    size_t sizes[1] = { sizeof(iv) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

/// 用 CoreGraphics 造 CGColor：参数全是整数寄存器（x0/x1），
/// 分量数组写在 trojanMem 里。完全不碰 UIColor。
/// UIColor 的类方法（clearColor/blackColor/colorWithRed:…）在跨进程
/// 调用里会把 SpringBoard 打死：16:06 与 16:21 两次安装都停在 color 步骤，
/// 之后整条通道 consecutive 超时。
- (uint64_t)newCGColorR:(double)r g:(double)g b:(double)b a:(double)a {
    if (!_rc) return 0;
    uint64_t cs = RemoteArbCall(_rc, CGColorSpaceCreateDeviceRGB);
    if (!cs) return 0;
    double comps[4] = { r, g, b, a };
    uint64_t where = _rc.trojanMem + kAXColorScratch;
    if (![_rc remote_write:where from:comps size:sizeof(comps)]) return 0;
    return RemoteArbCall(_rc, CGColorCreate, cs, where);
}

/// 传一个裸指针参数（CALayer.backgroundColor 这类）。
- (void)setPtr:(uint64_t)v on:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return;
    const void *vals[1] = { &v };
    size_t sizes[1] = { sizeof(v) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
}

- (CGRect)getRect:(uint64_t)obj selector:(const char *)name {
    if (!_rc || !obj) return CGRectZero;
    CGRect r = CGRectZero;
    if (![self callMain:obj selector:name values:NULL sizes:NULL count:0
                    ret:&r retSize:sizeof(r)]) return CGRectZero;
    return r;
}

/// 带一个 id 参数的 CGRect getter（locationInView: 这类）。
- (CGRect)getRect:(uint64_t)obj selector:(const char *)name arg:(uint64_t)arg {
    if (!_rc || !obj) return CGRectZero;
    CGRect r = CGRectZero;
    const void *vals[1] = { &arg };
    size_t sizes[1] = { sizeof(arg) };
    if (![self callMain:obj selector:name values:vals sizes:sizes count:1
                    ret:&r retSize:sizeof(r)]) return CGRectZero;
    return r;
}

- (CGPoint)pointOf:(uint64_t)obj selector:(const char *)name {
    // locationInView: 要一个 UIView*；传 nil = 窗口坐标（AX 同款）。
    CGRect r = [self getRect:obj selector:name arg:0];
    return r.origin;
}

- (CGRect)screenBounds {
    uint64_t screen = [self msg:[self clsFor:"UIScreen"] sel:"mainScreen" a0:0 a1:0 a2:0 a3:0];
    if (!screen) return _screenBounds;
    CGRect r = [self getRect:screen selector:"bounds"];
    if (r.size.width < 1 || r.size.height < 1) return _screenBounds;
    return r;
}

- (CGSize)remoteScreenSize {
    return [self screenBounds].size;
}

- (void)beginCATransaction {
    // CATransaction 的 begin/commit 会建事务对象，不能在 trojan 线程直接调。
    uint64_t cls = [self clsFor:"CATransaction"];
    [self main0:cls sel:"begin"];
    [self setBool:YES on:cls selector:"setDisableActions:"];
}

- (void)commitCATransaction {
    uint64_t cls = [self clsFor:"CATransaction"];
    [self main0:cls sel:"commit"];
}

- (NSUInteger)countOf:(uint64_t)array {
    return (NSUInteger)[self msg:array sel:"count" a0:0 a1:0 a2:0 a3:0];
}

- (void)clear:(uint64_t)array {
    [self main0:array sel:"removeAllObjects"];
}

/// AX 主题卡：把预渲染中文贴图写进 SpringBoard 内单独 mmap 的一页，
/// 用 NSData -> UIImage -> UIImageView 挂到 _host。菜单热区用透明 UIView
/// + UITapGestureRecognizer(target=NSMutableArray, action=addObject:)，
/// App 侧 poll 读数组回调 Swift，不往远程传 NSString/CATextLayer（锁屏红线）。
- (void)installPanelMenuOn:(uint64_t)host {
    if (!_rc || !host) return;
    // AX 1.6.0 同款整块面板：贴图由 App 侧渲染后经 updatePanelTexture: 推过来，
    // 这里只挂一个 UITapGestureRecognizer，点击坐标回传给 App 做命中测试。
    // 这样不再需要每行一个透明热区 + 一个数组（旧方案 5 组，约 100 次远程调用）。
    _hostTapArray = [self newArray];
    _hostTap = [self newGesture:"UITapGestureRecognizer" target:_hostTapArray];
    // 故意不挂到 host 上：面板点击统一由窗口那个长按(0s)手势判定，
    // 多挂一个 tap 会和它抢同一次触摸（13:52 实测：后挂的会把先挂的顶掉）。
    AXBridgeLog(@"[UU-WIN]", @"panel tap installed host=0x%llx arr=0x%llx tap=0x%llx",
                host, _hostTapArray, _hostTap);
}

/// 把 App 渲染好的 557x360 @2x PNG 写进 SpringBoard 里的 1MB 匿名页，
/// 再 NSData -> UIImage -> UIImageView 挂到 _host 上。
- (BOOL)updatePanelTexture:(NSData *)png {
    if (!_rc || !_host || png.length == 0) return NO;
    static uint64_t sTexMem = 0;
    static uint64_t sTexCap = 0;
    if (!sTexMem) {
        sTexCap = 1 << 20;
        sTexMem = RemoteArbCallWithTimeout(100, _rc, mmap, 0, sTexCap,
            VM_PROT_READ | VM_PROT_WRITE, MAP_PRIVATE | MAP_ANON, (uint64_t)-1, 0);
        if (!sTexMem || sTexMem == UINT64_MAX) {
            sTexMem = 0;
            AXBridgeLog(@"[UU-WIN]", @"panel texture mmap failed");
            return NO;
        }
        RemoteArbCallWithTimeout(100, _rc, memset, sTexMem, 0, sTexCap);
        AXBridgeLog(@"[UU-WIN]", @"panel texture mem=0x%llx cap=%llu", sTexMem, sTexCap);
    }
    if (png.length > sTexCap) return NO;
    if (![_rc remote_write:sTexMem from:png.bytes size:png.length]) {
        AXBridgeLog(@"[UU-WIN]", @"panel texture write failed len=%lu", (unsigned long)png.length);
        return NO;
    }
    uint64_t data = [self msg:[self clsFor:"NSData"] sel:"dataWithBytes:length:"
                          a0:sTexMem a1:png.length a2:0 a3:0];
    uint64_t image = data ? [self msg:[self clsFor:"UIImage"] sel:"imageWithData:"
                                   a0:data a1:0 a2:0 a3:0] : 0;
    if (!image) {
        AXBridgeLog(@"[UU-WIN]", @"panel texture image failed len=%lu", (unsigned long)png.length);
        return NO;
    }
    [self msg:image sel:"retain" a0:0 a1:0 a2:0 a3:0];
    if (!_panelIV) {
        _panelIV = [self allocInit:"UIImageView"];
        if (!_panelIV) return NO;
        [self msg:_panelIV sel:"retain" a0:0 a1:0 a2:0 a3:0];
        [self setRect:CGRectMake(0, 0, 557, 360) on:_panelIV selector:"setFrame:"];
        [self setBool:NO on:_panelIV selector:"setUserInteractionEnabled:"];
        [self setInteger:UIViewContentModeScaleAspectFit on:_panelIV selector:"setContentMode:"];
        [self main1:_host sel:"addSubview:" a0:_panelIV];
    }
    [self main1:_panelIV sel:"setImage:" a0:image];
    AXBridgeLog(@"[UU-WIN]", @"panel texture len=%lu iv=0x%llx",
                (unsigned long)png.length, _panelIV);
    return YES;
}

/// 绘制层贴图：与面板同一套「远程写页 → NSData → UIImage → UIImageView」，
/// 但用独立的 1MB 匿名页，避免和面板贴图互相覆盖；视图插到 _canvas 最底层。
- (BOOL)updateDrawTexture:(NSData *)png size:(CGSize)size {
    // 绘制层挂在 _win 上，不挂 _canvas：_canvas 是面板容器，收起面板时会被
    // setHidden:YES，绘制层跟着一起消失（球还在、绘制全没了）。
    if (!_rc || !_win || png.length == 0) {
        AXBridgeLog(@"[UU-DRAW]", @"texture skip rc=%p win=0x%llx len=%lu",
                    _rc, _win, (unsigned long)png.length);
        return NO;
    }
    static uint64_t sDrawMem = 0;
    static uint64_t sDrawCap = 0;
    if (!sDrawMem) {
        sDrawCap = 1 << 20;
        sDrawMem = RemoteArbCallWithTimeout(100, _rc, mmap, 0, sDrawCap,
            VM_PROT_READ | VM_PROT_WRITE, MAP_PRIVATE | MAP_ANON, (uint64_t)-1, 0);
        if (!sDrawMem || sDrawMem == UINT64_MAX) {
            sDrawMem = 0;
            AXBridgeLog(@"[UU-DRAW]", @"draw texture mmap failed");
            return NO;
        }
        RemoteArbCallWithTimeout(100, _rc, memset, sDrawMem, 0, sDrawCap);
        AXBridgeLog(@"[UU-DRAW]", @"draw texture mem=0x%llx cap=%llu", sDrawMem, sDrawCap);
    }
    if (png.length > sDrawCap) {
        AXBridgeLog(@"[UU-DRAW]", @"texture oversize len=%lu cap=%llu",
                    (unsigned long)png.length, sDrawCap);
        return NO;
    }
    if (![_rc remote_write:sDrawMem from:png.bytes size:png.length]) {
        AXBridgeLog(@"[UU-DRAW]", @"draw texture write failed len=%lu", (unsigned long)png.length);
        return NO;
    }

    uint64_t data = [self msg:[self clsFor:"NSData"] sel:"dataWithBytes:length:"
                          a0:sDrawMem a1:png.length a2:0 a3:0];
    uint64_t image = data ? [self msg:[self clsFor:"UIImage"] sel:"imageWithData:"
                                   a0:data a1:0 a2:0 a3:0] : 0;
    if (!image) {
        AXBridgeLog(@"[UU-DRAW]", @"draw texture image failed len=%lu", (unsigned long)png.length);
        return NO;
    }
    [self msg:image sel:"retain" a0:0 a1:0 a2:0 a3:0];

    // 朝向：横屏游戏时 SpringBoard 的窗口仍是竖屏场景，贴图必须按当前界面
    // 朝向自转，否则 852x393 的横屏内容会被塞进 393x852 的竖屏窗口，
    // 小地图跑到左下角（12:28 真机截图）。
    _hudRotation = [self hudCounterRotation];
    _drawSize = size;

    if (!_drawIV) {
        _drawIV = [self allocInit:"UIImageView"];
        if (!_drawIV) {
            AXBridgeLog(@"[UU-DRAW]", @"texture iv alloc failed (rc=%p canvas=0x%llx)",
                        _rc, _canvas);
            return NO;
        }
        [self msg:_drawIV sel:"retain" a0:0 a1:0 a2:0 a3:0];
        [self applyDrawGeometry];
        [self setBool:NO on:_drawIV selector:"setUserInteractionEnabled:"];
        [self setBool:NO on:_drawIV selector:"setOpaque:"];
        [self setInteger:UIViewContentModeScaleToFill on:_drawIV selector:"setContentMode:"];
        // 压到最底层：球、面板都在它上面。_win 是常驻窗口，_canvas 收起时隐藏。
        // 必须走主线程（main2:）。12:01 实测：这一句在 trojan 线程上执行，
        // 2ms 后 SpringBoard 就 SIGABRT respring（pid 987→1090），紧接着的
        // setImage: 再也拿不到 methodSignature，设备停在锁屏。UIKit 的视图树
        // 变更只能在 SpringBoard 主线程做，与 addSubview: 同一条规矩。
        if (![self main2:_win sel:"insertSubview:atIndex:" a0:_drawIV a1:0]) {
            AXBridgeLog(@"[UU-DRAW]", @"draw texture insertSubview failed win=0x%llx iv=0x%llx",
                        _win, _drawIV);
            return NO;
        }
    } else {
        [self applyDrawGeometry];
    }
    if (![self main1:_drawIV sel:"setImage:" a0:image]) {
        AXBridgeLog(@"[UU-DRAW]", @"draw texture setImage failed len=%lu iv=0x%llx",
                    (unsigned long)png.length, _drawIV);
        return NO;
    }
    AXBridgeLog(@"[UU-DRAW]", @"draw texture len=%lu iv=0x%llx %.0fx%.0f",
                (unsigned long)png.length, _drawIV, size.width, size.height);
    return YES;
}

- (void)setDrawVisible:(BOOL)visible {
    if (!_drawIV) return;
    [self setBool:!visible on:_drawIV selector:"setHidden:"];
    AXBridgeLog(@"[UU-DRAW]", @"draw visible=%d iv=0x%llx", visible ? 1 : 0, _drawIV);
}

/// 绘制层几何：bounds 用贴图尺寸（横屏 852x393），center 用窗口 bounds 中心，
/// 再按 _hudRotation 自转。不能用 setFrame: —— 它同时改 bounds 和 center，
/// 横屏下会把贴图拉成竖屏尺寸，小地图落到屏幕左下角。
- (void)applyDrawGeometry {
    if (!_drawIV) return;
    // 绘制层挂在 _win 上：收起时窗口只有 60x60，center 必须按窗口 frame 原点
    // 换算到屏幕中心，否则贴图会以球心为中心、整屏偏移。
    CGRect winF = [self getRect:_win selector:"frame"];
    CGFloat w = MIN(_screenBounds.size.width, _screenBounds.size.height);
    CGFloat h = MAX(_screenBounds.size.width, _screenBounds.size.height);
    if (w < 1 || h < 1) return;
    [self setRect:CGRectMake(0, 0, _drawSize.width, _drawSize.height)
               on:_drawIV selector:"setBounds:"];
    [self setPoint:CGPointMake(w / 2.0 - winF.origin.x, h / 2.0 - winF.origin.y)
                on:_drawIV selector:"setCenter:"];
    [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                 on:_drawIV selector:"setTransform:"];
}

/// 在 SpringBoard 里 kill 目标进程。
/// App 自己受沙盒限制，kill 别的 App 一律 EPERM；SpringBoard 与目标同 uid（mobile），
/// 由它调 kill(2) 才有权限。用于菜单的「退出游戏 / 退出后台 App」。
- (BOOL)remoteKillPid:(int32_t)pid {
    if (!_rc || pid <= 0) {
        AXBridgeLog(@"[UU-KILL]", @"remote kill skip rc=%p pid=%d", _rc, pid);
        return NO;
    }
    int32_t r = (int32_t)RemoteArbCallWithTimeout(2, _rc, kill, (uint64_t)pid, (uint64_t)SIGKILL);
    AXBridgeLog(@"[UU-KILL]", @"remote kill pid=%d rc=%d timeout=%d",
                pid, r, _rc.lastCallTimedOut);
    return r == 0;
}

/// SpringBoard 侧关自动熄屏。App 退后台后自身 isIdleTimerDisabled 失效，
/// 必须让宿主进程把 idle timer 关掉，否则 30s 后整机熄屏。
- (BOOL)setSpringBoardIdleTimerDisabled:(BOOL)disabled {
    if (!_rc) {
        AXBridgeLog(@"[UU-WIN]", @"idleTimer skip: rc nil");
        return NO;
    }
    // 首选 SBIdleTimerGlobalCoordinator：SpringBoard 真正的 idle timer 聚合器。
    // UIApplication 的 idleTimerDisabled 在 SpringBoard 进程里会被策略层覆盖，
    // 04:01 / 10:34 两次都返回成功但屏幕仍按 30s 熄灭。
    uint64_t coordCls = [self clsFor:"SBIdleTimerGlobalCoordinator"];
    if (coordCls) {
        uint64_t coord = [self msg:coordCls sel:"sharedInstance" a0:0 a1:0 a2:0 a3:0];
        if (coord) {
            [self setBool:disabled on:coord selector:"setIdleTimerDisabled:"];
            AXBridgeLog(@"[UU-WIN]", @"idleTimer coordinator disabled=%d obj=0x%llx",
                        disabled ? 1 : 0, coord);
            return YES;
        }
    }
    // 回退：UIApplication（旧路径，保留兜底）
    uint64_t app = [self msg:[self clsFor:"UIApplication"] sel:"sharedApplication"
                          a0:0 a1:0 a2:0 a3:0];
    if (!app) {
        AXBridgeLog(@"[UU-WIN]", @"idleTimer: sharedApplication nil");
        return NO;
    }
    [self setBool:disabled on:app selector:"setIdleTimerDisabled:"];
    AXBridgeLog(@"[UU-WIN]", @"idleTimer disabled=%d app=0x%llx",
                disabled ? 1 : 0, app);
    return YES;
}

/// 取一次面板点击（host 本地坐标），取完清空数组。
- (BOOL)takePanelTapPoint:(CGPoint *)out {
    if (!_hostTapArray) return NO;
    if ([self countOf:_hostTapArray] == 0) return NO;
    uint64_t g = [self msg:_hostTapArray sel:"objectAtIndex:" a0:0 a1:0 a2:0 a3:0];
    [self clear:_hostTapArray];
    if (!g) return NO;
    CGRect r = [self getRect:g selector:"locationInView:" arg:_host];
    CGRect w = [self getRect:g selector:"locationInView:" arg:_win];
    AXBridgeLog(@"[UU-PANEL]", @"host tap raw=(%.1f,%.1f) win=(%.1f,%.1f)",
                r.origin.x, r.origin.y, w.origin.x, w.origin.y);
    if (out) *out = r.origin;
    return YES;
}

/// 窗口 tap 兜底：复用 _tapArray 里的手势对象，返回 host 设计坐标（557x360）。
/// 点在面板外时坐标会落在 0..557/0..360 之外，调用方据此区分面板点击与收起。
/// 单独再挂一个 tap 会顶掉 _tap（13:52 实测），所以只能复用同一个手势。
- (BOOL)takeWindowTapPoint:(CGPoint *)out {
    if (!_tapArray || !_host) return NO;
    if ([self countOf:_tapArray] == 0) return NO;
    uint64_t g = [self msg:_tapArray sel:"objectAtIndex:" a0:0 a1:0 a2:0 a3:0];
    [self clear:_tapArray];
    if (!g) return NO;
    CGRect r = [self getRect:g selector:"locationInView:" arg:_host];
    AXBridgeLog(@"[UU-PANEL]", @"win tap host=(%.1f,%.1f)", r.origin.x, r.origin.y);
    if (out) *out = r.origin;
    return YES;
}

- (void)warmClasses {
    static const char *names[] = {
        "UIApplication", "UIScreen", "UIView", "UIWindow", "UIColor", "CALayer",
        "NSMutableArray", "UITextField", "UIPanGestureRecognizer",
        "UITapGestureRecognizer", "NSNotificationCenter", "NSInvocation", "NSData", "UIImage", "UIImageView",
        "NSMethodSignature", "CATransaction", "NSObject", NULL
    };
    for (int i = 0; names[i]; i++) {
        uint64_t c = [self clsFor:names[i]];
        AXBridgeLog(@"[UU-WIN]", @"warm class %s=0x%llx timeout=%d",
                    names[i], c, _rc.lastCallTimedOut);
    }
}

/// ObjC 异常兜底：UIKit 的断言/NSInvocation 的参数校验会抛 NSException，
/// 穿过 Swift 的 rcQueue.sync 会直接 std::terminate（16:33 的 UU SIGABRT）。
/// 这里接住并把 stage / name / reason 落盘，App 不崩，kernel r/w 也能正常收尾。
- (BOOL)installWithBubbleCenter:(CGPoint)bubbleCenter level:(double)level {
    @try {
        return [self installUnsafeWithBubbleCenter:bubbleCenter level:level];
    } @catch (NSException *e) {
        NSString *reason = e.reason ?: @"";
        AXBridgeLog(@"[UU-WIN]", @"install exception stage=%s name=%s reason=%s",
                    _stage ?: "?", e.name.UTF8String ?: "?", reason.UTF8String ?: "?");
        _lastError = [NSString stringWithFormat:@"%@ at %s: %@",
                      e.name ?: @"NSException", _stage ?: "?", reason];
        return NO;
    }
}

- (BOOL)installUnsafeWithBubbleCenter:(CGPoint)bubbleCenter level:(double)level {
    if (!_rc) {
        _lastError = @"RemoteCall not ready";
        return NO;
    }
    if (_win) return YES;

    _center = bubbleCenter;
    [_rc resetCallHealth];
    CFAbsoluteTime installT0 = CFAbsoluteTimeGetCurrent();
    AXBridgeLog(@"[UU-WIN]", @"install begin bubble=(%.1f,%.1f) level=%.1f",
                bubbleCenter.x, bubbleCenter.y, level);

    // warmClasses 会额外打 15 次远程调用；RemoteCall 通道在 ~100 次调用后
    // 出现状态损坏（16:06 / 16:21 都在第 ~100 次调用处把 SpringBoard 打死）。
    // 类解析本身很快，改为按需解析，省下的调用额度留给建窗。
    AXBridgeLog(@"[UU-WIN]", @"install step=warm(skip) t=+%.3fs",
                CFAbsoluteTimeGetCurrent() - installT0);

    AXBridgeLog(@"[UU-WIN]", @"probe app.1 getClass UIApplication");
    uint64_t clsApp = [self clsFor:"UIApplication"];
    AXBridgeLog(@"[UU-WIN]", @"probe app.2 cls=0x%llx", clsApp);
    _app = [self msg:clsApp sel:"sharedApplication" a0:0 a1:0 a2:0 a3:0];
    AXBridgeLog(@"[UU-WIN]", @"probe app.3 sharedApplication=0x%llx timeout=%d",
                _app, _rc.lastCallTimedOut);
    if (!_app) {
        _lastError = @"sharedApplication returned 0";
        return NO;
    }
    if (![self installChannelOK:"sharedApplication"]) return NO;

    // 跨实例清理：只在真的存在带 tag 的残留窗时才需要。
    // 目前 HUD 从未成功建窗，跳过这 60+ 次远程调用（通道调用额度有限）。
    // 等 HUD 稳定后再恢复：cleanupStaleWindows 内部会按 tag 过滤。

    AXBridgeLog(@"[UU-WIN]", @"probe scene.1 keyWindow");
    uint64_t keyWin = [self msg:_app sel:"keyWindow" a0:0 a1:0 a2:0 a3:0];
    AXBridgeLog(@"[UU-WIN]", @"probe scene.2 keyWin=0x%llx timeout=%d", keyWin, _rc.lastCallTimedOut);
    _scene = keyWin ? [self msg:keyWin sel:"windowScene" a0:0 a1:0 a2:0 a3:0] : 0;
    if (_scene) _sceneHostWin = keyWin;
    const char *sceneFrom = _scene ? "keyWindow" : "none";
    if (!_scene) {
        // keyWindow 在 SpringBoard 上可能为空：遍历 windows，跳过 tag=0x585850 的残留窗。
        uint64_t wins = [self msg:_app sel:"windows" a0:0 a1:0 a2:0 a3:0];
        NSInteger cnt = wins ? (NSInteger)[self msg:wins sel:"count" a0:0 a1:0 a2:0 a3:0] : 0;
        for (NSInteger i = 0; i < cnt; i++) {
            uint64_t w = [self msg:wins sel:"objectAtIndex:" a0:(uint64_t)i a1:0 a2:0 a3:0];
            if (!w) continue;
            NSInteger tag = (NSInteger)[self msg:w sel:"tag" a0:0 a1:0 a2:0 a3:0];
            if (tag == kAXHUDWindowTag) continue;
            uint64_t scene = [self msg:w sel:"windowScene" a0:0 a1:0 a2:0 a3:0];
            if (scene) {
                _scene = scene;
                _sceneHostWin = w;
                sceneFrom = "windows[]";
                break;
            }
        }
    }
    if (!_scene) {
        _lastError = @"SpringBoard windowScene is nil";
        AXBridgeLog(@"[UU-WIN]", @"install fail stage=scene keyWin=0x%llx", keyWin);
        return NO;
    }
    AXBridgeLog(@"[UU-WIN]", @"install scene from=%s scene=0x%llx", sceneFrom, _scene);
    AXBridgeLog(@"[UU-WIN]", @"install step=scene-ok t=+%.3fs", CFAbsoluteTimeGetCurrent() - installT0);
    if (![self installChannelOK:"scene"]) return NO;

    AXBridgeLog(@"[UU-WIN]", @"probe screen.1 mainScreen");
    _screen = [self msg:[self clsFor:"UIScreen"] sel:"mainScreen" a0:0 a1:0 a2:0 a3:0];
    AXBridgeLog(@"[UU-WIN]", @"probe screen.2 screen=0x%llx timeout=%d", _screen, _rc.lastCallTimedOut);
    CGRect screen = [self screenBounds];
    AXBridgeLog(@"[UU-WIN]", @"probe screen.3 bounds=%.0fx%.0f", screen.size.width, screen.size.height);
    _screenBounds = screen;
    AXBridgeLog(@"[UU-WIN]", @"install step=screen screen=0x%llx %.0fx%.0f t=+%.3fs",
                _screen, screen.size.width, screen.size.height,
                CFAbsoluteTimeGetCurrent() - installT0);
    if (![self installChannelOK:"screen"]) return NO;

    // ---- L9 面板（先建，球后建，球在合成树上层）----
    AXBridgeLog(@"[UU-WIN]", @"probe views.1 canvas");
    // 场景坐标恒为竖屏：装包时前台可能已是横屏游戏（screen=852x393），
    // 画布/遮罩必须按短边 x 长边建，否则展开后可见区被横着切一刀。
    CGFloat Wp0 = MIN(screen.size.width, screen.size.height);
    CGFloat Hp0 = MAX(screen.size.width, screen.size.height);
    _canvas = [self newViewWithFrame:CGRectMake(0, 0, Wp0, Hp0)];
    AXBridgeLog(@"[UU-WIN]", @"probe views.2 canvas=0x%llx timeout=%d", _canvas, _rc.lastCallTimedOut);
    _dim    = [self newViewWithFrame:CGRectMake(0, 0, Wp0, Hp0)];
    AXBridgeLog(@"[UU-WIN]", @"probe views.3 dim=0x%llx timeout=%d", _dim, _rc.lastCallTimedOut);
    // host 与菜单贴图 1:1（290x230）：贴图按 (0,0) 原尺寸绘制，热区才能用像素坐标
    // 直接对齐；用 320x320 会在右侧/底部留出 30/90pt 的空白卡片，行也整体偏移。
    _host   = [self newViewWithFrame:CGRectMake(20, 60, 557, 360)];
    AXBridgeLog(@"[UU-WIN]", @"install step=views canvas=0x%llx dim=0x%llx host=0x%llx t=+%.3fs",
                _canvas, _dim, _host, CFAbsoluteTimeGetCurrent() - installT0);
    if (!_canvas || !_dim || !_host) {
        _lastError = @"panel views alloc failed";
        return NO;
    }
    if (![self installChannelOK:"views"]) return NO;

    // 颜色全部走 CoreGraphics：CGColorCreate 是 C 函数，参数走整数寄存器，
    // 不碰 UIColor 的类方法（clearColor/blackColor 两次把 SpringBoard 打死）。
    uint64_t clear = 0;  // nil = 透明
    uint64_t blackCG = [self newCGColorR:0 g:0 b:0 a:1];
    uint64_t cardCG  = [self newCGColorR:0.08 g:0.09 b:0.10 a:0.94];
    AXBridgeLog(@"[UU-WIN]", @"install step=colors blackCG=0x%llx cardCG=0x%llx calls=%lu t=+%.3fs",
                blackCG, cardCG, (unsigned long)_rcCalls, CFAbsoluteTimeGetCurrent() - installT0);

    [self main1:_canvas sel:"setBackgroundColor:" a0:clear];
    [self setDouble:0.0 on:_canvas selector:"setAlpha:"];
    [self setBool:YES on:_canvas selector:"setHidden:"];

    uint64_t dimLayer = 0;
    [self callMain:_dim selector:"layer" values:NULL sizes:NULL count:0
                ret:&dimLayer retSize:sizeof(dimLayer)];
    if (dimLayer) [self setPtr:blackCG on:dimLayer selector:"setBackgroundColor:"];
    [self setDouble:0.35 on:_dim selector:"setAlpha:"];

    // -[UIView layer] 也走主线程：UIKit 视图的 layer 访问在后台线程会触发断言，
    // 被 RemoteCall 的异常端口吞掉后整条通道变哑（不崩、只超时）。
    uint64_t hostLayer = 0;
    [self callMain:_host selector:"layer" values:NULL sizes:NULL count:0
                ret:&hostLayer retSize:sizeof(hostLayer)];
    if (hostLayer) {
        [self setPtr:cardCG on:hostLayer selector:"setBackgroundColor:"];
        [self setDouble:18.0 on:hostLayer selector:"setCornerRadius:"];
        [self setBool:YES on:hostLayer selector:"setMasksToBounds:"];
    }

    [self main1:_canvas sel:"addSubview:" a0:_dim];
    [self main1:_canvas sel:"addSubview:" a0:_host];
    [self installPanelMenuOn:_host];

    // dim 点击：target 是 NSMutableArray，action 是 addObject:（App 轮询计数）
    _dimTapArray = [self newArray];
    _dimTap = [self newGesture:"UITapGestureRecognizer" target:_dimTapArray];
    // 同上：dim 不再单独挂 tap，点空白收起由窗口长按手势按坐标判。
    AXBridgeLog(@"[UU-WIN]", @"install step=gesture arr=0x%llx tap=0x%llx calls=%lu t=+%.3fs",
                _dimTapArray, _dimTap, (unsigned long)_rcCalls, CFAbsoluteTimeGetCurrent() - installT0);

    // ---- L3 交互窗口 ----
    _win = [self allocWindowWithScene];
    if (!_win) {
        _lastError = @"initWithWindowScene: failed";
        AXBridgeLog(@"[UU-WIN]", @"install fail stage=window scene=0x%llx", _scene);
        return NO;
    }
    AXBridgeLog(@"[UU-WIN]", @"install window=0x%llx t=+%.3fs", _win,
                CFAbsoluteTimeGetCurrent() - installT0);
    if (![self installChannelOK:"window"]) return NO;
    // 故意 retain：teardown 的 cancel 是 wait=NO，若主线程还没跑完取消，
    // 延迟 setHidden: 的 target 必须仍然存活。AX 同样不释放这些远程对象。
    [self msg:_win sel:"retain" a0:0 a1:0 a2:0 a3:0];

    [self setRect:CGRectMake(bubbleCenter.x - kAXHUDBubbleSide / 2.0,
                             bubbleCenter.y - kAXHUDBubbleSide / 2.0,
                             kAXHUDBubbleSide, kAXHUDBubbleSide)
               on:_win selector:"setFrame:"];
    [self setInteger:(int64_t)kAXHUDWindowTag on:_win selector:"setTag:"];
    [self setBool:NO on:_win selector:"setOpaque:"];
    [self setBool:YES on:_win selector:"setUserInteractionEnabled:"];
    [self main1:_win sel:"setBackgroundColor:" a0:clear];
    [self setDouble:(level > 0 ? level : kAXHUDWindowLevel) on:_win selector:"setWindowLevel:"];
    AXBridgeLog(@"[UU-WIN]", @"install level=%.1f tag=0x%lx t=+%.3fs",
                (level > 0 ? level : kAXHUDWindowLevel), (unsigned long)kAXHUDWindowTag,
                CFAbsoluteTimeGetCurrent() - installT0);

    // canvas 铺满屏幕；collapsed 时隐藏
    [self setRect:CGRectMake(0, 0, Wp0, Hp0)
               on:_canvas selector:"setFrame:"];
    [self main1:_win sel:"addSubview:" a0:_canvas];

    // 球 60pt / 圆角 30 / #12a9b8
    _ball = [self newViewWithFrame:CGRectMake(0, 0, kAXHUDBubbleSide, kAXHUDBubbleSide)];
    if (!_ball) {
        _lastError = @"ball alloc failed";
        return NO;
    }
    [self msg:_ball sel:"retain" a0:0 a1:0 a2:0 a3:0];
    uint64_t ballCG = [self newCGColorR:18.0 / 255.0
                                      g:169.0 / 255.0
                                      b:184.0 / 255.0
                                      a:1.0];
    [self main1:_ball sel:"setBackgroundColor:" a0:0];
    uint64_t ballLayer = 0;
    [self callMain:_ball selector:"layer" values:NULL sizes:NULL count:0
                ret:&ballLayer retSize:sizeof(ballLayer)];
    if (ballLayer) {
        [self setPtr:ballCG on:ballLayer selector:"setBackgroundColor:"];
        [self setDouble:(kAXHUDBubbleSide / 2.0) on:ballLayer selector:"setCornerRadius:"];
        [self setBool:YES on:ballLayer selector:"setMasksToBounds:"];
    }
    [self main1:_win sel:"addSubview:" a0:_ball];
    [self installBallIconOn:_ball];
    // 球与面板一起反向自转：场景是竖屏坐标，横屏时整窗被系统转了 90°。
    // 图标资源按“自然方向”（缺口朝上）提供，自转后在任何界面朝向下都正立。
    _hudRotation = [self hudCounterRotation];
    [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                 on:_ball selector:"setTransform:"];
    [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                 on:_host selector:"setTransform:"];
    AXBridgeLog(@"[UU-WIN]", @"hud counter-rotation=%.3f applied to ball+host", _hudRotation);
    if (![self installChannelOK:"ball"]) return NO;

    // ---- L8 常驻 secure 层（AX 0x10057EF84 同一动作）----
    _shield = [self allocInit:"UITextField"];
    if (_shield) {
        [self setRect:CGRectMake(0, 0, kAXHUDBubbleSide, kAXHUDBubbleSide)
                   on:_shield selector:"setFrame:"];
        [self setBool:NO on:_shield selector:"setUserInteractionEnabled:"];
        [self main1:_shield sel:"setBackgroundColor:" a0:clear];
        [self setBool:YES on:_shield selector:"setSecureTextEntry:"];
        [self main1:_ball sel:"addSubview:" a0:_shield];
    }

    // ---- L8 第二层：UIScreenCapturedDidChangeNotification ----
    // 与 dim 点击同一套：observer = NSMutableArray、selector = addObject:，
    // poll 里读数组计数，不再每 300ms 远程查 isCaptured。
    _captureArray = [self newArray];
    uint64_t noteCenter = [self msg:[self clsFor:"NSNotificationCenter"]
                                 sel:"defaultCenter" a0:0 a1:0 a2:0 a3:0];
    uint64_t noteName = [self remoteString:"UIScreenCapturedDidChangeNotification"];
    if (_captureArray && noteCenter && noteName) {
        [self main4:noteCenter sel:"addObserver:selector:name:object:"
                 a0:_captureArray a1:[self selFor:"addObject:"] a2:noteName a3:0];
        _captureNotify = YES;
    }

    // ---- L4 手势：单个「长按(0s)」承担 tap + 拖动 ----
    // 不用 UITapGestureRecognizer：它的 locationInView: 在 poll 里读到的恒是
    // host 中心（14:13 真机：点 (110,224) 读到 (278.5,180)），拿不到真实落点。
    // 长按(0s) 在 Began/Changed 阶段触摸还活着，坐标是准的；Ended 时用最后
    // 记录的点判 tap。只挂这一个，避免两个手势互相顶掉（13:52 实测）。
    _panArray = [self newArray];
    _pan = [self newGesture:"UILongPressGestureRecognizer" target:_panArray];
    if (_pan) {
        [self setDouble:0.0 on:_pan selector:"setMinimumPressDuration:"];
        [self setDouble:10000.0 on:_pan selector:"setAllowableMovement:"];
        [self main1:_win sel:"addGestureRecognizer:" a0:_pan];
    }

    // 注意：不要再给 _win 挂第二个 tap。13:52 实测：同一次触摸只有一个 tap
    // 能进 action，后挂的那个会把 _tap 顶掉，球点击直接失效。
    // 面板坐标复用 _tapArray 里的手势对象读 locationInView:_host。

    // 只用 setHidden:NO，不用 makeKeyAndVisible（AX 红线）。
    [self setBool:NO on:_win selector:"setHidden:"];
    AXBridgeLog(@"[UU-WIN]", @"install step=shown win=0x%llx t=+%.3fs", _win,
                CFAbsoluteTimeGetCurrent() - installT0);
    if (![self installChannelOK:"shown"]) return NO;

    // 安装时屏幕可能已经在录屏/投屏：先对一次初始态，后续靠通知。
    if (_screen) {
        uint8_t cap = 0;
        [self callMain:_screen selector:"isCaptured" values:NULL sizes:NULL count:0
                    ret:&cap retSize:sizeof(cap)];
        BOOL captured = cap ? YES : NO;
        _captured = captured;
        if (captured) {
            [self setBool:YES on:_win selector:"setHidden:"];
        }
    }
    if (![self installChannelOK:"captured"]) return NO;

    _lastError = @"";
    AXBridgeLog(@"[UU-WIN]", @"install done win=0x%llx ball=0x%llx pan=%d tap=%d notify=%d captured=%d t=+%.3fs",
                _win, _ball, _pan ? 1 : 0, _tap ? 1 : 0, _captureNotify ? 1 : 0, _captured ? 1 : 0,
                CFAbsoluteTimeGetCurrent() - installT0);
    return YES;
}

- (void)cleanupStaleWindows {
    AXBridgeLog(@"[UU-WIN]", @"probe cleanup.1 windows");
    uint64_t arr = [self msg:_app sel:"windows" a0:0 a1:0 a2:0 a3:0];
    AXBridgeLog(@"[UU-WIN]", @"probe cleanup.2 arr=0x%llx timeout=%d", arr, _rc.lastCallTimedOut);
    if (!arr) return;
    NSInteger cnt = (NSInteger)[self msg:arr sel:"count" a0:0 a1:0 a2:0 a3:0];
    AXBridgeLog(@"[UU-WIN]", @"probe cleanup.3 cnt=%ld timeout=%d", (long)cnt, _rc.lastCallTimedOut);
    for (NSInteger i = cnt - 1; i >= 0; i--) {
        AXBridgeLog(@"[UU-WIN]", @"probe cleanup.4 i=%ld objectAtIndex", (long)i);
        uint64_t w = [self msg:arr sel:"objectAtIndex:" a0:(uint64_t)i a1:0 a2:0 a3:0];
        if (!w || w == _win) continue;
        NSInteger tag = (NSInteger)[self msg:w sel:"tag" a0:0 a1:0 a2:0 a3:0];
        AXBridgeLog(@"[UU-WIN]", @"probe cleanup.5 w=0x%llx tag=0x%lx timeout=%d",
                    w, (unsigned long)tag, _rc.lastCallTimedOut);
        if (tag != kAXHUDWindowTag) continue;
        AXBridgeLog(@"[UU-WIN]", @"probe cleanup.6 hide stale w=0x%llx", w);
        [self setBool:YES on:w selector:"setHidden:"];
        AXBridgeLog(@"[UU-WIN]", @"probe cleanup.7 remove stale");
        [self main0:w sel:"removeFromSuperview"];
    }
    AXBridgeLog(@"[UU-WIN]", @"probe cleanup.8 done");
}

#pragma mark - L4 / L5 拖动与几何

- (CGPoint)clamp:(CGPoint)p {
    CGFloat r = kAXHUDBubbleSide / 2.0;
    // 场景坐标恒为竖屏：横屏时 _screenBounds 是 852x393，直接用会把球钳到屏幕外。
    CGFloat W = MIN(_screenBounds.size.width, _screenBounds.size.height);
    CGFloat H = MAX(_screenBounds.size.width, _screenBounds.size.height);
    CGFloat maxX = MAX(r, W - r);
    CGFloat maxY = MAX(r, H - r);
    return CGPointMake(MAX(r, MIN(p.x, maxX)), MAX(r, MIN(p.y, maxY)));
}

- (BOOL)moveBubbleTo:(CGPoint)center {
    if (!_win || _panelExpanded) return NO;
    _center = [self clamp:center];
    // 收起态窗口就是 60x60 的球：直接改 frame，球在窗口内恒为 (30,30)。
    // 用 frame 而不是 bounds+center，窗口的命中矩形才会跟着球走。
    [self setRect:CGRectMake(_center.x - kAXHUDBubbleSide / 2.0,
                             _center.y - kAXHUDBubbleSide / 2.0,
                             kAXHUDBubbleSide, kAXHUDBubbleSide)
               on:_win selector:"setFrame:"];
    [self setPoint:CGPointMake(kAXHUDBubbleSide / 2.0, kAXHUDBubbleSide / 2.0)
                on:_ball selector:"setCenter:"];
    [self applyDrawGeometry];
    return YES;
}

- (BOOL)applyPanelExpanded:(BOOL)expanded {
    if (!_win || !_canvas) return NO;
    if (expanded == _panelExpanded) return YES;

    // 几何切换前清掉三条手势数组：HID 点击收起时窗口级 tap 也会入队，
    // 不清会在收起后的下一 tick 被当成球点击再次展开。
    if (_tapArray) [self clear:_tapArray];
    if (_panArray) [self clear:_panArray];
    if (_dimTapArray) [self clear:_dimTapArray];
    if (_winTapArray) [self clear:_winTapArray];

    if (expanded) {
        // 先立旗，再动窗口（AX §2.9）：避免 30ms tick 把展开误判为抬手。
        self.panelExpanded = YES;

        // 每次展开重算一次反向角：横竖屏切换后球/面板要跟着回正。
        _hudRotation = [self hudCounterRotation];
        [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                     on:_ball selector:"setTransform:"];

        // 窗口直接用 frame 铺满整屏（原点归零）。早先的写法只改 bounds+center：
        // 渲染没问题，但窗口的命中矩形仍停在 60x60，面板上的点击全部进不来
        // （12:58 真机：点「小地图绘制」没有任何 panel tap 日志）。
        // SpringBoard 场景坐标恒为竖屏：宽取短边、高取长边。
        CGFloat Wp = MIN(_screenBounds.size.width, _screenBounds.size.height);
        CGFloat Hp = MAX(_screenBounds.size.width, _screenBounds.size.height);

        [self beginCATransaction];
        [self setRect:CGRectMake(0, 0, Wp, Hp) on:_win selector:"setFrame:"];
        [self setRect:CGRectMake(0, 0, Wp, Hp) on:_canvas selector:"setFrame:"];
        [self setPoint:_center on:_ball selector:"setCenter:"];
        [self commitCATransaction];
        [self applyDrawGeometry];

        [self setBool:NO on:_canvas selector:"setHidden:"];
        [self setDouble:1.0 on:_canvas selector:"setAlpha:"];

        // 面板避开球。展开后窗口 frame 就是屏幕，canvas 坐标 == 屏幕坐标，
        // 所以球左上角 (bx,by) 直接来自 _center。
        // 贴图按 557x360 正向绘制，横屏自转 90° 后包围盒宽高互换，布局按包围盒算。
        {
            CGFloat panelW = 557.0;   // 与 App 侧 UUControlPanel.size 一致
            CGFloat panelH = 360.0;
            CGFloat ballSide  = kAXHUDBubbleSide;
            CGFloat margin    = 16.0;
            CGFloat bx = _center.x - ballSide / 2.0;
            CGFloat by = _center.y - ballSide / 2.0;
            CGRect scrB = [self getRect:_screen selector:"bounds"];
            CGFloat sw = scrB.size.width  > 0 ? scrB.size.width  : _screenBounds.size.width;
            CGFloat sh = scrB.size.height > 0 ? scrB.size.height : _screenBounds.size.height;
            CGFloat Wc = MIN(sw, sh);   // 场景坐标恒为竖屏
            CGFloat Hc = MAX(sw, sh);
            BOOL quarter = fabs(sin(_hudRotation)) > 0.5;
            // 557pt 原尺寸在 393pt 屏上右侧会被切掉（12:57 真机：第二列开关
            // 整列不可见）。按可用宽度等比缩放，命中测试仍在 557x360 设计坐标里。
            CGFloat scale = MIN(1.0, (Wc - margin * 2.0) / panelW);
            if (scale < 0.5) scale = 0.5;
            CGFloat bw = (quarter ? panelH : panelW) * scale;   // canvas 坐标下的包围盒
            CGFloat bh = (quarter ? panelW : panelH) * scale;
            CGFloat minX = margin, maxX = Wc - bw - margin;
            CGFloat minY = margin, maxY = Hc - bh - margin;
            if (maxX < minX) maxX = minX;
            if (maxY < minY) maxY = minY;

            CGFloat hx, hy;
            if (bx + ballSide + margin + bw <= Wc - margin) {
                // 球 canvas +x 侧（屏幕上 = 球上方）放得下
                hx = bx + ballSide + margin;
                hy = MIN(MAX(minY, by - (bh - ballSide) / 2.0), maxY);
            } else if (bx - margin - bw >= margin) {
                hx = bx - margin - bw;
                hy = MIN(MAX(minY, by - (bh - ballSide) / 2.0), maxY);
            } else if (by + ballSide + margin + bh <= Hc - margin) {
                hx = MIN(MAX(minX, bx - (bw - ballSide) / 2.0), maxX);
                hy = by + ballSide + margin;
            } else if (by - margin - bh >= margin) {
                hx = MIN(MAX(minX, bx - (bw - ballSide) / 2.0), maxX);
                hy = by - margin - bh;
            } else {
                hx = MIN(MAX(minX, bx - bw / 2.0), maxX);
                hy = MIN(MAX(minY, by - bh / 2.0), maxY);
            }
            [self beginCATransaction];
            [self setRect:CGRectMake(0, 0, panelW, panelH)
                       on:_host selector:"setBounds:"];
            [self setPoint:CGPointMake(hx + bw / 2.0, hy + bh / 2.0)
                        on:_host selector:"setCenter:"];
            CGAffineTransform tr = CGAffineTransformMakeRotation(_hudRotation);
            tr = CGAffineTransformScale(tr, scale, scale);
            [self setAffine:tr on:_host selector:"setTransform:"];
            [self commitCATransaction];
            AXBridgeLog(@"[UU-WIN]", @"panel host=(%.0f,%.0f,%.0f,%.0f) scale=%.2f ball=(%.0f,%.0f) screen=%.0fx%.0f rot=%.2f",
                        hx, hy, bw, bh, scale, bx, by, sw, sh, _hudRotation);
        }
    } else {
        [self setBool:YES on:_canvas selector:"setHidden:"];
        [self setDouble:0.0 on:_canvas selector:"setAlpha:"];

        [self beginCATransaction];
        [self setRect:CGRectMake(_center.x - kAXHUDBubbleSide / 2.0,
                                 _center.y - kAXHUDBubbleSide / 2.0,
                                 kAXHUDBubbleSide, kAXHUDBubbleSide)
                   on:_win selector:"setFrame:"];
        [self setPoint:CGPointMake(kAXHUDBubbleSide / 2.0, kAXHUDBubbleSide / 2.0)
                    on:_ball selector:"setCenter:"];
        [self commitCATransaction];
        [self applyDrawGeometry];

        self.panelExpanded = NO;
    }
    return YES;
}

#pragma mark - 轮询

- (void)poll {
    if (!_rc || !_win) return;
    _pollTick++;

    // L8 第二层：UIScreenCapturedDidChangeNotification 只置数组，
    // isCaptured 在这里读一次，不做周期性远程查询。
    // 通知注册失败时退回每 10 tick（约 0.3s）轮询，保证防截屏不失效。
    if (_captureNotify) {
        if ([self countOf:_captureArray] > 0) {
            [self clear:_captureArray];
            [self refreshCaptureState];
        }
    } else if ((_pollTick % 10) == 0) {
        [self refreshCaptureState];
    }
    if (_captured) return;

    // 朝向跟踪：横屏游戏起来后 UIScreen.bounds 变 852x393，球与绘制层要回正。
    // 每 30 tick（≈0.9s）算一次，避免每帧都走两次远程调用。
    if ((_pollTick % 30) == 0) {
        CGFloat rot = [self hudCounterRotation];
        if (fabs(rot - _hudRotation) > 0.01) {
            _hudRotation = rot;
            [self setAffine:CGAffineTransformMakeRotation(rot)
                         on:_ball selector:"setTransform:"];
            // 面板开着时转向：整块重排一次（位置/缩放/自转都跟着变）。
            // 先清旗再走 YES 分支，否则 applyPanelExpanded 会直接 return。
            if (_panelExpanded) {
                _panelExpanded = NO;
                [self applyPanelExpanded:YES];
            }
            [self applyDrawGeometry];
            AXBridgeLog(@"[UU-WIN]", @"rotation applied %.2f", rot);
        }
    }

    // 手势统一在 pollPan 里判定（长按 0s：tap / 拖动 / 面板点击）。
    // 收起态和展开态都要跑，否则面板上的触摸没人读。
    [self pollPan];

    if (_panelExpanded) {
        if (_hasPendingTap) {
            _hasPendingTap = NO;
            CGPoint p = _pendingTap;
            AXBridgeLog(@"[UU-PANEL]", @"press tap host=(%.1f,%.1f)", p.x, p.y);
            if (p.x >= 0 && p.y >= 0 && p.x <= 557.0 && p.y <= 360.0) {
                if (self.panelPointHandler) self.panelPointHandler(p);
            } else {
                // 点在面板外 = 点空白收起。
                [self clear:_dimTapArray];
                _tapSuppressUntil = CFAbsoluteTimeGetCurrent() + 0.45;
                if (self.panelTapHandler) self.panelTapHandler();
            }
            return;
        }
        if ([self countOf:_dimTapArray] > 0) {
            [self clear:_dimTapArray];
            _tapSuppressUntil = CFAbsoluteTimeGetCurrent() + 0.45;
            if (self.panelTapHandler) self.panelTapHandler();
        }
        return;
    }
}

- (void)pollPan {
    if (!_panArray) return;
    NSInteger n = [self countOf:_panArray];
    if (n <= 0) return;

    // 必须按入队顺序把整批状态全部消费掉：一次 30ms tick 里可能同时排着
    // Began + Ended（HID 快速点击）。旧写法只取 lastObject 再 clear，会把
    // Began 丢掉 → Ended 时 _lastHostPoint 还是上一次触摸的旧坐标，面板
    // 点击就会落到错误控件上（14:2x 静态复查发现）。
    // 先整批取到本地再清数组：处理 Ended 时 tapHandler 会展开面板，
    // applyPanelExpanded 内部会 clear 同一个数组，边遍历边清会越界。
    if (n > 8) n = 8;
    uint64_t objs[8] = {0};
    for (NSInteger i = 0; i < n; i++) {
        objs[i] = [self msg:_panArray sel:"objectAtIndex:"
                          a0:(uint64_t)i a1:0 a2:0 a3:0];
    }
    [self clear:_panArray];

    for (NSInteger i = 0; i < n; i++) {
        uint64_t g = objs[i];
        if (!g) continue;

        NSInteger state = (NSInteger)[self msg:g sel:"state" a0:0 a1:0 a2:0 a3:0];
        // 坐标只在触摸还活着（Began/Changed）时读：Ended 之后再读 locationInView:
        // 拿到的是视图中心，不是手指位置（14:13 实测）。
        if (state == 1 || state == 2) {
            CGPoint loc = [self pointOf:g selector:"locationInView:"];
            CGRect winF = [self getRect:_win selector:"frame"];
            CGPoint screen = CGPointMake(loc.x + winF.origin.x, loc.y + winF.origin.y);
            CGRect hr = [self getRect:g selector:"locationInView:" arg:_host];
            _lastHostPoint = hr.origin;

            if (state == 1) { // Began
                _dragging = YES;
                _lastScreen = screen;
                _dragDistance = 0;
                AXBridgeLog(@"[UU-PANEL]", @"press began screen=(%.1f,%.1f) host=(%.1f,%.1f)",
                            screen.x, screen.y, hr.origin.x, hr.origin.y);
                continue;
            }

            // Changed
            CGFloat dx = screen.x - _lastScreen.x;
            CGFloat dy = screen.y - _lastScreen.y;
            _lastScreen = screen;
            _dragDistance += hypot(dx, dy);

            // 小于 5pt 视为抖动，不移动窗口；展开态不拖球。
            if (!_panelExpanded && _dragDistance > 5.0) {
                CGPoint next = [self clamp:CGPointMake(_center.x + dx, _center.y + dy)];
                _center = next;
                [self setRect:CGRectMake(next.x - kAXHUDBubbleSide / 2.0,
                                         next.y - kAXHUDBubbleSide / 2.0,
                                         kAXHUDBubbleSide, kAXHUDBubbleSide)
                           on:_win selector:"setFrame:"];
                [self setPoint:CGPointMake(kAXHUDBubbleSide / 2.0, kAXHUDBubbleSide / 2.0)
                            on:_ball selector:"setCenter:"];
                [self applyDrawGeometry];
            }
            continue;
        }

        if (state == 3 || state == 4) { // Ended / Cancelled
            BOOL isTap = (state == 3 && _dragDistance < 8.0);
            _dragging = NO;
            _dragDistance = 0;
            if (!isTap) continue;
            double now = CFAbsoluteTimeGetCurrent();
            if (_panelExpanded) {
                // 刚展开面板的那一次抬手不能算面板点击：Began 发生在收起态，
                // 坐标是球的位置，派发下去会误触/误关。
                if (now < _tapSuppressUntil) continue;
                _pendingTap = _lastHostPoint;
                _hasPendingTap = YES;
            } else if (now >= _tapSuppressUntil) {
                _tapSuppressUntil = now + 0.45;
                if (self.tapHandler) self.tapHandler();
            }
        }
    }
}

- (void)refreshCaptureState {
    if (!_screen) {
        _screen = [self msg:[self clsFor:"UIScreen"] sel:"mainScreen" a0:0 a1:0 a2:0 a3:0];
    }
    if (!_screen) return;

    uint8_t cap = 0;
    [self callMain:_screen selector:"isCaptured" values:NULL sizes:NULL count:0
                ret:&cap retSize:sizeof(cap)];
    BOOL captured = cap ? YES : NO;
    if (captured == _captured) return;
    _captured = captured;

    // 录屏/投屏时整窗隐藏；恢复后重新显示（AX 第二层捕获态响应）。
    [self setBool:captured on:_win selector:"setHidden:"];
}

#pragma mark - 销毁

- (int)destroy {
    if (!_rc) return 0;

    if (_captureArray) {
        uint64_t center = [self msg:[self clsFor:"NSNotificationCenter"]
                                 sel:"defaultCenter" a0:0 a1:0 a2:0 a3:0];
        if (center) {
            [self main1:center sel:"removeObserver:" a0:_captureArray];
        }
        _captureArray = 0;
    }

    [self setBool:YES on:_win selector:"setHidden:"];
    [self main0:_win sel:"removeFromSuperview"];
    [self main0:_ball sel:"removeFromSuperview"];
    [self main0:_canvas sel:"removeFromSuperview"];

    int rc = [_rc destroyRemoteCall];
    _rc = nil;
    _win = 0;
    _ball = 0;
    _canvas = 0;
    _dim = 0;
    _host = 0;
    _panelExpanded = NO;
    return rc;
}

@end
