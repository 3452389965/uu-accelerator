//
//  HUDSpringBoard.m — 跨 App 悬浮球 / 自治控制面（运行在 SpringBoard 进程内）
//
//  对齐《UU加速器开发.md》§10–§14 + AX Pro Max 1.5.3 技术栈：
//   - 野生 UIWindow：必须挂到 UIWindowScene（iOS 13+ 无 scene 的 window 不显示），
//     仍不 makeKeyAndVisible，只 setHidden:NO，避免抢 SpringBoard 的 key window
//   - windowLevel = 10000000.0，**不用 makeKeyAndVisible**，用 setHidden:NO
//   - 球 54pt / 圆角 27 / 主色 #12a9b8 / 初始 (20,100)，compact/full 球心不跳位
//   - 租约：mach port RECEIVE + 心跳，3s 超时清理（App 死后球可在 SB 内自治）
//   - AX L7 CoreAnimation 绘制层（AXHUDRenderer）进程内直调
//   - 菜单动作（绘制/过直播/退出自身/退出游戏/退出HUD）全部在 SB 内消费，
//     不经过 RemoteCall exception handler，规避「App 被杀 → CoverSheet 卡死 → 锁屏」。
//
//  mach 消息协议（App → SpringBoard，lease port）：
//   msgh_id=0  心跳，续租
//   msgh_id=1  移动请求（兼容保留）
//   msgh_id=2  teardown（移除窗口）
//   msgh_id=3  设置目标进程名：body 为以 0 结尾的 UTF-8 字符串（p_comm）
//   msgh_id=4  设置绘制开关：body 一个 uint32（0=关 1=开）
//   msgh_id=5  设置 UU 自身进程名：body 为以 0 结尾的 UTF-8 字符串（p_comm）
//   msgh_id=6  下发绘制配置：body 为 uu_draw_cfg（13 个功能位 + 主题色 + 尺寸坐标），
//              bit31 同时表示总开关，等价于 msgh_id=4
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <mach/bootstrap.h>
#import <mach/mach_time.h>
#import <dispatch/dispatch.h>
#import <sys/sysctl.h>
#import <sys/param.h>
#import <signal.h>
#import <string.h>
#import <fcntl.h>
#import <unistd.h>
#import "AXHUDRenderer.h"   // AX L7 绘制层（CoreAnimation 轨）
#import "uu_ball_icon.h"    // UU加速器 AppIcon（内嵌 PNG）

// iOS 26.x SDK 不再公开导出 bootstrap_* 私有 Mach API，显式声明避免 C99 隐式声明错误。
extern kern_return_t bootstrap_register(mach_port_t bp, const char *service_name, mach_port_t service_port);
extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *service_port);

#define KXP_HUD_TAG 0x4B585048  /* 'KXPH' */
#define UU_LEASE_NAME "com.yourteam.uuapp.lease"
#define UU_TOUCH_NAME "com.yourteam.uuapp.touch"
#define UU_WINDOW_LEVEL 10000000.0
#define UU_BALL_SIZE 54.0
#define UU_MENU_BUTTON_H 30.0
// App 与 SpringBoard 跨 bootstrap 命名空间，进程名走共享文件传递。
//
// 落点必须放在 App 自己的数据容器里：App 是沙盒进程，写 /tmp 会被
// 直接拒绝（实测 "You don't have permission to save the file ... in the
// folder tmp" / NSPOSIXErrorDomain Code=1）。SpringBoard 不受沙盒限制，
// 可以遍历 /var/mobile/Containers/Data/Application/*/tmp/ 找到这个文件。
#define UU_STATE_FILE_NAME "uu_hud_state"
#define UU_STATE_BASE      "/var/mobile/Containers/Data/Application"

// 在容器列表里找 UU 写的状态文件；命中后缓存，避免每次菜单点击都遍历。
static NSString *uu_state_file_path(void)
{
    static NSString *cached = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (cached && [fm fileExistsAtPath:cached]) return cached;
    cached = nil;
    NSString *base = @UU_STATE_BASE;
    NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:base error:NULL];
    for (NSString *d in dirs) {
        NSString *p = [[base stringByAppendingPathComponent:d]
                       stringByAppendingPathComponent:@"tmp/" @UU_STATE_FILE_NAME];
        if ([fm fileExistsAtPath:p]) { cached = p; break; }
    }
    return cached;
}

// 解析 key=value 行（target=xxx / self=yyy）。找不到文件返回 nil。
static NSDictionary<NSString *, NSString *> *uu_read_state(void)
{
    NSString *path = uu_state_file_path();
    if (path.length == 0) return nil;
    NSString *text = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (text.length == 0) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:
                            [NSCharacterSet newlineCharacterSet]]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [line substringToIndex:eq.location];
        NSString *v = [line substringFromIndex:eq.location + 1];
        v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (k.length && v.length) out[k] = v;
    }
    return out.count ? out : nil;
}

