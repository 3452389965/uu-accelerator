# AX 技术栈迁移实施方案（UU加速器 Swift 工程）

> 文档状态：**已实施（2026-12-06）**。AX Pro Max 1.5.3 技术栈已落地到本工程，
> 实施清单与回滚方式见文末「13. 2026-12-06 已实施」。
> 本文保留原始方案作为对照；与实施不一致的地方以第 13 节为准。
> 依据：`E:\04_WorkBuddy\WorkBuddy_PoJie\ipa-破解\AX Pro Max_1.5.3.ipa\AX Pro Max_1.5.3逆向分析\`（权威逆向结论）
> 与本机完整同源源码：`E:\04_WorkBuddy\WorkBuddy_PoJie\ipa-破解\AX Pro Max_1.5.3.ipa\_re\darksword_source\lara\lara\`。

---

## 0. 一句话结论

当前 KXP「伪造 ipc_port + 自签 dylib 注入」路线在 arm64e 上已被 4 份日志证伪，必须整体切换为 AX 同源的 **DarkSword/XPF 内核底座 + TaskRop RemoteCall 远程调用 + SpringBoard 内野生 UIWindow** 路线。切换后，App 必须从 `arm64` 改为 `arm64e` 构建；这与此前 KXP 路线的架构结论相反，原因是 RemoteCall 依赖 arm64e/PAC 运行环境，而 KXP 的手工 `xpaci` 不依赖。

---

## 1. 为什么必须废弃 KXP 路线（实证，不再修）

| 时间 | 日志 | 现象 | 根因 |
|---|---|---|---|
| 2026-12-04 22:36 | `panic-full-...-223632.0002.ips` | 点加速 8% 设备重启 | `PAC failure from kernel with DA key while authing x16`，`x16=0xffffffe1b40ff580` 裸内核地址。`ipc_port.ip_kobject` 在 arm64e 上是 DA-key 签名指针，KXP 写入未签名裸值 |
| 2026-12-04 23:22/23:24 | `UU加速器-2026-12-04-232245.ips` | App 闪退 | `EXC_GUARD / GUARD_TYPE_MACH_PORT / INVALID_OPTIONS on mach port 0`，栈 `mach_vm_allocate → kxp_sb_inject_pid`。只写 `ip_kobject` 单个 0x20 块导致 `ip_bits` 未复制，port 类型不对 |
| 2026-12-04 23:56 | `panic-full-...-235621.0002.ips` | 设备重启 | `x16=0xffffffeb8649f580`，等于日志中的 `task=` 地址，仍是裸指针。`pac_mask` 只是符号扩展，对 `0xffffffeb...` 是 no-op，从未生成 PAC tag |
| 2026-12-05 01:12 | `panic-full-...-011215.0002.ips` | 设备重启 | `x16=0xffffffde37cfc320`，从 `proc_ro->pr_task` 用 `kread64` 读出的仍是裸地址。内核已签名指针这条路在 KXP 的 `kread64` 下拿不到 |

结论：**KXP 不具备真正生成 DA-key 签名的能力**（`pac_mask` 拼接、高位切片、XOR 借用 tag 全部无效——PAC tag 依赖地址值，不可跨地址复用）。继续在 `kxp_task_port_for_pid()` 上打补丁没有出口。

AX 的做法不是「伪造一个能用的 task port」，而是**绕开对本地 task port send right 的依赖**：

- `RemoteCall` 通过内核 kread 遍历 `proc_task → task_itk_space → ipc_entry → ipc_port` 定位内核对象，用 `mach_port_construct` 建立 first/second exception port，挂起 trojan 线程，改写线程上下文，用 `brk` 陷阱 + 双返回陷阱在目标进程里执行任意 C/ObjC 函数（`RemoteCall.m:1147-1536`）。
- 需要真 port 的地方，AX 用 `sandbox_extension_issue_mach` 给从内核读出的**真实** port 签权限（`底层能力链与HUD生命周期裁定.md:62, 96-100`），而不是 splice 一个假的。
- 宿主代码不走 dlopen 自签 dylib（Library Validation 拒绝），直接写机器码 + RemoteCall 调 ObjC API。

---

## 2. AX 技术栈精确拆解

按 `AX_PROMAX_1.5.3_完整逆向分析报告.md:100-170` 与 `底层能力链与HUD生命周期裁定.md`：

```
[第1层 内核]   DarkSword LPE + XPF 偏移解析 + libgrabkernel2 取内核
              ds_run() → 内核 R/W，104 条 darksword.* 偏移，t1sz_boot=17
                    ↓
[第2层 进程]   kread 遍历 proc/task/ipc_port 拿真实 port
              sandbox_extension_issue_mach 签发 Mach 权限 → mach_vm_allocate
                    ↓
[第3层 IPC]    mach_port_construct ×2 → first/second exception port
              pthread_create_suspended_np → 挂起 dummy thread
              thread_set_state 改写 x0-x7/pc/lr → brk #0xc471 / brk #1 陷阱
              useMigFilterBypass → waitexc → 取回 retval（RemoteCall）
              bootstrap_register → mach_make_memory_entry_64 + IOSurface 共享缓冲
                    ↓
[第4层 UI]     SpringBoard 内野生 UIWindow
              initWithFrame → windowLevel=10000000.0/10000010.0 → setHidden:NO（不使用 makeKeyAndVisible）
              对象地址属于 SpringBoard 堆，SBWindowManager 报 "Ignoring ... isn't an SBWindow"
                    ↓
[控制面]       bootstrap lease port + App 1s 心跳 + SpringBoard 3s 超时移除
              finger-child 坐标 → mach_msg → App HIDTouchManager 状态机
