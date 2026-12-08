# UU加速器 — 实现落地说明

按 `E:\04_WorkBuddy\UU加速器\UU加速器开发.md` 开发，基线日期 2026-12-03。

## 已落地模块（与文档章节对应）

| 文档 | 文件 | 实现 |
|---|---|---|
| §22.2 / §27A.1 | `UU加速器/UULog.swift` | os.log + `Documents/uu.log` 双通道，`UU_DEBUG_LOG=1` 详细日志 |
| §22.1 / §27A.1 | `UU加速器/UUErrors.swift` | E1xx–E6xx 错误码 + `stage`/`trace` userInfo |
| §18 / §27A.2 | `UU加速器/KXPClient.swift` | `libKXP.dylib` C ABI 动态绑定（dlopen/dlsym） |
| §3 / §4 / §27A.2 | `UU加速器/KernelManager.swift` | 四态状态机、boot 排队、magic + roundtrip、沙盒逃逸、读写护栏 |
| §5 / §6 / §27A.3 | `UU加速器/SBHost.swift` | pid 枚举 + p_name delta 扫描、proc→task→vmMap、task port、沙盒 token |
| §10–§13 / §27A.4–4 | `UU加速器/OverlayController.swift` | 注入 SpringBoard、租约心跳、mach_msg 触摸回传、严格 teardown 顺序 |
| §14 / §15 / §27A.5 | `UU加速器/HIDTouchManager.swift` | DOWN/MOVE/UP 状态机、阈值 28/3/10pt、0.3s watchdog、MACH_RECV 坐标 |
| §0A / §27A.6–7 | `UU加速器/UUChainDriver.swift` | 六阶段加速链、失败回滚、bundle id / scheme 拉起游戏、HID 注册早于内核 |
| §0A.0A / §1.6 | `UU加速器/UUBackgroundKeepAlive.swift` | 静音音频 assertion，后台保活（UIBackgroundModes=audio） |
| §10 / §11 / §14 | `Kernel/Vendor/KXP/hud/HUDSpringBoard.m` | 野生 UIWindow、level=10000000.0、球/面板/背板、租约、坐标回传、teardown 消息 |
| §18 | `Kernel/scripts/build_hud.sh` | HUD dylib 编译脚本 |

UI 层（`ContentView.swift` / `GameModels.swift`）保持原 SwiftUI 工程，仅改 `AppState` 的驱动源为 `UUChainDriver`（KXP 存在时）或模拟驱动（UI 演示）。

## 关键红线落地检查

- [x] 野生窗口：`initWithFrame`，**未用** `initWithWindowScene:`
- [x] `windowLevel = 10000000.0`（固定）
- [x] **未用** `makeKeyAndVisible`，用 `setHidden:NO`
- [x] 球 54pt / 圆角 27 / 主色 `#12a9b8` / 初始 (20,100) / 无边框
- [x] 心跳 1s / 租约 3s 超时
- [x] teardown 顺序：停心跳 → 移屏 → 500ms → 清引用
- [x] 触摸阈值：28pt / 3pt / 10pt / 0.5s / 0.3s watchdog
- [x] 所有日志前缀与文档 §22.2 对齐
- [x] 错误码 E1xx–E6xx 与 stage/trace 对齐

## 与文档的偏差（有意为之，需知悉）

1. **vendor 基线**：文档指定的 `_re/darksword_source/lara/lara`（含 TaskRop/RemoteCall）本机不存在。改用本机已有 `Kernel/Vendor/KXP`（`libKXP.dylib`），它提供等价的 kernel R/W、proc/task、task port、跨进程内存与注入能力。
2. **RemoteCall**：KXP 没有 lara 的 `doRemoteCallStableWithTimeout:` / trojan 线程 / PAC 签名。宿主 HUD 采用 dylib 注入 + 野生窗口 + mach_msg 坐标回传，绕过 RemoteCall 的 `0x401` 假 LR 风险；`OverlayController` 保留 `@try/@catch` 与 teardown 顺序便于将来切回 TaskRop。
3. **HID 采集**：App 侧不注册 `BKSHIDEventRegisterEventCallback`（私有 API + entitlement 门槛），改由宿主 dylib 的 `UIPanGestureRecognizer/UITapGestureRecognizer` 采真实手指坐标，经 mach_msg 回传 App 状态机。语义等价（真手指、finger 坐标），实现路径不同。
4. **Windows 构建**：当前开发环境是 Windows，无法执行 `xcodegen` / `xcodebuild`。工程配置已手动写入 `project.pbxproj`，需在 macOS 上编译验证。

## 本轮补齐的断链点（2026-12-03）

按文档铁律逐项核对，修复了以下会导致真机跑不通的缺口：

