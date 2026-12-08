#!/usr/bin/env python3
"""verify_ipa.py -- structural + Mach-O checks for an .ipa.

    python tools/verify_ipa.py build/KXP.ipa [--bundle-id com.kxp.harness]
                                             [--expect-dylib FridaGadget.dylib]

Exit 0 = every hard check passed. Warnings do not fail the run.
"""
import argparse, os, plistlib, struct, sys, zipfile

MAGIC = {
    0xfeedface: "MH_MAGIC (32-bit, BE-order)",
    0xcefaedfe: "MH_CIGAM",
    0xfeedfacf: "MH_MAGIC_64",
    0xcffaedfe: "MH_CIGAM_64",
}
FAT = {0xcafebabe: "FAT_MAGIC", 0xbebafeca: "FAT_CIGAM",
       0xcafebabf: "FAT_MAGIC_64", 0xbfbafeca: "FAT_CIGAM_64"}
FILE_TYPES = {1: "MH_OBJECT", 2: "MH_EXECUTE", 6: "MH_DYLIB", 8: "MH_BUNDLE"}
CPU = {12: "arm", 0x0100000c: "arm64"}

LC_LOAD_DYLIB = 0xC
LC_VERSION_MIN_IPHONEOS = 0x25
LC_BUILD_VERSION = 0x32
PLATFORM = {1: "macOS", 2: "iOS", 3: "tvOS", 4: "watchOS", 6: "macCatalyst",
            7: "iOS-simulator", 11: "visionOS"}


def _u32(b, off, be=False):
    return struct.unpack_from(">I" if be else "<I", b, off)[0]


def macho_info(data):
    """Return dict(archs=[...], filetype=int|None) for a Mach-O blob."""
    if len(data) < 8:
        return None
    m = _u32(data, 0)
    if m in FAT:
        n = _u32(data, 4, be=True)
        archs = []
        for i in range(min(n, 8)):
            cpu = _u32(data, 8 + i * 20, be=True)
            archs.append(CPU.get(cpu, hex(cpu)))
        return {"archs": archs, "filetype": None, "fat": True}
    if m in MAGIC:
        cpu = _u32(data, 4)
        ft = _u32(data, 12)
        return {"archs": [CPU.get(cpu, hex(cpu))], "filetype": ft, "fat": False}
    return None


def load_commands(data):
    """Return (build_version, dylibs) for a thin 64-bit Mach-O, else (None, [])."""
    if len(data) < 32 or _u32(data, 0) not in (0xfeedfacf, 0xcffaedfe):
        return None, []
    ncmds = _u32(data, 16)
    off = 32
    bv, dylibs = None, []
    for _ in range(min(ncmds, 512)):
        if off + 8 > len(data):
            break
        cmd, size = _u32(data, off), _u32(data, off + 4)
        if size < 8:
            break
        if cmd == LC_BUILD_VERSION and off + 16 <= len(data):
            plat, minos = _u32(data, off + 8), _u32(data, off + 12)
            bv = ("LC_BUILD_VERSION", plat,
                  "%d.%d.%d" % (minos >> 16, (minos >> 8) & 0xFF, minos & 0xFF))
        elif cmd == LC_VERSION_MIN_IPHONEOS and off + 12 <= len(data):
            v = _u32(data, off + 8)
            bv = bv or ("LC_VERSION_MIN_IPHONEOS", 2,
                        "%d.%d.%d" % (v >> 16, (v >> 8) & 0xFF, v & 0xFF))
        elif cmd == LC_LOAD_DYLIB and off + 12 <= len(data):
            noff = _u32(data, off + 8)
            s = data[off + noff: off + size].split(b"\x00")[0]
            try:
                dylibs.append(s.decode("utf-8", "replace"))
            except Exception:                        # noqa: BLE001
                pass
        off += size
    return bv, dylibs


