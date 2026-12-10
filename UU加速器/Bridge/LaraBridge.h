//
//  LaraBridge.h
//  UU加速器
//
//  Swift → DarkSword / lara 内核底座的门面。
//  所有 ds_* 调用收敛在这里，Swift 侧不直接碰 C 函数。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LaraBridge : NSObject

+ (instancetype)shared;

/// 解析 Documents/kernelcache 得到真实 kernproc/allproc/t1sz_boot 偏移。
/// 只读本地文件，不联网；在 ds_run() 成功之后调用（避免 socket 污染与全局偏移竞态）。
- (BOOL)prepareOffsets;

/// 本地 kernelcache 是否已解析成功（幂等，重复调用直接返回 YES）。
@property (nonatomic, readonly) BOOL offsetsReady;

/// 在后台队列调用；内部执行 ds_run()。返回 0 表示成功。
- (int)runExploit;
- (BOOL)ready;
- (uint64_t)kernelBase;
- (uint64_t)kernelSlide;

/// 内核读写（已处理 PAC / xpaci）。
- (uint64_t)read64:(uint64_t)address;
- (uint32_t)read32:(uint64_t)address;
- (BOOL)readBytes:(uint64_t)address into:(void *)buffer length:(uint64_t)length;
- (void)write64:(uint64_t)address value:(uint64_t)value;

/// AX 式进程/任务定位（kread 遍历，不伪造 task port）。
- (uint64_t)findProcessNamed:(NSString *)name;
- (uint64_t)taskForProcess:(uint64_t)proc;
- (uint32_t)pidForProcess:(uint64_t)proc;
- (uint64_t)vmMapForTask:(uint64_t)task;
- (uint64_t)ipcPortObjectForTask:(uint64_t)task port:(mach_port_t)port;
- (uint64_t)kobjectForIpcPort:(uint64_t)port;

/// 跨进程整页读：把目标 task 的一个 4KB 页映射进本进程，拷贝后立即解映射。
/// 走 vm_map_entry → vm_object 的 pager 映射，不依赖 task port / mach_vm_read。
/// 只对文件页（__TEXT / __DATA / mmap 文件）有效；匿名堆页返回 NO。
- (BOOL)copyRemotePage:(uint64_t)address task:(uint64_t)task into:(void *)buffer;

/// 目标 task 的模块基址：遍历 vm_map，读每个 region 首 4KB 的 Mach-O 头，
/// 用 LC_ID_DYLIB 的 install name 匹配 needle（例如 "UnityFramework"）。
- (uint64_t)findModuleBaseInTask:(uint64_t)task matching:(NSString *)needle;

/// 同上，但每页走伪 task port 的 mach_vm_read_overwrite（纯读，不写内核 vm_map）。
/// port == 0 时退回 vmmapremotepage 路径。游戏加载期间 vm_map 高频变更，
/// 写内核 vmmapentry 的路径会与 mmap/munmap 赛跑，必须优先用这条。
- (uint64_t)findModuleBaseInTask:(uint64_t)task port:(uint32_t)port matching:(NSString *)needle;

/// 目标 task 的虚拟内存区间快照（start/end，按地址升序，最多 4096 条）。
- (NSArray<NSDictionary<NSString *, NSNumber *> *> *)regionsForTask:(uint64_t)task;

/// 内核 vnode 文件通道：vfs_init 之后可列目录 / 把别的 App 容器里的文件
/// 通过 vnode 重定向读进本 App 的沙盒（不依赖 sandbox escape）。
- (BOOL)prepareVFS;
- (NSArray<NSString *> *)vfsListDir:(NSString *)path;
- (BOOL)dumpFileViaRedirect:(NSString *)from to:(NSString *)to bytes:(uint64_t *)bytes
    NS_SWIFT_NAME(dumpFile(viaRedirect:to:bytes:));

/// 任务端口（实验）：把本进程一个 receive right 的 ip_kobject 指向目标 task，
/// 用 mach_vm_read_overwrite 读匿名堆页（vmmapremotepage 只对文件页有效）。
/// AX physical_read：task -> vm_map -> pmap -> tte 页表遍历，叶子 PTE 取 PA，
/// 再经 libsptm_papt_ranges 换成内核可读 VA。不写目标 vm_map、不等目标 page-in。
- (BOOL)pmapReady NS_SWIFT_NAME(pmapReady());
- (nullable NSData *)readWithPmapTask:(uint64_t)task address:(uint64_t)address size:(uint64_t)size
    NS_SWIFT_NAME(pmapRead(task:address:size:));
- (uint64_t)pmapTranslateTask:(uint64_t)task address:(uint64_t)va
    NS_SWIFT_NAME(pmapTranslate(task:address:));
- (NSString *)pmapDescribe;

- (uint32_t)createTaskPortForTask:(uint64_t)task NS_SWIFT_NAME(createTaskPort(forTask:));
- (nullable NSData *)readWithTaskPort:(uint32_t)port address:(uint64_t)address size:(uint64_t)size NS_SWIFT_NAME(read(taskPort:address:size:));
- (void)destroyTaskPort:(uint32_t)port NS_SWIFT_NAME(destroyTaskPort(_:));

/// 前台 App 监视：SBSCopyFrontmostApplicationDisplayIdentifier 在 iOS 18 失效，
/// 用 FBSDisplayLayoutMonitor 的 transitionHandler 维护最近的前台 bundle id。
+ (void)uu_startLayoutMonitor;
+ (nullable NSString *)uu_frontBundleFromLayout;

/// 日志转发：block 在 lara 内部线程回调，调用方负责派发到 UULOG。
- (void)setLogHandler:(void (^ _Nullable)(const char *message))handler;
- (void)setProgressHandler:(void (^ _Nullable)(double progress))handler;

/// App 启动时调用一次：把 lara 日志/进度回调接到 UULOG（在 Swift 侧注册，避免 ObjC init 捕获 self）。
- (void)installDefaultHandlersIfNeeded;

/// lara 内部日志（printf）重定向到 UULOG 用的最近一条消息。
@property (nonatomic, copy) NSString *lastLaraLog;

@end

NS_ASSUME_NONNULL_END
