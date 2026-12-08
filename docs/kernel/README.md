# 内核资料评估索引（6 个外部链接 × 本工程）

> 目标设备：iPhone16,1 / iOS 18.1 (22B83) / arm64e。
> 本地底座：`UU加速器/Vendor/lara`（darksword.m 63,706 B、offsets.h 80 个字段、libxpf 472 KB、libgrabkernel2 210 KB）。
> 结论只回答一件事：**能不能直接用到本工程**，以及用到哪一层。

---

## 0. 结论表

| 链接 | 是什么 | 对本工程 | 处置 |
|---|---|---|---|
| [XPF](https://github.com/opa334/XPF) | 从 kernelcache 解析内核符号/偏移 | **已经在用**（`Vendor/lara/lib/libxpf.dylib` + `Kernel/Vendor/KXP/vendor/XPF/src/xpf.c`） | 只做版本对照，不重复接入 |
| [ClearSword](https://github.com/TheRealClarity/ClearSword) | CVE-2025-43520 的 C 实现（VFS 竞态） | 同漏洞、不同实现；本地 darksword 更完整 | 只能逐函数对照，不能替换 |
| [DarkSword-Analysis](https://github.com/AntonioCiolino/DarkSword-Analysis) | 对 DarkSword 链的逐段分析（含 iOS 18.4+ MIG bypass） | 当前 iOS 18.1 用不上；18.4+ 才需要 | 存档为升级预研 |
| [ClearSword 博客](https://therealclarity.github.io/blog/clearsword/) | UPL/竞态/OOB/TFP0 原理长文 | 原理层可读，无 18.1 偏移数据 | 只作原理参考 |
| [Il2CppDumper](https://github.com/Perfare/Il2CppDumper) | Unity IL2CPP 符号/结构还原 | 本项目是加速器 + HUD，不读游戏内存 | 不接 |
| [ipsw](https://github.com/blacktop/ipsw) | IPSW 解析 / kernelcache 提取 / panic 符号化 | 离线验证 libxpf 与偏移的旁路工具 | 需要时安装（本机当前未装） |

---

## 1. XPF（opa334）—— 已闭环

本地证据：

```
Swift/UU加速器/Vendor/lara/lib/libxpf.dylib                 472,112 B
Swift/UU加速器/Vendor/lara/headers/xpf.h
Swift/Kernel/Vendor/KXP/vendor/XPF/src/xpf.c                 17,054 B
```

用途链：`offsets.m:resolvekernoffsets()` 调 XPF 从 kernelcache 解析 `allproc` / `kernel_base` / `ppl_*` 等符号，
`darksword.m:ds_run()` 拿到内核 R/W 后再用这些符号建立 kread/kwrite。

上游最新提交说明「修复 iOS 26/27 beta 的 metrics」——本机目标 iOS 18.1 不受影响。
本地 dylib 是否包含该提交**未验证**；验证方法见 §6。

结论：这条不需要再接，链接只用于比对版本。

---

## 2. ClearSword（TheRealClarity）—— 同源不同实现

事实对照：

| 项 | ClearSword | 本工程（lara） |
|---|---|---|
| 漏洞 | CVE-2025-43520，`cluster_write_contig` / `cluster_read_contig` VFS 竞态 | 同一漏洞，ObjC 移植（`darksword.m`） |
| 偏移字段 | `common.h` 11 个（inpcb/socket/thread/proc/task/map） | `offsets.h` **80 个**（含 vnode/namecache/ipc_space/pac_mask/t1sz_boot） |
| KRW 接口 | `krw.c` 9 个函数（`early_kread` / `early_kwrite32bytes` / `kwrite_zone_element`…） | `darksword.h` 20+ 个（`ds_kreadsmrptr` / `ds_kallocarrdec` / `ds_kwritezoneelement`…） |
| 版本窗口 | 作者实测 iOS 15 ~ 26.0.1，需按版本调偏移 | 目标 18.1，偏移已由 XPF 解析 |

可对照的两个点（真机卡住时用来反推哪一步偏了）：

1. `early_kread` 固定 32 字节窗口：`EARLY_KRW_LENGTH = 0x20`，先 `setsockopt` 写目标地址，再 `getsockopt` 回读；
   本地 `darksword.m` 的 `kwrite_length_buffer[0x20]` 应保证「不足 32 字节时先整块读回再改」——
   与 ClearSword `kwrite_length` 的 `if (write_size != EARLY_KRW_LENGTH) kread_length(...)` 分支逐行对。
2. `kwrite_zone_element` 要求 `len >= 0x20`，否则直接报错；本地同名函数若允许更小长度，就是潜在越界点。

结论：不能替换（本地更完整），只在 `ds_run` 失败时用它做行为对照。

---

## 3. DarkSword-Analysis（AntonioCiolino）—— 18.4+ 的预研

README 里与本工程直接相关的两节：

- **5.2 MIG Filter Bypass（iOS 18.4+）**：`MigFilterBypassThread.js` 用三步——把目标线程列表清零（GC disarming）、
  改 XNU `_duplicate_lock`（`lockData |= 0x410000` 置 interlock/can_sleep，清 `sbxMessageAddr`）、
  在目标线程内核栈上找 `_sb_evaluate_internal()` 的 LR 并把返回值改 0。
- **5.3 Cross-Process Code Execution**：`EXC_GUARD` 线程劫持 + 远程 exception port + PAC 签名 thread state 改写。

本工程现状：`RemoteCall.m` 已有 `useMigFilterBypass` 参数，`AXOverlay` 构造时传 `NO`。
目标 iOS 18.1 **早于 18.4**，MIG filter 尚未引入，当前传 `NO` 正确。

结论：当前不需要；设备升到 18.4+ 时，这个参数必须切 `YES`，这份 README 就是实现依据。

---

## 4. ClearSword 博客 —— 只有原理

已提取全文：`docs/kernel/clearsword-writeup.md`（52,336 B）。
内容包括 UPL 结构、竞态窗口拆分、两次迭代的 OOB 读写、TFP0 拿法、任意读写建立；
明确写了「tested from iOS 15 up to 26.0.1, although it'll need some minimal offset tweaks」。
**没有 iOS 18.1 的具体偏移表**。

结论：原理层可用，数据层零增量。

---

## 5. Il2CppDumper —— 与本项目无关

只有做「读游戏内存 / ESP 实体」才需要（AXReplica 那条线）。
本工程做的是加速器启动链 + SpringBoard HUD，不碰游戏进程内存。

结论：不接。

---

## 6. ipsw（blacktop）—— 离线诊断旁路

本机当前未安装（`ipsw version` → not installed）。

用途：当真机 `ds_run` 失败、怀疑是 libxpf 解析不出符号时，用它把 `iPhone16,1_18.1_22B83_Restore.ipsw`
里的 kernelcache 提出来，离线跑 XPF 验证：

```bash
ipsw download ipsw --device iPhone16,1 --version 18.1
ipsw extract --kernel iPhone16,1_18.1_22B83_Restore.ipsw
# 得到 kernelcache.release.iPhone16,1，再交给本地 XPF 解析 allproc/kernel_base
```

App 内已有等价路径：`offsets.m:grab_kernelcache(outpath)`（libgrabkernel2）+ `resolvekernoffsets(kcpath)`（XPF）。
ipsw 的价值是**不依赖设备**就能判断 CI 构建出来的 libxpf 是否正常。

结论：真机卡在内核层时的第一旁路工具；平时不需要常驻。

---

## 7. 三条可执行动作

1. **不新增依赖**：XPF / ClearSword 的能力本地都已覆盖，避免引入第二套偏移体系。
2. **对照一处边界**：把本地 `darksword.m` 的 `kwrite_length_buffer` 分支与 ClearSword `krw.c:kwrite_length` 对齐，
   确认「非 32 字节整数倍」时先整块读回。
3. **留一份 18.4 预案**：`RemoteCall` 的 `useMigFilterBypass` 在设备升级后切 `YES`，依据 DarkSword-Analysis §5.2。