// 菜单动作枚举（与 AXOverlay.panelActionHandler 的 action 编号一致）：
// 1=绘制功能 2=过直播开关 3=退出自身App 4=退出游戏 5=退出HUD
typedef NS_ENUM(NSUInteger, UUMenuAction) {
    UUMenuActionDraw      = 1,
    UUMenuActionCapture   = 2,
    UUMenuActionQuitSelf  = 3,
    UUMenuActionQuitGame  = 4,
    UUMenuActionQuitHUD   = 5,
};

// 宿主 → App 的触摸坐标消息（App 侧 HIDTouchManager 状态机消费）。
typedef struct {
    mach_msg_header_t header;
    uint32_t phase;   // 0=DOWN, 1=MOVE, 2=UP
    double x;
    double y;
} uu_touch_msg;

// App → SpringBoard 的带 body 租约消息。
typedef struct {
    mach_msg_header_t header;
    char body[256];
} uu_lease_msg;

static mach_port_t gTouchSinkPort = MACH_PORT_NULL;
static mach_port_t gTouchPort = MACH_PORT_NULL;

static void uu_send_touch(uint32_t phase, CGPoint p)
{
    if (gTouchSinkPort == MACH_PORT_NULL) {
        kern_return_t kr = bootstrap_look_up(bootstrap_port, "com.yourteam.uuapp.touch.sink", &gTouchSinkPort);
        if (kr != KERN_SUCCESS) gTouchSinkPort = MACH_PORT_NULL;
    }
    mach_port_t target = gTouchSinkPort;
    if (target == MACH_PORT_NULL) return;
    uu_touch_msg msg = {0};
    msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    msg.header.msgh_remote_port = target;
    msg.header.msgh_local_port = MACH_PORT_NULL;
    msg.header.msgh_id = 100;
    msg.header.msgh_size = (mach_msg_size_t)sizeof(msg);
    msg.phase = phase;
    msg.x = p.x;
    msg.y = p.y;
    kern_return_t kr = mach_msg(&msg.header, MACH_SEND_MSG, (mach_msg_size_t)sizeof(msg),
                                0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) gTouchSinkPort = MACH_PORT_NULL;
}

static inline uint64_t uu_now_ns(void) { return mach_absolute_time(); }

#pragma mark - 全局状态

static UIWindow *gWindow;
static UIView   *gBall;
static UIView   *gPanel;
static UIView   *gDim;
static UIView   *gDrawHost;         // AX L7 绘制层宿主 view
static AXHUDCanvasRenderer *gRenderer;
static BOOL      gInstalled;
static BOOL      gFullGeometry;
static BOOL      gDrawEnabled = NO;
static BOOL      gCaptureBypass = NO;
static UITextField *gCaptureField;  // AX L8：secureTextEntry 诱饵，切 UIScreen.isCaptured
static CGPoint   gBallCenter;
static NSString *gTargetProcName = @"";  // App 通过 msgh_id=3 写入的 p_comm
static NSString *gSelfProcName   = @"";  // App 通过 msgh_id=5 写入的自身 p_comm

static mach_port_t gLeasePort = MACH_PORT_NULL;
static dispatch_source_t gLeaseRecvSource;
static dispatch_source_t gLeaseTimerSource;
static uint64_t gLeaseDeadline = 0;
static dispatch_queue_t gLeaseQueue;

static void uu_remove_overlay(BOOL clearState);   // 菜单「退出HUD」用

static UIColor *uuCyan(void) {
    return [UIColor colorWithRed:0x12/255.0 green:0xa9/255.0 blue:0xb8/255.0 alpha:1.0];
}

#pragma mark - 进程终止（SpringBoard 内自治）

// p_comm 只有 MAXCOMLEN(16) 字节，超长名字（如 ShadowTrackerExtra）会被内核
// 截成 15 字符。这里按 p_comm 的实际长度做前缀比较，避免 strncmp(name, ..., 16)
// 在第 15 字节拿 '\0' 与真实字符比较而永远不命中。
static BOOL uu_comm_matches(const char *comm, const char *name) {
    if (!comm || !name) return NO;
    size_t cl = strnlen(comm, MAXCOMLEN);
    size_t nl = strlen(name);
    if (cl == 0 || nl < cl) return NO;
    return strncmp(comm, name, cl) == 0;
}

// sysctl(KERN_PROC_ALL) 枚举 + p_comm 前缀比较 + kill(SIGKILL)。
// 返回 >0 为被杀 pid，<=0 为错误码；绝不杀自身（SpringBoard）。
static int uu_kill_process_named(const char *name) {
    if (!name || name[0] == '\0') return -1;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return -2;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return -3;
    if (sysctl(mib, 4, procs, &size, NULL, 0) != 0) { free(procs); return -4; }
    size_t count = size / sizeof(struct kinfo_proc);
    int result = -5;
    for (size_t i = 0; i < count; i++) {
        if (uu_comm_matches(procs[i].kp_proc.p_comm, name)) {
            pid_t pid = procs[i].kp_proc.p_pid;
            if (pid == getpid()) { result = -7; break; }  // 禁止自杀 SpringBoard
            result = (kill(pid, SIGKILL) == 0) ? (int)pid : -6;
            break;
        }
    }
    free(procs);
    return result;
}