```

与当前 UU 文档的对应关系（`UU加速器开发.md`）：

| UU 文档章节 | 目标实现 |
|---|---|
| §3 / §4 | `ds_run` 幂等状态机（替换 `KernelManager` 的 `kxp_bootstrap`） |
| §5 / §6 / §27A.3 | `SBHost` 改为 lara 的 `proc_find_by_name` / `proc_task` / `task_get_ipc_port_object` |
| §7 / §9 | `RemoteCallWrapper` 封装 `RemoteCall` |
| §10–§13 | SpringBoard 内建窗 + 租约心跳 + teardown |
| §14 / §15 | 触摸坐标回传（AX 式 finger-child，mach_msg 到 App sink） |
| §18.2 | vendor 获取与工程配置 |

---

## 3. 能力差距矩阵（当前 → 目标）

| 能力 | 当前实现 | 目标实现 | 处置 |
|---|---|---|---|
| 内核利用 | `libKXP.dylib` / `kxp_bootstrap` | `ds_run`（DarkSword + XPF + grabkernel2） | **替换** |
| 进程定位 | KXP `kxp_proc_find_name` + 用户态 pid 扫描 | `proc_find_by_name` / `proc_task`（lara utils） | **替换** |
| task port | 伪造 `ipc_port`（panic 源） | RemoteCall 内部 kread 定位；需要真 port 时用 `sandbox_extension_issue_mach` | **删除伪造逻辑** |
| 跨进程调用 | `mach_vm_allocate` + `thread_create_running` + dlopen stub | `RemoteCall initWithProcess:useMigFilterBypass:NO` + `remote_msg` | **替换** |
| 宿主代码 | `HUDSpringBoard.dylib`（自签，被 Library Validation 拒绝） | SpringBoard 内直接构造野生 UIWindow | **废弃 dylib** |
| 窗口 | 宿主 dylib 内 UIKit | `remote_getClass/remote_sel/remote_msg` 调 UIKit | **重写** |
| 心跳/teardown | App 侧 `OverlayController` 已有完整逻辑 | 保留语义，控制消息改走 Mach/IOSurface | **保留并适配** |
| 触摸 | 宿主 dylib 手势回传 | SpringBoard 内手势/hitTest → mach_msg → App | **重写采集端** |
| 架构 | 主程序 arm64 + libKXP arm64 | **全 arm64e** | **必须改** |

---

## 4. 文件迁移清单（确认后执行）

### 4.1 新增：lara vendor 源码

来源（只读复制）：
`E:\04_WorkBuddy\WorkBuddy_PoJie\ipa-破解\AX Pro Max_1.5.3.ipa\_re\darksword_source\lara\lara\`

目标（新建）：
`E:\04_WorkBuddy\UU加速器\Swift\UU加速器\Vendor\lara\`

```
cp -R <lara>/kexploit        Vendor/lara/kexploit
cp -R <lara>/headers         Vendor/lara/headers
cp -R <lara>/lib             Vendor/lara/lib
rm -f Vendor/lara/kexploit/TaskRop/findcachedataoff.m   # 依赖 Swift 桥接，本工程不接
```

关键文件核对（均已确认存在）：

- `kexploit/darksword.h/.m` — `int ds_run(void)`、`ds_is_ready()`、`ds_get_kernel_base/slide()`、`ds_set_log_callback/progress_callback`
- `kexploit/offsets.h/.m` — 104 条偏移，`t1sz_boot=17` 分支在 `offsets.m:1238-1265`（iOS 18.x 的 `off_task_itk_space=0x310`、`off_ipc_port_ip_kobject=0x50`）
- `kexploit/utils.h/.m` — `proc_find_by_name`、`proc_task`、`task_get_ipc_port_object/kobject`、`ds_kread64/ds_kwrite64`
- `kexploit/TaskRop/RemoteCall.h/.m` — `initWithProcess:useMigFilterBypass:`、`doRemoteCallStableWithTimeout:`、`remoteRead/remote_write`、`destroyRemoteCall`
- `kexploit/TaskRop/pac.h/.m` — `nativestrip`、`pacia`、`ptrauthblend`、`ptrauthstrdisc`、`findpacia`、`remotepac`
- `kexploit/TaskRop/exc.h/.m`、`thread.h/.m`、`vm.h/.m`、`privateapi.h`
- `kexploit/pe/{rc,sbx,vfs,vnode,apfs,xpaci}.h/.m` — 权限/沙盒/文件系统原语
- `headers/` — `xpf.h`、`libgrabkernel2.h`、`fileport.h` 等
- `lib/libxpf.dylib`（472 KB）、`lib/libgrabkernel2.dylib`（210 KB）、`lib/choma/`

按需裁剪（降低编译面与联网风险）：

- `kexploit/ota.m`：AX 文档 `UU加速器开发.md:1175` 建议删除或改为本地缓存偏移 plist。**方案默认删除**（避免联网拉取固件 URL）。
- `kexploit/decrypt.m`、`persistence.m`、`screentime.m`：与悬浮球链无直接关系，若编译报错逐个剔除；不主动删，先保留同源一致性。
- `offsets_init()` 内部读 `NSUserDefaults` 的 `lara.t1sz_boot` 与 `off_<name>` 覆盖；AX 把键改名 `darksword.*`（`核心模块反编译与业务逻辑还原.md:498`）。**我们的 suite 用自有前缀 `uu.darksword.*`，绝不写 `com.apple.music`**。首次 `ds_run()` 成功后调 `savealloffsets()` 写回自己的 suite。

### 4.2 新增：ObjC 桥接层

```
UU加速器/Bridge/LaraBridge.h
UU加速器/Bridge/LaraBridge.m        # Swift 可见的 ObjC 门面
UU加速器/Bridge/UUAXOverlay.h
UU加速器/Bridge/UUAXOverlay.m        # SpringBoard 内建窗 + 控制面封装
UU加速器/UU加速器-Bridging-Header.h
```

### 4.3 修改：Swift 上层

| 文件 | 改动 |
|---|---|
| `UUSafety.swift` | 开关语义重写：`UU_STACK=kxp\|ax`（默认 `ax`）、`UU_SAFE=1`、`UU_SBX=1`、`UU_RC_MIGBYPASS=1`。删除「伪造 task port / dylib 注入」相关注释 |
| `KernelManager.swift` | `client.bootstrap()` → `LaraBridge.shared.run()`；`client.base()/slide()` → `ds_get_kernel_base/slide()`；magic/roundtrip 保留但改为 lara `ds_kread64/ds_kwrite64`；沙盒逃逸默认仍关闭 |
| `SBHost.swift` | 删除 `client.taskPort(forPID:)` 调用；改为 `proc_find_by_name("SpringBoard")`、`proc_task()`、`task_get_ipc_port_object()`。`bootstrap_*` dlsym 实现保留（控制面要用） |
| `OverlayController.swift` | `install()` 不再 `KXPClient.inject`，改为 `UUAXOverlay.install(rc:)`；心跳/teardown/移动语义保留，底层消息改走 Mach |
| `UUChainDriver.swift` | 阶段重定义：`startingBackend(8%) → kernelReady(45%) → remoteCallReady(60%) → installingOverlay(75%) → launchingTargetApp(90%) → completed(100%)` |
| `HIDTouchManager.swift` | 注册 sink 仍早于内核（铁律保留）；数据源从 dylib 手势改为 SpringBoard 侧 mach_msg |

### 4.4 停用（不删除，便于回滚对照）

```
Kernel/Vendor/KXP/                 # 保留文件，但 Xcode target 中移除编译
KXPClient.swift / KernelBridge.swift   # 保留源文件，从 target membership 移除
Kernel/Vendor/KXP/sb_inject.m          # 停用
Kernel/Vendor/KXP/hud/HUDSpringBoard.m # 停用，仅作为 UI 参数参考
Kernel/scripts/build_hud.sh            # 停用
```

所有停用一个 `UU_STACK=kxp` 环境变量可切回旧链（仅用于 A/B 对照，默认 `ax`）。

---

## 5. Xcode 工程改造（当前是手写 PBX，非 FileSystemSynchronized）

`UU加速器.xcodeproj/project.pbxproj` 现状：
- `PRODUCT_BUNDLE_IDENTIFIER = com.netease.cnuu`
- `IPHONEOS_DEPLOYMENT_TARGET = 16.0`
- `SWIFT_VERSION = 5.0`
- 无 `SWIFT_OBJC_BRIDGING_HEADER`、无 `HEADER_SEARCH_PATHS`、无 `OTHER_LDFLAGS`
- `CODE_SIGN_STYLE = Automatic`，**无 entitlements 文件**

必须改：

```pbxproj
// 两个 target config（Debug/Release）都加
ARCHS = arm64e;
ONLY_ACTIVE_ARCH = NO;                      // Release 必须为 NO
IPHONEOS_DEPLOYMENT_TARGET = 16.5;          // 与 lara xcodegen 模板一致
SWIFT_OBJC_BRIDGING_HEADER = "UU加速器/UU加速器-Bridging-Header.h";
CODE_SIGN_STYLE = Manual;
CODE_SIGN_ENTITLEMENTS = "UU加速器/Entitlements/app.entitlements";
DEVELOPMENT_TEAM = "$(DEVELOPMENT_TEAM)";
HEADER_SEARCH_PATHS = (
    "$(inherited)",
    "$(SRCROOT)/UU加速器",
    "$(SRCROOT)/UU加速器/Bridge",
    "$(SRCROOT)/UU加速器/Vendor/lara/kexploit",
    "$(SRCROOT)/UU加速器/Vendor/lara/kexploit/pe",
    "$(SRCROOT)/UU加速器/Vendor/lara/kexploit/TaskRop",
    "$(SRCROOT)/UU加速器/Vendor/lara/headers",
    "$(SRCROOT)/UU加速器/Vendor/lara/lib/choma",
);
LIBRARY_SEARCH_PATHS = ("$(inherited)", "$(SRCROOT)/UU加速器/Vendor/lara/lib");
LD_RUNPATH_SEARCH_PATHS = ("$(inherited)", "@executable_path/Frameworks", "@loader_path/Frameworks");
OTHER_LDFLAGS = ("$(inherited)", "-ObjC", "-lxpf", "-lgrabkernel2", "-lz");
GCC_PREPROCESSOR_DEFINITIONS = ("$(inherited)", "DISABLE_OTA=1");
```

`Entitlements/app.entitlements`（新建）：

```xml
<key>get-task-allow</key><true/>
```

签名仍用 Development 证书 + Development profile（`build_ipa.sh` 的 ExportOptions 不动，只确认 `get-task-allow=true` 随 development 签名生效）。

PBX 对象新增：
- `PBXFileReference`：所有 `.m/.h`、两个 dylib、`choma` 头文件、bridging header、entitlements
- `PBXGroup`：`Vendor/lara/{kexploit,headers,lib}`、`Bridge`、`Entitlements`
- `PBXSourcesBuildPhase`：所有 `.m` 文件（**`findcachedataoff.m` 不加**；`ota.m` 默认不加）
- `PBXFrameworksBuildPhase`：`libxpf.dylib`、`libgrabkernel2.dylib`（Embed & Sign）
- `PBXCopyFilesBuildPhase`（dstSubfolderSpec=10 Frameworks）：把两个 dylib 拷进 App Bundle，确保 `@rpath` 能找到

### 架构决策说明（回答此前「是否需要全 arm64e」）

- KXP 路线：主程序 arm64 + `libKXP.dylib` arm64 即可，因为 KXP 的 PAC 处理走内联 `xpaci` 汇编，不依赖编译器函数指针认证。
- **AX 路线：必须全 arm64e。** 依据：`RemoteCall.m:1166-1177` 明确 `RemoteCall needs an arm64e/PAC-capable launch context`；`libxpf.dylib`/`libgrabkernel2.dylib` 是预编译 arm64e；AX 文档 xcodegen 模板 `ARCHS: arm64e`（`UU加速器开发.md:1214`）。若主程序仍是 arm64，`dlsym` 得到的 arm64e 函数指针带 PAC 签名，会被当地址跳转 → 此前 `libKXP.dylib` arm64e 导致的 SIGSEGV 会重演（`IMPLEMENTATION.md:217-228`）。

---

## 6. ObjC 桥接层设计

### 6.1 `LaraBridge.h/.m`（Swift → lara C/ObjC）

面向 Swift 暴露一个单例，全部方法用 ObjC 类型，避免 Swift 直接碰 C 函数指针：

```objc
@interface LaraBridge : NSObject
+ (instancetype)shared;
- (int)runExploit;                       // ds_run()
- (BOOL)ready;                           // ds_is_ready()
- (uint64_t)kernelBase;                  // ds_get_kernel_base()
- (uint64_t)kernelSlide;                 // ds_get_kernel_slide()
- (uint64_t)read64:(uint64_t)address;    // ds_kread64（xpaci-safe）
- (BOOL)write64:(uint64_t)address value:(uint64_t)value;
- (void)setLogHandler:(void (^)(const char *))handler;  // ds_set_log_callback 转发到 UULOG
@end
```

实现要点：
- `ds_run()` 必须在全局队列、锁外执行（`UU加速器开发.md:439, 481, 492`）；Swift 侧 `KernelManager` 的状态机已满足，桥接层不重复加锁。
- `ds_set_log_callback` 回调里不要直接调 Swift，转成 block 由 Swift 侧派到 `UULOG`。
- `offsets_init()` 读 `NSUserDefaults` 的覆盖键；App 启动早期写一次 `uu.darksword.*` 默认集（可从 lara `offsets.m` 的 iOS 18.x 段抄默认值），避免首次联网/空偏移。

### 6.2 `UUAXOverlay.h/.m`（RemoteCall → 野生窗 → 控制面）

```objc
@interface UUAXOverlay : NSObject
- (instancetype)initWithProcess:(NSString *)process
                migFilterBypass:(BOOL)bypass;   // 内部 new RemoteCall
