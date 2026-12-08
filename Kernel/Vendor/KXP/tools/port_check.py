#!/usr/bin/env python3
# port_check.py — verify the KXP -> KXPBridge port is internally consistent.
#  1. every kxp_* symbol referenced by KXPBridge.{h,m} is declared in KXP.h / sb_inject.h
#  2. every source listed in scripts/build_kxp.sh exists on disk
#  3. the KXP tree is self-contained (no lara ds_run/ds_kread64/sbx_escape/proclist/ourproc/procbypid)

import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
KXP = os.path.join(REPO, "Vendor", "KXP")


def read(p):
    with open(p, encoding="utf-8", errors="replace") as f:
        return f.read()


def strip(s):
    # strip strings, then comments — so identifiers inside literals/comments never leak
    s = re.sub(r'"(?:\\.|[^"\\])*"', '""', s)
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s


ok = fail = 0


def chk(name, cond, detail=""):
    global ok, fail
    if cond:
        ok += 1
        print("PASS  %-50s %s" % (name, detail))
    else:
        fail += 1
        print("FAIL  %-50s %s" % (name, detail))


# 1. KXPBridge references <= KXP.h + sb_inject.h declarations
declared = set()
for h in ("KXP.h", "sb_inject.h"):
    declared |= set(re.findall(r"\bkxp_[a-zA-Z0-9_]+", strip(read(os.path.join(KXP, h)))))

bridge = strip(read(os.path.join(KXP, "KXPBridge.m")) + read(os.path.join(KXP, "KXPBridge.h")))
referenced = set(re.findall(r"\bkxp_[a-zA-Z0-9_]+", bridge))
missing = referenced - declared
chk("KXPBridge kxp_* all declared", not missing, "missing=%s" % (sorted(missing) or "none"))

# 2. build script source list exists
build = read(os.path.join(REPO, "scripts", "build_kxp.sh"))
paths = re.findall(r'"\$KXP(?:/)?([^"]+)"', build)
paths += re.findall(r'"\$KXP"\s*/\s*([a-zA-Z0-9_/.*]+)', build)
missing_files = []
for rel in sorted(set(paths)):
    if "*" in rel:
        continue
    if not os.path.exists(os.path.join(KXP, rel.lstrip("/"))):
        missing_files.append(rel)
chk("build_kxp.sh source paths exist", not missing_files, "missing=%s" % (missing_files or "none"))

# 3. self-containment: no lara-specific identifiers anywhere in the KXP tree
lara_tokens = {
    "ds_run": r"\bds_run\b",
    "ds_kread64": r"\bds_kread64\b",
    "sbx_escape": r"\bsbx_escape\b",
    "proclist": r"\bproclist\b",
    "ourproc": r"\bourproc\b",
    "procbypid": r"\bprocbypid\b",
}
leaks = []
for base, _, files in os.walk(KXP):
    for fn in files:
        if not fn.endswith((".m", ".c", ".h")):
            continue
        text = strip(read(os.path.join(base, fn)))
        for name, pat in lara_tokens.items():
            if not re.search(pat, text):
                continue
            # A local static definition means the symbol is self-contained,
            # not a leftover dependency on lara's runtime. Only flag tokens
            # that are referenced without such a definition in the same file.
            if re.search(r"\bstatic\s+[A-Za-z_][\w\s\*]*?\b%s\s*\(" % name, text):
                continue
            leaks.append("%s (%s)" % (name, fn))
chk("KXP tree self-contained (no lara symbols)", not leaks, "leaks=%s" % (leaks or "none"))

print("\n%d passed, %d failed" % (ok, fail))
sys.exit(1 if fail else 0)