// 同步 App 写入的进程名（每次杀进程前刷新，避免 mach 命名空间隔离导致消息收不到）。
static void uu_refresh_proc_names(void) {
    NSDictionary<NSString *, NSString *> *state = uu_read_state();
    NSString *t = state[@"target"];
    if (t.length > 0) gTargetProcName = [t copy];
    NSString *s = state[@"self"];
    if (s.length > 0) gSelfProcName = [s copy];
}

// 找 UU App 的 pid：UU App 的 p_comm 与实际可执行文件相关，优先用注入时记录的
// 目标进程名；找不到时返回 -5，由菜单日志体现，不影响球存活。
static int uu_kill_uu_app(void) {
    uu_refresh_proc_names();
    if (gSelfProcName.length > 0) {
        return uu_kill_process_named(gSelfProcName.UTF8String);
    }
    return -5;
}

#pragma mark - AX L7 绘制层

// 功能位定义与 App 侧 OverlayController.drawBits() 必须逐位一致。
enum {
    UUDrawBitMinimap          = 1u << 0,   // 小地图绘制
    UUDrawBitMinimapHP        = 1u << 1,   // 小地图血量
    UUDrawBitMinimapRecall    = 1u << 2,   // 小地图回城
    UUDrawBitMinimapMonster   = 1u << 3,   // 小地图野怪
    UUDrawBitMinimapLane      = 1u << 4,   // 小地图兵线
    UUDrawBitSummoner         = 1u << 5,   // 召唤师技能
    UUDrawBitWorldRay         = 1u << 6,   // 大地图射线
    UUDrawBitWorldBox         = 1u << 7,   // 大地图方框
    UUDrawBitWorldAvatar      = 1u << 8,   // 大地图头像
    UUDrawBitExecute          = 1u << 9,   // 斩杀敌人
    UUDrawBitSelfVisionLane   = 1u << 10,  // 自身视野暴露点(兵线)
    UUDrawBitSelfVisionEnemy  = 1u << 11,  // 自身视野暴露点(敌人)
    UUDrawBitMinimapEnemyVis  = 1u << 12,  // 小地图敌人视野
    UUDrawBitEnabled          = 1u << 31,  // 总开关（等价 msgh_id=4 的 on）
};

#define UU_DRAW_MAGIC 0x55445243u  /* 'UDRC' */
// 面板设计坐标系（与 OverlayController 的 W/H 一致），到屏幕按比例缩放。
#define UU_DESIGN_W 557.0
#define UU_DESIGN_H 360.0

typedef struct {
    uint32_t magic;
    uint32_t bits;
    uint32_t theme;
    uint32_t reserved;
    float r, g, b;
    float mapSize, mapX, mapY;      // 设计坐标：地图边长 / 左上角
    float skillSize, skillX, skillY;
    float killX, killY;             // 设计坐标：斩杀点
} uu_draw_cfg;

static uu_draw_cfg gDrawCfg = {
    UU_DRAW_MAGIC,
    UUDrawBitMinimap | UUDrawBitMinimapHP | UUDrawBitMinimapRecall |
    UUDrawBitMinimapMonster | UUDrawBitMinimapLane | UUDrawBitSummoner |
    UUDrawBitWorldRay | UUDrawBitWorldAvatar,
    0, 0,
    0.07f, 0.85f, 1.0f,
    124.0f, 42.0f, 42.0f,
    22.0f, 246.0f, 36.0f,
    0.0f, 0.0f
};

static UIColor *uu_draw_color(CGFloat alpha) {
    return [UIColor colorWithRed:gDrawCfg.r green:gDrawCfg.g blue:gDrawCfg.b alpha:alpha];
}

// 设计坐标 → 屏幕坐标
static CGPoint uu_ds(CGFloat x, CGFloat y, CGSize s) {
    return CGPointMake(x / UU_DESIGN_W * s.width, y / UU_DESIGN_H * s.height);
}
static CGFloat uu_dw(CGFloat v, CGSize s) { return v / UU_DESIGN_W * s.width; }

// 演示用实体采样点（归一化屏幕坐标）。
// 真实坐标由内存读取层填入：AX 1.6.0 走 Mach 异常端口线程劫持远程调用取实体
// （Qv8Kp2ZmR5: trojanMem / callThreadAddr / exceptionPort），拿到后替换本数组即可。
static const CGPoint kEnemyUV[3]   = {{0.28, 0.42}, {0.62, 0.55}, {0.75, 0.30}};
static const CGPoint kMonsterUV[2] = {{0.20, 0.70}, {0.80, 0.72}};

