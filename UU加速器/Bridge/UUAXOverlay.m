//
//  UUAXOverlay.m
//  UU加速器
//
//  AX / TaskRop RemoteCall → SpringBoard 内野生 UIWindow + 球。
//  关键 ABI：CGFloat/CGRect 参数走 d0-d3（浮点寄存器），不是 x2-x5。
//  用 CAMetalDrawable 的 dirtyRect/setDirtyRect: 作为 d0-d3 spill gadget
//  （lara 的 remote_getCGRect/remote_setCGRect 用的就是同一组 gadget）。
//

#import "UUAXOverlay.h"
#import "RemoteCall.h"
#import "darksword.h"
#import "utils.h"
#import <objc/runtime.h>
#import <objc/message.h>   /* objc_msgSend — runtime.h alone does not declare it */
#import <UIKit/UIKit.h>

/// 带返回值的浮点参数调用：等价于 lara 的 remote_setCGRect，但保留 objc_msgSend 的
/// x0 返回值。步骤完全照抄 RemoteCall.m:1720-1734：
///   1) 把 4 个 double 写进 trojanMem
///   2) 用 -[CAMetalDrawable dirtyRect] 的 ldp d0-d3,[x0,#0x20] 把值装进浮点寄存器
///   3) doRemoteCallStableWithTimeout 调 objc_msgSend(obj, sel, 0,0,0,0)
static uint64_t uu_remote_msg_doubles(RemoteCall *rc, uint64_t obj, uint64_t sel,
                                      double d0, double d1, double d2, double d3) {
    if (!rc) return 0;
    double vals[4] = { d0, d1, d2, d3 };
    if (![rc remote_write:rc.trojanMem from:vals size:sizeof(vals)]) return 0;

    Class cls = NSClassFromString(@"CAMetalDrawable");
    Method m = cls ? class_getInstanceMethod(cls, @selector(dirtyRect)) : NULL;
    if (!m) return 0;
    IMP spill = method_getImplementation(m);

    // 先把 d0-d3 装好（lara 原版 RemoteArbCall 只传 1 个参数：x0 = where-0x20）
    uint64_t spillArgs[2] = { rc.trojanMem - 0x20, 0 };
    [rc doRemoteCallStableWithTimeout:5 functionName:"dirtyRectSpill"
                       functionPointer:(void *)spill args:spillArgs argCount:1];

    // 真正的调用：objc_msgSend(obj, sel)，浮点参数在 d0-d3
    uint64_t args[6] = { obj, sel, 0, 0, 0, 0 };
    return [rc doRemoteCallStableWithTimeout:5 functionName:"objc_msgSend_doubles"
                              functionPointer:(void *)objc_msgSend args:args argCount:6];
}

@implementation UUAXOverlay {
    RemoteCall *_rc;
    uint64_t _window;
    uint64_t _ball;
    BOOL _windowInstalled;
    NSString *_lastError;
}

- (instancetype)initWithProcess:(NSString *)process migFilterBypass:(BOOL)bypass {
    self = [super init];
    if (!self) return nil;

    _window = 0;
    _ball = 0;
    _windowInstalled = NO;
    _lastError = @"";

    if (!ds_is_ready()) {
        _lastError = @"kernel not ready";
        return self;
    }

    _rc = [[RemoteCall alloc] initWithProcess:process useMigFilterBypass:bypass];
    if (!_rc) {
        _lastError = [RemoteCall lastInitError] ?: @"RemoteCall init failed";
        return self;
    }
    return self;
}

- (BOOL)ready { return _rc != nil; }
- (NSString *)lastError { return _lastError ?: @""; }
- (pid_t)remotePid { return _rc ? _rc.pid : -1; }
- (uint64_t)windowAddress { return _window; }

- (uint64_t)remoteRead64:(uint64_t)address {
    return _rc ? [_rc remoteRead64From:address] : 0;
}

- (BOOL)remoteWrite64:(uint64_t)address value:(uint64_t)value {
    return _rc ? [_rc remote_write64:address value:value] : NO;
}

#pragma mark - 野生 UIWindow + 球