@property (readonly) BOOL ready;
@property (readonly) NSString *lastError;       // [RemoteCall lastInitError]

// 阶段 P3：验证 RemoteCall 读写
- (uint64_t)remoteRead64:(uint64_t)address;
- (BOOL)remoteWrite64:(uint64_t)address value:(uint64_t)value;

// 阶段 P4：建窗（同步在主线程 RemoteCall 调用链内完成）
- (BOOL)installWindowWithFrame:(CGRect)frame level:(double)level;
- (BOOL)removeWindow;

// 阶段 P6：触摸坐标观察（第二次迭代）
- (BOOL)installGestureBridgeWithSinkPort:(mach_port_t)port;

// 控制面
- (uint64_t)windowAddress;
- (uint64_t)remoteCallAddress;
- (int)destroy;                                // 必须最后调
@end
```

关键约束：
- 所有 `remote_msg` 调用必须走 `doRemoteCallStableWithTimeout:`（全局递归锁串行化），**不能**并发多次调用（`UU加速器开发.md:706-710`）。
- 单次 RemoteCall 失败下限 10s；teardown 总预算 3.0s，**不得串行多次调用**（`UU加速器开发.md:87, 347`）。
- `destroy` 必须在窗口移除之后；否则 trojan 线程返回假 LR `0x401` 时视图仍在宿主 → 崩宿主（`UU加速器开发.md:1028`）。

---

## 7. RemoteCall 初始化序列（严格按 lara 源码）

```
0  dd LaraBridge runExploit → ds_run()==0 && ds_is_ready()
1  proc_find_by_name("SpringBoard")            // utils.m:814
2  proc_task(proc)                              // utils.m:810 → taskbyproc()
3  [RemoteCall alloc] initWithProcess:@"SpringBoard" useMigFilterBypass:NO
    内部（RemoteCall.m:1147-1536，不要重写）：
      - rc_is_ios16() 判断走 iOS16 分支（当前 iOS 18.1 走通用分支，源码有 iOS16 特化分支，实测以日志 `(rc) route ... ios16=` 为准）
      - is_pac_supported() && !pacsignworks() → 失败（arm64e 构建才能过）
      - proc_find_by_name → proc_task
      - createexcport() ×2 → first/second exception port（mach_port_construct，MPO_INSERT_SEND_RIGHT | 0x8000）
      - rc_disable_excguard_kill_checked(_taskAddr)
      - rc_task_get_ipc_port_object(selfTask, first/secondPort)
      - pthread_create_suspended_np(dummy=getpid) → dummyThreadMach → dummyThreadAddr/tro
      - 遍历 task->threads 选 trojan thread，写线程状态，暂挂
      - trojanMem = RemoteArbCall(malloc, PAGE_SIZE) 或 stack fallback
      - memset(trojanMem, 0, PAGE_SIZE)
