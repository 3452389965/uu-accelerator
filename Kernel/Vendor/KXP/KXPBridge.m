//
//  KXPBridge.m — ObjC facade over KXP (see KXPBridge.h)
//

#import "KXPBridge.h"
#import "KXP.h"
#import "sb_inject.h"

#import <UIKit/UIKit.h>
#import <syslog.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
#import <errno.h>
#import <fcntl.h>
#import <pthread.h>
#import <sys/stat.h>

NSString *const KXPBridgeErrorDomain = @"KXPBridgeErrorDomain";

#define KXP_MH_MAGIC64 0x100000cfeedfacfULL

static NSString *KXPErr(NSInteger code, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    return msg;
}

static NSError *KXPNSError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:KXPBridgeErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @""}];
}

@interface KXPBridge ()
@property (nonatomic, assign) BOOL bootedFlag;
@end

@implementation KXPBridge {
    pthread_mutex_t _lock;
    BOOL _bootInFlight;
}

+ (instancetype)sharedBridge {
    static dispatch_once_t once;
    static KXPBridge *bridge = nil;
    dispatch_once(&once, ^{
        bridge = [[KXPBridge alloc] init];
    });
    return bridge;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&_lock, NULL);
        _bootInFlight = NO;
        _bootedFlag = NO;
    }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&_lock);
}

- (BOOL)booted { return _bootedFlag; }
- (uint64_t)kernelBase { return _bootedFlag ? kxp_kbase() : 0; }
- (int64_t)kernelSlide { return _bootedFlag ? (int64_t)kxp_kslide() : 0; }
- (const char *)lastError { return kxp_last_error(); }

#pragma mark - 启动

- (void)bootWithCompletion:(void (^)(BOOL, NSString *))completion {
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *msg) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, msg); });
        }
    };

    pthread_mutex_lock(&_lock);
    if (_bootedFlag) {
        pthread_mutex_unlock(&_lock);
        finish(YES, @"already booted");
        return;
    }
    if (_bootInFlight) {
        pthread_mutex_unlock(&_lock);
        finish(NO, @"boot already in flight");
        return;
    }
    _bootInFlight = YES;
    pthread_mutex_unlock(&_lock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int rc = kxp_bootstrap();
        if (rc != KXP_OK) {
            pthread_mutex_lock(&_lock);
            _bootInFlight = NO;
            pthread_mutex_unlock(&_lock);
            finish(NO, KXPErr(rc, @"kxp_bootstrap rc=%d err=%s", rc, kxp_last_error()));
            return;
        }
        uint64_t magic = kxp_kread64(kxp_kbase());
        if (magic != KXP_MH_MAGIC64) {
            pthread_mutex_lock(&_lock);
            _bootInFlight = NO;
            pthread_mutex_unlock(&_lock);
            finish(NO, KXPErr(rc, @"kernel_base magic mismatch 0x%llx", magic));
            return;
        }
        pthread_mutex_lock(&_lock);
        _bootedFlag = YES;
        _bootInFlight = NO;
        pthread_mutex_unlock(&_lock);
        finish(YES, [NSString stringWithFormat:@"boot ok base=0x%llx slide=0x%llx",
                     kxp_kbase(), (uint64_t)(int64_t)kxp_kslide()]);
    });
}

- (BOOL)bootWithError:(NSError **)error {
    if (_bootedFlag) return YES;
    if ([NSThread isMainThread]) {
        if (error) *error = KXPNSError(KXP_ERR_EXPLOIT, @"bootWithError 禁止在主线程调用");
        return NO;
    }
    __block BOOL ok = NO;
    __block NSString *msg = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self bootWithCompletion:^(BOOL success, NSString *message) {
        ok = success;
        msg = message;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)));
    if (!ok && error) *error = KXPNSError(KXP_ERR_EXPLOIT, msg ?: @"boot 超时");
    return ok;
}

#pragma mark - 内核读写

- (uint64_t)readKernel64:(uint64_t)address { return _bootedFlag ? kxp_kread64(address) : 0; }
- (uint32_t)readKernel32:(uint64_t)address { return _bootedFlag ? kxp_kread32(address) : 0; }

- (BOOL)readKernel:(uint64_t)address into:(void *)buffer size:(size_t)size {
    if (!_bootedFlag || buffer == NULL || size == 0) return NO;
    kxp_kread(address, buffer, size);
    return YES;
}

- (BOOL)writeKernel64:(uint64_t)address value:(uint64_t)value {
    if (!_bootedFlag) return NO;
    kxp_kwrite64(address, value);
    return YES;
}

