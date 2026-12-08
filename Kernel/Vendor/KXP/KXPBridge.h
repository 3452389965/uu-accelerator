//
//  KXPBridge.h
//  VantaHUD
//
//  ObjC facade over the KXP C kernel-primitive layer (KXP.h).
//
//  This is the ONLY bridge the app layer should talk to. It replaces the
//  lara-specific DarkSwordAPIShim / ds_* / utils / sbx path: every kernel
//  capability the app needs is exposed here, method-for-method, over the
//  self-contained KXP backend (kexploit_opa334 + krw + kutils + offsets +
//  sandbox_escape + apfs_own + sb_inject + XPF).
//
//  Capability map (KXP C API -> ObjC):
//    kxp_bootstrap()              -> -bootWithCompletion:
//    kxp_kbase/kxp_kslide         -> kernelBase / kernelSlide
//    kxp_kread64/kxp_kwrite*      -> readKernel*/writeKernel*
//    kxp_proc_find/_name/_task    -> procForPID/procNamed/taskForPID
//    kxp_task_port_for_pid        -> taskPortForPID:
//    kxp_proc_read/write          -> readRemote:/writeRemote:
//    kxp_escape_sandbox           -> escapeSandboxWithError:
//    kxp_elevate_root             -> elevateToRootWithError:
//    kxp_amfi_allow_pid           -> patchAMFIWithError: (per-cred label drop)
//    kxp_sb_inject_name           -> injectIntoProcessNamed:error:
//    kxp_xpf_init/kxp_kcall       -> xpfInit / kcallAvailable (gated)
//

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#include <stdint.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const KXPBridgeErrorDomain;

@interface KXPBridge : NSObject

+ (instancetype)sharedBridge;

/// ---- phase 1: exploit + KASLR ----
@property (nonatomic, readonly) BOOL booted;
@property (nonatomic, readonly) uint64_t kernelBase;
@property (nonatomic, readonly) int64_t  kernelSlide;
- (void)bootWithCompletion:(void (^_Nullable)(BOOL success, NSString *message))completion;
- (BOOL)bootWithError:(NSError *_Nullable *_Nullable)error;
- (const char *)lastError;

/// ---- phase 2: kernel memory ----
- (uint64_t)readKernel64:(uint64_t)address;
- (uint32_t)readKernel32:(uint64_t)address;
- (BOOL)readKernel:(uint64_t)address into:(void *)buffer size:(size_t)size;
- (BOOL)writeKernel64:(uint64_t)address value:(uint64_t)value;
- (BOOL)writeKernel:(uint64_t)address from:(const void *)buffer size:(size_t)size;

/// ---- phase 3: proc / task graph ----
- (uint64_t)procSelf;
- (uint64_t)procForPID:(int)pid;
- (uint64_t)procNamed:(const char *)name;
- (uint64_t)taskForPID:(int)pid;
- (pid_t)pidForProc:(uint64_t)proc;

/// ---- phase 4: task ports + cross-process memory ----
- (mach_port_t)taskPortForPID:(int)pid;
- (mach_port_t)kernelTaskPort;
- (BOOL)readRemote:(int)pid address:(uint64_t)address into:(void *)buffer size:(size_t)size;
- (BOOL)writeRemote:(int)pid address:(uint64_t)address from:(const void *)buffer size:(size_t)size;

/// ---- phase 5: privilege / policy ----
- (BOOL)escapeSandboxWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)elevateToRootWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)isRoot;
- (BOOL)patchAMFIWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)allowAMFIForPID:(int)pid;

/// ---- phase 6: cross-app injection (SpringBoard global overlay) ----
- (BOOL)injectIntoProcessNamed:(NSString *)name dylibPath:(NSString *)dylibPath error:(NSError *_Nullable *_Nullable)error;
- (BOOL)injectSpringBoardWithHUD:(NSString *)dylibPath error:(NSError *_Nullable *_Nullable)error;

/// ---- phase 7: kernelcache symbols / kcall ----
- (BOOL)xpfInitWithError:(NSError *_Nullable *_Nullable)error;
- (BOOL)kcallAvailable;
- (uint64_t)kcallGadget;

/// ---- self test ----
- (void)runSelfTestToPath:(NSString *)path
               completion:(void (^_Nullable)(BOOL ok, NSString *summary))completion;

@end

NS_ASSUME_NONNULL_END
