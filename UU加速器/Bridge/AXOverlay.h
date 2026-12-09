//
//  AXOverlay.h
//  UU加速器
//
//  AX Pro Max 1.5.3 同款 HUD 载体：
//    SpringBoard 进程内野生 UIWindow（initWithWindowScene: / tag 0x585850 /
//    windowLevel 10000010.0）→ canvas + dim + host 面板 → secureTextEntry 护盾。
//  所有对象都在 SpringBoard 堆里，App 只通过 RemoteCall 读写。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <mach/mach.h>

NS_ASSUME_NONNULL_BEGIN

@interface AXOverlay : NSObject

/// process 传 @"SpringBoard"。bypass 一般传 NO（AX 默认）。
- (instancetype)initWithProcess:(NSString *)process
                migFilterBypass:(BOOL)bypass;

@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, readonly, copy) NSString *lastError;
@property (nonatomic, readonly) pid_t remotePid;
@property (nonatomic, readonly) uint64_t windowAddress;
@property (nonatomic, readonly) uint64_t ballAddress;
@property (nonatomic, readonly) uint64_t canvasAddress;
@property (nonatomic, readonly) BOOL panelExpanded;
/// 球心（屏幕坐标）。moveBubbleTo: 钳制后的真实值。
@property (nonatomic, readonly) CGPoint bubbleCenter;

/// 文档 §7.3 超时策略门面：Swift 不直接引用 lara 符号。
/// 安装窗口内把 ceiling 收到 2500ms，宿主失联时快速失败；装完恢复 0（不限制）。
+ (void)setRemoteTimeoutFloorMs:(int)ms;
+ (void)setRemoteTimeoutCeilingMs:(int)ms;

/// 通道健康度：最近一次远程调用是否超时。安装链每个阶段据此 fail-fast。
@property (nonatomic, readonly) BOOL channelTimedOut;
@property (nonatomic, readonly) int consecutiveTimeouts;
- (void)resetChannelHealth;

/// P3 通道探针：读 SpringBoard 地址空间。仅用于安装后的双向通道校验。
- (uint64_t)remoteRead64:(uint64_t)address;

/// SpringBoard 侧当前看到的屏幕点尺寸。跟着前台 App 的界面朝向走：
/// 横屏游戏在前台时返回 852x393，App 自己在后台读 UIScreen 不会更新。
- (CGSize)remoteScreenSize;

/// AX L3：建野生 UIWindow。bubbleCenter 为屏幕坐标，level 传 10000010.0。
/// 内部先按 tag 清理上一实例遗留窗口，再建 canvas/dim/host 与 60pt 球。
- (BOOL)installWithBubbleCenter:(CGPoint)bubbleCenter level:(double)level;

/// AX L4/L5：移动球心（屏幕坐标）。展开面板时忽略。
- (BOOL)moveBubbleTo:(CGPoint)center;

/// AX L9：compact ↔ full 几何切换（改 bounds/center，不改 frame）。
/// 注意：ObjC 的 set<Name>: 形式被属性 setter 规则约束为 void 返回，
/// 这里保留 BOOL 结果所以用 apply 前缀。
- (BOOL)applyPanelExpanded:(BOOL)expanded;

/// AX 1.6.0 同款控制面板：App 渲染 557x360 @2x PNG，推到 SpringBoard 的 _host 上。
- (BOOL)updatePanelTexture:(NSData *)png;

/// 绘制层位图后端：App 侧用 AXHUDCanvasImageRenderer 画好整屏 PNG，
/// 这里挂一张全屏 UIImageView（不拦触摸、压在球和面板下面）。
/// size 传屏幕点尺寸（如 393x852），首次调用时建 view。
- (BOOL)updateDrawTexture:(NSData *)png size:(CGSize)size;

/// 绘制总开关：bits==0 时收起，不销毁 view。
- (void)setDrawVisible:(BOOL)visible;

/// 在 SpringBoard 里 kill 目标进程（同 uid，才有权限）。
/// App 侧 kill 别的 App 是 EPERM，必须走这条。
- (BOOL)remoteKillPid:(int32_t)pid;

/// SpringBoard 侧关自动熄屏：App 退后台后仍保持屏幕常亮。
/// App 自己的 isIdleTimerDisabled 只在 didBecomeActive 生效，进后台即失效，
/// 30s 后整机熄屏 → dvt screenshot 全黑、球与绘制看不见（真机 04:01 复现）。
- (BOOL)setSpringBoardIdleTimerDisabled:(BOOL)disabled;

/// 取一次面板点击（host 本地坐标，1x）。没有点击返回 NO。
- (BOOL)takePanelTapPoint:(CGPoint *)out;

/// 30/20Hz 轮询：手势数组、面板点击、录屏捕获态。
/// 必须在同一个串行队列调用，RemoteCall 内部锁会串行化。
- (void)poll;

/// 球点击 / 背板点击（面板展开时点空白关闭）。
@property (nonatomic, copy, nullable) void (^tapHandler)(void);
@property (nonatomic, copy, nullable) void (^panelTapHandler)(void);

/// 菜单动作回传（从 SpringBoard 手势数组轮询得到）。
/// action: 1=绘制功能 2=过直播开关 3=退出自身App 4=退出游戏 5=退出HUD。
/// 菜单点击不会调用 panelTapHandler（面板保持展开）。
@property (nonatomic, copy, nullable) void (^panelActionHandler)(int action);

/// 面板整块点击回传（host 本地坐标）。命中测试与重绘在 App 侧 UUControlPanel。
@property (nonatomic, copy, nullable) void (^panelPointHandler)(CGPoint point);

/// 必须最后调用；先拆窗口，再 destroyRemoteCall。
- (int)destroy;

@end

NS_ASSUME_NONNULL_END

/// 进程终止辅助：用 sysctl(KERN_PROC_ALL) 枚举进程名后 kill。
/// 返回 0 表示命中并发信号成功，非 0 表示未找到或系统调用失败。
int UUKillProcessNamed(const char * _Nullable name);
