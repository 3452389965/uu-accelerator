//
//  UUAXOverlay.h
//  UU加速器
//
//  RemoteCall → SpringBoard 内野生 UIWindow → Mach 控制面。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

@interface UUAXOverlay : NSObject

/// process 传 @"SpringBoard"。bypass 一般传 NO。
- (instancetype)initWithProcess:(NSString *)process
                migFilterBypass:(BOOL)bypass;

@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, readonly, copy) NSString *lastError;
@property (nonatomic, readonly) pid_t remotePid;

/// 阶段 P3：RemoteCall 读写探针。
- (uint64_t)remoteRead64:(uint64_t)address;
- (BOOL)remoteWrite64:(uint64_t)address value:(uint64_t)value;

/// 阶段 P4：在 SpringBoard 内建野生 UIWindow（initWithFrame + level + setHidden:NO）。
/// 不使用 makeKeyAndVisible，避免抢 SpringBoard key window。
- (BOOL)installWindowWithFrame:(CGRect)frame level:(double)level;
- (BOOL)removeWindow;

/// 窗口地址与 remoteCall 地址（诊断用）。
@property (nonatomic, readonly) uint64_t windowAddress;

/// 必须最后调用；否则 trojan 线程假 LR 会在宿主视图里崩。
- (int)destroy;

@end

NS_ASSUME_NONNULL_END
