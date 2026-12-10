//
//  AXHIDTouch.m
//  UU加速器
//
//  L6 全局触摸 —— 严格按 AX Pro Max 1.5.3 序列：
//    ① 连调两次 IOHIDEventSystemClientCreateSimpleClient(NULL) 并强持有
//       AX 原始指令 0x100925560 ldr x0,[x22]
//                   0x100925564 bl  _IOHIDEventSystemClientCreateSimpleClient
//                   0x100925568 ldr x0,[x22]
//                   0x10092556c bl  同上
//                   0x100925574 str w8,[x19,#0x3b4]   ← 立「已注册」标志
//    ② BKSHIDEventRegisterEventCallback（AX 全 __text 仅 0x1009255e0 / 0x100925644 两处）
//       callback 0x100925ac0；AX 在 0x10092563c paciza x16 后才传
//    ③ digitizer child 取坐标：IOHIDEventGetChildren → child(type 0xB)
//       → GetFloatValue((0xB<<16)|0 / |1)，stop bit = GetIntegerValue((0xB<<16)|5)
//
//  AX.HUD.PhysicalTouchSenderID = 0xFFFFFFB7（容器 plist 实证）
//
//  链接说明：AX 主程序直接链接 BackBoardServices（LC_LOAD_DYLIB 可见
//  /System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices）。
//  本工程不新增私有 framework 链接项，改为同一路径 dlopen + dlsym 解析
//  同一个 _BKSHIDEventRegisterEventCallback 符号；调用点、参数、callback 语义与 AX 一致。
//

#import "AXHIDTouch.h"

#import <dlfcn.h>
#import <mach/mach_time.h>
#import <math.h>

// iOS SDK 不提供 <IOKit/hid/IOHIDEvent.h>（那是 macOS SDK 的头）。
// AX 主程序是直接 bl _IOHIDEventSystemClientCreateSimpleClient
// （0x100925564 / 0x10092556c），这里走同一路径的运行时解析：
// 不新增 framework 链接项，符号缺失时降级为注册失败日志，而不是链接期报错。
typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;

typedef IOHIDEventSystemClientRef (*AXHIDCreateClientFn)(CFAllocatorRef);
typedef uint32_t (*AXHIDGetTypeFn)(IOHIDEventRef);
typedef CFArrayRef (*AXHIDGetChildrenFn)(IOHIDEventRef);
typedef double (*AXHIDGetFloatFn)(IOHIDEventRef, uint32_t);
typedef int64_t (*AXHIDGetIntFn)(IOHIDEventRef, uint32_t);
typedef IOHIDEventRef (*AXHIDCreateDigitizerFn)(CFAllocatorRef, uint64_t, int, uint32_t,
                                                uint32_t, uint32_t, uint32_t,
                                                double, double, double, double, double,
                                                Boolean, Boolean, uint32_t);
typedef void (*AXHIDDispatchFn)(IOHIDEventSystemClientRef, IOHIDEventRef);
typedef void (*AXHIDSetIntFn)(IOHIDEventRef, int32_t, int64_t);

static AXHIDCreateClientFn sCreateClient = NULL;
static AXHIDGetTypeFn      sGetType = NULL;
static AXHIDGetChildrenFn  sGetChildren = NULL;
static AXHIDGetFloatFn     sGetFloat = NULL;
static AXHIDGetIntFn       sGetInt = NULL;
static AXHIDCreateDigitizerFn sCreateDigitizer = NULL;
static AXHIDDispatchFn     sDispatch = NULL;
static AXHIDSetIntFn       sSetInt = NULL;

static BOOL AXHIDResolveIOKit(void) {
    static dispatch_once_t once;
    static BOOL ok = NO;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (!h) {
            h = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
        }
        if (!h) return;
        sCreateClient = (AXHIDCreateClientFn)dlsym(h, "IOHIDEventSystemClientCreateSimpleClient");
        sGetType      = (AXHIDGetTypeFn)dlsym(h, "IOHIDEventGetType");
        sGetChildren  = (AXHIDGetChildrenFn)dlsym(h, "IOHIDEventGetChildren");
        sGetFloat     = (AXHIDGetFloatFn)dlsym(h, "IOHIDEventGetFloatValue");
        sGetInt       = (AXHIDGetIntFn)dlsym(h, "IOHIDEventGetIntegerValue");
        sCreateDigitizer = (AXHIDCreateDigitizerFn)dlsym(h, "IOHIDEventCreateDigitizerEvent");
        sDispatch     = (AXHIDDispatchFn)dlsym(h, "IOHIDEventSystemClientDispatchEvent");
        sSetInt       = (AXHIDSetIntFn)dlsym(h, "IOHIDEventSetIntegerValue");
        ok = (sCreateClient && sGetType && sGetChildren && sGetFloat && sGetInt);
    });
    return ok;
}