def verify(path, expect_bid=None, expect_dylib=None, allow_dylib=False,
           require_prov=False):
    rows = []

    def add(name, ok, detail=""):
        rows.append((name, bool(ok), detail))

    if not os.path.isfile(path):
        add("ipa exists", False, path)
        return rows
    add("ipa exists", True, "%d bytes" % os.path.getsize(path))

    try:
        z = zipfile.ZipFile(path)
    except Exception as e:
        add("zip opens", False, str(e))
        return rows
    add("zip opens", True, "%d entries" % len(z.namelist()))

    names = z.namelist()
    apps = sorted({n.split("/")[1] for n in names
                   if n.startswith("Payload/") and len(n.split("/")) > 2
                   and n.split("/")[1].endswith(".app")})
    add("Payload/<X>.app present", len(apps) == 1, str(apps))
    if len(apps) != 1:
        return rows
    appdir = "Payload/%s/" % apps[0]
    app = apps[0]

    bad = [n for n in names if "\\" in n or n.startswith("/")]
    add("zip paths use '/' and are relative", not bad, str(bad[:3]))

    pl = appdir + "Info.plist"
    info = None
    if pl in names:
        try:
            info = plistlib.loads(z.read(pl))
            add("Info.plist parses", True, "%d keys" % len(info))
        except Exception as e:
            add("Info.plist parses", False, str(e))
    else:
        add("Info.plist parses", False, "missing")

    exe = (info or {}).get("CFBundleExecutable")
    add("CFBundleExecutable set", bool(exe), str(exe))

    if exe:
        ep = appdir + exe
        if ep in names:
            data = z.read(ep)
            mi = macho_info(data)
            add("executable present", True, "%d bytes" % len(data))
            add("executable is Mach-O", mi is not None,
                "magic=%s" % ("ok" if mi else data[:4].hex()))
            if mi:
                archs = mi["archs"]
                add("arch contains arm64", any(a.startswith("arm64") for a in archs),
                    str(archs))
                bv, dylibs = load_commands(data)
                if bv:
                    add("platform is iOS", bv[1] == 2,
                        "%s platform=%s(%s) minos=%s"
                        % (bv[0], bv[1], PLATFORM.get(bv[1], "?"), bv[2]))
                if expect_dylib:
                    add("LC_LOAD_DYLIB names " + expect_dylib,
                        any(expect_dylib in d for d in dylibs),
                        "; ".join(dylibs) or "no LC_LOAD_DYLIB")
                if allow_dylib:
                    add("filetype is MH_EXECUTE", True, "skipped")
                else:
                    add("filetype is MH_EXECUTE", mi["filetype"] == 2,
                        FILE_TYPES.get(mi["filetype"], str(mi["filetype"])))
        else:
            add("executable present", False, ep)

    bid = (info or {}).get("CFBundleIdentifier")
    if expect_bid:
        add("bundle id matches", bid == expect_bid, "%s (want %s)" % (bid, expect_bid))

    add("_CodeSignature/CodeResources", appdir + "_CodeSignature/CodeResources" in names)
    prov = appdir + "embedded.mobileprovision"
    if prov in names:
        add("embedded.mobileprovision present", True, "present")
    else:
        add("embedded.mobileprovision present", not require_prov,
            "REQUIRED but missing" if require_prov else "absent (fine for ad-hoc/TrollStore)")

    if expect_dylib:
        found = [n for n in names if n.endswith("/" + expect_dylib)]
        add("injected dylib in Frameworks/", bool(found), str(found))
        if exe:
            data = z.read(appdir + exe)
            add("main binary references dylib", expect_dylib.encode() in data)

    if appdir + "PIPELINE_PROOF.txt" in names:
        add("NOTE: bundle is a pipeline proof, not a KXP build", True,
            "PIPELINE_PROOF.txt present")

    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ipa")
    ap.add_argument("--bundle-id")
    ap.add_argument("--expect-dylib")
    ap.add_argument("--allow-dylib", action="store_true")
    ap.add_argument("--require-provision", action="store_true")
    a = ap.parse_args()

    rows = verify(a.ipa, a.bundle_id, a.expect_dylib, a.allow_dylib,
                  a.require_provision)
    width = max(len(r[0]) for r in rows) + 2
    fails = 0
    for name, ok, detail in rows:
        if not ok:
            fails += 1
        print("%-4s %-*s %s" % ("PASS" if ok else "FAIL", width, name, detail))
    print("\n%d/%d checks passed" % (len(rows) - fails, len(rows)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