static void uu_render_draw_frame(void)
{
    if (!gDrawEnabled || !gRenderer || !gDrawHost) return;
    CGSize s = gDrawHost.bounds.size;
    if (s.width < 1 || s.height < 1) return;   // 尚未布局完成，等下一次推送
    [gRenderer beginFrame];

    CGFloat w = s.width, h = s.height;
    uint32_t bits = gDrawCfg.bits;
    UIColor *c  = uu_draw_color(0.95);
    UIColor *cd = uu_draw_color(0.45);
    UIColor *warn = [UIColor colorWithRed:1.0 green:0.36 blue:0.30 alpha:0.95];

    // ---------- 小地图 ----------
    CGFloat ms = uu_dw(gDrawCfg.mapSize > 0 ? gDrawCfg.mapSize : 124, s);
    CGPoint mo = uu_ds(gDrawCfg.mapX, gDrawCfg.mapY, s);
    CGRect mr = CGRectMake(mo.x, mo.y, ms, ms);

    if (bits & UUDrawBitMinimap) {
        [gRenderer addRect:mr color:c rounding:4 flags:0 thickness:1.5];
        for (int i = 1; i < 3; i++) {
            CGFloat t = mr.origin.x + ms * i / 3.0;
            CGFloat u = mr.origin.y + ms * i / 3.0;
            [gRenderer addLineFrom:CGPointMake(t, mr.origin.y)
                                to:CGPointMake(t, CGRectGetMaxY(mr))
                             color:cd thickness:0.8];
            [gRenderer addLineFrom:CGPointMake(mr.origin.x, u)
                                to:CGPointMake(CGRectGetMaxX(mr), u)
                             color:cd thickness:0.8];
        }
        // 对角线（地图主干道示意）
        [gRenderer addLineFrom:CGPointMake(mr.origin.x, CGRectGetMaxY(mr))
                            to:CGPointMake(CGRectGetMaxX(mr), mr.origin.y)
                         color:cd thickness:1.0];
    }

    if (bits & UUDrawBitMinimapLane) {
        [gRenderer addLineFrom:CGPointMake(mr.origin.x, CGRectGetMaxY(mr) - ms * 0.1)
                            to:CGPointMake(CGRectGetMaxX(mr) - ms * 0.15, mr.origin.y)
                         color:[UIColor colorWithRed:0.95 green:0.78 blue:0.30 alpha:0.85]
                       thickness:2.0];
    }

    if (bits & UUDrawBitMinimapMonster) {
        for (int i = 0; i < 2; i++) {
            CGPoint p = CGPointMake(mr.origin.x + ms * kMonsterUV[i].x,
                                    mr.origin.y + ms * kMonsterUV[i].y);
            [gRenderer addCircleAt:p radius:ms * 0.035
                             color:[UIColor colorWithRed:0.65 green:0.90 blue:0.45 alpha:0.9]
                            filled:NO thickness:1.2];
        }
    }

    if (bits & UUDrawBitMinimapEnemyVis) {
        for (int i = 0; i < 3; i++) {
            CGPoint p = CGPointMake(mr.origin.x + ms * kEnemyUV[i].x,
                                    mr.origin.y + ms * kEnemyUV[i].y);
            [gRenderer addArcAt:p radius:ms * 0.10 startAngle:0 endAngle:3.14159
                          color:warn thickness:1.2];
        }
    }

    if (bits & UUDrawBitMinimapRecall) {
        CGPoint p = CGPointMake(mr.origin.x + ms * 0.5, mr.origin.y + ms * 0.5);
        [gRenderer addArcAt:p radius:ms * 0.12 startAngle:-1.5708 endAngle:1.5708
                      color:[UIColor colorWithRed:0.45 green:0.75 blue:1.0 alpha:0.95]
                  thickness:2.0];
    }

    // 小地图上的敌人点 + 血条
    for (int i = 0; i < 3; i++) {
        CGPoint p = CGPointMake(mr.origin.x + ms * kEnemyUV[i].x,
                                mr.origin.y + ms * kEnemyUV[i].y);
        if (bits & UUDrawBitMinimap) {
            [gRenderer addCircleAt:p radius:ms * 0.030 color:warn filled:YES thickness:0];
        }
        if (bits & UUDrawBitMinimapHP) {
            CGFloat bw = ms * 0.16, bh = 2.5;
            CGRect bg = CGRectMake(p.x - bw / 2, p.y - ms * 0.075, bw, bh);
            [gRenderer addRect:bg color:[UIColor colorWithWhite:0.15 alpha:0.85]
                      rounding:1 flags:1 thickness:0];
            CGRect fg = CGRectMake(bg.origin.x, bg.origin.y, bw * (0.35 + 0.2 * i), bh);
            [gRenderer addRect:fg color:[UIColor colorWithRed:0.35 green:0.95 blue:0.45 alpha:0.95]
                      rounding:1 flags:1 thickness:0];
        }
    }

    // ---------- 召唤师技能 ----------
    if (bits & UUDrawBitSummoner) {
        CGFloat r = uu_dw(gDrawCfg.skillSize, s) / 2.0;
        CGPoint base = uu_ds(gDrawCfg.skillX, gDrawCfg.skillY, s);
        for (int i = 0; i < 2; i++) {
            CGPoint p = CGPointMake(base.x + i * (r * 2.4 + 8), base.y);
            [gRenderer addCircleAt:p radius:r color:c filled:NO thickness:1.5];
            [gRenderer addText:(i == 0 ? @"F" : @"S") position:p fontSize:r * 0.9 color:c];
        }
    }

    // ---------- 大地图（屏幕空间） ----------
    CGPoint center = CGPointMake(w / 2, h * 0.62);
    for (int i = 0; i < 3; i++) {
        CGPoint p = CGPointMake(w * kEnemyUV[i].x, h * kEnemyUV[i].y);
        if (bits & UUDrawBitWorldRay) {
            [gRenderer addLineFrom:center to:p color:cd thickness:1.0];
        }
        if (bits & UUDrawBitWorldBox) {
            CGFloat bw = 46, bh = 92;
            [gRenderer addRect:CGRectMake(p.x - bw / 2, p.y - bh / 2, bw, bh)
                         color:warn rounding:3 flags:0 thickness:1.6];
        }
        if (bits & UUDrawBitWorldAvatar) {
            [gRenderer addCircleAt:CGPointMake(p.x, p.y - 58) radius:14
                             color:c filled:NO thickness:1.2];
            [gRenderer addText:[NSString stringWithFormat:@"%d", i + 1]
                      position:CGPointMake(p.x, p.y - 58) fontSize:11 color:c];
        }
    }

    // ---------- 自身视野暴露点 ----------
    CGPoint self = CGPointMake(w * 0.5, h * 0.80);
    if (bits & UUDrawBitSelfVisionLane) {
        [gRenderer addCircleAt:CGPointMake(self.x - 70, self.y + 26) radius:5
                         color:[UIColor colorWithRed:0.95 green:0.78 blue:0.30 alpha:0.95]
                        filled:YES thickness:0];
    }
    if (bits & UUDrawBitSelfVisionEnemy) {
        [gRenderer addCircleAt:CGPointMake(self.x + 74, self.y + 26) radius:5
                         color:warn filled:YES thickness:0];
    }

    // ---------- 斩杀敌人 ----------
    if (bits & UUDrawBitExecute) {
        CGPoint kp = uu_ds(gDrawCfg.killX, gDrawCfg.killY, s);
        if (gDrawCfg.killX <= 0 && gDrawCfg.killY <= 0) kp = CGPointMake(w * 0.62, h * 0.55);
        [gRenderer addRect:CGRectMake(kp.x - 26, kp.y - 52, 52, 104)
                     color:warn rounding:2 flags:0 thickness:2.0];
        [gRenderer addText:@"斩杀" position:CGPointMake(kp.x, kp.y - 62)
                   fontSize:12 color:warn];
    }

    [gRenderer endFrame];
}

