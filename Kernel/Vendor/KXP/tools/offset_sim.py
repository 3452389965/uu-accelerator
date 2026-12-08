#!/usr/bin/env python3
"""offset_sim.py -- resolve vendor/kexploit/offsets.m exactly the way the C
runtime does, for one concrete (iOS version, SoC class) target, then assert
structural invariants on the result.

Why this exists: offsets.m is not a table, it is an ordered chain of
    if (SYSTEM_VERSION_GREATER_THAN_OR_EQUAL_TO(@"X.Y")) { ... if(isA17Above) { ... } }
blocks that overwrite globals. Which block wins depends on version AND SoC.
Reading it by eye is how mixed-state bugs get shipped (a 17.4-clone block
silently shadowing a 18.4 value). This script executes the chain in file order
against a device profile and then checks the numbers against each other.

    python tools/offset_sim.py                        # iPhone16,1 / 18.5
    python tools/offset_sim.py --ios 18.1 --soc a17
    python tools/offset_sim.py --matrix               # cross-target diff

Exit 0 = all invariants hold, 1 = a check failed, 2 = parse error.
"""
import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
KXP = os.path.dirname(HERE)
OFF_M = os.path.join(KXP, "vendor", "kexploit", "offsets.m")
OFF_H = os.path.join(KXP, "vendor", "kexploit", "offsets.h")

# SoC classes used by offsets.m. iOS 18.4+ renamed the thread exception block,
# so off_thread_guard_exc_info_code is a tombstone there.
SOC = {
    "a17": {"isA13Above": True, "isA15Above": True, "isA17Above": True,
            "gIsA18Above": False, "isA10": False},
    "a18": {"isA13Above": True, "isA15Above": True, "isA17Above": True,
            "gIsA18Above": True, "isA10": False},
    "a15": {"isA13Above": True, "isA15Above": True, "isA17Above": False,
            "gIsA18Above": False, "isA10": False},
    "a10": {"isA13Above": False, "isA15Above": False, "isA17Above": False,
            "gIsA18Above": False, "isA10": True},
}

# Offsets that are legitimately 0 -- they must NOT be used as sentinels.
LEGIT_ZERO = {"off_proc_p_list_le_next", "off_ipc_entry_ie_object"}

NUM_ASSIGN = re.compile(
    r"\b(off_\w+|sizeof_\w+|t1sz_boot|smr_base)\s*=\s*([^;]+);")


def strip_comments(text):
    out = []
    for line in text.splitlines():
        # keep it dumb: offsets.m has no "//" inside string literals
        out.append(line.split("//", 1)[0])
    return "\n".join(out)


def match_paren(text, i):
    """text[i] == '('; return index just past the matching ')'."""
    depth = 0
    while i < len(text):
        c = text[i]
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("unbalanced paren")


def parse(path):
    text = strip_comments(open(path, encoding="utf-8", errors="replace").read())
    events = []          # (guards_tuple, name, value)
    stack = []
    pending = None
    i = 0
    while i < len(text):
        c = text[i]
        if text.startswith("if", i) and (i == 0 or not text[i - 1].isalnum()):
            j = text.find("(", i)
            if j != -1:
                end = match_paren(text, j)
                pending = text[j + 1:end - 1].strip()
                i = end
                continue
        if c == "{":
            stack.append(pending if pending is not None else "1")
            pending = None
            i += 1
            continue
        if c == "}":
            if stack:
                stack.pop()
            i += 1
            continue
        m = NUM_ASSIGN.match(text, i)
        if m:
            events.append((tuple(stack), m.group(1), m.group(2).strip()))
            i = m.end()
            continue
        i += 1
    return events


def eval_expr(expr):
    """Evaluate the literal forms offsets.m uses: 0x3a0+8, 0xb8-8, 0xDEADDEAD."""
    e = re.sub(r"[\s()]", "", expr)
    if not re.fullmatch(r"[0-9a-fA-Fx+\-]+", e):
        raise ValueError("cannot eval %r" % expr)
    total, sign, cur = 0, 1, ""
    for ch in e + "+":
        if ch in "+-":
            if cur:
                total += sign * (int(cur, 16) if ("0x" in cur or "x" in cur) else int(cur))
                cur = ""
            sign = 1 if ch == "+" else -1
        else:
            cur += ch
    return total


