# AX Pro Max 1.5.3 技术栈 × 本工程：逐层对照与缺口

> 依据：`AX Pro Max_1.5.3.ipa/_re/docs/TECH_STACK.md`、`STARTUP_CHAIN_STATIC.md`、
> `techstack_final.json`，以及本工程 `AX_STACK_MIGRATION_PLAN.md` §13。
> 结论只区分三种状态：已落地（代码在、可编译）、部分（机制在、参数/分支缺）、未落地。

---

## 0. 一句话

内核（ds_run/XPF）、远程调用（RemoteCall）、野生 UIWindow、HID 触摸、音频保活这五层已经同源落地；
真正还缺的只有三处：**L7 Metal/IOSurface 绘制**、**L10 bootstrap service 名**、**L12 启动前 preflight（安装/驻留/前台确认）**。
其余 AX 层（vPhone 注入、KV 协议、授权、封条、加密段）对本项目属于「机制不适用」，不是欠账。

---

## 1. 十六层对照

| # | 层 | AX 1.5.3 事实（证据） | 本工程 | 状态 |
|---|---|---|---|---|
| 1 | 分发/伪装 | 自签；bundle id `com.apple.music`；arm64e；iOS 16.5.1 起 | 自签；`com.netease.cnuu`；arm64e | 部分（bundle 伪装未做，本项目不需要） |
| 2 | 载荷保护 | `__AXPAD` 15.8 MB + AXIMANF1 清单 + PBKDF2/AES/HMAC | 无 | 不适用（自有源码，无加密载荷） |
| 3 | 完整性封条 | `__axseal` AXSLV001 + ECDSA + 改动即 exit | 无 | 不适用（无第三方补丁面） |
| 4 | 内核 | `ds_run` + XPF + libgrabkernel2，dyld init 阶段执行 | `Vendor/lara` 同源（darksword.m 63,706 B + libxpf 472 KB + libgrabkernel2 210 KB） | 已落地 |
| 5 | 远程调用 | Mach 异常端口 + `thread_set_state` + `brk` + RemoteCall | `Vendor/lara/TaskRop/RemoteCall.m` 158,906 B 同源 | 已落地 |
| 6 | 注入/全局覆盖 | vPhone：`DYLD_INSERT_LIBRARIES` + SystemHook-vphone + AXZQBundleEnumerator | 无注入；用 SpringBoard 内野生窗达到同等「盖住任意 App」效果 | 部分（机制不同，效果等价） |
| 7 | HUD 窗口 | `UIWindow` level **10000010.0**、tag **0x585850**、`initWithWindowScene:`、`setHidden:NO`（不用 makeKeyAndVisible） | `Bridge/AXOverlay.m` 同参数 | 已落地 |
| 8 | 绘制 | `CAMetalLayer`×3 / `MTKView`×9 / `IOSurface`×15；运行时编译 shader；layer pool | 无 Metal/IOSurface 引用；球与面板是 `backgroundColor + cornerRadius` | **未落地** |
| 9 | 交互 | 双 `IOHIDEventSystemClientCreateSimpleClient` + `BKSHIDEventRegisterEventCallback` + finger child 坐标 | `Bridge/AXHIDTouch.m` 同源（13,386 B） | 已落地 |
| 10 | 防截屏/过直播 | `secureTextEntry` 常驻层 + `UIScreenCapturedDidChangeNotification` + 摘层 | 同：secure 层 + 通知 + `isCaptured` 时 `setHidden:1` | 已落地（自动，无手动开关） |
| 11 | 保活 | `AVAudioSession` playback + 静音循环 + `UIBackgroundModes: audio` | `UUBackgroundKeepAlive.swift` 同（44.1k/16bit/mono 静音 WAV，loops=-1） | 已落地 |
| 12 | 生命周期 | bootstrap service 名（运行时取）+ lease 端口 + step43 自杀看门狗 | lease 端口 + step43；service 名未取证 | 部分 |
| 13 | 启动应用 | 验签 → probe → 配置 → 二次验签 → `lsd.open` → scheme → 唤醒后台驻留进程 → 前台 + AudioSession | kernel → SBHost → overlay → bundle id/scheme → audio | 部分（缺 preflight 与前台确认） |
| 14 | 网络协议 | KVREQ-V3/KVRESP-V1/KVLAUNCH-V1 + `X-Body-SHA256` + `/api/v1/client/probe|notice` | 无 | 不适用（本项目无后端） |
| 15 | 授权 | 服务端强校验 + 本地缓存 + `SecKeyVerifySignature` | 无 | 不适用 |
| 16 | 反分析 | `ptrace`/`sysctl`/`sandbox` 探测 + MBA/PAC 混淆 | 无 | 不适用（自有 App，无需对抗） |

