# 8% 重启定位与修复（ds_run / kernelcache 污染）

## 1. 8% 对应哪一步

`GameModels.swift`：`case .startingBackend = 1 // 8%`。
`UUChainDriver.runChain` 在 `emit(.startingBackend)` 之后立即 `KernelManager.bootSync()`，
`performBoot` 里第一件重活就是 `bridge.runExploit()` → `ds_run()`。

所以 8% 重启 = **内核利用 `ds_run` 执行中 panic**，不是 UI、不是窗口、不是拉起。

## 2. 现场证据（12-05 20:08 同签名日志）

`Swift/build/crash_reports/lara.log` 最后四行：

```
(ds) spraying 22528 sockets...
(ds) socket_ports_count: 0x5800
(ds) start_pcb_id: 0x34
(ds) end_pcb_id: 0xb032
(ds) looking in search mapping: 0 / 8
```

之后设备重启。`boot.trace` 同一时刻显示：

```
ds_run: calling dlkcache (kernelcache symbol resolve)
ds_run: dlkcache FAILED (using hardcoded offsets)
ds_run: calling pe()
```

即：`pe()` 之前跑过 `dlkcache()`（`grab_kernelcache` 走 HTTPS/URLSession）。

## 3. 根因链

1. `grab_kernelcache()` 在进程内开 socket，推进 `inp_gencnt` / PCB 分配；
2. `pe_v1()` 随后 spray 22528 个 socket，第一个 PCB id 变成 `0x34`（干净进程应更高）；
3. `find_and_corrupt_socket()` 按预期区间找不到目标 PCB，OOB 写落到错误对象；
4. 第一次 `physical_oob_read_mo` 返回后内核 panic，日志停在 `search mapping 0 / 8`。

`darksword.m` 里已有一段注释记录同一结论（20:08 日志），但当时的修复只是把
`dlkcache` 从 `ds_run` 移到 `KernelManager.init` 的后台队列 —— 这只改变了调用栈，
没有消除竞态：用户点加速时 `KernelManager.shared` 才首次初始化，
`prepareOffsets`（含 `dlkcache`）与 `ds_run` 仍然并发。

## 4. 修复（commit 8c33a3f / remote 262da75）

两处改动：

### 4.1 `Bridge/LaraBridge.m`

`prepareOffsets` 不再调用 `dlkcache()`（会联网），改为
`emergencyfixfunctiontobereplacedlateronquestionmark()`：

```objc
BOOL ok = emergencyfixfunctiontobereplacedlateronquestionmark(); // 只读 Documents/kernelcache
if (ok) { offsets_init(); self.offsetsReady = YES; }
```

新增 `offsetsReady` 幂等标记；重复调用直接返回 YES。

### 4.2 `KernelManager.swift`

- 删除 `init` 里的后台 `prepareOffsets`（消除与 `ds_run` 的全局偏移竞态）；
- `ds_run` 成功、`bridge.ready()` 之后才调用 `prepareOffsets`；
- 本地 kernelcache 缺失时显式失败：

```
[UU-KERNEL] prepareOffsets(after ds_run)=0
fail stage=kernelcache detail=Documents/kernelcache 缺失或 XPF 解析失败
```

不再把问题拖到 host 阶段，也不会再在 `pe()` 前开任何 socket。

## 5. 新的启动顺序

```
点加速
  → AXHIDTouch 注册（无 socket）
  → ds_run：init_offsets / offsets_init（硬编码 18.1 偏移）→ pe()（socket spray 干净）
  → ds_run 返回 0
  → prepareOffsets：只读 Documents/kernelcache → XPF 解析 kernproc/allproc/t1sz_boot
  → SBHost → 野生窗 → 拉起
```

`Documents/kernelcache` 必须预先放入（18.8 MB，来自 AX 设备容器：
`_re/cap/ax_docs_now/Documents/kernelcache`），否则会在 45% 前报 `kernelcache` 失败。

## 6. 验证判据

成功时应看到（`uu.log`）：

```
[UU-KERNEL] ds_run rc=0
[UU-KERNEL] prepareOffsets(after ds_run)=1
[UU-KERNEL] kernel_base=0x... slide=0x...
[UU-KERNEL] READY kbase=0x... slide=0x...
[UU-ACCEL] stage=host.ok
[UU-WIN] install done ...
[UU-ACCEL] stage=launch.ok
```

`lara.log` 里 `start_pcb_id` 应不再是 `0x34`，且不再出现
`looking in search mapping: 0 / 8` 后立即断流。

失败分支：

| 日志 | 含义 |
|---|---|
| `prepareOffsets(after ds_run)=0` | Documents/kernelcache 没 push 或 XPF 解析失败 |
| `ds_run rc!=0` | 漏洞路径失败，看 `lara.log` 最后一行 |
| 仍在 8% 重启 | 说明还有别的 socket 活动在 pe() 前，查 `lara.log` 的 `start_pcb_id` |

## 7. 回滚

`git revert 8c33a3f` 或还原三文件：

```
UU加速器/Bridge/LaraBridge.h
UU加速器/Bridge/LaraBridge.m
UU加速器/KernelManager.swift
```
