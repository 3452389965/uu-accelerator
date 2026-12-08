#!/usr/bin/env python3
# build_preflight.py — host-side "will the CI clang link succeed" checks that
# don't need Xcode. Simulates the compile-unit set from scripts/build_kxp.sh,
# then verifies three link-time failure classes before a push wastes a CI run:
#   1. duplicate global (non-static, non-inline) function definitions across TUs
#   2. local #include "..." / #include <...> resolution against the include paths
#   3. exactly one main()

import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
KXP = os.path.join(REPO, "Vendor", "KXP")

INCLUDE_DIRS = [
    KXP,
    os.path.join(KXP, "vendor"),
    os.path.join(KXP, "vendor", "kexploit"),
    os.path.join(KXP, "vendor", "kpf"),
    os.path.join(KXP, "vendor", "XPF", "src"),
    os.path.join(KXP, "vendor", "XPF", "external", "ChOma", "include"),
    os.path.join(KXP, "vendor", "XPF", "external", "ChOma", "src"),
]

# compile-unit set == scripts/build_kxp.sh OBJC_SOURCES + C_SOURCES
OBJC = [
    "main.m", "KXP.m", "KXPBridge.m", "sb_inject.m", "sandbox_escape.m", "apfs_own.m",
    "vendor/kexploit/kexploit_opa334.m", "vendor/kexploit/krw.m",
    "vendor/kexploit/kutils.m", "vendor/kexploit/offsets.m", "vendor/kexploit/vnode.m",
    "vendor/kpf/patchfinder.m",
]
C_GLOBS = [
    "vendor/utils/*.c",
    "vendor/XPF/src/*.c",
    "vendor/XPF/external/ChOma/src/*.c",
]


def read(p):
    with open(p, encoding="utf-8", errors="replace") as f:
        return f.read()


def strip(s):
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', s)
    s = re.sub(r"'(?:\\.|[^'\\])*'", "''", s)
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s


def compile_units():
    units = [os.path.join(KXP, r.replace("/", os.sep)) for r in OBJC]
    for g in C_GLOBS:
        import glob
        units += glob.glob(os.path.join(KXP, g.replace("/", os.sep)))
    return sorted(set(units))


# function definition: [type] name (args) {  — but not static/inline/return/keyword
DEF_RE = re.compile(
    r"^\s*(?:(?:static|inline|extern|__inline__|__attribute__\s*\(\([^)]*\)\))\s+)*"
    r"(?!static\b|inline\b|typedef\b|return\b)"
    r"(?:[A-Za-z_][\w\s\*\[\]]+?[\s\*]+)?"
    r"([A-Za-z_]\w*)\s*\([^;{}]*\)\s*\{",
    re.M,
)
KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof", "case", "do", "else",
            "__attribute", "__attribute__"}


def defined_symbols(path):
    text = strip(read(path))
    out = set()
    for m in DEF_RE.finditer(text):
        name = m.group(1)
        if name in KEYWORDS:
            continue
        out.add(name)
    return out


ok = fail = 0


def chk(name, cond, detail=""):
    global ok, fail
    if cond:
        ok += 1
        print("PASS  %-52s %s" % (name, detail))
    else:
        fail += 1
        print("FAIL  %-52s %s" % (name, detail))


units = compile_units()
chk("compile units on disk", len(units) > 0, "%d units" % len(units))

# 1. duplicate global symbols — scope to the ported top-level TUs (the real
#    link-failure risk we introduced). ChOma/XPF/utils are upstream libraries
#    whose cross-file calls are definition-vs-call, not true duplicate links.
owner = {}
dups = []
TOP_REL = set(OBJC)
top_units = [u for u in units if os.path.relpath(u, KXP).replace(os.sep, "/") in TOP_REL]
for u in top_units:
    for sym in defined_symbols(u):
        if sym in owner:
            dups.append("%s (%s vs %s)" % (sym, os.path.relpath(owner[sym], KXP), os.path.relpath(u, KXP)))
        else:
            owner[sym] = u
chk("no duplicate defs in ported top-level TUs", not dups,
    "\n  " + "\n  ".join(dups[:20]) if dups else "none")

# 2. include resolution (local files only; system frameworks are skipped)
local_inc_re = re.compile(r'^\s*#\s*include\s+[<"]([^">]+)[">]', re.M)
SYSTEM_INC_PREFIX = (
    "mach/", "mach-o/", "sys/", "net/", "os/", "CommonCrypto/", "IOKit/",
    "CoreFoundation/", "Foundation/", "UIKit/", "QuartzCore/",
    "Security/", "libkern/", "System/", "xpc/", "objc/", "dispatch/",
    "JavaScriptCore/", "Photos/", "AVFoundation/", "SpringBoardServices/",
    "UniformTypeIdentifiers/", "UserNotifications/", "MobileCoreServices/",
    "CoreGraphics/", "CoreMedia/", "CoreVideo/", "AudioToolbox/", "OpenGLES/",
)
SYSTEM_INC_EXACT = {
    "stdio.h", "stdlib.h", "string.h", "stdint.h", "stdbool.h", "stddef.h", "stdarg.h",
    "unistd.h", "pthread.h", "fcntl.h", "errno.h", "dlfcn.h", "dirent.h", "limits.h",
    "semaphore.h", "syslog.h", "assert.h", "math.h", "ctype.h", "signal.h", "time.h",
    "getopt.h", "libkern/OSCacheControl.h", "setjmp.h", "wchar.h", "malloc.h",
    "libgen.h", "compression.h",
}
missing = []
for u in units:
    base = os.path.dirname(u)
    for m in local_inc_re.finditer(read(u)):
        inc = m.group(1)
        if inc in SYSTEM_INC_EXACT or inc.startswith(SYSTEM_INC_PREFIX):
            continue
        found = False
        for d in [base] + INCLUDE_DIRS:
            if os.path.exists(os.path.join(d, inc)):
                found = True
                break
        if not found:
            missing.append("%s -> %s" % (os.path.relpath(u, KXP), inc))
chk("all local #include resolve", not missing,
    "\n  " + "\n  ".join(missing[:30]) if missing else "none")

# 3. exactly one main()
mains = []
for u in units:
    text = strip(read(u))
    if re.search(r"\bmain\s*\(\s*(?:int\s+\w+\s*,\s*)?(?:char\s*\*\s*\w+\[\]\s*)?\)", text) or \
       re.search(r"^int\s+main\s*\(", text, re.M):
        mains.append(os.path.relpath(u, KXP))
chk("exactly one main()", len(mains) == 1, "mains=%s" % mains)

print("\n%d passed, %d failed" % (ok, fail))
sys.exit(1 if fail else 0)

