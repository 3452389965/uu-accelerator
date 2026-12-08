import os, re
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def read(p):
    with open(p, encoding="utf-8", errors="replace") as f: return f.read()
def strip(s):
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', s)
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s

known = set()
for base, _, files in os.walk(os.path.join(ROOT, "vendor")):
    for fn in files:
        if fn.endswith((".h", ".m", ".c")):
            for m in re.finditer(r"\b([A-Za-z_]\w*)\s*\(", read(os.path.join(base, fn))):
                known.add(m.group(1))
FILES = ("KXP.m", "main.m", "sb_inject.m", os.path.join("hud", "HUDSpringBoard.m"))

for fn in ("KXP.h", "sb_inject.h", "KXP.m", "main.m", "sb_inject.m",
           os.path.join("hud", "HUDSpringBoard.m")):
    for m in re.finditer(r"\b([A-Za-z_]\w*)\s*\(", read(os.path.join(ROOT, fn))):
        known.add(m.group(1))

kw = set("if while for switch return sizeof typeof __typeof__ defined do else case".split())
syscalls = set("""printf fprintf snprintf vsnprintf puts putchar fflush malloc calloc free memcpy memset memcmp memmove
strlen strcmp strncmp strcpy strcat strerror open close read write unlink pipe usleep sleep getpid getuid
pthread_create pthread_join pthread_exit pthread_mutex_lock pthread_mutex_unlock sem_init sem_wait sem_post
mach_task_self mach_thread_self mach_port_allocate mach_port_deallocate mach_port_insert_right
mach_vm_read_overwrite mach_vm_write mach_vm_map vm_allocate vm_deallocate
mach_vm_allocate mach_vm_protect thread_create_running mach_error_string dlsym access
MAX MIN
printf NSLog objc_msgSend dispatch_async dispatch_after dispatch_time dispatch_get_main_queue
dispatch_once os_log""".split())

left = {}
for fn in FILES:
    src = strip(read(os.path.join(ROOT, fn)))
    for m in re.finditer(r"(?<![\w.>])([A-Za-z_]\w*)\s*\(", src):
        name = m.group(1)
        if name in kw or name in syscalls or name in known: continue
        line = src[:m.start()].count("\n") + 1
        left.setdefault(name, []).append("%s:%d" % (fn, line))

if not left:
    print("no unresolved call identifiers")
else:
    for n, locs in sorted(left.items()):
        print("UNRESOLVED  %-32s %s" % (n, ",".join(locs[:4])))
print("total unresolved:", len(left))

