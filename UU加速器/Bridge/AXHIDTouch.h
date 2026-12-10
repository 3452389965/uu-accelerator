//
//  AXHIDTouch.h
//  UU加速器
//
//  AX L6 全局触摸：两个 IOHIDEventSystemClientCreateSimpleClient 强持有
//  + BKSHIDEventRegisterEventCallback，坐标取 digitizer finger child
//  (0xB<<16)|0/1，stop bit 取 (0xB<<16)|5。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Bridge 层（ObjC）与 UULogger 同文件的日志出口：
/// 写 Documents/uu.log（格式与 UULogger 一致）+ NSLog 兜底。
/// 真机判据统一从 uu.log 拉取，不区分 Swift / ObjC 产出。
FOUNDATION_EXPORT void AXBridgeLog(NSString *prefix, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);

/// 合成一次点击（IOKit digitizer 事件注入）。
/// x/y 为屏幕像素坐标（竖屏原生方向）。
FOUNDATION_EXPORT BOOL AXHIDTapAt(double x, double y);

@interface AXHIDTouch : NSObject

+ (instancetype)shared;

/// 实际创建成功的 IOHIDEventSystemClient 数量（0–2）。判据用，不是常量。
@property (nonatomic, readonly) NSInteger clientCount;

/// BKSHIDEventRegisterEventCallback 是否已成功注册。
@property (nonatomic, readonly) BOOL callbackRegistered;

/// 是否已收到过至少一个 digitizer 事件。
@property (nonatomic, readonly) BOOL sawFirstEvent;

/// ds_run（内核利用）是否已成功执行。由 Swift 侧在 kernel.ok 后写入，
/// 供 REGISTER 日志判据读取真实值。
@property (nonatomic, assign) BOOL kernelExploitDone;

/// AX 原序列：双 client → 注册 BKS callback。返回 YES 只代表注册流程完成。
- (BOOL)startWithCenterProvider:(CGPoint (^)(void))centerProvider
                    moveHandler:(void (^)(CGPoint))moveHandler
                     tapHandler:(void (^)(void))tapHandler
              regionTestHandler:(BOOL (^)(CGPoint p, BOOL *allowDrag))regionTest
                tapPointHandler:(void (^)(CGPoint))tapPointHandler;

/// 内核利用（pe()）会重置 BKS 注册状态；在 ds_run 成功后调用。
- (void)restartAfterKernelExploit;

- (void)stop;

@end

NS_ASSUME_NONNULL_END
