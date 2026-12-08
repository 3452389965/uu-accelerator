#!/usr/bin/env python3
"""make_ipa.py -- build and sign KXP.ipa, or inject libKXP.dylib into a host app.

app mode (default):
    python tools/make_ipa.py --binary build/kxp
    -> build/KXP.ipa, ad-hoc signed (TrollStore-ready)

cert mode:
    python tools/make_ipa.py --binary build/kxp --sign cert \
        --cert ../_re/demo_sign/cert.p12 --password 1 \
        --prov ../_re/demo_sign/prov.mobileprovision --ent entitlements.plist

inject mode (the product shape: KXP inside an existing app):
    python tools/make_ipa.py --mode inject --host build/Host.app --dylib build/libKXP.dylib

Exit codes: 0 built+verified, 1 built but failed verification, 2 cannot build
(no Mach-O / no zsign / bad args).
"""
import argparse, os, plistlib, shutil, subprocess, sys, zipfile

HERE  = os.path.dirname(os.path.abspath(__file__))
KXP   = os.path.dirname(HERE)
REPO  = os.path.dirname(KXP)
ZSIGN = os.path.join(REPO, "_re", "tools", "zsign.exe")

sys.path.insert(0, HERE)
import verify_ipa

MAC_HINT = (
    "KXP needs an arm64/arm64e Mach-O. Build it on macOS or CI first:\n"
    "    cd KXP && make && make sign\n"
    "then re-run:  python tools/make_ipa.py --binary build/kxp\n"
)

def die(msg, code=2):
    sys.stderr.write(msg.rstrip() + "\n")
    sys.exit(code)

def info_plist(name, bid):
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": name,
        "CFBundleIdentifier": bid,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": name,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": "15.0",
        "UIDeviceFamily": [1],
        "UIRequiresFullScreen": True,
    }

def zip_payload(stage, out):
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for base, _, files in os.walk(stage):
            for fn in files:
                full = os.path.join(base, fn)
                arc = os.path.relpath(full, stage).replace(os.sep, "/")
                z.write(full, arc)

def run(cmd):
    print("+ " + " ".join(cmd))
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
    print(((r.stdout or "") + (r.stderr or "")).rstrip())
    return r.returncode

def build_app(a):
    out = a.out or os.path.join(KXP, "build",
                                "KXP-pipeline-proof.ipa" if a.proof else "KXP.ipa")
    binary = a.binary or os.path.join(KXP, "build", "kxp")
    if not os.path.isfile(binary):
        die("ERROR: no Mach-O at %s\n%s" % (binary, MAC_HINT))
    magic = open(binary, "rb").read(4).hex()
    if magic not in ("cffaedfe", "cafebabe", "cefaedfe", "bfbafeca"):
        die("ERROR: %s is not a Mach-O (magic %s)\n%s" % (binary, magic, MAC_HINT))

    stage = os.path.join(KXP, "build", "ipa-app")
    if os.path.isdir(stage):
        shutil.rmtree(stage)
    app = os.path.join(stage, "Payload", a.name + ".app")
    os.makedirs(app)

    with open(os.path.join(app, "Info.plist"), "wb") as f:
        plistlib.dump(info_plist(a.name, a.bundle_id), f)
    shutil.copy2(binary, os.path.join(app, a.name))

    if a.embed_src:
        src = os.path.join(app, "KXP-src")
        os.makedirs(src)
        flat = ("KXP.h", "KXP.m", "main.m", "sb_inject.h", "sb_inject.m",
                "Makefile", "README.md", "TEST-REPORT.md",
                "entitlements.plist", "entitlements.profile.plist")
        nested = (("hud", "HUDSpringBoard.m"),)
        for fn in flat:
            p = os.path.join(KXP, fn)
            if os.path.isfile(p):
                shutil.copy2(p, src)
        for d, fn in nested:
            p = os.path.join(KXP, d, fn)
            if os.path.isfile(p):
                os.makedirs(os.path.join(src, d), exist_ok=True)
                shutil.copy2(p, os.path.join(src, d))

    if a.proof:
        with open(os.path.join(app, "PIPELINE_PROOF.txt"), "w", encoding="utf-8") as f:
            f.write("Executable in this bundle is a STAND-IN: %s\n" % binary)
            f.write("KXP was not compiled on this host (no clang / iOS SDK).\n")
            f.write("Replace with a real build/kxp and re-run make_ipa.py.\n")

    os.makedirs(os.path.dirname(out), exist_ok=True)
    if a.sign == "none":
        zip_payload(stage, out)
        print(">> packed %s (unsigned)" % out)
    else:
        if not os.path.isfile(a.zsign):
            die("ERROR: zsign not found at %s" % a.zsign)
        cmd = [a.zsign, "-f", "-o", out]
        if a.sign == "adhoc":
            cmd.append("-a")
        else:
            cmd += ["-k", a.cert, "-p", a.password, "-m", a.prov, "-b", a.bundle_id]
            if a.ent:
                cmd += ["-e", a.ent]
        cmd.append(app)
        if run(cmd) != 0:
            die("ERROR: zsign failed")
        print(">> signed %s (%s)" % (out, a.sign))
    return out, a.bundle_id, None