static void uu_set_draw_enabled(BOOL enabled)
{
    gDrawEnabled = enabled;
    if (enabled && !gRenderer && gDrawHost) {
        gRenderer = [[AXHUDCanvasRenderer alloc] initWithHostLayer:gDrawHost.layer];
    }
    gDrawHost.hidden = !enabled;
    if (enabled) uu_render_draw_frame();
    NSLog(@"[UU-DRAW] enabled=%d renderer=%p bits=0x%08x",
          enabled ? 1 : 0, gRenderer, gDrawCfg.bits);
}

// AX L8：过直播 —— secureTextEntry 让 UIScreen.isCaptured 在录屏/直播时翻转，
// 这里维持一个隐藏 UITextField，避免系统回收导致开关失效。
static void uu_set_capture_bypass(BOOL enabled)
{
    gCaptureBypass = enabled;
    if (enabled && !gCaptureField) {
        gCaptureField = [[UITextField alloc] initWithFrame:CGRectZero];
        gCaptureField.secureTextEntry = YES;
        gCaptureField.hidden = YES;
        [gWindow.rootViewController.view addSubview:gCaptureField];
    }
    gCaptureField.secureTextEntry = enabled;
    NSLog(@"[UU-CAPTURE] bypass=%d captured=%d", enabled?1:0,
          [UIScreen mainScreen].isCaptured ? 1 : 0);
}

#pragma mark - 菜单（SpringBoard 内自治，不依赖 App reply）

@interface UUMenuButton : UIButton
@property (nonatomic, assign) UUMenuAction action;
@end
@implementation UUMenuButton
@end

@interface KXPPanelView : UIView
@end

@implementation KXPPanelView

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.94];
        self.layer.cornerRadius = 18;
        self.layer.masksToBounds = YES;

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, frame.size.width-28, 26)];
        title.text = @"UU加速器";
        title.textColor = [UIColor whiteColor];
        title.font = [UIFont boldSystemFontOfSize:15];
        [self addSubview:title];

        NSArray *titles = @[@"1 绘制功能", @"2 过直播开关", @"3 退出自身App",
                            @"4 退出游戏", @"5 退出HUD"];
        for (NSUInteger i = 0; i < titles.count; i++) {
            UUMenuButton *b = [UUMenuButton buttonWithType:UIButtonTypeCustom];
            b.action = (UUMenuAction)(i + 1);
            b.frame = CGRectMake(14, 40 + i*(UU_MENU_BUTTON_H+4),
                                 frame.size.width-28, UU_MENU_BUTTON_H);
            [b setTitle:titles[i] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:13];
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
            b.layer.cornerRadius = 6;
            [b addTarget:self action:@selector(onAction:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:b];
        }

        UIView *accent = [[UIView alloc] initWithFrame:CGRectMake(10, 12, 4, 20)];
        accent.backgroundColor = uuCyan();
        accent.layer.cornerRadius = 2;
        [self addSubview:accent];
    }
    return self;
}