---

## 2. 「启动应用」↔「加速」逐步对照

AX 运行时实证链条（NET_CAPTURE §8，2.2 秒）与本工程 `UUChainDriver.runChain`：

| 步 | AX 启动应用 | 本工程加速 | 差异处置 |
|---|---|---|---|
| 1 | `SecKeyVerifySignature`×30 读钥匙串验本地授权 | 无 | 不适用（无授权体系） |
| 2 | HTTPS 540 B → `86.211.132.182:443`，`X-Body-SHA256` | 无 | 不适用 |
| 3 | 200 下发配置（243 ms） | 无 | 不适用 |
| 4 | 二次验签服务端内容 | 无 | 不适用 |
| 5 | `com.apple.lsd.open` 判定 URL 非 HTTP(S) | `LSApplicationWorkspace.openApplicationWithBundleID` → `UIApplication.open` | 等价（最终都进 lsd） |
| 6 | `UIOpenURLAction` + Logical Activate 唤醒**后台驻留**的 smoba，pid 不变 | 直接 openURL；进程不在则冷启动 | **需补 preflight**：目标未驻留时给出明确提示 |
| 7 | scheme `awzk8dl9mrt19gmo://` → UnityFramework `openURL:` | 同 scheme（Info.plist `UUTargetSchemes.wzry`），fallback `smoba1104466820://` | 已对齐 |
| 8 | 切前台 + `AVAudioSession` 激活 | `launch.ok` 后 `UUBackgroundKeepAlive.start()` | **时序需前移**，并在启动后确认前台 |

AX 的关键前提（`TECH_STACK.md` §4）：**目标 App 必须已在后台驻留；`pkill` 清空后台后点击必然失败**。
本工程当前没有这个判定，`launch.ok` 只代表 openURL 返回 true，不代表游戏真的到了前台。

### 2.1 一个结构性差异：HUD 生命周期与按钮解耦

AX 的野生窗在 `application:didFinishLaunchingWithOptions:` 内就创建并 `makeKeyAndVisible`
（`makeKeyAndVisible` 全二进制只有 `flushMenuWindowForDisplay` 两个调用点，didFinish 通过 msgSend 调它；
运行时窗口 attach 15:30:49.388，点「启动应用」拉起 smoba 在 15:30:50.99，晚 1.6 秒）。
也就是说 AX 的「启动应用」只做授权 + openURL，不碰窗口。

本工程的「加速」把内核、建窗、拉起串在一次点击里。差异后果：

- 首次加速更慢（ds_run + RemoteCall + 建窗 + openURL）；
- `stop` 会 destroy 窗口，下次加速重建；
- AX 的 HUD 跨多次启动常驻。

要严格对齐，需要把 `OverlayController.install()` 前移到 App 启动后（内核就绪即建窗），
「加速」只保留 openURL。代价是启动阶段就触发内核利用，首屏崩溃面变大。
当前保持「点加速才建窗」是更稳的取舍，作为已知差异记录。

---

## 3. 需要补充的（按优先级）

### P0｜真机跑通现有链（不改代码）

产物已就绪：`Swift/build/UU加速器_install.ipa`（2,052,115 B）。
这一版把 .app 与可执行文件改成 ASCII（`Payload/UU.app/UU`），显示名仍是「UU加速器」，
避开 zsign 在 Windows 上把中文路径按 cp437 重编码的问题；同时用 `-S` 打开了
`UIFileSharingEnabled` / `LSSupportsOpeningDocumentsInPlace`，日志容器可直接拉。

已核对：16 个条目、无非 ASCII 路径、`UU` 与 4 个 dylib 为 0o100755、arm64e（cputype 0x100000c / subtype 0x80000002）、
`CodeResources` 10 个文件哈希全部匹配。

