#!/usr/bin/env python3
# make_kxp_ipa.py — package the KXP harness binary + HUDSpringBoard.dylib into
# a minimal .app bundle and zip it as KXP.ipa (unsigned; CI ad-hoc signs the
# Mach-Os, the .ipa itself is signed later with zsign on the operator's host).

import os
import plistlib
import shutil
import subprocess
import sys


def main(out_dir: str, run_mode: str = "") -> None:
    out_dir = os.path.abspath(out_dir)
    binary = os.path.join(out_dir, "kxp")
    hud = os.path.join(out_dir, "HUDSpringBoard.dylib")
    if not os.path.exists(binary):
        print(f"missing binary: {binary}", file=sys.stderr)
        sys.exit(1)

    app_dir = os.path.join(out_dir, "KXP.app")
    if os.path.exists(app_dir):
        shutil.rmtree(app_dir)
    os.makedirs(app_dir, exist_ok=True)

    shutil.copy2(binary, os.path.join(app_dir, "kxp"))
    if os.path.exists(hud):
        fw = os.path.join(app_dir, "Frameworks")
        os.makedirs(fw, exist_ok=True)
        shutil.copy2(hud, os.path.join(fw, "HUDSpringBoard.dylib"))

    bundle_id = os.environ.get("KXP_BUNDLE_ID", "app.snowleopard6351.opal6411")
    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": "KXP",
        "CFBundleExecutable": "kxp",
        "CFBundleIdentifier": bundle_id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "KXP",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0.0",
        "CFBundleVersion": "1",
        "MinimumOSVersion": "15.0",
        "UIDeviceFamily": [1, 2],
    }
    if run_mode:
        info["KXPRunMode"] = run_mode
    with open(os.path.join(app_dir, "Info.plist"), "wb") as f:
        plistlib.dump(info, f)

    payload = os.path.join(out_dir, "Payload")
    if os.path.exists(payload):
        shutil.rmtree(payload)
    os.makedirs(payload, exist_ok=True)
    shutil.move(app_dir, os.path.join(payload, "KXP.app"))

    ipa = os.path.join(out_dir, "KXP.ipa")
    if os.path.exists(ipa):
        os.remove(ipa)
    subprocess.run(
        ["zip", "-qr", ipa, "Payload"],
        cwd=out_dir,
        check=True,
    )
    shutil.rmtree(payload, ignore_errors=True)
    print(f"wrote {ipa}")


if __name__ == "__main__":
    if len(sys.argv) < 2 or len(sys.argv) > 3:
        print(f"usage: {sys.argv[0]} OUT_DIR [RUN_MODE]", file=sys.stderr)
        sys.exit(2)
    main(sys.argv[1], sys.argv[2] if len(sys.argv) == 3 else "")