- (void)onAction:(UUMenuButton *)sender
{
    NSLog(@"[UU-MENU] panel action=%lu", (unsigned long)sender.action);
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (sender.action) {
            case UUMenuActionDraw:
                uu_set_draw_enabled(!gDrawEnabled);
                break;
            case UUMenuActionCapture:
                uu_set_capture_bypass(!gCaptureBypass);
                break;
            case UUMenuActionQuitSelf: {
                // 只 kill UU App，绝不调用 destroyRemoteCall / teardown 窗口。
                int pid = uu_kill_uu_app();
                NSLog(@"[UU-KILL] self pid=%d", pid);
                break;
            }
            case UUMenuActionQuitGame: {
                uu_refresh_proc_names();
                int pid = uu_kill_process_named(gTargetProcName.UTF8String);
                NSLog(@"[UU-KILL] game name=%@ pid=%d", gTargetProcName, pid);
                break;
            }
            case UUMenuActionQuitHUD:
                gFullGeometry = NO;
                gPanel.hidden = YES;
                gDim.hidden = YES;
                // 「退出HUD」= 拆窗口，不是收面板；否则菜单项名不副实，
                // 用户点完球还在，只能重启 SpringBoard 才能清掉。
                uu_remove_overlay(YES);
                break;
        }
    });
}

@end

#pragma mark - 球

@interface KXPBallView : UIView
@end

@implementation KXPBallView
{
    UIImageView *_iconView;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor clearColor];
        self.layer.cornerRadius = frame.size.width / 2.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0; // AX 文档：border 曾触发锁屏，禁用

        NSData *png = [NSData dataWithBytes:uu_ball_icon_png length:uu_ball_icon_png_len];
        UIImage *icon = [UIImage imageWithData:png];
        if (icon) {
            _iconView = [[UIImageView alloc] initWithImage:icon];
            _iconView.frame = self.bounds;
            _iconView.contentMode = UIViewContentModeScaleAspectFill;
            _iconView.clipsToBounds = YES;
            _iconView.layer.cornerRadius = frame.size.width / 2.0;
            _iconView.layer.masksToBounds = YES;
            _iconView.userInteractionEnabled = NO;
            [self addSubview:_iconView];
        } else {
            self.backgroundColor = uuCyan();
        }

        [self addGestureRecognizer:[[UIPanGestureRecognizer alloc]
                                    initWithTarget:self action:@selector(onPan:)]];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc]
                                    initWithTarget:self action:@selector(onTap:)]];
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? self : (CGRectContainsPoint(self.bounds, point) ? self : nil);
}

- (void)onPan:(UIPanGestureRecognizer *)g
{
    UIView *host = self.superview;
    if (!host) return;
    CGPoint t = [g translationInView:host];
    CGPoint c = self.center;
    c.x += t.x; c.y += t.y;
    [g setTranslation:CGPointZero inView:host];
    CGFloat r = self.bounds.size.width / 2.0;
    CGFloat inset = r + 6.0;
    c.x = MAX(inset, MIN(host.bounds.size.width - inset, c.x));
    c.y = MAX(inset + 40.0, MIN(host.bounds.size.height - inset - 30.0, c.y));
    self.center = c;
    gBallCenter = c;
    if (g.state == UIGestureRecognizerStateBegan) uu_send_touch(0, c);
    uu_send_touch(1, c);
    if (g.state == UIGestureRecognizerStateEnded) uu_send_touch(2, c);
}

- (void)onTap:(UITapGestureRecognizer *)g
{
    if (g.state != UIGestureRecognizerStateEnded) return;
    CGPoint c = self.center;
    uu_send_touch(0, c);
    uu_send_touch(2, c);
    gFullGeometry = !gFullGeometry;
    [self applyGeometry];
    NSLog(@"[UU-WIN] HUDGEOM %@", gFullGeometry ? @"full" : @"compact");
}

- (void)applyGeometry
{
    UIView *host = self.superview;
    if (!host) return;
    if (gFullGeometry) {
        gDim.hidden = NO;
        gDim.frame = host.bounds;
        gPanel.hidden = NO;
        // 面板避开球：球在左上时面板居中；球被拖到中间时面板下移。
        CGRect base = CGRectMake((host.bounds.size.width - 320)/2.0,
                                 (host.bounds.size.height - 268)/2.0, 320, 230);
        if (CGRectContainsPoint(base, gBallCenter)) {
            base.origin.y = MIN(host.bounds.size.height - base.size.height - 8,
                                gBallCenter.y + UU_BALL_SIZE/2.0 + 12);
        }
        gPanel.frame = base;
    } else {
        gDim.hidden = YES;
        gPanel.hidden = YES;
    }
}

@end

#pragma mark - 租约（App 死后 SB 自治）