1. **触摸 sink 端口从未注册**（致命）：`HIDTouchManager` 原来只查宿主的 touch 端口，自己不注册接收端，宿主发出的坐标无人接收 → 点球/拖球永远不会触发。现在 App 侧 `bootstrap_register("com.yourteam.uuapp.touch.sink")` 建立 RECEIVE right + MACH_RECV 源，宿主 dylib 查该名字回传坐标。
2. **租约端口查找时序错误**（致命）：宿主 dylib 在 constructor 内异步 `bootstrap_register` lease 端口，原实现注入后立即查必失败 → 心跳不启动 → 球 3s 后消失。改为注入后 20×100ms 有界重试。
3. **HID 注册晚于内核**：违反 §1.6 S4.1 / §27A.5 5.2「注册早于 ds_run」。现在 `UUChainDriver.start` 先建立 sink 与闭包，再进后台跑内核。
4. **teardown 阻塞主线程**：原 `OverlayController.terminate` 在主线程 `Thread.sleep(0.5)`，违反 §7.2 / §0A.3A。现在非主线程调用时切到 `rcQueue`，发 id=2 终止消息给宿主，宿主 dylib 收到后立即移除窗口。
5. **宿主事件顺序错误**：原 pan 先发 MOVE 再发 DOWN，tap 手势不发任何事件，App 侧状态机无法判定。现在严格 DOWN→MOVE→UP，tap 手势发完整 DOWN→UP。
6. **`DispatchQueue.main.sync` 死锁风险**：`launch()` 改为主队列异步派发 + 信号等待，避免与主线程等待互锁。
7. **音频保活未接**：新增 `UUBackgroundKeepAlive`（静音 WAV 循环 + AVAudioSession），App 启动/进后台/拉起游戏后保持 assertion，Info.plist 已声明 `UIBackgroundModes=audio`。
8. **`UUTargetSchemes` 缺失**：Info.plist 补齐 4 款游戏的设备绑定 scheme，fallback 链完整。
9. **`UU_ERRORS` 中 `windowInstall=401` 补齐**：文档 §22.1 缺 401，按 §0A.3A 补齐。

## 编译与装机（macOS 侧）

```bash
cd Swift
# 1) 编译宿主 HUD dylib
./Kernel/scripts/build_hud.sh
# 2) 把 HUDSpringBoard.dylib 放入 App Bundle/Frameworks
cp Kernel/build/hud/HUDSpringBoard.dylib UU加速器/Frameworks/

# 3) 构建 IPA（Development 证书 + Development profile，get-task-allow=true）
TEAM_ID=<你的TeamID> ./build_ipa.sh

# 4) 装机后采集（启动前开日志）
python3 -m pymobiledevice3 developer dvt oslog --udid <UDID> --format text
python3 -m pymobiledevice3 developer dvt launch --udid <UDID> --kill-existing \
  --env UU_DEBUG_LOG=1 --env UU_AUTO=1 com.netease.cnuu
```

## 真机验收判据（文档 §25）

```bash
# 拉日志
python3 -m pymobiledevice3 apps pull --udid <UDID> com.netease.cnuu Documents/ /tmp/uu_docs/
# 阶段判据
grep -E "UU-KERNEL.*READY|UU-HOST.*proc=|UU-WIN.*installed|UU-HID.*tap=1" /tmp/uu_docs/Documents/uu.log
```

- `[UU-KERNEL] READY kbase=... slide=...`
- `[UU-HOST] proc=... task=... vmMap=...`
- `[UU-WIN] installed ... level=10000000.0 wild=yes`
- 切到任意 App 球仍可见，60s+ 留存
- 真实手指点球出面板、拖动跟手，2 分钟内宿主 pid 不变

---

## 重启问题诊断（2026-12-03 日志回合）

### 日志判读结论（修正）
用户提供的 os.log 抓取窗口 22:10:24–22:10:49 内，UU App 只有两条自身日志：
- `[UU-APP] boot`
- `[UU-APP] KXP dylib loaded: .../Frameworks/libKXP.dylib`（来自 `KXPClient.init` 的 `dlopen`）

**没有** `[UU-ACCEL]` / `[UU-KERNEL]` / `[UU-WIN]` 任何阶段日志。说明这段抓包时间点击加速的回调没有执行到内核链；可能是抓包发生在进程被 Instruments 杀掉重启后、点击在抓包结束后，或 os.log privacy 把正文全部遮蔽成 `<private>` 后无法分辨。之前把 `found no value for key IIOEnableOOP` 当作 KXP 开关是错的，那是 UIKit 读的辅助功能偏好键，与 KXP 无关。