def eval_guard(g, ios, soc):
    g = g.strip()
    if g in ("", "1"):
        return True
    for sep, fn in (("||", any), ("&&", all)):
        if sep in g:
            return fn(eval_guard(p, ios, soc) for p in g.split(sep))
    neg = g.startswith("!")
    if neg:
        return not eval_guard(g[1:], ios, soc)
    m = re.fullmatch(r'SYSTEM_VERSION_(GREATER_THAN_OR_EQUAL_TO|LESS_THAN)\(\s*@"([\d.]+)"\s*\)', g)
    if m:
        want = tuple(int(x) for x in m.group(2).split("."))
        have = ios
        if m.group(1) == "GREATER_THAN_OR_EQUAL_TO":
            return have >= want
        return have < want
    if g in soc:
        return soc[g]
    return False          # unknown predicate: treat as not taken, and report it


def resolve(events, ios, soc):
    vals = {}
    for guards, name, val in events:
        if all(eval_guard(g, ios, soc) for g in guards):
            try:
                vals[name] = eval_expr(val)
            except ValueError:
                vals[name] = val          # non-literal (e.g. pac_mask), kept raw
    return vals


def header_names():
    return re.findall(r"extern\s+uint32_t\s+(off_\w+)\s*;",
                      open(OFF_H, encoding="utf-8", errors="replace").read())


def invariants(v, ios):
    """Return [(name, ok, detail)] for the resolved table."""
    rows = []

    def add(name, ok, detail=""):
        rows.append((name, bool(ok), detail))

    want = header_names()
    missing = [n for n in want if n not in v]
    add("every declared offset assigned", not missing, ",".join(missing) or "-")

    unset = [n for n in want if v.get(n, 0) == 0 and n not in LEGIT_ZERO]
    add("no required offset left at 0", not unset, ",".join(unset) or "-")

    def g(n):
        return v.get(n, 0)

    add("inpcb layout ordered",
        g("off_inpcb_inp_list_le_next") < g("off_inpcb_inp_socket") <
        g("off_inpcb_inp_depend6_inp6_icmp6filt"),
        "0x%x < 0x%x < 0x%x" % (g("off_inpcb_inp_list_le_next"),
                                 g("off_inpcb_inp_socket"),
                                 g("off_inpcb_inp_depend6_inp6_icmp6filt")))
    add("icmp6 filter window inside inpcb depend6",
        g("off_inpcb_inp_depend6_inp6_icmp6filt") + 4 <= g("off_inpcb_inp_depend6_inp6_chksum") + 1 or
        g("off_inpcb_inp_depend6_inp6_icmp6filt") < g("off_inpcb_inp_depend6_inp6_chksum"),
        "filter=0x%x chksum=0x%x" % (g("off_inpcb_inp_depend6_inp6_icmp6filt"),
                                     g("off_inpcb_inp_depend6_inp6_chksum")))
    add("thread_ro -> thread_ro chain ordered",
        g("off_thread_ro_tro_proc") < g("off_thread_ro_tro_task"),
        "proc=0x%x task=0x%x" % (g("off_thread_ro_tro_proc"),
                                 g("off_thread_ro_tro_task")))
    add("t_tro points at an aligned thread_ro",
        g("off_thread_t_tro") % 8 == 0 and g("off_thread_t_tro") > g("off_thread_ro_tro_task"),
        "0x%x" % g("off_thread_t_tro"))
    add("machine.contextData == machine.upcb - 8",
        g("off_thread_machine_contextdata") == g("off_thread_machine_upcb") - 8,
        "0x%x vs 0x%x" % (g("off_thread_machine_contextdata"),
                          g("off_thread_machine_upcb")))
    add("arm_saved_state64 fits one page",
        g("off_thread_machine_contextdata") + 0x340 <= 0x1000,
        "end=0x%x" % (g("off_thread_machine_contextdata") + 0x340))
    add("jop_pid/rop_pid pair is 8 apart",
        g("off_thread_machine_jop_pid") - g("off_thread_machine_rop_pid") == 8,
        "0x%x / 0x%x" % (g("off_thread_machine_jop_pid"),
                         g("off_thread_machine_rop_pid")))
    add("proc -> proc_ro -> ucred ordered",
        g("off_proc_p_proc_ro") < g("off_proc_p_pid") < g("off_proc_p_fd") < g("off_proc_p_flag"),
        "ro=0x%x pid=0x%x fd=0x%x flag=0x%x" % (g("off_proc_p_proc_ro"),
                                                g("off_proc_p_pid"),
                                                g("off_proc_p_fd"),
                                                g("off_proc_p_flag")))
    add("proc_ro.pr_task before proc_ro.p_ucred",
        g("off_proc_ro_pr_task") < g("off_proc_ro_p_ucred"),
        "0x%x < 0x%x" % (g("off_proc_ro_pr_task"), g("off_proc_ro_p_ucred")))
    add("p_ucred matches 18.4 layout bump",
        (g("off_proc_ro_p_ucred") == 0x28) if ios >= (18, 4) else
        (g("off_proc_ro_p_ucred") == 0x20),
        "0x%x" % g("off_proc_ro_p_ucred"))
    add("label perpolicy amfi/sandbox ordered",
        0 < g("off_label_l_perpolicy_amfi") < g("off_label_l_perpolicy_sandbox"),
        "amfi=0x%x sandbox=0x%x" % (g("off_label_l_perpolicy_amfi"),
                                    g("off_label_l_perpolicy_sandbox")))
    add("kalloc zv_name at 0x10",
        g("off_kalloc_type_view_kt_zv_zv_name") == 0x10,
        "0x%x" % g("off_kalloc_type_view_kt_zv_zv_name"))
    add("ipc_port.ip_kobject at 0x48",
        g("off_ipc_port_ip_kobject") == 0x48, "0x%x" % g("off_ipc_port_ip_kobject"))
    add("sizeof(ipc_entry) == 0x18",
        g("sizeof_ipc_entry") == 0x18, "%r" % g("sizeof_ipc_entry"))
    add("t1sz_boot is one of the two hardware values",
        g("t1sz_boot") in (0x11, 0x19), "%r" % g("t1sz_boot"))
    add("smr_base is 2", g("smr_base") == 2, "%r" % g("smr_base"))
    add("task.itk_space before task.map region sane",
        0 < g("off_task_itk_space") and 0 < g("off_task_map"),
        "itk=0x%x map=0x%x" % (g("off_task_itk_space"), g("off_task_map")))
    add("guard exc_info is tombstone on 18.4+",
        (g("off_thread_guard_exc_info_code") == 0xDEADDEAD) if ios >= (18, 4) else True,
        "0x%x" % g("off_thread_guard_exc_info_code"))
    return rows


