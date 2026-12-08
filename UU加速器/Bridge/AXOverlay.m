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
    CGFloat  _hudRotation;    // 场景→屏幕的反向自转角（横屏 = ±π/2）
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

- (void)main1:(uint64_t)obj sel:(const char *)name a0:(uint64_t)a0 {
    const void *vals[1] = { &a0 };
    size_t sizes[1] = { sizeof(a0) };
    [self callMain:obj selector:name values:vals sizes:sizes count:1 ret:NULL retSize:0];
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

/// 把一个点从视图坐标转到指定 UICoordinateSpace，拿回转换结果。
- (BOOL)convertPoint:(CGPoint)p on:(uint64_t)view toSpace:(uint64_t)space out:(CGPoint *)out {
    if (!_rc || !view || !space) return NO;
    const void *vals[1] = { &p };
    size_t sizes[1] = { sizeof(p) };
    CGPoint r = CGPointZero;
    if (![self callMain:view selector:"convertPoint:toCoordinateSpace:"
                 values:vals sizes:sizes count:1 ret:&r retSize:sizeof(r)]) return NO;
    if (out) *out = r;
    return YES;
}

/// 反向自转角：SpringBoard 的场景坐标恒为竖屏，横屏游戏时整个窗口被系统转了 90°，
/// 画在窗口坐标里的球图标/面板会跟着转（19:36 真机截图：菜单文字竖排）。
///
/// 首选实测：把窗口的 +x 轴投影到 UIScreen.coordinateSpace（随界面旋转的“世界”
/// 坐标系），atan2 直接得到场景相对屏幕的转角，反向即所需自转角。这条路不依赖
/// interfaceOrientation 的枚举约定（landscapeLeft/Right 的语义极易搞反）。
/// 实测失败再退回枚举查表：3=landscapeLeft 需 -90°，4=landscapeRight 需 +90°。
- (CGFloat)hudCounterRotation {
    int64_t o = -1;
    if (_win && _screen) {
        uint64_t world = [self msg:_screen sel:"coordinateSpace" a0:0 a1:0 a2:0 a3:0];
        CGPoint p0 = CGPointZero, p1 = CGPointZero;
        BOOL ok0 = [self convertPoint:CGPointMake(0, 0) on:_win toSpace:world out:&p0];
        BOOL ok1 = [self convertPoint:CGPointMake(64, 0) on:_win toSpace:world out:&p1];
        CGFloat dx = p1.x - p0.x;
        CGFloat dy = p1.y - p0.y;
        if (ok0 && ok1 && (fabs(dx) + fabs(dy)) > 1.0) {
            CGFloat a = -atan2(dy, dx);
            while (a > M_PI)  a -= 2 * M_PI;
            while (a < -M_PI) a += 2 * M_PI;
            // 探针给 0 但界面是横屏 = UIScreen.coordinateSpace 没跟着界面转，
            // 这条数据不可信，退回 interfaceOrientation 查表。
            if (fabs(a) < 0.01) {
                uint64_t scene = [self msg:_win sel:"windowScene" a0:0 a1:0 a2:0 a3:0];
                if (scene) o = (int64_t)[self msg:scene sel:"interfaceOrientation" a0:0 a1:0 a2:0 a3:0];
                if (o == 3 || o == 4) {
                    CGFloat f = (o == 3) ? -M_PI_2 : M_PI_2;
                    AXBridgeLog(@"[UU-WIN]", @"rotation probe=0 but orientation=%lld -> fallback %.3f",
                                o, f);
                    return f;
                }
            }
            static CGFloat sLastProbe = 999.0;
            if (fabs(a - sLastProbe) > 0.01) {
                sLastProbe = a;
                AXBridgeLog(@"[UU-WIN]", @"rotation probe dx=%.1f dy=%.1f counter=%.3f",
                            dx, dy, a);
            }
            return a;
        }
        AXBridgeLog(@"[UU-WIN]", @"rotation probe failed ok0=%d ok1=%d p0=(%.1f,%.1f) p1=(%.1f,%.1f)",
                    ok0, ok1, p0.x, p0.y, p1.x, p1.y);
    }
    o = 1;
    if (_win) {
        uint64_t scene = [self msg:_win sel:"windowScene" a0:0 a1:0 a2:0 a3:0];
        if (scene) {
            o = (int64_t)[self msg:scene sel:"interfaceOrientation" a0:0 a1:0 a2:0 a3:0];
        }
    }
    CGFloat a = 0.0;
    if (o == 3)      a = -M_PI_2;
    else if (o == 4) a = M_PI_2;
    else if (o == 2) a = M_PI;
    static int64_t sLastLogged = -1;
    if (o != sLastLogged) {
        sLastLogged = o;
        AXBridgeLog(@"[UU-WIN]", @"orientation=%lld counterRotation=%.3f (fallback)", o, a);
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
    if (uu_panel_texture_ax_png_len > 0x1000) {
        AXBridgeLog(@"[UU-WIN]", @"panel menu texture too large %lu",
                    (unsigned long)uu_panel_texture_ax_png_len);
        return;
    }
    uint64_t menuMem = RemoteArbCallWithTimeout(100, _rc, mmap, 0, PAGE_SIZE,
        VM_PROT_READ | VM_PROT_WRITE, MAP_PRIVATE | MAP_ANON, (uint64_t)-1, 0);
    if (!menuMem || menuMem == UINT64_MAX) {
        AXBridgeLog(@"[UU-WIN]", @"panel menu mmap failed");
        return;
    }
    // 关键：mmap 返回的是「未落物理页」的私有匿名页。vmmapremotepage 只能把
    // 已经存在的页映射到本进程，空页会让 get_shmemForPage 返回 NULL，
    // remote_write 直接失败（真机 19:18 实测：panel menu texture write failed，
    // 面板只剩暗底、贴图全空）。先用远端 memset 把页落下，再写贴图。
    // 与 RemoteCall 初始化里 memset(_trojanMem) 的做法一致。
    RemoteArbCallWithTimeout(100, _rc, memset, menuMem, 0, PAGE_SIZE);
    if (![_rc remote_write:menuMem from:uu_panel_texture_ax_png
                      size:uu_panel_texture_ax_png_len]) {
        AXBridgeLog(@"[UU-WIN]", @"panel menu texture write failed mem=0x%llx len=%lu",
                    menuMem, (unsigned long)uu_panel_texture_ax_png_len);
        return;
    }
    uint64_t data = [self msg:[self clsFor:"NSData"]
                          sel:"dataWithBytes:length:"
                           a0:menuMem a1:uu_panel_texture_ax_png_len a2:0 a3:0];
    uint64_t image = data ? [self msg:[self clsFor:"UIImage"] sel:"imageWithData:"
                                   a0:data a1:0 a2:0 a3:0] : 0;
    if (image) {
        [self msg:image sel:"retain" a0:0 a1:0 a2:0 a3:0];
        uint64_t iv = [self allocInit:"UIImageView"];
        if (iv) {
            [self setRect:CGRectMake(0, 0, 290, 230) on:iv selector:"setFrame:"];
            [self setBool:NO on:iv selector:"setUserInteractionEnabled:"];
            [self setInteger:UIViewContentModeScaleAspectFit on:iv selector:"setContentMode:"];
            [self main1:iv sel:"setImage:" a0:image];
            [self main1:host sel:"addSubview:" a0:iv];
        }
    }

    // 5 个动作热区（跳过「菜单主题」纯展示行），y 坐标对应贴图行 2..7。
    _action1Array = [self newArray];
    _action2Array = [self newArray];
    _action3Array = [self newArray];
    _action4Array = [self newArray];
    _action5Array = [self newArray];
    uint64_t arrays[5] = { _action1Array, _action2Array, _action3Array,
                           _action4Array, _action5Array };
    // 贴图 290x230 以 (0,0) 1:1 贴进 host，热区必须逐行对齐贴图上的方框。
    // 实测行框（PNG 像素坐标，深色横线）：
    //   行1 32–54 菜单主题 / 行2 58–80 绘制功能 / 行3 84–106 过直播开关
    //   行4 110–132 退出自身App / 行5 136–158 退出游戏 / 行6 162–184 版本说明
    //   行7 188–210 退出HUD
    // 旧值 82/108/134/160/212 整体下移了一行：点「绘制功能」实际命中过直播，
    // 点「退出HUD」落在贴图外没有任何反应。
    NSArray *rects = @[
        [NSValue valueWithBytes:&(CGRect){8, 56, 274, 26} objCType:@encode(CGRect)],   // 2 绘制功能
        [NSValue valueWithBytes:&(CGRect){8, 82, 274, 26} objCType:@encode(CGRect)],   // 3 过直播开关
        [NSValue valueWithBytes:&(CGRect){8, 108, 274, 26} objCType:@encode(CGRect)],  // 4 退出自身App
        [NSValue valueWithBytes:&(CGRect){8, 134, 274, 26} objCType:@encode(CGRect)],  // 5 退出游戏
        [NSValue valueWithBytes:&(CGRect){8, 186, 274, 24} objCType:@encode(CGRect)]   // 7 退出HUD
    ];
    for (int i = 0; i < 5; i++) {
        CGRect rect = CGRectZero;
        [rects[i] getValue:&rect];
        uint64_t area = [self newViewWithFrame:rect];
        if (!area) continue;
        [self main1:host sel:"addSubview:" a0:area];
        uint64_t g = [self newGesture:"UITapGestureRecognizer" target:arrays[i]];
        if (g) [self main1:area sel:"addGestureRecognizer:" a0:g];
    }
    AXBridgeLog(@"[UU-WIN]", @"panel menu installed mem=0x%llx data=0x%llx image=0x%llx",
                menuMem, data, image);
}

#pragma mark - L3 建窗

/// 建窗前一枪把用到的类全部解析掉。
/// objc_getClass 要走 runtime 锁；和主线程 perform 队列交错时偶发 5s 不返回
/// （probe window.1 cls=0x0 timeout=1 就是在建完 3 个 UIView 之后卡住）。
/// 放在任何 UIKit 操作之前做，避开与主线程 runtime 锁的争用。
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
    _canvas = [self newViewWithFrame:screen];
    AXBridgeLog(@"[UU-WIN]", @"probe views.2 canvas=0x%llx timeout=%d", _canvas, _rc.lastCallTimedOut);
    _dim    = [self newViewWithFrame:screen];
    AXBridgeLog(@"[UU-WIN]", @"probe views.3 dim=0x%llx timeout=%d", _dim, _rc.lastCallTimedOut);
    // host 与菜单贴图 1:1（290x230）：贴图按 (0,0) 原尺寸绘制，热区才能用像素坐标
    // 直接对齐；用 320x320 会在右侧/底部留出 30/90pt 的空白卡片，行也整体偏移。
    _host   = [self newViewWithFrame:CGRectMake(20, 60, 290, 230)];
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
    if (_dimTap) {
        [self main1:_dim sel:"addGestureRecognizer:" a0:_dimTap];
    }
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
    [self setRect:CGRectMake(0, 0, screen.size.width, screen.size.height)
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

    // ---- L4 手势：pan + tap，target 都是 NSMutableArray ----
    _panArray = [self newArray];
    _pan = [self newGesture:"UIPanGestureRecognizer" target:_panArray];
    if (_pan) {
        [self main1:_win sel:"addGestureRecognizer:" a0:_pan];
    }

    _tapArray = [self newArray];
    _tap = [self newGesture:"UITapGestureRecognizer" target:_tapArray];
    if (_tap) {
        [self main1:_win sel:"addGestureRecognizer:" a0:_tap];
    }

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
    CGFloat maxX = MAX(r, _screenBounds.size.width - r);
    CGFloat maxY = MAX(r, _screenBounds.size.height - r);
    return CGPointMake(MAX(r, MIN(p.x, maxX)), MAX(r, MIN(p.y, maxY)));
}

- (BOOL)moveBubbleTo:(CGPoint)center {
    if (!_win || _panelExpanded) return NO;
    _center = [self clamp:center];
    [self setPoint:_center on:_win selector:"setCenter:"];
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

    if (expanded) {
        // 先立旗，再动窗口（AX §2.9）：避免 30ms tick 把展开误判为抬手。
        self.panelExpanded = YES;

        // 每次展开重算一次反向角：横竖屏切换后球/面板要跟着回正。
        _hudRotation = [self hudCounterRotation];
        [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                     on:_ball selector:"setTransform:"];

        CGRect b = CGRectMake(-(_center.x - kAXHUDBubbleSide / 2.0),
                              -(_center.y - kAXHUDBubbleSide / 2.0),
                              _screenBounds.size.width,
                              _screenBounds.size.height);
        CGPoint c = CGPointMake(_screenBounds.size.width / 2.0,
                                _screenBounds.size.height / 2.0);

        [self beginCATransaction];
        [self setRect:b on:_win selector:"setBounds:"];
        [self setPoint:c on:_win selector:"setCenter:"];
        [self setRect:CGRectMake(b.origin.x, b.origin.y,
                                 b.size.width, b.size.height)
                   on:_canvas selector:"setFrame:"];
        [self commitCATransaction];

        [self setBool:NO on:_canvas selector:"setHidden:"];
        [self setDouble:1.0 on:_canvas selector:"setAlpha:"];

        // 面板避开球。展开后窗口 bounds 原点被挪到“球左上角 = 窗口 (0,0)”，
        // 于是 canvas 坐标里的可见区 = (bx,by,Wc,Hc)：bx/by 是球左上角，
        // Wc/Hc 是 SpringBoard 场景的竖屏尺寸（屏幕短边/长边）。
        // 贴图按 290x230 正向绘制，host 自转 90° 后包围盒宽高互换，布局要按包围盒算。
        {
            CGFloat panelW = 290.0;   // 与 uu_panel_texture_ax 的 290x230 一致
            CGFloat panelH = 230.0;
            CGFloat ballSide  = kAXHUDBubbleSide;
            CGFloat margin    = 16.0;
            CGRect winF = [self getRect:_win    selector:"frame"];
            CGRect winB = [self getRect:_win    selector:"bounds"];
            CGRect scrB = [self getRect:_screen selector:"bounds"];
            CGFloat bx = winF.origin.x - winB.origin.x;   // 球左上角（canvas 坐标）
            CGFloat by = winF.origin.y - winB.origin.y;
            CGFloat sw = scrB.size.width  > 0 ? scrB.size.width  : _screenBounds.size.width;
            CGFloat sh = scrB.size.height > 0 ? scrB.size.height : _screenBounds.size.height;
            CGFloat Wc = MIN(sw, sh);   // 场景坐标恒为竖屏
            CGFloat Hc = MAX(sw, sh);
            BOOL quarter = fabs(sin(_hudRotation)) > 0.5;
            CGFloat bw = quarter ? panelH : panelW;   // canvas 坐标下的包围盒
            CGFloat bh = quarter ? panelW : panelH;
            // canvas 坐标系里可见区恒为 (0,0,Wc,Hc)：canvas.frame == win.bounds，
            // 所以 canvas 原点就是窗口可见原点；球在其中的位置是 (bx,by)。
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
            [self setAffine:CGAffineTransformMakeRotation(_hudRotation)
                        on:_host selector:"setTransform:"];
            [self commitCATransaction];
            AXBridgeLog(@"[UU-WIN]", @"panel host=(%.0f,%.0f,%.0f,%.0f) ball=(%.0f,%.0f) screen=%.0fx%.0f rot=%.2f",
                        hx, hy, bw, bh, bx, by, sw, sh, _hudRotation);
        }
    } else {
        [self setBool:YES on:_canvas selector:"setHidden:"];
        [self setDouble:0.0 on:_canvas selector:"setAlpha:"];

        [self beginCATransaction];
        [self setRect:CGRectMake(0, 0, kAXHUDBubbleSide, kAXHUDBubbleSide)
                   on:_win selector:"setBounds:"];
        [self setPoint:_center on:_win selector:"setCenter:"];
        [self commitCATransaction];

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

    if (_panelExpanded) {
        // 菜单动作优先于 dim 收起：热区视图在 host 内，dim tap 不会收到菜单点击；
        // 这里仍先读动作数组，避免触摸事件分发顺序波动时丢失动作。
        int action = 0;
        if ([self countOf:_action1Array] > 0) { [self clear:_action1Array]; action = 1; }
        else if ([self countOf:_action2Array] > 0) { [self clear:_action2Array]; action = 2; }
        else if ([self countOf:_action3Array] > 0) { [self clear:_action3Array]; action = 3; }
        else if ([self countOf:_action4Array] > 0) { [self clear:_action4Array]; action = 4; }
        else if ([self countOf:_action5Array] > 0) { [self clear:_action5Array]; action = 5; }
        if (action != 0) {
            if (self.panelActionHandler) self.panelActionHandler(action);
            return;
        }
        if ([self countOf:_dimTapArray] > 0) {
            [self clear:_dimTapArray];
            // dim 在 canvas 内，窗口级 tap 也会同时收到同一次触摸；
            // 不清窗口数组，收起后的下一 tick 会把这次点击当成球点击再展开。
            [self clear:_tapArray];
            [self clear:_panArray];
            // 同一次触摸的窗口级 tap 往往晚于 dim tap 几十毫秒才入队，
            // 这里开一个短抑制窗，避免刚收起就被同一个点击重新展开。
            _tapSuppressUntil = CFAbsoluteTimeGetCurrent() + 0.45;
            if (self.panelTapHandler) self.panelTapHandler();
        }
        return;
    }

    [self pollPan];

    if ([self countOf:_tapArray] > 0) {
        [self clear:_tapArray];
        if (CFAbsoluteTimeGetCurrent() >= _tapSuppressUntil) {
            if (self.tapHandler) self.tapHandler();
        }
    }
}

- (void)pollPan {
    if ([self countOf:_panArray] == 0) return;

    uint64_t g = [self msg:_panArray sel:"lastObject" a0:0 a1:0 a2:0 a3:0];
    if (!g) {
        [self clear:_panArray];
        return;
    }

    NSInteger state = (NSInteger)[self msg:g sel:"state" a0:0 a1:0 a2:0 a3:0];
    CGPoint loc = [self pointOf:g selector:"locationInView:"];
    // locationInView: 是窗口坐标（bounds 0,0,60,60）；窗口 frame.origin = _center - 30。
    // 直接用 _center 还原屏幕坐标，不再每 tick 远程读 frame（少 6 次跨进程调用，
    // 也避免 frame 与 setCenter: 之间的时序差）。不能只用窗口坐标增量：
    // 窗口跟着手指移动后，窗口坐标增量会归零。
    CGPoint screen = CGPointMake(_center.x - kAXHUDBubbleSide / 2.0 + loc.x,
                                 _center.y - kAXHUDBubbleSide / 2.0 + loc.y);

    if (state == 1) { // Began
        _dragging = YES;
        _lastScreen = screen;
        _dragDistance = 0;
        return;
    }

    if (state == 2) { // Changed
        if (!_dragging) {
            _dragging = YES;
            _lastScreen = screen;
            _dragDistance = 0;
            return;
        }

        CGFloat dx = screen.x - _lastScreen.x;
        CGFloat dy = screen.y - _lastScreen.y;
        _lastScreen = screen;
        _dragDistance += hypot(dx, dy);

        // 小于 5pt 视为抖动，不移动窗口。
        if (_dragDistance > 5.0) {
            CGPoint next = [self clamp:CGPointMake(_center.x + dx, _center.y + dy)];
            _center = next;
            [self setPoint:next on:_win selector:"setCenter:"];
        }
        return;
    }

    if (state == 3 || state == 4) { // Ended / Cancelled
        _dragging = NO;
        _dragDistance = 0;
        _lastScreen = screen;
        [self clear:_panArray];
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