- (BOOL)installWindowWithFrame:(CGRect)frame level:(double)level {
    if (!_rc) {
        _lastError = @"RemoteCall not ready";
        return NO;
    }
    if (_windowInstalled && _window) return YES;

    RemoteCall *rc = _rc;

    // 1) 类 & selector
    uint64_t clsUIWindow   = remote_getClass(rc, "UIWindow");
    uint64_t clsUIView     = remote_getClass(rc, "UIView");
    uint64_t clsUIColor    = remote_getClass(rc, "UIColor");
    uint64_t clsCALayer    = remote_getClass(rc, "CALayer");
    if (!clsUIWindow || !clsUIView || !clsUIColor) {
        _lastError = [NSString stringWithFormat:@"classes missing win=%llx view=%llx color=%llx",
                      (unsigned long long)clsUIWindow,
                      (unsigned long long)clsUIView,
                      (unsigned long long)clsUIColor];
        return NO;
    }

    uint64_t selAlloc          = remote_sel(rc, "alloc");
    uint64_t selInitFrame      = remote_sel(rc, "initWithFrame:");
    uint64_t selSetLevel       = remote_sel(rc, "setWindowLevel:");
    uint64_t selSetHidden      = remote_sel(rc, "setHidden:");
    uint64_t selSetBG          = remote_sel(rc, "setBackgroundColor:");
    uint64_t selAddSubview     = remote_sel(rc, "addSubview:");
    uint64_t selColorRGBA      = remote_sel(rc, "colorWithRed:green:blue:alpha:");
    uint64_t selLayer          = remote_sel(rc, "layer");
    uint64_t selSetCorner      = remote_sel(rc, "setCornerRadius:");
    uint64_t selSetMasks       = remote_sel(rc, "setMasksToBounds:");
    uint64_t selSetUserInt     = remote_sel(rc, "setUserInteractionEnabled:");
    if (!selAlloc || !selInitFrame || !selSetLevel || !selSetHidden ||
        !selSetBG || !selAddSubview || !selColorRGBA) {
        _lastError = @"selectors missing";
        return NO;
    }

    // 2) UIWindow alloc + initWithFrame:（CGRect 走 d0-d3）
    uint64_t win = remote_msg(rc, clsUIWindow, selAlloc, 0, 0, 0, 0);
    if (!win) {
        _lastError = @"UIWindow alloc returned 0";
        return NO;
    }
    uint64_t initialized = uu_remote_msg_doubles(rc, win, selInitFrame,
                                                 frame.origin.x, frame.origin.y,
                                                 frame.size.width, frame.size.height);
    if (initialized) win = initialized;

    // 3) windowLevel = 10000000.0（double 走 d0）
    uu_remote_msg_doubles(rc, win, selSetLevel, level, 0, 0, 0);

    // 4) window 背景透明
    uint64_t clearColor = remote_msg(rc, clsUIColor, remote_sel(rc, "clearColor"), 0,0,0,0);
    if (clearColor) remote_msg(rc, win, selSetBG, clearColor, 0, 0, 0);

    // 5) 球 UIView（54pt / 圆角 27 / #12a9b8 / 初始 (20,100)）
    uint64_t ball = remote_msg(rc, clsUIView, selAlloc, 0, 0, 0, 0);
    if (ball) {
        uint64_t ballInit = uu_remote_msg_doubles(rc, ball, selInitFrame, 20, 100, 54, 54);
        if (ballInit) ball = ballInit;

        // UIColor colorWithRed:green:blue:alpha: —— 4 个 CGFloat 走 d0-d3
        uint64_t ballColor = uu_remote_msg_doubles(rc, clsUIColor, selColorRGBA,
                                                  18.0 / 255.0,
                                                  169.0 / 255.0,
                                                  184.0 / 255.0,
                                                  1.0);
        if (ballColor) remote_msg(rc, ball, selSetBG, ballColor, 0, 0, 0);

        // layer.cornerRadius = 27；masksToBounds = YES
        if (clsCALayer && selLayer && selSetCorner) {
            uint64_t layer = remote_msg(rc, ball, selLayer, 0, 0, 0, 0);
            if (layer) {
                uu_remote_msg_doubles(rc, layer, selSetCorner, 27, 0, 0, 0);
                if (selSetMasks) remote_msg(rc, layer, selSetMasks, 1, 0, 0, 0);
            }
        }

        remote_msg(rc, win, selAddSubview, ball, 0, 0, 0);
        _ball = ball;
    }

    // 6) 显示：只用 setHidden:NO，不使用 makeKeyAndVisible（避免抢 SpringBoard key window）
    remote_msg(rc, win, selSetUserInt, 1, 0, 0, 0);
    remote_msg(rc, win, selSetHidden, 0, 0, 0, 0);

    _window = win;
    _windowInstalled = YES;
    _lastError = @"";
    return YES;
}

- (BOOL)removeWindow {
    if (!_rc || !_windowInstalled || !_window) return YES;

    uint64_t selSetHidden = remote_sel(_rc, "setHidden:");
    uint64_t selRemove    = remote_sel(_rc, "removeFromSuperview");
    uint64_t selRelease   = remote_sel(_rc, "release");
    remote_msg(_rc, _ball, selRemove, 0, 0, 0, 0);
    remote_msg(_rc, _window, selSetHidden, 1, 0, 0, 0);
    if (selRelease) {
        remote_msg(_rc, _ball, selRelease, 0, 0, 0, 0);
        remote_msg(_rc, _window, selRelease, 0, 0, 0, 0);
    }

    _window = 0;
    _ball = 0;
    _windowInstalled = NO;
    return YES;
}

- (int)destroy {
    [self removeWindow];
    int rc = _rc ? [_rc destroyRemoteCall] : 0;
    _rc = nil;
    return rc;
}

- (void)dealloc {
    if (_rc) [self destroy];
}

@end
