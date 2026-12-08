#!/usr/bin/env python3
# KXP static test suite -- checks that do not need a Mac, SDK or device.
# Run: python tools/kxp_static_test.py
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ok = fail = 0
def chk(name, cond, detail=""):
    global ok, fail
    if cond: ok += 1;  print("PASS  %-52s %s" % (name, detail))
    else:    fail += 1; print("FAIL  %-52s %s" % (name, detail))

def read(p):
    with open(p, "r", encoding="utf-8", errors="replace") as f:
        return f.read()

def strip_comments(s):
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s

hdr  = read(os.path.join(ROOT, "KXP.h"))
impl = read(os.path.join(ROOT, "KXP.m"))
main = read(os.path.join(ROOT, "main.m"))

# ---------- 1. API: declaration <-> definition ----------
decl_re = re.compile(r"^\s*(?:const\s+)?[A-Za-z_][\w\s\*]*?\s+(\w+)\s*\(([^;]*?)\)\s*;", re.M)
decls = {}
for m in decl_re.finditer(hdr):
    name, params = m.group(1), m.group(2).strip()
    if name.startswith("kxp_"):
        decls[name] = 0 if params in ("void", "") else params.count(",") + 1

def_re = re.compile(r"^(?!\s*static)(?:const\s+)?[A-Za-z_][\w\s\*]*?\s+(\w+)\s*\(([^)]*)\)\s*\{", re.M)
defs = {}
for m in def_re.finditer(impl):
    name, params = m.group(1), m.group(2).strip()
    if name in ("if", "while", "for", "switch", "return"): continue
    if name.startswith("kxp_"):
        defs[name] = 0 if params in ("void", "") else params.count(",") + 1

missing = sorted(set(decls) - set(defs))
chk("header decls all defined", not missing, "missing=%s" % missing if missing else "%d fns" % len(decls))

arity = sorted(n for n in decls if n in defs and decls[n] != defs[n])
chk("decl/def arity match", not arity,
    "mismatch=%s" % [(n, decls[n], defs[n]) for n in arity] if arity else "%d checked" % len(decls))

extra = sorted(set(defs) - set(decls))
chk("no undocumented public defs", not extra, "extra=%s" % extra if extra else "none")

# ---------- 2. Makefile sources exist ----------
mk = read(os.path.join(ROOT, "Makefile"))
text = re.sub(r"\\\r?\n", " ", mk)
src_chunks = re.findall(r"(?:OBJC|CSRC)\s*:=\s*(.*)", text)
srcs = []
for ch in src_chunks:
    ch = re.sub(r"\$\(wildcard[^)]*\)", "", ch)
    srcs += [t for t in ch.split() if t and not t.startswith("-")]
listed = [s for s in srcs if s.endswith((".m", ".c"))]
miss = [s for s in listed if not os.path.exists(os.path.join(ROOT, s))]
chk("Makefile sources on disk", not miss, "missing=%s" % miss if miss else "%d files" % len(listed))
wc = re.findall(r"\$\(wildcard\s+([^)]*)\)", mk)
for w in wc:
    d = os.path.join(ROOT, w.split("*")[0])
    chk("wildcard dir %s" % w.split("*")[0], os.path.isdir(d), d)

# ---------- 3. local includes resolve ----------
cands = ["", "vendor", "vendor/kexploit", "vendor/kpf", "vendor/XPF/src", "vendor/utils"]
bad = []
for fname, src in (("KXP.m", impl), ("main.m", main)):
    for inc in re.findall(r'#(?:include|import)\s+"([^"]+)"', src):
        if not any(os.path.exists(os.path.join(ROOT, c, inc)) for c in cands):
            bad.append(fname + ":" + inc)
chk("local includes resolve", not bad, "unresolved=%s" % bad if bad else "all ok")

# ---------- 4. offsets + saved-state constants ----------
offs = read(os.path.join(ROOT, "vendor/kexploit/offsets.m"))
for name, want in (("off_arm_saved_state64_lr", "0xf0"), ("off_arm_saved_state64_pc", "0x100")):
    vals = re.findall(name + r"\s*=\s*(0x[0-9a-fA-F]+)\s*;", offs)
    chk("offset %s == %s" % (name, want), bool(vals) and all(v.lower() == want for v in vals),
        "values=%s" % vals)

code = strip_comments(impl)
chk("kcall uses arm_saved_state64 sp (lr+8), not kernel-state sp",
    "off_arm_saved_state64_lr + 8" in code and "off_arm_kernel_saved_state_sp" not in code,
    "kernel-state sp refs=%d" % code.count("off_arm_kernel_saved_state_sp"))

chk("kcall compiled out unless verified",
    "#ifndef KXP_KCALL_VERIFIED" in impl and "#else  /* KXP_KCALL_VERIFIED */" in impl,
    "gate refs=%d" % impl.count("KXP_KCALL_VERIFIED"))

# ---------- 5. trust-cache write stays inside buf[64] ----------
m = re.search(r"const size_t entry_at = ([^;]+);", impl)
if m:
    entry_at = eval(m.group(1).replace(" ", ""))
    n = entry_at + 24
    chk("trust_cache write within buf[64]", n <= 64, "entry_at=%d write=%d" % (entry_at, n))
else:
    chk("trust_cache write within buf[64]", False, "entry_at not found")

# ---------- 6. structure ----------
for fname, src in (("KXP.m", impl), ("KXP.h", hdr), ("main.m", main)):
    o, c = src.count("{"), src.count("}")
    chk("braces balanced %s" % fname, o == c, "%d/%d" % (o, c))
chk("single main()", len(re.findall(r"^\s*int\s+main\s*\(", main, re.M)) == 1, "")

# ---------- 7. mach_vm_* need <mach/mach_vm.h> (mach.h does not export them) ----------
for sym in ("mach_vm_read_overwrite", "mach_vm_write"):
    if sym in code:
        has_hdr = bool(re.search(r"#\s*include\s*<mach/mach_vm\.h>", impl))
        has_proto = bool(re.search(r"extern\s+kern_return_t\s+" + sym + r"\s*\(", code))
        chk("%s has a prototype source" % sym, has_hdr or has_proto,
            "header" if has_hdr else ("extern" if has_proto else "NONE"))

print("\n%d passed, %d failed" % (ok, fail))
sys.exit(1 if fail else 0)