- (BOOL)writeKernel:(uint64_t)address from:(const void *)buffer size:(size_t)size {
    if (!_bootedFlag || buffer == NULL || size == 0) return NO;
    kxp_kwrite(address, buffer, size);
    return YES;
}

#pragma mark - 进程 / 任务

- (uint64_t)procSelf { return _bootedFlag ? kxp_proc_self() : 0; }
- (uint64_t)procForPID:(int)pid { return _bootedFlag ? kxp_proc_find((pid_t)pid) : 0; }
- (uint64_t)procNamed:(const char *)name { return _bootedFlag ? kxp_proc_find_name(name) : 0; }
- (uint64_t)taskForPID:(int)pid {
    uint64_t proc = [self procForPID:pid];
    return proc ? kxp_proc_task(proc) : 0;
}
- (pid_t)pidForProc:(uint64_t)proc { return _bootedFlag ? kxp_proc_pid(proc) : -1; }

#pragma mark - 任务端口 + 跨进程

- (mach_port_t)taskPortForPID:(int)pid {
    if (!_bootedFlag) return MACH_PORT_NULL;
    return kxp_task_port_for_pid((pid_t)pid);
}

- (mach_port_t)kernelTaskPort {
    if (!_bootedFlag) return MACH_PORT_NULL;
    return kxp_kernel_task_port();
}

- (BOOL)readRemote:(int)pid address:(uint64_t)address into:(void *)buffer size:(size_t)size {
    if (!_bootedFlag || buffer == NULL || size == 0) return NO;
    return kxp_proc_read((pid_t)pid, address, buffer, size) == KXP_OK;
}

- (BOOL)writeRemote:(int)pid address:(uint64_t)address from:(const void *)buffer size:(size_t)size {
    if (!_bootedFlag || buffer == NULL || size == 0) return NO;
    return kxp_proc_write((pid_t)pid, address, buffer, size) == KXP_OK;
}

#pragma mark - 提权 / 策略

- (BOOL)escapeSandboxWithError:(NSError **)error {
    if (!_bootedFlag) {
        if (error) *error = KXPNSError(KXP_ERR_ARG, @"内核未就绪");
        return NO;
    }
    int rc = kxp_escape_sandbox();
    // 独立验证：写 /var/mobile
    BOOL wrote = NO;
    if (rc == KXP_OK) {
        int fd = open("/var/mobile/.kxp_sbx_probe", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) { wrote = YES; close(fd); unlink("/var/mobile/.kxp_sbx_probe"); }
    }
    BOOL ok = (rc == KXP_OK) && wrote;
    if (!ok && error) {
        *error = KXPNSError(rc, [NSString stringWithFormat:@"kxp_escape_sandbox rc=%d wrote=%d", rc, wrote]);
    }
    return ok;
}

- (BOOL)elevateToRootWithError:(NSError **)error {
    if (!_bootedFlag) {
        if (error) *error = KXPNSError(KXP_ERR_ARG, @"内核未就绪");
        return NO;
    }
    int rc = kxp_elevate_root();
    BOOL ok = (rc == KXP_OK) && (getuid() == 0) && (geteuid() == 0);
    if (!ok && error) {
        *error = KXPNSError(rc, [NSString stringWithFormat:@"kxp_elevate_root rc=%d uid=%d", rc, getuid()]);
    }
    return ok;
}

- (BOOL)isRoot { return getuid() == 0 && geteuid() == 0; }

- (BOOL)patchAMFIWithError:(NSError **)error {
    if (!_bootedFlag) {
        if (error) *error = KXPNSError(KXP_ERR_ARG, @"内核未就绪");
        return NO;
    }
    int dropped = kxp_amfi_allow_self();
    // kxp_amfi_allow_self 返回 1=drop 了一个 slot，0=本来就空；负数是错误。
    BOOL ok = (dropped >= 0);
    if (!ok && error) {
        *error = KXPNSError(dropped, [NSString stringWithFormat:@"kxp_amfi_allow_self rc=%d", dropped]);
    }
    return ok;
}

- (BOOL)allowAMFIForPID:(int)pid {
    if (!_bootedFlag) return NO;
    return kxp_amfi_allow_pid((pid_t)pid) >= 0;
}

#pragma mark - 跨 App 注入

- (BOOL)injectIntoProcessNamed:(NSString *)name dylibPath:(NSString *)dylibPath error:(NSError **)error {
    if (!_bootedFlag) {
        if (error) *error = KXPNSError(KXP_ERR_KBASE, @"内核未就绪（先 boot）");
        return NO;
    }
    if (name.length == 0 || dylibPath.length == 0) {
        if (error) *error = KXPNSError(KXP_ERR_ARG, @"进程名 / dylib 路径为空");
        return NO;
    }
    int rc = kxp_sb_inject_name(name.UTF8String, dylibPath.fileSystemRepresentation);
    if (rc != KXP_OK) {
        if (error) {
            *error = KXPNSError(rc, [NSString stringWithFormat:@"kxp_sb_inject_name(%@) rc=%d err=%s",
                                     name, rc, kxp_last_error()]);
        }
        return NO;
    }
    return YES;
}

