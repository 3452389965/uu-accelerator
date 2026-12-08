//
//  AXHUDRenderer.h — AX Pro Max 1.5.3 L7 绘制层（CoreAnimation 轨）
//
//  严格对齐 AXHUDCoreAnimationRenderer（29 方法，VA 0x10093B7E0 起）的 API 形状：
//    addLineFrom:to:color:thickness:              @ 0x10093FC24
//    addRect:color:rounding:flags:thickness:       @ 0x1009407B8
//    addCircleAt:radius:color:filled:thickness:    @ 0x10094139C
//    addArcAt:radius:startAngle:endAngle:color:thickness: @ 0x100941F98
//    addText:position:fontSize:color:              @ 0x100942C18
//    addImage:frame:color:rounding:                @ 0x10094491C
//  + AXHUDReusableLayerPool 的 layer 复用（dequeueLayerOfClass:hostLayer:time:
//    @ 0x1009370B0 / finishFrameAtTime: @ 0x100939654）。
//  证据源（只读引用，非复制代码）：
//    AX Pro Max_1.5.3.ipa/_re/delivery/HUD_RENDER_CHAIN.md §1/§4
//    AX Pro Max_1.5.3.ipa/docs/AX_PROMAX_AX同款技术方案.md §2.7（轨 B）
//
//  关键差异（这是能严格同款的前提）：本 renderer 运行在 HUDSpringBoard.dylib 内，
//  即 SpringBoard 进程内直接调用 CoreAnimation，不走 RemoteCall。因此 AX 文档里
//  「CGColor getter 触发 CoverSheet 锁屏」「CATextLayer setString 堆字符串阻塞」
//  这两条 RemoteCall 侧红线在此不复存在——UIColor→CGColor、堆 NSString 都是进程内调用。
//
//  Metal 轨（gdr2sae1a，62 方法 / MTKView×9 / newLibraryWithSource 运行时 shader）
//  的 shader 源码在加密 CFString（0x100EB9990）里，静态拿不到，保留 CA 轨作为可运行实现。

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// AXHUDReusableLayerPool 同款：按 beginFrame/finishFrame 复用 layer，
/// 避免每帧新建 CALayer 造成 SpringBoard 内内存抖动。
@interface AXHUDReusableLayerPool : NSObject
- (instancetype)initWithHostLayer:(CALayer *)hostLayer;
- (void)beginFrameWithTime:(CFTimeInterval)time;
- (void)finishFrameAtTime:(CFTimeInterval)time;
- (CAShapeLayer *)dequeueShapeLayer;
- (CATextLayer *)dequeueTextLayer;
- (CAGradientLayer *)dequeueGradientLayer;
@end

/// AXHUDCoreAnimationRenderer 同款命令式绘制。
@interface AXHUDCanvasRenderer : NSObject
- (instancetype)initWithHostLayer:(CALayer *)hostLayer;

- (void)beginFrame;
- (void)endFrame;

- (CAShapeLayer *)addLineFrom:(CGPoint)from to:(CGPoint)to
                        color:(UIColor *)color thickness:(CGFloat)thickness;
- (CAShapeLayer *)addRect:(CGRect)rect color:(UIColor *)color
                 rounding:(CGFloat)rounding flags:(NSUInteger)flags
                thickness:(CGFloat)thickness;
- (CAShapeLayer *)addCircleAt:(CGPoint)center radius:(CGFloat)radius
                        color:(UIColor *)color filled:(BOOL)filled
                    thickness:(CGFloat)thickness;
- (CAShapeLayer *)addArcAt:(CGPoint)center radius:(CGFloat)radius
                startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle
                     color:(UIColor *)color thickness:(CGFloat)thickness;
- (CATextLayer *)addText:(NSString *)text position:(CGPoint)position
                 fontSize:(CGFloat)fontSize color:(UIColor *)color;
- (void)addGradientInRect:(CGRect)rect colors:(NSArray<UIColor *> *)colors
                  rounding:(CGFloat)rounding;
@end

NS_ASSUME_NONNULL_END