static void uu_remove_overlay(BOOL clearState)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [gBall removeFromSuperview];
            [gPanel removeFromSuperview];
            [gDim removeFromSuperview];
            [gDrawHost removeFromSuperview];
            gWindow.rootViewController = nil;
            gWindow.hidden = YES;
            gWindow = nil;
            gBall = nil; gPanel = nil; gDim = nil; gDrawHost = nil; gRenderer = nil;
            gInstalled = NO;
            gDrawEnabled = NO;
            gFullGeometry = NO;
            if (clearState) { gTargetProcName = @""; gSelfProcName = @""; }
        } @catch (NSException *e) {
            NSLog(@"[UU-LIFE] teardown threw: %@", e);
        }
    });
}

static void uu_lease_install(void)
{
    if (gLeasePort != MACH_PORT_NULL) return;
    kern_return_t kr = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &gLeasePort);
    if (kr != KERN_SUCCESS) { NSLog(@"[UU-LIFE] lease allocate failed kr=%d", kr); return; }
    mach_port_insert_right(mach_task_self_, gLeasePort, gLeasePort, MACH_MSG_TYPE_MAKE_SEND);
    kr = bootstrap_register(bootstrap_port, UU_LEASE_NAME, gLeasePort);
    if (kr != KERN_SUCCESS) NSLog(@"[UU-LIFE] bootstrap_register failed kr=%d", kr);

    kr = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &gTouchPort);
    if (kr == KERN_SUCCESS) {
        mach_port_insert_right(mach_task_self_, gTouchPort, gTouchPort, MACH_MSG_TYPE_MAKE_SEND);
        kr = bootstrap_register(bootstrap_port, UU_TOUCH_NAME, gTouchPort);
        if (kr != KERN_SUCCESS) NSLog(@"[UU-HID] touch port register failed kr=%d", kr);
    }

    gLeaseQueue = dispatch_queue_create("com.yourteam.uuapp.hud.lease", DISPATCH_QUEUE_SERIAL);
    gLeaseRecvSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV,
                                              (uintptr_t)gLeasePort, 0, gLeaseQueue);
    dispatch_source_set_event_handler(gLeaseRecvSource, ^{
        uu_lease_msg msg = {0};
        kern_return_t r = mach_msg(&msg.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                                   0, sizeof(msg), gLeasePort, 100, MACH_PORT_NULL);
        if (r != KERN_SUCCESS) return;
        uint32_t id = msg.header.msgh_id;
        if (id == 2) {
            NSLog(@"[UU-LIFE] teardown msg received");
            uu_remove_overlay(YES);
            return;
        }
        if (id == 3) { // 设置目标进程名
            msg.body[sizeof(msg.body)-1] = '\0';
            NSString *name = [NSString stringWithUTF8String:msg.body];
            if (name.length > 0) {
                gTargetProcName = [name copy];
                NSLog(@"[UU-LIFE] target proc=%@", gTargetProcName);
            }
        }
        if (id == 5) { // 设置 UU 自身进程名
            msg.body[sizeof(msg.body)-1] = '\0';
            NSString *name = [NSString stringWithUTF8String:msg.body];
            if (name.length > 0) {
                gSelfProcName = [name copy];
                NSLog(@"[UU-LIFE] self proc=%@", gSelfProcName);
            }
        }
        if (id == 4) { // 绘制开关（body 首 4 字节 uint32）
            uint32_t on = 0;
            memcpy(&on, msg.body, sizeof(on));
            dispatch_async(dispatch_get_main_queue(), ^{ uu_set_draw_enabled(on != 0); });
        }
        if (id == 6) { // 绘制配置：13 个功能位 + 主题色 + 尺寸坐标
            uu_draw_cfg cfg = {0};
            memcpy(&cfg, msg.body, sizeof(cfg));
            if (cfg.magic == UU_DRAW_MAGIC) {
                BOOL on = (cfg.bits & UUDrawBitEnabled) != 0;
                cfg.bits &= ~UUDrawBitEnabled;
                dispatch_async(dispatch_get_main_queue(), ^{
                    gDrawCfg = cfg;
                    uu_set_draw_enabled(on);
                });
                NSLog(@"[UU-DRAW] cfg bits=0x%08x theme=%u map=%.0f@(%.0f,%.0f) on=%d",
                      cfg.bits, cfg.theme, cfg.mapSize, cfg.mapX, cfg.mapY, on ? 1 : 0);
            }
        }
        if (id == 0 || id == 1 || id == 3 || id == 4 || id == 5 || id == 6) {
            gLeaseDeadline = uu_now_ns() + 3ULL * NSEC_PER_SEC;
        }
    });
    dispatch_resume(gLeaseRecvSource);
    gTouchSinkPort = MACH_PORT_NULL;

    gLeaseTimerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gLeaseQueue);
    dispatch_source_set_timer(gLeaseTimerSource, DISPATCH_TIME_NOW, 1*NSEC_PER_SEC, 0);
    dispatch_source_set_event_handler(gLeaseTimerSource, ^{
        if (gLeaseDeadline == 0) { gLeaseDeadline = uu_now_ns() + 3ULL*NSEC_PER_SEC; }
        // 注意：App 死后不摘球（自治）；仅在从未收到心跳且未安装时清理空状态。
        if (uu_now_ns() > gLeaseDeadline && gInstalled) {
            NSLog(@"[UU-LIFE] lease timeout -> keep autonomous HUD (no App dependency)");
            gLeaseDeadline = uu_now_ns() + 3ULL*NSEC_PER_SEC;
        }
    });
    dispatch_resume(gLeaseTimerSource);
    NSLog(@"[UU-LIFE] lease established name=%s", UU_LEASE_NAME);
}