4  校验 rc != nil，取 [RemoteCall lastInitError] 记日志
5  读写探针：remote_getClass("NSString") / remote_sel("stringWithCString:") / remote_NSString("uu-probe")
   读回内容一致 → RemoteCall 双向通道可用（阶段 P3 判据）
```

不做的事（明确禁止）：
- 不再 `kxp_task_port_for_pid` / splice `ip_kobject`
- 不再 `mach_vm_allocate(targetTask, ...)` + `thread_create_running`
- 不再向 SpringBoard `dlopen` 任何 dylib

---

## 8. SpringBoard 内建野生 UIWindow 调用序列

全部通过 `remote_getClass / remote_sel / remote_msg`（`RemoteCall.m:1659-1680`），参数 >4 个时按 `doRemoteCallStableWithTimeout:args:argCount:` 压栈规则处理。

### 8.1 建窗（阶段 P4）

```
clsUIView         = remote_getClass("UIView")
clsUIWindow       = remote_getClass("UIWindow")
clsUIColor        = remote_getClass("UIColor")
clsUIScreen       = remote_getClass("UIScreen")

selMainScreen     = remote_sel("mainScreen")
selBounds         = remote_sel("bounds")
selAlloc          = remote_sel("alloc")
selInitFrame      = remote_sel("initWithFrame:")
selSetLevel       = remote_sel("setWindowLevel:")      // AX 现场是 10000000.0，完整报告另记 10000010.0
selSetHidden      = remote_sel("setHidden:")
selSetBG          = remote_sel("setBackgroundColor:")
selSetUserInt     = remote_sel("setUserInteractionEnabled:")
selAddSubview     = remote_sel("addSubview:")