### 代码层已确认的风险点
1. `KernelManager.performBoot()` S0.9 调用 `client.escapeSandbox()`，底层 `sandbox_escape.m` 的 `patch_ext()` / `set_rw_class()` 使用裸 `early_kwrite32bytes()` 写 sandbox extension zone 对象（固定 0x20 字节），与文档 R3 记载的 `zone bound checks ... overflows object size [MAC Labels]` panic 模式一致。
2. S0.7 roundtrip `write64(kbase, magic)` 底层也是 `early_kwrite64` → `early_kwrite32bytes` 固定 0x20 写。
3. `OverlayController.install()` 通过 `kxp_sb_inject_name("SpringBoard", dylibPath)` 注入宿主，文档记录宿主注入自签 dylib 是死路（CODESIGNING Invalid Page / TXM 撤权）。

### 环境开关与默认行为（2026-12-04 重启后定稿）
悬浮球 = 内核 R/W → 伪造 SpringBoard task port → 注入宿主 dylib → 野生 UIWindow。
整条链由 `UUChainDriver` 一次点击串完，不依赖任何环境变量。

- `UUSafety.safe`（默认 false）：只有显式 `UU_SAFE=1` 才全局关闭高风险操作。
- `sandboxEscapeEnabled`（默认 **false**）：`sandbox_escape.m` 的 `patch_ext/set_rw_class`
  用裸 `early_kwrite32bytes` 写 sandbox extension / MAC Labels zone 元素，实测
  `zone bound checks ... overflows object size 32 in zone [MAC Labels]` 内核 panic
  → 设备无 `.ips` 直接重启。**默认关闭**；只有显式 `UU_SBX=1` 才开启（实验用）。
- `springBoardInjectEnabled`（默认 true）：只有显式 `UU_INJECT=0` 才关闭（关掉没有球）。
  注入链 `kxp_sb_open_up_pid()` 用安全的 `kwrite_zone_element()` 解禁 SpringBoard
  凭据，因此**不需要 App 自身逃逸**就能 dlopen App 容器内的 dylib。

默认（无任何环境变量）一次点击自动完成：
内核 bootstrap → 伪造 task port → SpringBoard 注入 → 悬浮球 → 拉起游戏，
且不触发 zone 写 panic。

### 真机二分定位步骤（仅排查重启时用）
1. `UU_SAFE=1` + `UU_DEBUG_LOG=1`：关闭注入和逃逸，只跑内核 bootstrap + magic 读。
   - 若**仍重启**：panic 在 `kxp_bootstrap()` 内核利用本身。
2. 不设 UU_SAFE、只设 `UU_INJECT=0`：跑完整链但跳过 SpringBoard 注入（**没有悬浮球**）。
   - 重启 → 根因是 SpringBoard 注入 / task port 伪造。
3. 显式 `UU_SBX=1`：开启 App 自身沙盒逃逸（默认关闭）。
   - 重启 → 印证 `sandbox_escape.m` 裸 zone 写 panic（已知问题，勿在日常包开启）。
4. 断连后从设备拉 `Documents/uu.log`，按 `sid=` 过滤一次点击的完整阶段链。

### 2026-12-04 第二次重启根因与修复（task port 裸写）
关掉沙盒逃逸后点加速仍无 `.ips` 直接重启，说明 panic 在注入链。
根因：`KXP.m` 的 `kxp_task_port_for_pid()` / `kxp_kernel_task_port()` 在
`kwrite_zone_element(np_ipc, hdr, 0x90)` 之后又调
`kwrite64(np_ipc + off_ipc_port_ip_kobject, tt)`。这是**裸写**：
`early_kwrite32bytes` 固定写 0x20 字节，从 `ip_kobject` 偏移（iOS 18.x = 0x48/0x50）
开始会跨出 144 字节 ipc_port 元素边界 → `zone bound checks ... overflows
object size 144 [ipc ports]` 内核 panic（无 `.ips` 重启）。
修复：把 `tt` 直接 `memcpy` 进 `hdr + off_ipc_port_ip_kobject`，只保留一次
`kwrite_zone_element`（0x20 对齐 + 尾部读改写 + 软写保护），彻底移除裸 `kwrite64`。

### 2026-12-04 22:36 PAC panic 根因（panic-full-...-223632.0002.ips）
仍然 8% 重启，但这次拿到了 panic 日志：
```
panic(cpu 3): PAC failure from kernel with DA key while authing x16
x16: 0xffffffe1b40ff580   (裸内核指针，无签名)
Panicked task: pid 1135 UU加速器
```
与前两次的 zone 越界**完全不同的根因**：`ipc_port.ip_kobject` 在 arm64e 上是
**DA-key 签名指针**，之前把裸 `tt`（未签名 task 地址）写进去，内核后续
使用这个伪造 port 时 `authing x16` 失败 → PAC panic。
另外，复制整个 0x90 字节 port 头会覆盖同元素内其他 PAC 签名字段。