#pragma mark - install

static void kxp_install(void);   // 供 scene 通知回调重入

// iOS 13+ 的 UIWindow 必须绑定 UIWindowScene 才会进渲染树：
// 只 alloc/initWithFrame 得到的 window，windowScene 为 nil，hidden=NO 也不显示。
// SpringBoard 里用 connectedScenes 取前台 active 的那个 scene。
static UIWindowScene *uu_active_window_scene(void)
{
    UIApplication *app = UIApplication.sharedApplication;
    if (![app respondsToSelector:@selector(connectedScenes)]) return nil;
    UIWindowScene *fallback = nil;
    for (UIScene *s in app.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        if (!fallback) fallback = ws;
    }
    return fallback;
}

static void uu_wait_for_scene(void)
{
    static BOOL observing = NO;
    if (observing) return;
    observing = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    void (^retry)(NSNotification *) = ^(NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{ kxp_install(); });
    };
    // 注意：UIKit 没有 UIWindowSceneDidConnectNotification；
    // scene 连上/激活分别对应 UISceneWillConnectNotification / UISceneDidActivateNotification。
    [nc addObserverForName:UISceneWillConnectNotification
                    object:nil queue:[NSOperationQueue mainQueue] usingBlock:retry];
    [nc addObserverForName:UISceneDidActivateNotification
                    object:nil queue:[NSOperationQueue mainQueue] usingBlock:retry];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil queue:[NSOperationQueue mainQueue] usingBlock:retry];
    NSLog(@"[UU-WIN] no window scene yet, waiting for connect/activate");
}

static void kxp_install(void)
{
    if (gInstalled || gWindow) return;
    UIWindowScene *scene = uu_active_window_scene();
    if (!scene) { uu_wait_for_scene(); return; }
    CGRect bounds = scene.coordinateSpace.bounds;
    if (CGRectIsEmpty(bounds)) bounds = UIScreen.mainScreen.bounds;
    gWindow = [[UIWindow alloc] initWithWindowScene:scene];
    gWindow.frame = bounds;
    if (!gWindow) return;
    gWindow.windowLevel = UU_WINDOW_LEVEL;
    gWindow.backgroundColor = [UIColor clearColor];
    gWindow.rootViewController = [[UIViewController alloc] init];
    gWindow.rootViewController.view.backgroundColor = [UIColor clearColor];
    gWindow.rootViewController.view.frame = bounds;
    gWindow.tag = KXP_HUD_TAG;
    gWindow.hidden = NO; // 不用 makeKeyAndVisible
    gWindow.userInteractionEnabled = YES;

    gDim = [[UIView alloc] initWithFrame:bounds];
    gDim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    gDim.hidden = YES;
    [gWindow.rootViewController.view addSubview:gDim];

    // AX L7 绘制宿主：覆盖全屏但默认 hidden，不吃触摸。
    gDrawHost = [[UIView alloc] initWithFrame:bounds];
    gDrawHost.backgroundColor = [UIColor clearColor];
    gDrawHost.userInteractionEnabled = NO;
    gDrawHost.hidden = YES;
    [gWindow.rootViewController.view addSubview:gDrawHost];

    gBallCenter = CGPointMake(20 + UU_BALL_SIZE/2.0, 100 + UU_BALL_SIZE/2.0);
    gBall = [[KXPBallView alloc] initWithFrame:
             CGRectMake(20, 100, UU_BALL_SIZE, UU_BALL_SIZE)];
    [gWindow.rootViewController.view addSubview:gBall];

    gPanel = [[KXPPanelView alloc] initWithFrame:CGRectMake(0, 0, 320, 230)];
    gPanel.hidden = YES;
    [gWindow.rootViewController.view addSubview:gPanel];

    gFullGeometry = NO;
    gInstalled = YES;
    uu_lease_install();
    NSLog(@"[UU-WIN] installed win=%p level=%.0f wild=yes autonomous=yes", gWindow, UU_WINDOW_LEVEL);
}

__attribute__((constructor))
static void kxp_hud_load(void)
{
    @autoreleasepool {
        NSString *mark = [NSString stringWithFormat:@"pid=%d uid=%d ts=%.0f\n",
                          getpid(), getuid(), [NSDate date].timeIntervalSince1970];
        [mark writeToFile:@"/tmp/hud_sb_loaded" atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                kxp_install();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5*NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try { kxp_install(); } @catch (NSException *e) {
                        NSLog(@"[UU-WIN] retry threw: %@", e);
                    }
                });
            } @catch (NSException *e) {
                NSLog(@"[UU-WIN] install threw: %@", e);
            }
        });
    }
}