mainScreen = remote_msg(clsUIScreen, selMainScreen, 0,0,0,0)
frame      = remote_getCGRect(mainScreen, selBounds)    // 注意用 double 寄存器 spill helper
win        = remote_msg(clsUIWindow, selAlloc, 0,0,0,0)
win        = remote_msg(win, selInitFrame, frame 拆成 4 个 uint64 入参, ...)
remote_msg(win, selSetLevel, levelBits, 0,0,0)          // double 位模式经 remote_setCGRect 同款 spill 机制
remote_msg(win, selSetBG, ... UIColor 对象, 0,0,0)
remote_msg(win, selSetUserInt, 1, 0,0,0)
remote_msg(win, selSetHidden, 0, 0,0,0)                 // 不使用 makeKeyAndVisible，避免抢 SpringBoard key window
```

说明：
- **不用 `initWithWindowScene:`**（UU 文档红线）。
- `windowLevel` 固定 `10000000.0`（UU 文档）或 `10000010.0`（AX 完整报告实测）；实现取 `10000000.0`，与现有 `HUDSpringBoard.m` 参数一致，真机 A/B 再定。
- `makeKeyAndVisible` 与 `setHidden:NO` 的取舍：AX 报告虽全 Mach-O 有 2 处 `makeKeyAndVisible`（`0x1005533E4`/`0x1005535D4`），但 UU 文档红线明确「未用 makeKeyAndVisible，用 setHidden:NO」。**按用户决定：不使用 makeKeyAndVisible，只用 `setHidden:NO` 显示窗口**，避免抢 SpringBoard 的 key window 引发状态栏/控制中心异常。窗口显示靠 `windowLevel=10000000.0` + `hidden=NO` 已足够。
- 球/面板/背板 UI 分两步做：阶段 P4 先建一个带背景色的窗口证明跨 App 可见；P6 再建 `54pt` 球（圆角 27、`#12a9b8`、初始位置 (20,100)、无边框），复用 `HUDSpringBoard.m` 的布局常量，只是构造方式换成 remote_msg。

### 8.2 触摸坐标（阶段 P6，第二次迭代）

AX 走 finger-child 坐标 + mach_msg。lara 侧可行做法：

1. 用 `objc_allocateClassPair` 在 SpringBoard 内动态建一个代理类，实现 `handleTap:` / `handlePan:`。
2. `remote_sel("initWithTarget:action:")` 创建 `UITapGestureRecognizer` / `UIPanGestureRecognizer`，target 指向代理对象。
3. 代理方法内部读 `UIPanGestureRecognizer.locationInView:` 的 finger 坐标，经 `mach_msg` 发到 App 的 `com.yourteam.uuapp.touch.sink`（该 sink 已由 `HIDTouchManager` 注册，且注册早于内核——铁律保留）。
4. App 侧 `HIDTouchManager` 状态机阈值不变：28pt / 3pt / 10pt / 0.5s / 0.3s watchdog。

若动态类方案在 SpringBoard 上受阻，退路是 swizzle 一个已有 SpringBoard 类的触摸回调（AX 有类似 swizzle 先例，见 `pe/rc.m:546-619` 的 `enable_debug_overlay`），同样把坐标 mach_msg 回 App。

---

## 9. 心跳 / 控制面 / teardown

沿用 `OverlayController` 现有语义，仅换底层载体：

| 项 | 现状 | AX 化后 |
|---|---|---|
| lease 端口 | `bootstrap_register("com.yourteam.uuapp.lease")` | 不变（App 侧 dlsym 真实现，`SBHost.swift:19-38` 已修好） |
| 心跳 | App 每 1s `mach_msg(id=1)` | 不变 |
| 超时 | SpringBoard 3s 未收到心跳移除窗口 | 不变；在 SpringBoard 内用 `dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER)` 实现（经 RemoteCall 调 C 函数），或由 App 心跳驱动一个远端 flag |
| 移动 | `move(to:)` 发 id=1 + 坐标 | 保持协议，远端更新球 frame |
| teardown | 停心跳 → 移屏 → 500ms → 清引用 | 不变，且 `destroyRemoteCall` 放到最后 |

`bootstrap_register` / `bootstrap_look_up` 当前是 dlsym 动态绑定（`SBHost.swift:27-38`），**保留**：它正是 AX 文档 §115 的 IPC 控制面入口。

---

## 10. 分阶段验证判据（每阶段独立可观测，失败即停）

| 阶段 | 操作 | 成功判据 | 失败信号 |
|---|---|---|---|
| P0 构建 | 解包 IPA | `otool -hv` 主程序与两个 dylib 全部 `arm64e`；entitlements 含 `get-task-allow=true` | arm64/arm64e 混编 → SIGSEGV |
| P1 内核 | 点加速 | 日志 `[UU-KERNEL] ds_run rc=0` + `kernel_base=0x...`；设备不重启 | panic → 偏移/LPE 问题，先查 `t1sz_boot` 与 `off_*` |
| P2 RemoteCall | 同上 | 日志 `(rc) route process=SpringBoard ...` → `(rc) Finished successfully`；`remoteCallReady` | `RemoteCall needs an arm64e/PAC-capable launch context` → 架构没切干净 |
| P3 通道 | 同上 | `remote_NSString("uu-probe")` 读回一致；`remoteRead64` 与 lara `ds_kread64` 同址一致 | 读写不一致 → PAC 签名或 trojanMem 问题 |
| P4 建窗 | 同上 | SpringBoard syslog 出现 `Window(0x...)(UIWindow) will attach` + `did update windowLevel(10000000.0)`；切到任意 App 球仍可见 | 只有 `SBWindowManager: Ignoring ... isn't an SBWindow` 且不可见 → frame/level/窗口场景问题 |
| P5 留存 | 等待 60s | 球仍在，SpringBoard pid 不变，心跳日志连续 | 3s 消失 → lease port 或心跳未通 |
| P6 触摸 | 真手指点/拖 | 面板展开、球跟手；App 日志 `tap=1` / `move` | 无事件 → 手势桥或 sink 端口问题 |
| P7 业务 | 同上 | 王者荣耀拉起，球覆盖其上 | 游戏未起 → `UUChainDriver.launch()` scheme 链问题（已可用，保持不动） |

日志必须落盘（`Documents/uu.log`）且阶段前缀统一：`UU-KERNEL` / `UU-HOST` / `UU-RC` / `UU-WIN` / `UU-HID` / `UU-ACCEL`。

---

## 11. 风险与回滚