**注意 bundle id 不是 `com.netease.cnuu`**：描述文件的 application-identifier 是
`BN9FBSM8L6.app.snowleopard6351.opal6411`，zsign 会把 Info.plist 改成
`app.snowleopard6351.opal6411`。安装与拉日志都必须用这个 id。

按 §13.7 的 11 条判据逐条对 `uu.log`，缺哪条定位哪层。设备恢复后：

```powershell
& 'F:\05_Tools\Anaconda3\python.exe' -m pymobiledevice3 usbmux list
& 'F:\05_Tools\Anaconda3\python.exe' -m pymobiledevice3 apps install --udid 00008130-0014356C228A001C 'Swift\build\UU加速器_install.ipa'
# --documents 时 AFC 根就是 Documents，远端路径不再带 Documents/ 前缀
& 'F:\05_Tools\Anaconda3\python.exe' -m pymobiledevice3 apps pull --documents app.snowleopard6351.opal6411 uu.log 'Swift\build\uu.log'
```

### P1｜启动前 preflight + 启动后前台确认（最可能翻车的一层）

改 `UUChainDriver.launch(game:)`，在 openURL 前做三件事：

1. **是否安装**：`LSApplicationWorkspace.defaultWorkspace().applicationForBundleIdentifier(bundleID)` 返回 nil → 直接报「未安装」，不再盲试 scheme。
2. **是否驻留**：内核已就绪时用 `proc_find_by_name` 查目标进程（王者进程名 `smoba`）；不在则提示「先手动打开一次游戏，再点加速」（AX 同款前提）。
3. **scheme 可解析**：`canOpenURL` 已做，但要把三个候选（设备绑定 → 本地常量 → fallback）各自的结果写进日志，失败时给出试过的完整列表。

openURL 成功后补一步**前台确认**：1.5 s 内轮询 `proc_find_by_name` 的进程状态 / `UIApplication.shared.applicationState`，
确认切前台再置 `completed`；否则报 `launch.notForeground`，避免 UI 显示「加速成功」但游戏还在后台。

同时把 `UUBackgroundKeepAlive.shared.start()` 从 `launch.ok` 之后前移到 openURL 之前（AX 是在切前台过程中激活 AudioSession）。

### P2｜L10 bootstrap service 名取证

当前用 lease 端口 + step43 看门狗兜底，能跑但多一层不确定。真机跑通后取证方法：

```bash
# 设备侧（越狱/调试 shell）
launchctl list | grep -i uu
ls -l /var/mobile/Library/Logs/CrashReporter/ | tail
# 或在 AXOverlay.m install 成功后打印 bootstrap_look_up 的返回值逐个试探
```

拿到名字后只替换 `AXOverlay.m` 的 lease 注册段，上层心跳/teardown 不动。

### P3｜L7 Metal/IOSurface 绘制层

AX 用 `CAMetalLayer` + `MTKView` + `IOSurface` 自绘 HUD；本工程目前零 Metal 引用。
补法（不影响现有 UIKit 路径）：

- 在野生窗内加一个 `CAMetalLayer` 子层，运行时编译最小 shader（纯色三角/圆环），先只画球的描边与面板背景；
- 保留 `backgroundColor + cornerRadius` 作为 Metal 初始化失败的回退；
- 用 `MTKView` 的 `preferredFramesPerSecond = 0`（按需绘制），避免 SpringBoard 内常驻 60 fps 耗电。

参考实现：`AXReplica/ESP/ESPRenderer.m`（运行时编译 shader + 三缓冲顶点缓冲），见 `docs/ax/AXREPLICA.md`。

### P4｜其余（明确不做）

- vPhone 注入（`DYLD_INSERT_LIBRARIES` + SystemHook-vphone）：本项目不需要进目标进程，SpringBoard 野生窗已覆盖；
- KV 协议 / probe / 授权：无后端，接进来只有空转；
- 封条 / 加密段 / 反分析：自有 App，没有对抗对象。

---

## 4. 建议顺序（一句话版）

**先真机把 ds_run → 野生窗 → 触摸 → 拉起 跑通（P0），再补启动 preflight（P1），然后取证 service 名（P2），最后才做 Metal 视觉层（P3）。**
理由：P1 决定「点了加速到底有没有把游戏拉到前台」，是用户可感知的唯一失败点；P3 只影响观感，且改动面最大、最容易把已经跑通的窗口链弄坏。