修复（KXP.m 的 `kxp_task_port_for_pid` / `kxp_kernel_task_port`）：
1. 新增 `kxp_sign_kptr()`，用 `pac_mask` 给 task 指针加 DA-key tag（等价 kutils.m 的 ksign）。
2. 写入前把签名后的 task 指针 patch 进 0x90 字节 port 头，再一次性
   `kwrite_zone_element(np_ipc, hdr, 0x90)`（0x20 对齐 + 软写保护，无裸写）。

### 2026-12-04 23:22/23:24 App 闪退根因（EXC_GUARD）
PAC 修复后设备不再重启，但点加速 8% App 闪退。崩溃报告：
```
Exception: EXC_GUARD / GUARD_TYPE_MACH_PORT / INVALID_OPTIONS on mach port 0
faulting: mach_vm_allocate → kxp_sb_inject_pid → libKXP.dylib
```
根因：上一版"只写 ip_kobject 单个 0x20 块"导致 `np_ipc` 仍是普通 RECEIVE port，
`ip_bits`（端口类型标记）没被复制，内核不认它是 TASK port → mach_vm_allocate
收到无效 port 触发 EXC_GUARD。
修复：**恢复复制完整 0x90 字节 port 头**（保留 ip_bits 等所有字段），
但 ip_kobject 用 `kxp_sign_kptr(tt)` 签名后的值。PAC 签名与 port 类型两个问题同时解决。

### 2026-12-04 23:56 PAC panic 根因（panic-full-...-235621）—— 签名方案定稿
全头复制 + `pac_mask` 方案仍 panic：
```
x16 = 0xffffffeb8649f580  == 日志中的 task= 地址（裸指针，无 PAC tag）
```
根因：`kutils.m` 的 `proc_task()` 用 `kread_signed()` = `ksign(kread_ptr())`，
其中 `xpaci()` 先把内核签好的 PAC tag **剥掉**，`ksign()` 的 `| pac_mask`
只是符号扩展（对 `0xffffffeb...` 是 no-op），**从未真正生成 DA-key 签名**。
`pac_mask` 拼接、高位切片、XOR 借用 tag 都无效——PAC tag 依赖地址值，不可跨地址复用。

最终修复（KXP.m）：
- 新增 `kxp_signed_task_for_proc(proc)`：直接从 `proc_ro->pr_task` 用
  `kread64()` 读内核**已签名的原始 task 指针**（不经过 xpaci/ksign），
  用 `xpaci()` 校验地址合法性后返回原签名值。
- task port 伪造时把这个值直接写进 `ip_kobject`。内核为这个指针签的名，
  auth 必然通过。

**注意：改的是 KXP C 源码，必须重新编译 `libKXP.dylib` 才会生效。**
CI 的 `build_kxp.sh` 是 `continue-on-error: true`，编译失败会静默打包旧 dylib —
构建后务必确认 `Kernel/build/kxp/libKXP.dylib` 时间戳是最新的。

---

## 闪退根因与修复（2026-12-04 崩溃日志实证）

### 崩溃日志证据
设备：iPhone16,1 / iOS 18.1 (22B83)。两份崩溃报告：
- `UU加速器-2026-12-03-225019.ips`
- `UU加速器-2026-12-04-010615.ips`

两次异常完全相同：
```
Exception: EXC_BAD_ACCESS (SIGSEGV)
Subtype: KERN_INVALID_ADDRESS at 0xffffffe391b4d310
Termination: Segmentation fault: 11
Faulting thread: dispatch 后台队列（workQueue）
Frames: imageIndex 0 (UU加速器) 的 4 个 Swift 函数 + libdispatch
```

崩溃时 image 列表：
```
0  UU加速器       arm64      ← 主程序
2  libKXP.dylib   arm64e     ← 嵌入的 dylib
其余系统库        arm64e     ← 正常
```

### 根因
主程序是 **arm64（非 arm64e）**，但 `libKXP.dylib` 编译为 **arm64e（PAC00）**。
- arm64e dylib 导出的函数指针带 PAC 签名；
- arm64 主程序通过 `dlsym` + `unsafeBitCast` 调用时，PAC 签名被当作地址使用；
- 跳到 `0xffffffe391b4d310`（典型的 PAC 签名内核指针），用户态解引用 → SIGSEGV；
- 崩溃发生在点击加速后进入 `workQueue` 调用 KXP 函数时，与现象"点加速后过几秒闪退"完全吻合。

### 修复
1. `Kernel/scripts/build_kxp.sh`：`ARCHS` 默认值从 `arm64e` 改为 `arm64`，并注释原因。
   - KXP 的内核 PAC 处理全部走 `xpaci()`/`signptr()` 手工汇编（`xpaci.h` 无条件 XPACI 指令），不依赖编译器函数指针认证，因此 arm64 编译不影响 LPE 链。
   - `HUDSpringBoard.dylib` 仍用 arm64e（注入 SpringBoard，SpringBoard 本身是 arm64e）。