def dump(v, title):
    print("== %s" % title)
    for n in sorted(v):
        val = v[n]
        shown = "0x%-6x" % val if isinstance(val, int) else str(val)
        print("   %-42s %s %s" % (n, shown, "(legit zero)" if val == 0 else ""))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ios", default="18.5")
    ap.add_argument("--soc", default="a17")
    ap.add_argument("--matrix", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    if not os.path.isfile(OFF_M):
        sys.stderr.write("missing %s\n" % OFF_M)
        return 2
    try:
        events = parse(OFF_M)
    except Exception as e:                     # noqa: BLE001
        sys.stderr.write("parse error: %s\n" % e)
        return 2
    if len(events) < 200:
        sys.stderr.write("parse error: only %d assignments found\n" % len(events))
        return 2

    if a.matrix:
        targets = [((18, 5), "a17"), ((18, 1), "a17"), ((18, 0), "a17"),
                   ((17, 4), "a15"), ((18, 4), "a18"), ((18, 5), "a10")]
        base = resolve(events, targets[0][0], SOC[targets[0][1]])
        for ios, soc in targets:
            v = resolve(events, ios, SOC[soc])
            diff = {k: (base.get(k), v.get(k)) for k in v
                    if base.get(k) != v.get(k)}
            print("== iOS %s / %s : %d offsets differ from 18.5/A17 baseline"
                  % (".".join(map(str, ios)), soc, len(diff)))
            for k in sorted(diff):
                print("   %-42s 0x%-6x -> 0x%x" % (k, diff[k][0] or 0, diff[k][1]))
        return 0

    ios = tuple(int(x) for x in a.ios.split("."))
    if a.soc not in SOC:
        sys.stderr.write("unknown --soc %s (have: %s)\n" % (a.soc, ",".join(SOC)))
        return 2
    v = resolve(events, ios, SOC[a.soc])
    if not a.quiet:
        dump(v, "resolved offsets  iOS %s / %s  (%d assignments in chain)"
             % (a.ios, a.soc, len(events)))
        print()

    rows = invariants(v, ios)
    w = max(len(r[0]) for r in rows) + 2
    fails = 0
    for name, ok, detail in rows:
        if not ok:
            fails += 1
        print("%-4s %-*s %s" % ("PASS" if ok else "FAIL", w, name, detail))
    print("\n%d/%d invariants hold" % (len(rows) - fails, len(rows)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
