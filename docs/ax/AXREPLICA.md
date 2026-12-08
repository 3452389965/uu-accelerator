# AXReplica 仓库可用性评估

> 仓库：https://github.com/12306-qqq/AXReplica
> 本地：`.tmp_axreplica/src/AXReplica-main`（58,021 B zip，25 个源文件）
> 定位：作者对 AX Pro **1.4.9** 的二进制逆向结论重建的「教学框架」，内核层需要外接漏洞实现。

---

## 0. 一句话

**没有任何可直接使用的游戏数据。** 能用的只有绘制层（`ESPRenderer.m`）和窗口层（`ESPOverlay.m`）的写法；
内核层、进程层、游戏偏移层都是壳，按仓库原样编译运行会在第一处 `KRWInit` / `ProcFindByName` 失败。

---

## 1. 仓库构成

| 目录/文件 | 大小 | 性质 |
|---|---:|---|
| `Kernel/KRW.c/.h` | 3,368 / 3,445 B | 内核读写抽象 + 偏移表（硬编码猜测值） |
| `Kernel/ProcFinder.c/.h` | 4,995 / 1,528 B | allproc 链表遍历 |
| `Kernel/MemoryReader.c/.h` | 6,847 / 2,623 B | ARM64 页表遍历（跨进程读） |
| `Kernel/clearsword_bridge.c` | 3,337 B | ClearSword 弱符号桥接 |
| `Game/GameOffsets.c/.h` | 11,294 / 3,355 B | 游戏对象扫描（占位实现） |
| `ESP/ESPRenderer.m` | 12,846 B | Metal 线段渲染器（真实实现） |
| `ESP/ESPOverlay.m` | 6,111 B | 应用内透明窗（真实实现） |
| `ESP/ESPMath.h` | 3,550 B | 世界坐标 → 屏幕坐标 |
| `Controller/ESPController.m` | 6,788 B | 主循环 |
| `build.sh` / `project.yml` / `.github/workflows/build.yml` | 3,157 / 4,391 / 8,613 B | xcodegen + CI |

---

## 2. 不能用的部分（逐条证据）

### 2.1 游戏数据：零

`GameOffsets.c` 里所有实体偏移都是占位常量，源码自己写着「需按版本校准」：

```c
if (!g_off.ent_world_pos) g_off.ent_world_pos = 0x88;   // ← 需按版本校准
if (!g_off.ent_hp)        g_off.ent_hp        = 0x2C;
if (!g_off.ent_hp_max)    g_off.ent_hp_max    = 0x30;
if (!g_off.ent_team)      g_off.ent_team      = 0x1C;
```

模块基址扫描的 `modNames[]` 循环体是空的：

```c
for (int i = 0; modNames[i]; i++) {
    (void)modNames[i];      // 没有实现
}
```

摄像机是「扫到像 4×4 投影矩阵就当前 16 个候选」，实体列表偏移全部靠 `0x88/0x2C/0x30` 这类默认值。
**对王者荣耀（smoba）没有任何一个经过验证的偏移**，接进本项目只会读到垃圾。

### 2.2 内核层：初始化即失败

`KRW.c:setup_offsets()` 给的是 iOS 17 参考值（`proc_p_comm = 0x2BD`、`task_itk_space = 0x2E0`），
且 `KRWInit()` 明确把 `allproc` 留空：

```c
g_off.kernel_base  = 0;
g_off.kernel_slide = 0;
// allproc 从未赋值
```

`ProcFindByName()` 第一行就检查：

```c
if (!off || !off->allproc) {
    fprintf(stderr, "[ProcFinder] 缺少 allproc 偏移\n");
    return 0;
}
```

→ 仓库原样运行，进程定位 100% 失败。对比本工程：`Vendor/lara/offsets.h` 80 个字段 + XPF 运行时解析 `allproc`。

### 2.3 跨进程读：页表索引位宽错误

`MemoryReader.c` 按 16 KB 页写，但三级索引的位宽不对（iOS arm64、16 KB granule、T0SZ=17）：

```c
uint64_t l1_idx = (va >> 36) & 0x7;              // 3 位；应为 11 位（46:36）
uint64_t l2_idx = (va >> 25) & PTE_INDEX_MASK;   // 14 位；应为 11 位（35:25）
uint64_t l3_idx = (va >> PAGE_SHIFT) & PTE_INDEX_MASK; // 14 位；应为 11 位（24:14）
```

`PTE_PPN_MASK = 0x0000FFFFFFFC0000` 只保留到 bit 18，16 KB 页的 PPN 是 bit 47:14，少 4 位。
另外 `MemRead` 遇到未映射页时 `done += chunk` 直接跳过，不回填零，调用方拿到的是未初始化缓冲区。

→ 即使接上可用的 KRW，这个遍历也会读错页。不能作为本工程的跨进程读实现。

### 2.4 ClearSword 桥接：仓库里没有 ClearSword

`clearsword_bridge.c` 用 `__attribute__((weak_import))` 声明 `clearsword_run` / `kread_length` / `kwrite_length`，
但仓库**不包含** ClearSword 源码或静态库。链接能过（弱符号为 NULL），运行时第一句就返回：

```
[CSBridge] ✗ clearsword_run 符号不存在
```

→ 这个仓库的「内核层」是接口壳，不是可运行实现。

---

## 3. 能用的部分

### 3.1 `ESP/ESPRenderer.m` —— L7 绘制层的现成参考

真实实现，包含：

- 运行时编译 Metal shader（`newLibraryWithSource:`，不需要 `.metal` 文件和构建脚本）；
- 三缓冲顶点缓冲（`_vbuf[3]`）避免等 GPU；
- `CAMetalLayer` 配置（`pixelFormat = BGRA8Unorm`、`framebufferOnly = YES`、`opaque = NO`）；
- 线段图元 + 顶点色，足够画球描边、面板边框、准星。

本工程当前 `grep Metal|CAMetalLayer|IOSurface` 在 `AXOverlay.m` / `OverlayController.swift` / `ContentView.swift` 中**零命中**，
球是 `backgroundColor + cornerRadius`。要做 L7，这是最短路径的参考代码（不是直接拖入，需要按野生窗的远程调用方式重写）。

### 3.2 `ESP/ESPOverlay.m` —— 窗口参数对照

- `windowLevel = 20100000.0`（比 AX 的 10000010.0 更高，但 AX 用 10000010.0 已够）；
- `initWithWindowScene:` + `connectedScenes` 查找活跃 scene；
- `userInteractionEnabled = NO` 保证触摸穿透。

本工程的野生窗在 SpringBoard 进程内，scene 获取方式不同（`keyWindow` → `windows.firstObject.windowScene` 回退），
但「必须绑 scene」「必须 clearColor」「必须 setHidden:NO 而不是 makeKeyAndVisible」这三条结论一致，可作为交叉验证。

### 3.3 构建脚本

`build.sh` + `project.yml`（xcodegen）+ `.github/workflows/build.yml` 是一套可用的「Windows 上靠 CI 出 IPA」模板，
与本工程现有的 GitHub Actions 流程同构，可对照检查签名/打包步骤。

---

## 4. 处置建议

| 用途 | 结论 |
|---|---|
| 当游戏数据源（偏移/实体/摄像机） | 不用，零真实数据 |
| 当内核/进程层 | 不用，原样必失败；本工程 lara 更完整 |
| 当 L7 Metal 绘制参考 | 用，`ESPRenderer.m` 直接对照 |
| 当窗口参数交叉验证 | 用，`ESPOverlay.m` 三条结论一致 |
| 当 CI 打包模板 | 可对照，不必替换现有流程 |