1. **LPE 冲突**：KXP 与 lara 不能同时运行。默认 `UU_STACK=ax`；切 `kxp` 仅供对照，且不要在同一次进程生命周期内切换。
2. **arm64e 全量要求**：主程序、两个 dylib、所有 Swift 代码统一 arm64e；任何 arm64/arm64e 混编都会复现旧 SIGSEGV（`IMPLEMENTATION.md:217-228`）。
3. **PAC 签名**：RemoteCall 内部用 `pac.h` 的 `findpacia/remotepac/ptrauthblend` 处理；如果 `pacsignworks()` 返回 false，说明 ipa 不是 arm64e 或签名不对，不要试图手动补 tag。
4. **teardown 顺序**：`destroyRemoteCall` 必须最后；单次调用下限 10s，总预算 3s 内不能串多次。
5. **ota.m 联网**：默认不编译 `ota.m`，避免运行时拉固件 URL。
6. **偏移来源**：首次 `ds_run` 成功后写自有 suite `uu.darksword.*`，不写 `com.apple.music`。
7. **Makefile/脚本**：`build_hud.sh` 停用；`build_ipa.sh` 保持，确认 ExportOptions 用 Development profile。
8. **回滚触发条件**：P1 出现 PAC/zone panic、P2 无法初始化 RemoteCall、P4 窗口不可见且日志异常。回滚方式：Xcode target membership 切回 KXP 源文件 + `UU_STACK=kxp`（仅诊断用，不是最终交付）。
9. **文档同步**：本方案确认并实施后，再更新 `IMPLEMENTATION.md`（追加「2026-12-05 重大方向修正：KXP → AX/lara」章节），当前不动它。

---

## 12. 确认后的执行顺序（不改代码阶段不执行）

1. 复制 lara vendor 到 `UU加速器/Vendor/lara`，删除 `findcachedataoff.m`、`ota.m`。
2. 编辑 `project.pbxproj`：架构 arm64e、bridging header、entitlements、header/library/runpath/ldflags、PBX 文件引用与编译阶段；加入两个 dylib 的 Embed & Sign。
3. 新建 `LaraBridge`、`UUAXOverlay`、bridging header、entitlements。
4. 重写 `KernelManager` / `SBHost` / `OverlayController` / `UUSafety` / `UUChainDriver` 中对应阶段。
5. 先跑 P0（只构建，不装机）→ P1 → P2 → P3 → P4 → P5 → P6 → P7，逐阶段验收。
6. 更新 `IMPLEMENTATION.md` 与本方案的「已实施」状态。

**本清单已于 2026-12-06 执行；逐项落地结果见第 13 节。**

---

## 13. 2026-12-06 已实施

### 13.1 一句话

「加速」按钮现在执行的就是 AX「启动应用」的同一条链：

```
点加速
  → AXHIDTouch 先注册（双 IOHIDEventSystemClientCreateSimpleClient + BKS callback）
  → ds_run（DarkSword + XPF + libgrabkernel2）
  → restartAfterKernelExploit
  → SBHost 定位 SpringBoard（proc_find_by_name → proc_task → vmMap）
  → AXOverlay 在 SpringBoard 建野生 UIWindow
       initWithWindowScene: / tag 0x585850 / level 10000010.0 / setHidden:NO
       canvas + dim + host + 60pt 球（#12a9b8 / 圆角 30 / 初始 (47,127)）
       pan/tap → NSMutableArray addObject: → 30ms 轮询
       secureTextEntry 护盾 + isCaptured 响应
  → step43 延迟自杀看门狗（SpringBoard 主 runloop，3s）
  → LSApplicationWorkspace / awzk8dl9mrt19gmo:// 拉起游戏
```

### 13.2 逐文件改动

| 文件 | 动作 | 内容 |
| --- | --- | --- |
| `Swift/UU加速器/Bridge/AXOverlay.h` | 新增 | 门面：installWithBubbleCenter:level: / moveBubbleTo: / setPanelExpanded: / poll / tapHandler / panelTapHandler / armDeadmanSwitch: / disarmDeadmanSwitch / destroy / bubbleCenter / remoteRead64: |
| `Swift/UU加速器/Bridge/AXOverlay.m` | 新增 | L3 野生 UIWindow（initWithWindowScene: / tag 0x585850 / level 10000010.0 / setHidden:NO）；L9 canvas+dim+host；L4 pan/tap（target=NSMutableArray / action=addObject:）；L5 只改 bounds+center + CATransaction；L8 UITextField.secureTextEntry + UIScreenCapturedDidChangeNotification（observer=NSMutableArray / action=addObject:）；L10 step43 看门狗（NSInvocation → performSelectorOnMainThread → 主 runloop afterDelay） |
| `Swift/UU加速器/Bridge/AXHIDTouch.h` | 新增 | L6 接口：shared / startWithCenterProvider:... / restartAfterKernelExploit / stop |
| `Swift/UU加速器/Bridge/AXHIDTouch.m` | 新增 | 双 IOHID client 强持有；BKSHIDEventRegisterEventCallback（同路径 dlopen + dlsym）；digitizer child 取 (0xB<<16)\|0/1、stop bit \|5；DOWN/MOVE/UP 由 prevContact + stopBit 推导；8pt tap 判定 |
| `Swift/UU加速器/OverlayController.swift` | 重写 | RemoteCall 串行在 rcQueue；心跳 1s（lease mach_msg id=0 + 端口排空）；轮询 30ms；每 2s 重挂 3s 看门狗；move → moveBubbleTo；togglePanel 双来源 250ms 去重；teardown 停表 → 收面板 → 0.5s → destroyRemoteCall |
| `Swift/UU加速器/UUChainDriver.swift` | 修改 | HID 改用 AXHIDTouch（注册早于 ds_run）；kernel.ok 后 restartAfterKernelExploit；stop 改用 AXHIDTouch.stop；拉起 scheme 走 awzk8dl9mrt19gmo:// |
| `Swift/UU加速器/UU加速器-Bridging-Header.h` | 修改 | 去掉 UUAXOverlay.h，加入 Bridge/AXOverlay.h、Bridge/AXHIDTouch.h |
| `Swift/UU加速器/Info.plist` | 修改 | UUTargetSchemes.wzry = awzk8dl9mrt19gmo://（已在 LSApplicationQueriesSchemes） |
| `Swift/UU加速器.xcodeproj/project.pbxproj` | 修改 | 新增 AXOverlay.h/.m、AXHIDTouch.h/.m 文件引用与 Bridge group；Sources 阶段加入 AXOverlay.m / AXHIDTouch.m；UUAXOverlay.m 从 Sources 移除（文件保留在磁盘） |
| `Swift/UU加速器/UUSafety.swift` | 注释 | 技术栈说明改为 AXOverlay / AXHIDTouch / level 10000010.0 |