def build_inject(a):
    host, dylib = a.host, a.dylib
    if not host or not os.path.exists(host):
        die("ERROR: --host missing or not found")
    if not dylib or not os.path.isfile(dylib):
        die("ERROR: no dylib at %s\n%s" % (dylib, MAC_HINT))
    # zsign archives by looking for a "Payload" directory next to the .app.
    # Handing it .../Payload/X.app makes the injection succeed but the archive
    # step fail with "Can't find payload directory", so pass the parent.
    target = host.rstrip("\\/")
    if target.lower().endswith(".app"):
        target = os.path.dirname(target)
    stem = os.path.splitext(os.path.basename(host.rstrip("\\/")))[0]
    out = a.out or os.path.join(KXP, "build", stem + "-kxp.ipa")
    if not os.path.isfile(a.zsign):
        die("ERROR: zsign not found at %s" % a.zsign)
    cmd = [a.zsign, "-f", "-o", out, "-l", dylib]
    if a.sign == "adhoc":
        cmd.append("-a")
    else:
        cmd += ["-k", a.cert, "-p", a.password, "-m", a.prov]
        if a.ent:
            cmd += ["-e", a.ent]
    cmd.append(target)
    if run(cmd) != 0:
        die("ERROR: zsign failed")
    print(">> injected %s -> %s" % (os.path.basename(dylib), out))
    return out, None, os.path.basename(dylib)

def report(out, bid, dyl, allow_dylib, require_prov):
    print("\n===== verify %s =====" % os.path.basename(out))
    rows = verify_ipa.verify(out, bid, dyl, allow_dylib=allow_dylib,
                             require_prov=require_prov)
    w = max(len(r[0]) for r in rows) + 2
    fails = 0
    for name, ok, detail in rows:
        if not ok:
            fails += 1
        print("%-4s %-*s %s" % ("PASS" if ok else "FAIL", w, name, detail))
    print("\n%d/%d checks passed" % (len(rows) - fails, len(rows)))
    if fails:
        print(">> ipa written but FAILED verification: %s" % out)
        return 1
    print(">> OK: %s" % out)
    return 0

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["app", "inject"], default="app")
    ap.add_argument("--binary"); ap.add_argument("--host"); ap.add_argument("--dylib")
    ap.add_argument("--out")
    ap.add_argument("--name", default="KXP")
    ap.add_argument("--bundle-id", default="com.kxp.harness")
    ap.add_argument("--sign", choices=["adhoc", "cert", "none"], default="adhoc")
    ap.add_argument("--cert"); ap.add_argument("--password", default="1")
    ap.add_argument("--prov"); ap.add_argument("--ent")
    ap.add_argument("--zsign", default=ZSIGN)
    ap.add_argument("--proof", action="store_true")
    ap.add_argument("--embed-src", dest="embed_src", action="store_true", default=True)
    ap.add_argument("--no-embed-src", dest="embed_src", action="store_false")
    ap.add_argument("--no-verify", action="store_true")
    a = ap.parse_args()
    if a.sign == "cert" and not (a.cert and a.prov):
        die("ERROR: --sign cert needs --cert and --prov")

    out, bid, dyl = build_app(a) if a.mode == "app" else build_inject(a)
    if a.no_verify:
        print("\n>> skipped verification; ipa at %s" % out)
        return 0
    return report(out, bid, dyl, allow_dylib=(a.mode == "inject"),
                  require_prov=(a.sign == "cert"))

if __name__ == "__main__":
    sys.exit(main())