// MARK: - Bridge 日志出口
//
// UULogger 在 Swift 侧，Bridge 层（ObjC）无法直接调用。
// 早先两边写同一个 Documents/uu.log：两把独立的锁 + 各自 seekToEndOfFile，
// 交错时后写者会把前写者刚追加的整段覆盖掉（实测 install step=* 行整片丢失）。
// 现在 Bridge 独占 Documents/uu-win.log，格式不变，拉日志时两份一起看。

void AXBridgeLog(NSString *prefix, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (!msg) msg = @"";

    static NSDateFormatter *formatter = nil;
    static NSLock *lock = nil;
    static NSString *logPath = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"HH:mm:ss.SSS";
        lock = [NSLock new];
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES).firstObject;
        if (!docs) docs = NSTemporaryDirectory();
        logPath = [docs stringByAppendingPathComponent:@"uu-win.log"];
    });

    [lock lock];
    NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                      [formatter stringFromDate:[NSDate date]], prefix, msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:logPath]) {
        [fm createFileAtPath:logPath contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
        // 与 UULogger 一致：真机断连/拉不到盘时，最后阶段必须已落盘。
        [fh synchronizeFile];
    } @catch (NSException *e) {
        // 磁盘满 / 句柄失效时不能让日志本身打断手势线程。
    } @finally {
        [fh closeFile];
    }
    [lock unlock];

    // os.log 兜底：uu.log 拉不到时还能从 dvt oslog 看到。
    NSLog(@"%@ %@", prefix, msg);
}

typedef void (*AXHIDEventCallback)(uint64_t event, void *ctx, void *a2, void *a3);
typedef void (*AXHIDRegisterCallbackFn)(AXHIDEventCallback cb);

// 这两个 client 必须与进程同生命周期；stop 时也不释放（AX 原语义）。
static IOHIDEventSystemClientRef sClient1 = NULL;
static IOHIDEventSystemClientRef sClient2 = NULL;
static BOOL sRegisteredOnce = NO;
static AXHIDTouch *sShared = nil;

/// 物理触摸 sender ID，AX 用 0xFFFFFFB7 区分「真手指」与「自己合成的触摸」
static const uint32_t kAXPhysicalTouchSenderID __attribute__((unused)) = 0xFFFFFFB7;

static void axhid_callback(uint64_t event, void *ctx, void *a2, void *a3);

@interface AXHIDTouch ()
@property (copy) CGPoint (^centerProvider)(void);
@property (copy) void (^moveHandler)(CGPoint);
@property (copy) void (^tapHandler)(void);
@property (copy) BOOL (^regionTest)(CGPoint p, BOOL *allowDrag);
@property (copy) void (^tapPointHandler)(CGPoint);
@property (assign) BOOL dragAllowed;

- (void)handlePoint:(CGPoint)p stopped:(BOOL)stop;
@end

@implementation AXHIDTouch {
    BOOL _running;
    CGPoint _lastPoint;
    BOOL _down;
    CGFloat _dragDistance;
@public
    // callback 是 C 函数，需要直接置位；对外仍只暴露 readonly 属性。
    BOOL _sawFirstEvent;
}

- (NSInteger)clientCount {
    NSInteger n = 0;
    if (sClient1) n++;
    if (sClient2) n++;
    return n;
}

- (BOOL)callbackRegistered {
    return sRegisteredOnce;
}

- (BOOL)sawFirstEvent {
    return _sawFirstEvent;
}

+ (instancetype)shared {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sShared = [AXHIDTouch new];
    });
    return sShared;
}

#pragma mark - 注册

/// 解析 _BKSHIDEventRegisterEventCallback。AX 走静态链接；这里同路径动态解析。
static AXHIDRegisterCallbackFn AXHIDResolveRegister(void) {
    static AXHIDRegisterCallbackFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
                              RTLD_LAZY);
        if (handle) {
            fn = (AXHIDRegisterCallbackFn)dlsym(handle, "BKSHIDEventRegisterEventCallback");
        }
        if (!fn) {
            // 框架已随 SpringBoard 常驻时，RTLD_DEFAULT 也能命中。
            fn = (AXHIDRegisterCallbackFn)dlsym(RTLD_DEFAULT, "BKSHIDEventRegisterEventCallback");
        }
    });
    return fn;
}