### 13.3 与 AX 的逐层对照

| 层 | AX 事实 | 本工程落地 |
| --- | --- | --- |
| L1 内核 | darksword.m ds_run + XPF + libgrabkernel2 | 原样（`Vendor/lara`） |
| L2 注入 | TaskRop RemoteCall（异常端口 + trojan 线程 + brk） | 原样（`RemoteCall`） |
| L3 窗口 | initWithWindowScene: 必需；tag 0x585850；level 10000010.0；setHidden:NO | 原样；keyWindow 为空时回退 windows.firstObject.windowScene |
| L4 拖动 | UIPanGestureRecognizer + translationInView: | 手势与数组轮询原样；因本实现移动的是窗口本体（不是全屏窗内的球），位移用 locationInView: + `_center`（frame.origin = _center - 30）还原屏幕坐标，避免窗口跟手后窗口坐标增量归零，也不再每 tick 远程读 frame |
| L5 展开 | 只改 bounds/center；CATransaction；先立旗再动窗 | 原样 |
| L6 触摸 | 双 IOHID client + BKS callback + finger child 坐标 | 原样；BKS 符号走同一私有框架路径动态解析 |
| L7 视觉 | Metal 离屏渲染 + AXHUDCoreAnimationRenderer | **未伪造**：球用 UIView backgroundColor + layer.cornerRadius（#12a9b8 / 60pt / 圆角 30）落地；shader 源码、函数名、调色板仍在 1,426 条加密 CFString 内，属待取证项 |
| L8 防截屏 | secureTextEntry 常驻层 + UIScreenCapturedDidChangeNotification | 原样（通知只置数组，poll 读计数后查一次 isCaptured） |
| L9 面板 | canvas 全屏 + dim(黑 0.35) + host(20,60,320,320) | 原样 |
| L10 生命周期 | bootstrap service name（运行时取）+ 端口存活 | **service name 未取证**：用 AX 自身 step43 延迟自杀看门狗（主 runloop）+ 自持 lease 端口排空；service name 取证后可直接替换 lease 端，不动上层 |

### 13.4 验证

Windows 无 Xcode，本机只能做静态校验。已执行：

- C/ObjC/Swift 括号配平：AXHIDTouch.m 21/21、AXOverlay.m 89/89、OverlayController.swift 75/75、UUChainDriver.swift 38/38。
- `project.pbxproj`：56 个 24 位对象 ID 全部有定义、无重复、无悬空引用；AXOverlay.m / AXHIDTouch.m 各出现 2 次（build file + Sources）。
- 关键常量/selector grep 对照：tag 0x585850、level 10000010.0、0xB digitizer、addObject:、cancelPreviousPerformRequestsWithTarget:selector:object:、awzk8dl9mrt19gmo。

macOS 构建：

```bash
cd Swift
xcodebuild -project "UU加速器.xcodeproj" -scheme "UU加速器" \
  -configuration Debug -destination 'generic/platform=iOS' \
  ARCHS=arm64e build
```

真机日志判据（前缀与 §10 一致）：

| 阶段 | 关键字 |
| --- | --- |
| HID | `[UU-HID] REGISTER before ds_run=1 clients=2 once=1` |
| 内核 | `[UU-KERNEL] ds_run rc=0` + `kernel_base=0x...` |
| 通道 | `[UU-RC] probe win=0x... isa=0x...`（isa 非 0 即双向通道通；内核地址在用户态恒 0，不作判据） |
| 建窗 | `[UU-WIN] installed wild window level=10000010.0`；SpringBoard syslog `Window(0x...)(UIWindow) will attach` / `did update windowLevel(10000010.0)` / `Ignoring window ... isn't an SBWindow` |
| 留存 | 60s 后球仍在，`[UU-LIFE] timers started` 连续，无 `armDeadmanSwitch failed` |
| 触摸 | 点球展开、点空白收起、拖动跟手；`[UU-HID] REGISTER` 后无 `tap outside bubble` 误报 |
| 业务 | `[UU-ACCEL] stage=launch.ok`，游戏前台，球覆盖其上 |

### 13.5 回滚

同目录备份（`.bak_before_ax_stack_20261206`）：

```
OverlayController.swift
UUChainDriver.swift
UUSafety.swift
HIDTouchManager.swift
UU加速器-Bridging-Header.h
project.pbxproj
Info.plist
```

回滚命令：

```powershell
Copy-Item "Swift\UU加速器\OverlayController.swift.bak_before_ax_stack_20261206" "Swift\UU加速器\OverlayController.swift" -Force
Copy-Item "Swift\UU加速器\UUChainDriver.swift.bak_before_ax_stack_20261206" "Swift\UU加速器\UUChainDriver.swift" -Force
Copy-Item "Swift\UU加速器\UUSafety.swift.bak_before_ax_stack_20261206" "Swift\UU加速器\UUSafety.swift" -Force
Copy-Item "Swift\UU加速器\UU加速器-Bridging-Header.h.bak_before_ax_stack_20261206" "Swift\UU加速器\UU加速器-Bridging-Header.h" -Force
Copy-Item "Swift\UU加速器\Info.plist.bak_before_ax_stack_20261206" "Swift\UU加速器\Info.plist" -Force
Copy-Item "Swift\UU加速器.xcodeproj\project.pbxproj.bak_before_ax_stack_20261206" "Swift\UU加速器.xcodeproj\project.pbxproj" -Force
```

新增文件（AXOverlay.h/.m、AXHIDTouch.h/.m）在回滚时删除即可；`UUAXOverlay.m` 与 `HIDTouchManager.swift` 一直保留在磁盘，未删除。

