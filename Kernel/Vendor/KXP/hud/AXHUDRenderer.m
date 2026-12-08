//
//  AXHUDRenderer.m — AX Pro Max 1.5.3 L7 CoreAnimation 轨实现
//
//  运行位置：HUDSpringBoard.dylib（SpringBoard 进程内），因此所有 UIColor/NSString/
//  CGColor 调用都是进程内直调，绕开 RemoteCall 侧的三条锁屏红线。
//  色彩口径取 AX 实测：球主色 #12a9b8（HUD_RENDER_CHAIN §4 附近 colorWithRed 0.12/0.45/0.95
//  是菜单蓝，球用 §文档 0x12a9b8），描边默认黑（AX 刻意不设 borderColor）。

#import "AXHUDRenderer.h"

#pragma mark - layer pool

@implementation AXHUDReusableLayerPool {
    __weak CALayer *_hostLayer;
    NSMutableArray<CAShapeLayer *> *_shapeFree;
    NSMutableArray<CATextLayer *> *_textFree;
    NSMutableArray<CAGradientLayer *> *_gradientFree;
    NSMutableArray<CALayer *> *_frameUsed;
    NSUInteger _frameIndex;
}

- (instancetype)initWithHostLayer:(CALayer *)hostLayer
{
    if ((self = [super init])) {
        _hostLayer = hostLayer;
        _shapeFree = [NSMutableArray array];
        _textFree = [NSMutableArray array];
        _gradientFree = [NSMutableArray array];
        _frameUsed = [NSMutableArray array];
        _frameIndex = 0;
    }
    return self;
}

- (void)beginFrameWithTime:(CFTimeInterval)time
{
    // 把上一帧用过的 layer 回收进 free 池，隐藏而不是移除，复用时再现身。
    for (CALayer *layer in _frameUsed) {
        layer.hidden = YES;
        if ([layer isKindOfClass:[CAShapeLayer class]]) {
            [_shapeFree addObject:(CAShapeLayer *)layer];
        } else if ([layer isKindOfClass:[CATextLayer class]]) {
            [_textFree addObject:(CATextLayer *)layer];
        } else if ([layer isKindOfClass:[CAGradientLayer class]]) {
            [_gradientFree addObject:(CAGradientLayer *)layer];
        }
    }
    [_frameUsed removeAllObjects];
    _frameIndex = 0;
}

- (void)finishFrameAtTime:(CFTimeInterval)time
{
    // 本帧未被认领的 layer 已经在 free 池里，这里只清空帧标记。
    // AX 的 finishFrameAtTime: 会提交 CATransaction，此处无隐式动画可提交，保持 API 形状即可。
}

- (void)adopt:(CALayer *)layer
{
    CALayer *host = _hostLayer;
    if (!host) return;
    if (!layer.superlayer) {
        [host addSublayer:layer];
    }
    layer.hidden = NO;
    layer.zPosition = _frameIndex++;
    [_frameUsed addObject:layer];
}

- (CAShapeLayer *)dequeueShapeLayer
{
    CAShapeLayer *layer = _shapeFree.lastObject;
    if (layer) {
        [_shapeFree removeLastObject];
    } else {
        layer = [CAShapeLayer layer];
    }
    // 每帧都重置几何与样式，避免复用上一帧的 path / 边框。
    layer.path = nil;
    layer.fillColor = nil;
    layer.strokeColor = nil;
    layer.lineWidth = 0;
    layer.cornerRadius = 0;
    [self adopt:layer];
    return layer;
}

- (CATextLayer *)dequeueTextLayer
{
    CATextLayer *layer = _textFree.lastObject;
    if (layer) {
        [_textFree removeLastObject];
    } else {
        layer = [CATextLayer layer];
        layer.contentsScale = UIScreen.mainScreen.scale;
    }
    layer.string = nil;
    [self adopt:layer];
    return layer;
}

- (CAGradientLayer *)dequeueGradientLayer
{
    CAGradientLayer *layer = _gradientFree.lastObject;
    if (layer) {
        [_gradientFree removeLastObject];
    } else {
        layer = [CAGradientLayer layer];
    }
    layer.colors = nil;
    layer.cornerRadius = 0;
    [self adopt:layer];
    return layer;
}

@end

#pragma mark - renderer

@implementation AXHUDCanvasRenderer {
    AXHUDReusableLayerPool *_pool;
    CALayer *_host;
}

- (instancetype)initWithHostLayer:(CALayer *)hostLayer
{
    if ((self = [super init])) {
        _host = hostLayer;
        _pool = [[AXHUDReusableLayerPool alloc] initWithHostLayer:hostLayer];
    }
    return self;
}