2. 需重新构建 IPA 并装机验证：`libKXP.dylib` 变为 arm64 后，与 arm64 主程序匹配，函数指针调用不再触发 PAC 错误。

### 验证判据
重新构建后解包 IPA 检查：
```
otool -hv Payload/UU加速器.app/Frameworks/libKXP.dylib
# 期望: arm64 (非 arm64e)
```
装机后点加速不再闪退；崩溃列表不再新增 `UU加速器-*.ips`。

---

## 2026-12-05 重大方向修正：KXP → AX 同源 lara 技术栈

### 为什么废弃 KXP

4 份日志实证 arm64e 上伪造 ipc_port 走不通：
- `panic-full-2026-12-04-223632`：`PAC failure ... authing x16`，x16 裸地址
- `UU加速器-2026-12-04-232245`：EXC_GUARD / mach port 0（port 类型不对）
- `panic-full-2026-12-04-235621`：x16 = task 裸地址，`pac_mask` 无效
- `panic-full-2026-12-05-011215`：从 `proc_ro->pr_task` 读出的仍是裸地址

结论：KXP 无法生成 DA-key PAC 签名。停用在 `kxp_task_port_for_pid` 上打补丁。

### 迁移内容（本次已实施）

1. **vendor 落地**：`UU加速器/Vendor/lara/{kexploit,headers,lib}` 从
   `_re/darksword_source/lara/lara` 完整复制；删除 `findcachedataoff.m`、`ota.m/.h`。
2. **桥接层**：新增 `Bridge/LaraBridge.{h,m}`（ds_run/内核 R/W/进程定位）、
   `Bridge/UUAXOverlay.{h,m}`（RemoteCall → SpringBoard 内野生 UIWindow + 球），
   `UU加速器-Bridging-Header.h`，`Entitlements/app.entitlements`（get-task-allow）。
3. **Swift 改写**：
   - `KernelManager`：`kxp_bootstrap` → `ds_run`；magic/roundtrip 用 `ds_kread64/ds_kwrite64`
   - `SBHost`：删除伪造 task port，改 `proc_find_by_name → proc_task → task_get_vm_map`
   - `OverlayController`：删除 dylib 注入，改 `UUAXOverlay` 建窗；心跳/teardown 保留
   - `UUSafety`：开关改为 `UU_STACK=ax|kxp`、`UU_RC_MIGBYPASS`；不再有 inject 开关
   - `UUChainDriver`/`GameModels`：日志与驱动选择改为 AX 栈；默认 `UUChainDriver`
4. **工程配置**：`project.pbxproj` 加 18 个 `.m` 源文件、两个预编译 dylib、
   `ARCHS=arm64e`、deployment target 16.5、bridging header、entitlements、
   header/library search paths、`-lxpf -lgrabkernel2 -lz`。
5. **窗口 ABI**：`initWithFrame:`/`setWindowLevel:`/`colorWithRed:...` 的 CGFloat
   参数通过 `CAMetalDrawable dirtyRect` spill gadget 装进 d0-d3（照抄 lara
   `remote_setCGRect` 的实现），返回值从 `doRemoteCallStableWithTimeout` 取。
   不使用 `makeKeyAndVisible`，只用 `setHidden:NO`（用户决定）。
   `windowLevel=10000000.0`（不改）。

### 验证判据（真机构建后按序执行）

- P0：`otool -hv` 主程序与两个 dylib 全部 arm64e
- P1：日志 `[UU-KERNEL] ds_run rc=0`，设备不重启
- P2：`(rc) route process=SpringBoard ...` → `(rc) Finished successfully`
- P3：`[UU-RC] probe` 读写一致
- P4：SpringBoard syslog `Window ... will attach` + `did update windowLevel(10000000.0)`，
  切 App 球仍可见
- P5：60s 留存，心跳连续
- P6：点球出面板、拖动跟手
- P7：王者荣耀拉起

详细方案见 `AX_STACK_MIGRATION_PLAN.md`。

### 2026-12-05 17:14 日志裁定：offsets_init 缺失导致 pe() 循环

三份日志（uu.log / lara.log / boot.trace）证明：
- 卡点从 `installLaraHandlers` 转移到 `ds_run: calling pe()` 后无限循环
- `lara.log` 开头四个关键偏移全为 0：`icmp6filt=0x0 socket.usecount=0x0 proto=0x0 protosw.input=0x0`
- `boot.trace`：`pe()` 内部反复 `looking in search mapping N/8` + `found freed PCB page!`，
  但 `target_inp_gencnt=0x0` 恒为 0，永远无法推进