/// AX 的完整注册序列。缺任何一步都会出现「注入后零 ENTRY / 时通时断」。
- (BOOL)startWithCenterProvider:(CGPoint (^)(void))centerProvider
                    moveHandler:(void (^)(CGPoint))moveHandler
                     tapHandler:(void (^)(void))tapHandler
              regionTestHandler:(BOOL (^)(CGPoint p, BOOL *allowDrag))regionTest
                tapPointHandler:(void (^)(CGPoint))tapPointHandler {

    self.centerProvider  = centerProvider;
    self.moveHandler     = moveHandler;
    self.tapHandler      = tapHandler;
    self.regionTest      = regionTest;
    self.tapPointHandler = tapPointHandler;

    AXBridgeLog(@"[UU-HID]", @"REGISTER begin ds_run=%d clients=%d once=%d",
                self.kernelExploitDone ? 1 : 0,
                (int)self.clientCount,
                sRegisteredOnce ? 1 : 0);

    // ① 双 client，强持有。IOKit 符号先运行时解析（iOS SDK 无 IOKit/hid 头）。
    if (!AXHIDResolveIOKit()) {
        _running = NO;
        AXBridgeLog(@"[UU-HID]", @"REGISTER fail stage=iokit symbol missing");
        return NO;
    }
    if (!sClient1) sClient1 = sCreateClient(NULL);
    if (!sClient2) sClient2 = sCreateClient(NULL);
    if (!sClient1 || !sClient2) {
        _running = NO;
        AXBridgeLog(@"[UU-HID]", @"REGISTER fail stage=client c1=%p c2=%p",
                    sClient1, sClient2);
        return NO;
    }

    // ② 注册 BKS 回调（只注册一次；AX 的 sRegisteredOnce 门控）
    if (!sRegisteredOnce) {
        AXHIDRegisterCallbackFn reg = AXHIDResolveRegister();
        if (!reg) {
            _running = NO;
            AXBridgeLog(@"[UU-HID]", @"REGISTER fail stage=dlsym symbol=BKSHIDEventRegisterEventCallback");
            return NO;
        }
        // 函数指针指向本进程 __TEXT，签名交给链接器；不要在 RWX 页上 paciza
        // （AX 0x10092563c 只在本进程合法代码页成立）。
        reg(axhid_callback);
        sRegisteredOnce = YES;
    }

    _running = YES;
    AXBridgeLog(@"[UU-HID]", @"REGISTER after clients=%d once=1 ds_run=%d",
                (int)self.clientCount,
                self.kernelExploitDone ? 1 : 0);
    return YES;
}

/// 内核利用（pe()）会重置 BKS 注册状态，App 侧感知不到 —— 必须再 start 一次。
/// AX 语义：二次注册会静默，所以这里只重置状态、不重复注册。
- (void)restartAfterKernelExploit {
    _running = NO;
    _down = NO;
    self.dragAllowed = NO;
    if (sRegisteredOnce) {
        _running = YES;
    }
}

- (void)stop {
    _running = NO;
    _down = NO;
    self.dragAllowed = NO;
    self.centerProvider  = nil;
    self.moveHandler     = nil;
    self.tapHandler      = nil;
    self.regionTest      = nil;
    self.tapPointHandler = nil;
}

#pragma mark - 回调

static void axhid_callback(uint64_t event, void *ctx, void *a2, void *a3) {
    // BKSHIDEventRegisterEventCallback 在 client 启动/停止时也会回调一次
    // event=NULL；AX 原实现不判空，IOHIDEventGetType(NULL) 直接
    // KERN_INVALID_ADDRESS 0x68（12-06 23:48:58 UU-2026-12-06-234858.ips）。
    if (event == 0) return;

    @autoreleasepool {
        // 只要 digitizer
        if (!sGetType || sGetType((IOHIDEventRef)event) != 0xB) return;

        CFArrayRef kids = sGetChildren((IOHIDEventRef)event);
        if (!kids) return;

        CFIndex n = CFArrayGetCount(kids);
        for (CFIndex i = 0; i < n; i++) {
            IOHIDEventRef child = (IOHIDEventRef)CFArrayGetValueAtIndex(kids, i);
            if (!child || sGetType(child) != 0xB) continue;

            double x = sGetFloat(child, (0xB << 16) | 0);      // 0xB0000
            double y = sGetFloat(child, (0xB << 16) | 1);      // 0xB0001
            int64_t mask = sGetInt(child, (0xB << 16) | 5);    // 0xB0005
            BOOL stop = (mask & 0x1) != 0;

            AXHIDTouch *touch = [AXHIDTouch shared];
            if (!touch.sawFirstEvent) {
                touch->_sawFirstEvent = YES;
                AXBridgeLog(@"[UU-HID]", @"EVENT first digitizer pt=(%.1f,%.1f) stop=%d kids=%d",
                            x, y, stop ? 1 : 0, (int)n);
            }
            [[AXHIDTouch shared] handlePoint:CGPointMake(x, y) stopped:stop];
            break;
        }
    }
}