- (void)beginFrame
{
    [_pool beginFrameWithTime:CFAbsoluteTimeGetCurrent()];
}

- (void)endFrame
{
    [_pool finishFrameAtTime:CFAbsoluteTimeGetCurrent()];
}

// 进程内直调 UIColor.CGColor：AX 远程路径下这条会锁屏，此处安全。
static CGColorRef AXCGColor(UIColor *color)
{
    return color ? color.CGColor : [UIColor blackColor].CGColor;
}

- (CAShapeLayer *)addLineFrom:(CGPoint)from to:(CGPoint)to
                        color:(UIColor *)color thickness:(CGFloat)thickness
{
    CAShapeLayer *layer = [_pool dequeueShapeLayer];
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathMoveToPoint(path, NULL, from.x, from.y);
    CGPathAddLineToPoint(path, NULL, to.x, to.y);
    layer.path = path;
    CGPathRelease(path);
    layer.strokeColor = AXCGColor(color);
    layer.fillColor = nil;
    layer.lineWidth = thickness;
    layer.lineCap = kCALineCapRound;
    return layer;
}

- (CAShapeLayer *)addRect:(CGRect)rect color:(UIColor *)color
                 rounding:(CGFloat)rounding flags:(NSUInteger)flags
                thickness:(CGFloat)thickness
{
    CAShapeLayer *layer = [_pool dequeueShapeLayer];
    layer.path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:rounding].CGPath;
    // flags bit0 = filled，其余位沿用 AX 的 flags 语义（bit1 = 只描边）。
    BOOL filled = (flags & 0x1) != 0;
    layer.fillColor = filled ? AXCGColor(color) : nil;
    layer.strokeColor = filled ? nil : AXCGColor(color);
    layer.lineWidth = thickness;
    return layer;
}

- (CAShapeLayer *)addCircleAt:(CGPoint)center radius:(CGFloat)radius
                        color:(UIColor *)color filled:(BOOL)filled
                    thickness:(CGFloat)thickness
{
    CAShapeLayer *layer = [_pool dequeueShapeLayer];
    CGRect box = CGRectMake(center.x - radius, center.y - radius, radius * 2, radius * 2);
    layer.path = [UIBezierPath bezierPathWithOvalInRect:box].CGPath;
    layer.fillColor = filled ? AXCGColor(color) : nil;
    layer.strokeColor = filled ? nil : AXCGColor(color);
    layer.lineWidth = thickness;
    return layer;
}

- (CAShapeLayer *)addArcAt:(CGPoint)center radius:(CGFloat)radius
                startAngle:(CGFloat)startAngle endAngle:(CGFloat)endAngle
                     color:(UIColor *)color thickness:(CGFloat)thickness
{
    CAShapeLayer *layer = [_pool dequeueShapeLayer];
    CGMutablePathRef path = CGPathCreateMutable();
    CGPathAddArc(path, NULL, center.x, center.y, radius, startAngle, endAngle, NO);
    layer.path = path;
    CGPathRelease(path);
    layer.fillColor = nil;
    layer.strokeColor = AXCGColor(color);
    layer.lineWidth = thickness;
    layer.lineCap = kCALineCapRound;
    return layer;
}

- (CATextLayer *)addText:(NSString *)text position:(CGPoint)position
                 fontSize:(CGFloat)fontSize color:(UIColor *)color
{
    CATextLayer *layer = [_pool dequeueTextLayer];
    layer.string = text;
    layer.fontSize = fontSize;
    layer.foregroundColor = AXCGColor(color);
    layer.alignmentMode = kCAAlignmentCenter;
    layer.frame = CGRectMake(position.x - 80, position.y - fontSize, 160, fontSize * 2);
    return layer;
}

- (void)addGradientInRect:(CGRect)rect colors:(NSArray<UIColor *> *)colors
                  rounding:(CGFloat)rounding
{
    if (colors.count < 2) return;
    CAGradientLayer *layer = [_pool dequeueGradientLayer];
    layer.frame = rect;
    layer.cornerRadius = rounding;
    layer.masksToBounds = YES;
    NSMutableArray *cg = [NSMutableArray arrayWithCapacity:colors.count];
    for (UIColor *c in colors) [cg addObject:(__bridge id)AXCGColor(c)];
    layer.colors = cg;
    layer.startPoint = CGPointMake(0, 0);
    layer.endPoint = CGPointMake(1, 1);
}

@end