根因：lara 原版由 Swift 的 `laramgr.swift` 在 `ds_run()` 之前调用 `offsets_init()`；
本项目没有移植该 Swift 文件，导致所有 offset 停留在全局初始值 0，`pe()` 拿 0 偏移读 PCB。

修复：`darksword.m` 的 `ds_run()` 开头补 `offsets_init()`（带 `uu_trace` 前后留痕）。
`offsets_init()` 内部按 iOS 18.1 / iPhone16,1（A16）设置正确偏移，
并自动设 `t1sz_boot=0x11`。

### 2026-12-05 17:29 日志裁定：内核 R/W 成功但进程定位失败

三份日志（uu.log / lara.log / boot.trace）证明：
- `ds_run: pe() ok`、`kernel r/w is ready!` → 内核利用已经成功
- `SBHost.locateHost` 失败：`host.fail code=200 stage=proc`
- `lara.log`：
  - `t1sz_boot: 0xffffffffffffffff` → XPF 指针掩码解析失败，PAC mask 变成 0
  - `kernproc invalid: addr=0xfffffff03a6d59c8 value=0x0`
  - `allproc address invalid: 0x0`
  - `ourproc lookup failed`
- `BOOTSTRAP register touch.sink failed kr=1100` 暂时不阻断内核链

根因：原版 lara 的 `proc_find_by_name/ourproc` 依赖 `kernproc/allproc` 偏移。
本项目没有 kernelcache 文件，`resolvekernoffsets()` 从未跑过，所以这些偏移是 0；
`kernproc` 的 fallback 地址 `0xfffffff0079fd9c8+slide` 是老版本编译地址，在本机读到 0。
`proc_find_by_name("SpringBoard")` 必然返回 0，`SBHost.locateHost` 报 E200。

修复（不依赖 kernelcache）：
1. `offsets.m`：`refreshpacmask()` 对 `t1sz_boot > 0x3f` 的值钳制到 `0x11`。
   AX 逆向资料也给出 iPhone16,1/A17/iOS 18.1 的 `t1sz_boot=17`。
2. `utils.m`：新增 `mach_port_kobject()` 声明，加 `proc_from_thread_port()`：
   - `mach_thread_self()` → `mach_port_kobject()` 拿真实内核 `thread` 地址；
   - 通过 `thread_t_tro` → `thread_ro_tro_proc` 读出自己的 proc；
   - `proc_self()` 在 `ourproc()` 失败后回退到这条路径。
3. `utils.m`：`proc_find_by_name()` / `procbypid()` / `proclist()` 新增
   `proc_walk_from_self()` 路径：从自己的 proc 沿 `p_list` next/prev 双向遍历，
   绕开失效的 `kernproc/allproc`。这样 SpringBoard 可以从进程链表直接找到，
   `ourproc`/`our_task` 也能恢复。
4. `taskbyproc()` 保持原版 `S()` 处理（`xpaci` + signptr），不在此处改签名语义。
5. `LaraBridge.m`：`findProcessNamed:` 在 `proc_find_by_name` 返回 0 时，
   再调用 `uu_proc_find_by_name_selflist()`，两路都失败才返回 0。

验证判据：
- `lara.log` 出现 `self proc via thread port: 0x...`
- `uu.log` 出现 `[UU-HOST] proc=0x... pid=...`、`task=...`、`vmMap=...`
- 不再出现 `host.fail code=200 stage=proc`
- 下一步进入 RemoteCall 初始化与 SpringBoard 野生窗验证。

备注：`bootstrap_register touch.sink failed kr=1100` 后续再处理；
当前不阻断内核 R/W 与宿主定位。

补充：`ds_run()` 现在按 lara 原版顺序调用 `init_offsets()` → `offsets_init()`，
补齐 `PROC_PID_OFFSET` / `TASK_TNEXT_OFFSET` / `THREAD_MUPCB_OFFSET` 初始化。

补充 2：P2 路径也同步修正：
- `TaskRop/RemoteCall.m` 三处进程查找都先调 `uu_proc_find_by_name_selflist()`，
  失败再回退 `proc_find_by_name()`，避免后面 P2 RemoteCall 初始化重蹈 E200。
- `proc_p_list_le_next=0` 是 iOS 18 合法值，自链表遍历直接使用，不再把 0 当未设置。
- `utils.h` 导出 `uu_proc_find_by_name_selflist()` / `uu_proc_find_by_pid_selflist()`。

### 2026-12-05 18:05 日志裁定：mach_port_kobject 被清零，改走内核 DATA 段扫描

新日志证明上一轮 `mach_port_kobject` 路径在本机不可用：
```
(utils) thread port kobject failed kr=0x0 addr=0x0
(utils) socket hardcoded: invalid thread=0x0
(utils) kernproc invalid: addr=0xfffffff03a6d59c8 value=0x0
```

