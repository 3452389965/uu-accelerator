//
//  sb_inject.h — inject a dylib into SpringBoard (the only place a window can
//  float above other apps on iOS without a jailbreak).
//
//  Why SpringBoard and not "our app + a high window level":
//  an app's UIWindow lives in that app's scene and is composited only while
//  the app is frontmost. UIKit on a third-party app has no API to attach a
//  window to the system display, so any in-app "悬浮球" disappears the moment
//  the user switches apps. The window server composites SpringBoard's windows
//  over every app, so the overlay has to be created by SpringBoard itself.
//

#ifndef SB_INJECT_H
#define SB_INJECT_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

// Inject `dylib_path` into the process `pid`. Requires kxp_bootstrap() to have
// succeeded (kread/kwrite live) — the task port is forged out of kernel memory,
// no task_for_pid() and no entitlement involved.
//
//   0                     injected, remote thread started
//   KXP_ERR_KBASE         bootstrap not done
//   KXP_ERR_ARG           pid/proc/dylib path invalid
//   KXP_ERR_TASKPORT      forged port rejected the self-check
//   KXP_ERR_VMOP          remote allocate / write / protect failed
//
int kxp_sb_inject_pid(pid_t pid, const char *dylib_path);

// Same, resolved by name ("SpringBoard", "backboardd", ...).
int kxp_sb_inject_name(const char *proc_name, const char *dylib_path);

// Convenience: SpringBoard.
int kxp_sb_inject(const char *dylib_path);

// Clears the sandbox and AMFI policy slots on `pid`'s credential so the target
// can read the dylib out of our container. Safe to call twice, idempotent.
int kxp_sb_open_up_pid(pid_t pid);

#ifdef __cplusplus
}
#endif

#endif /* SB_INJECT_H */