/// DOWN / MOVE / UP 由 prevContact + stopBit 推导，不依赖 GetHitTestPoint
/// （后者传 a0/a1/a2 会崩：path 是 callback 内部构造的 [x21+0x10]，与回调参数无绑定）。
- (void)handlePoint:(CGPoint)p stopped:(BOOL)stop {
    if (!_running) return;

    BOOL allowDrag = NO;
    BOOL hit = self.regionTest ? self.regionTest(p, &allowDrag) : NO;

    if (!_down) {
        _down = YES;
        _lastPoint = p;
        _dragDistance = 0;
        self.dragAllowed = hit && allowDrag;
        AXBridgeLog(@"[UU-HID]", @"DOWN pt=(%.1f,%.1f) hit=%d drag=%d",
                    p.x, p.y, hit ? 1 : 0, self.dragAllowed ? 1 : 0);
        return;
    }

    if (stop) {
        _down = NO;
        // AX 的点击判定是「整段手势位移 < 8pt」，不是最后一次增量：
        // 拖动时球跟手，抬手前最后一次 move 的增量必然很小，
        // 用 last-delta 会把每次拖动都误判成点击（球刚拖完就弹面板）。
        BOOL isTap = (_dragDistance < 8.0);
        if (isTap) {
            if (hit && self.tapHandler) self.tapHandler();
            else if (self.tapPointHandler) self.tapPointHandler(p);
        }
        AXBridgeLog(@"[UU-HID]", @"UP tap=%d dist=%.1f hit=%d pt=(%.1f,%.1f)",
                    isTap ? 1 : 0, _dragDistance, hit ? 1 : 0, p.x, p.y);
        self.dragAllowed = NO;
        _dragDistance = 0;
        _lastPoint = p;
        return;
    }

    _dragDistance += hypot(p.x - _lastPoint.x, p.y - _lastPoint.y);
    if (self.dragAllowed && self.moveHandler) self.moveHandler(p);
    _lastPoint = p;
}

@end

#pragma mark - Synthetic tap injection

BOOL AXHIDTapAt(double x, double y) {
    if (!AXHIDResolveIOKit()) {
        AXBridgeLog(@"[UU-TAP]", @"iokit resolve failed");
        return NO;
    }
    if (!sCreateDigitizer || !sDispatch || !sCreateClient) {
        AXBridgeLog(@"[UU-TAP]", @"symbols missing create=%d dispatch=%d client=%d",
                    sCreateDigitizer != NULL, sDispatch != NULL, sCreateClient != NULL);
        return NO;
    }
    static IOHIDEventSystemClientRef sTapClient = NULL;
    if (!sTapClient) {
        sTapClient = sCreateClient(kCFAllocatorDefault);
        AXBridgeLog(@"[UU-TAP]", @"tap client=%p", sTapClient);
    }
    if (!sTapClient) return NO;

    uint32_t downMask = (1u << 0) | (1u << 1) | (1u << 2) | (1u << 8);
    IOHIDEventRef down = sCreateDigitizer(kCFAllocatorDefault, mach_absolute_time(),
                                          3, 0, 1, downMask, 0,
                                          x, y, 0, 0, 0, true, true, 0);
    if (!down) { AXBridgeLog(@"[UU-TAP]", @"down nil"); return NO; }
    sDispatch(sTapClient, down);
    CFRelease(down);
    usleep(70000);

    uint32_t upMask = (1u << 0) | (1u << 2) | (1u << 3);
    IOHIDEventRef up = sCreateDigitizer(kCFAllocatorDefault, mach_absolute_time(),
                                        3, 0, 1, upMask, 0,
                                        x, y, 0, 0, 0, true, false, 0);
    if (up) { sDispatch(sTapClient, up); CFRelease(up); }
    AXBridgeLog(@"[UU-TAP]", @"tap (%.1f,%.1f) dispatched", x, y);
    return YES;
}