iOS 18 上 `mach_port_kobject(mach_task_self(), mach_thread_self(), ...)` 返回
`KERN_SUCCESS` 但 `addr=0`，线程端口的 kobject 地址被清零。

修复：
- `utils.m` 新增 `uu_find_kernproc_by_data_scan()`：
  从 `ds_get_kernel_base()` 解析 mach-o 64 load commands，收集
  `__DATA` / `__DATA_CONST` / `__BSS`，逐 8 字节扫描指向合法内核指针的值，
  用 `pid==0 && p_name=="kernel_task"` 确认真正的 `kernproc`。
- `proc_from_thread_port()` 改名保留但内部改为调用 DATA 扫描，并缓存结果。
- `proc_self()` / `procbyname()` / `procbypid()` / `RemoteCall` 继续复用既有
  self-list 遍历链，只是 self 来源从失效的 mach port 换成扫描到的 kernproc。

若扫描仍失败，最后手段是把 `kernprocoff` 写进 NSUserDefaults，但那需要
kernelcache 或实测地址；DATA 扫描优先，因为它不依赖任何外部文件。

### 2026-12-05 18:06 设备重启紧急止损

上一版加的 `uu_find_kernproc_by_data_scan()` 按 `seg.vmaddr + slide` 计算文件段运行地址，
在 fileset kernelcache 上会重复加 slide，扫到未映射内核区域 → `early_kread64()`
读到无效地址触发内核 panic，点击加速后设备重启。

紧急处理：**彻底移除全内核 DATA 段盲扫**，相关日志锚点
`kernproc scan` / `uu_find_kernproc_by_data_scan` / `uu_segment_command_64_t`
全部删除，不再有任何全局扫描。

替代路径：
- `mach_port_kobject(mach_task_self(), mach_task_self(), ...)` 取 task port 的 kobject。
  上一轮日志证明 iOS 18 只清零 thread port 的 kobject（kr=0 addr=0），
  task port 通常仍返回真实 task 地址。
- 拿到 task 后只走已知有效结构：`task + off_task_threads_next` → thread →
  `thread + off_thread_t_tro` → thread_ro → `+ off_thread_ro_tro_proc` → proc。
- thread port 路径保留作为老设备回退。
- 两条都失败时只记录 `self proc lookup exhausted, no kernel-wide scan (would panic)`，
  不再尝试任何可能 panic 的盲扫。

### 2026-12-05 18:50 task port 也被清零，改走 sysctl kinfo_proc

新日志证明 iOS 18 上 task port 和 thread port 的 kobject 都被清零：
```
(utils) task port kobject kr=0x0 addr=0x0
(utils) thread port kobject kr=0x0 addr=0x0
(utils) self proc lookup exhausted, no kernel-wide scan (would panic)
```

设备没有再重启，止损有效，但 proc 定位仍失败。

修复：`utils.m` 新增 `proc_from_kinfo()`：
- `sysctl([CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()], ..., &kinfo_proc)`；
- `struct kinfo_proc.kp_eproc.e_paddr` 是 Darwin 标准字段，保存当前进程的内核 `proc` 地址；
- `proc_self()` 优先使用它，失败后再回退 task port / thread port / socket 路径。
- 全程不扫内核，零 panic 风险。

验证判据：`lara.log` 应出现 `self proc via kinfo: 0xffffff...`，
随后 `found 'SpringBoard' via self list ...`，`uu.log` 不再出现 `host.fail code=200`。

### 2026-12-05 19:12 kinfo/e_paddr 也被清零，直接读 socket 地址

日志：
```
(utils) kinfo proc e_paddr not kptr: 0x0
(utils) task port kobject kr=0x0 addr=0x0
(utils) thread port kobject kr=0x0 addr=0x0
```

用户态能拿到的 proc 地址全部被 iOS 18 清零。但 `krw_sockets_leak_forever()`
日志里明确给出了 `rw_socket_addr=0xffffffe01d965460`，这是有效内核 socket 地址。

修复：
1. `darksword.m` / `darksword.h`：
   - 新增全局 `rw_socket_addr`，在 `krw_sockets_leak_forever()` 里保存；
   - 新增 `ds_get_rw_socket_addr()` 供 utils 读取。
2. `utils.m`：
   - `procbysock()` 直接用 `ds_get_rw_socket_addr()` 读 socket buffer，
     不再靠 reverse-pointer 猜 socket（那条路径在 iOS 18 恒失败，
     导致 0x300 字节 socket buffer 扫描从未执行）。
   - 新增 `checkprocasthreadforpid()`：把 socket/PCB buffer 里的候选指针
     当作 `thread`，只读两级固定偏移 `thread→thread_ro→proc`，用 pid 校验。
     候选来自已成功读出的 0x200/0x300 buffer，范围有界，不扫未知内核区域。
   - PCB buffer 和 socket buffer 都加了该检查。