### 13.6 收尾静态复核（2026-12-06 晚）

- `AXHIDTouch.m`：`<IOKit/hid/IOHIDEventSystemClient.h>` 改为 `__has_include` 兜底；缺头时本地 `typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;` + 声明 `IOHIDEventSystemClientCreateSimpleClient`。括号配平 113/113、花括号 21/21。
- `AXOverlay.m`：`poll` 在展开态处理 dim 点击时同步清空 `_tapArray` / `_panArray`。原因：dim 在 canvas 内，窗口级 tap 会收到同一次触摸；不清会在收起后的下一 tick 被当成球点击再次展开。括号配平 267/267、花括号 90/90。
- `project.pbxproj`：56 个 24 位 ID 全部有定义、无重复、无悬空引用（脚本复核）。
- 记忆落盘：`memory/2026-12-06.md`（`.codex` 在本机只读）。
- `AXOverlay.m` 参数编码改为 AX §2.2 原样：`setFrame:` / `setBounds:` / `setCenter:` / `setAlpha:` / `setWindowLevel:` / `setCornerRadius:` / `setHidden:` / `setTag:` / `setOpaque:` / `setUserInteractionEnabled:` / `setSecureTextEntry:` / `setMasksToBounds:` / `setDisableActions:` 全部走 `NSInvocation + setArgument:atIndex:`，invoke 排在 SpringBoard 主线程；不再用 `remote_setCGRect` / d0-d3 spill gadget 在 trojan 线程直接调 setter（AX 真机踩过 fake LR 0x401）。返回值走 `getReturnValue:` + trojanMem 槽位回读。
- invocation 生命周期：`invokeOnMain` 用 `alloc/initWithMethodSignature:` 持有 +1，wait 完成后 release；step43 的四个长生命周期 invocation 同样 alloc/init 持有，不依赖 trojan 线程上不存在的 autorelease pool。
- 拖动 tick 不再远程读 `frame`：`frame.origin = _center - 30` 本地推导，少 6 次跨进程调用。
- 新增 `setInt:` / `colorRGBA:`（NSInvocation 四 double）替代 `msgD:`；`msgD:` 与 `remote_setCGRect/remote_getCGRect` 引用已清零。
- 拖动单写者：默认由 SpringBoard 内的 UIPanGestureRecognizer 写 `setCenter:`（AX L4）；HID 回调只做点击/区域判定，避免 HID + pan 双通道同时移动造成 2x 位移。真机 hitTest 异常时用 `UU_HID_DRAG=1` 切 HID 拖动兜底。
- HID 点击判定改为整段位移 `_dragDistance < 8pt`，不再用最后一次增量（否则拖动抬手必被误判成点击，球刚拖完就弹面板）。
- RC 探针改为安装后读野生窗口 isa（用户态地址）；原 `SBHost.task` 是内核地址，用户态 VM map 恒 0，无判据意义。

### 13.7 可观测性修正（2026-12-06 深夜，上真机前的最后一步）

原判据 `[UU-HID] REGISTER before ds_run=1 clients=2 once=1` 是 `UUChainDriver` 里写死的常量字符串，不读任何真实状态：`ok` 为 true 就打印 `clients=2 / ds_run=1`，即使 client 实际只建了 1 个、内核还没跑。这条判据自证成立，会把真机排查带偏，已删除。

改动：

- `AXHIDTouch.h/.m` 新增只读状态：`clientCount`（实际创建成功的 IOHIDEventSystemClient 数）、`callbackRegistered`、`sawFirstEvent`；新增 `kernelExploitDone` 由 Swift 在 `kernel.ok` 后写入。
- `AXHIDTouch.m` 新增 `AXBridgeLog(prefix, fmt, ...)`：与 `UULogger` 写同一个 `Documents/uu.log`、同一行格式（`[HH:mm:ss.SSS] PREFIX MSG`），Bridge 层日志与 Swift 日志可在一次 pull 里对齐；同时 `NSLog` 兜底给 `dvt oslog`。
- 注册路径日志：`REGISTER begin ds_run=N clients=N once=N` → 失败分支带阶段（`stage=client` / `stage=dlsym`）→ `REGISTER after clients=N once=1 ds_run=N`。
- 事件路径日志：`EVENT first digitizer pt=(x,y) stop=N kids=N`（仅首次）、`DOWN pt hit drag`、`UP tap dist hit pt`；MOVE 不打，避免刷盘。
- `AXOverlay.m` 的 `invokeOnMain:` 6 个裸 `return NO` 全部补 `_lastError`，带 selector 名与阶段（`sel_registerName nil` / `methodSignature nil` / `NSInvocation alloc|init nil` / `remote_write arg` / `remoteRead ret`）。install 失败时 `rollback(detail:)` 能直接指出断在哪一步、哪个 selector。
- install 关键节点日志：`install begin bubble/level` → `install scene from=keyWindow|windows[]` → `install window=0x...` → `install level=... tag=...` → `install done win ball pan tap notify captured`。失败点带 `stage=scene|window`。

真机判据（uu.log，按顺序）：

```
[UU-HID] REGISTER begin ds_run=0 clients=0 once=0
[UU-HID] REGISTER after clients=2 once=1 ds_run=0
[UU-KERNEL] ds_run rc=0
[UU-HID] restartAfterKernelExploit done
[UU-WIN] install scene from=keyWindow scene=0x...
[UU-WIN] install window=0x...
[UU-WIN] install level=10000010.0 tag=0x585850
[UU-WIN] install done win=0x... ball=0x... pan=1 tap=1 notify=1 captured=0
[UU-RC] probe win=0x... isa=0x...        ← isa 非 0
[UU-ACCEL] stage=launch.ok
[UU-HID] EVENT first digitizer pt=(x,y) stop=0 kids=N   ← 手指第一次触屏
```

缺哪条就定位到哪一层：`REGISTER after` 缺 → IOHID/BKS；`install scene` 缺 → SpringBoard scene 获取；`install done` 缺 → 视图/手势构造；`probe isa=0` → RemoteCall 双向通道；`EVENT first` 缺 → BKS 回调未触发（entitlement 或注册时机）。