- (BOOL)injectSpringBoardWithHUD:(NSString *)dylibPath error:(NSError **)error {
    return [self injectIntoProcessNamed:@"SpringBoard" dylibPath:dylibPath error:error];
}

#pragma mark - XPF / kcall

- (BOOL)xpfInitWithError:(NSError **)error {
    if (!_bootedFlag) {
        if (error) *error = KXPNSError(KXP_ERR_KBASE, @"内核未就绪");
        return NO;
    }
    int rc = kxp_xpf_init();
    if (rc != KXP_OK) {
        if (error) *error = KXPNSError(rc, [NSString stringWithFormat:@"kxp_xpf_init rc=%d err=%s", rc, kxp_last_error()]);
        return NO;
    }
    return YES;
}

- (BOOL)kcallAvailable { return kxp_kcall_available() == 1; }
- (uint64_t)kcallGadget { return kxp_kcall_gadget(); }

#pragma mark - 自检

- (void)runSelfTestToPath:(NSString *)path
               completion:(void (^)(BOOL, NSString *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSString *> *log = [NSMutableArray arrayWithCapacity:32];
        void (^append)(NSString *, ...) = ^(NSString *fmt, ...) {
            va_list ap;
            va_start(ap, fmt);
            NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
            va_end(ap);
            [log addObject:line];
            syslog(LOG_NOTICE, "[KXP] %s", line.UTF8String ?: "");
        };

        int fails = 0;
        append(@"device=%@ os=%@", [[UIDevice currentDevice] model], [[UIDevice currentDevice] systemVersion]);

        int rc = kxp_bootstrap();
        append(@"bootstrap rc=%d err=%s", rc, kxp_last_error());
        if (rc != KXP_OK) { fails++; }

        uint64_t magic = kxp_kread64(kxp_kbase());
        BOOL mh = (magic == KXP_MH_MAGIC64);
        append(@"kread64(kbase)=0x%llx MH_MAGIC=%d", magic, mh);
        if (!mh) fails++;

        uint64_t selfProc = kxp_proc_self();
        uint64_t sb = kxp_proc_find_name("SpringBoard");
        append(@"proc self=0x%llx pid=%d springboard=0x%llx pid=%d",
               selfProc, selfProc ? kxp_proc_pid(selfProc) : -1,
               sb, sb ? kxp_proc_pid(sb) : -1);
        if (!selfProc || !sb) fails++;

        // forged task port self-test (fail-closed)
        {
            volatile uint64_t probe = 0x4b58505f5441534bULL;
            uint64_t got = 0;
            int trc = kxp_proc_read(getpid(), (uint64_t)&probe, &got, sizeof(got));
            BOOL ok = (trc == KXP_OK && got == probe);
            append(@"task port self-test rc=%d got=0x%llx ok=%d", trc, got, ok);
            if (!ok) fails++;
        }

        int sbc = kxp_escape_sandbox();
        append(@"sandbox escape rc=%d", sbc);
        if (sbc != KXP_OK) fails++;

        kxp_elevate_root();
        append(@"elevate uid=%d euid=%d", getuid(), geteuid());
        if (getuid() != 0) fails++;

        int dropped = kxp_amfi_allow_self();
        append(@"amfi label drop rc=%d", dropped);
        if (dropped < 0) fails++;

        int xpf = kxp_xpf_init();
        append(@"xpf init rc=%d gadget=0x%llx", xpf, kxp_kcall_gadget());

        append(@"kcall compiled=%d", kxp_kcall_available());

        BOOL allOk = (fails == 0);
        append(@"result=%@ (%d fails)", allOk ? @"PASS" : @"PARTIAL", fails);

        NSString *out = [log componentsJoinedByString:@"\n"];
        NSError *we = nil;
        [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&we];
        if (we) syslog(LOG_NOTICE, "[KXP] selftest write failed: %s", we.localizedDescription.UTF8String ?: "");

        NSString *summary = [NSString stringWithFormat:@"base=0x%llx slide=0x%llx root=%d sbx=%d amfi=%d",
                             kxp_kbase(), (uint64_t)(int64_t)kxp_kslide(),
                             getuid() == 0, sbc == KXP_OK, dropped >= 0];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(allOk, summary); });
        }
    });
}

@end