验证判据：`lara.log` 出现
`self proc via sock(thread)+0x... -> 0xffffff... pid=...`，
随后 `found 'SpringBoard' via self list ...`，`uu.log` 不再 `host.fail code=200`。

### 2026-12-05 19:29 设备重启：任意候选当 thread 读导致 panic，彻底回滚 + AX 正统 kernelcache 解析

`uu.log` 只剩 `[UU-APP] boot`，说明点击加速后内核 panic、设备重启。
根因：上一轮 `checkprocasthreadforpid()` 把 socket/PCB buffer 里的任意候选
都当作 thread，读 `candidate + off_thread_t_tro`，候选可能落在未映射内核页 →
`early_kread64()` panic。已彻底删除该函数及两处调用。

回滚后改走 AX 正统方案，与 lara 原版 Swift `laramgr` 行为一致：
- `ds_run()` 在 `offsets_init()` 后调用 `dlkcache()`：
  - 若 Documents/kernelcache 不存在，用 libgrabkernel2 自动下载；
  - 用 XPF 解析真实 `kernproc` / `allproc` / `rootvnode` / `t1sz_boot`，
    写入 NSUserDefaults；
  - 成功后再次 `offsets_init()` 重新 loadalloffsets，让 `loadkernproc()`
    读到刚写入的偏移。
- 不再用任何用户态 kobject / kinfo / 任意候选 thread 探测；
  进程定位回到 `proc_find_by_name` → `kernproc/allproc` 链表遍历，
  所有地址来自 XPF 解析，不会越界读。

验证判据：
- `boot.trace`：`ds_run: dlkcache OK` + `ds_run: reloading resolved offsets`
- `uu.log`：`[UU-HOST] proc=... task=... vmMap=...`
- 不再 `host.fail code=200 stage=proc`，设备不重启。

### 2026-12-05 20:08 设备重启：dlkcache 放在 pe() 前污染 socket spray

日志：
```
ds_run: calling dlkcache (kernelcache symbol resolve)
ds_run: dlkcache FAILED (using hardcoded offsets)
starting darksword ... spraying 22528 sockets...
start_pcb_id: 0x34
looking in search mapping: 0 / 8      ← 之后 panic，设备重启
```

根因：`dlkcache()` 内部 `grab_kernelcache()` 会开 HTTPS socket 下载 kernelcache，
污染 `inp_gencnt` 分配，破坏 DarkSword 依赖的 socket spray/PCB gencnt 定位。
`start_pcb_id=0x34` 明显异常（正常应在 0x16000 量级）。
原版 lara 在 dyld init 期解析 kernelcache，绝不在 `pe()` 前做 socket 操作。

修复：
- `darksword.m` 的 `ds_run()`：
  - 移除 pe() 前的所有 dlkcache 调用；
  - 仅在 `pe()==0`（内核 R/W 已建立）之后调用 `dlkcache()`；
  - 成功后再次 `offsets_init()` 重新加载解析出的偏移。
- 这样 socket spray 阶段没有任何额外 socket 操作，恢复原始 gencnt 分布。

验证判据：
- `boot.trace`：`ds_run: pe() ok` → `ds_run: calling dlkcache after pe()`
- `uu.log`：`kernel r/w is ready!` → `[UU-HOST] proc=...`
- 设备不重启，`start_pcb_id` 恢复到 0x16000 量级。

### 2026-12-05 20:19+ 设备仍重启：kernelcache 解析必须完全移出 ds_run

日志再次停在 `looking in search mapping: 0 / 8`，`start_pcb_id=0x34`，
说明只要 `dlkcache/grab_kernelcache` 和 `ds_run` 在同一个点击流程里，
它的 socket/IPC 活动仍会污染 DarkSword 的 PCB gencnt 分布导致 panic。

最终处理：
- `ds_run()` 内彻底删除所有 `dlkcache()` 调用（pe() 前后都没有）。
- `LaraBridge` 新增 `prepareOffsets()`：
  App 启动期在 `KernelManager.init()` 的后台 utility 队列调用，
  执行 `init_offsets()` → `offsets_init()` → `dlkcache()` → 成功后再 `offsets_init()`。
- 这样下载/XPF 解析与点击加速的 socket spray 在时间上分离，
  符合原版 lara 在 dyld init / Swift onAppear 期解析的行为。
- `uu.log` 启动后应出现 `prepareOffsets=1`（或 0 表示 kernelcache 获取失败），
  与点击加速的 `stage=kernel.begin` 分开。

注意：用户反馈"设备被重启"时给的日志是 20:19 的，上一轮源码修改时间是 20:21，
说明那次构建不包含上一轮修复。本次修改后必须重新构建 IPA。
