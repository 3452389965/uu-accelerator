#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
IPA 打包：把 Payload 目录打成 IPA，确保非 ASCII 文件名写入
ZIP general purpose bit 11（UTF-8 filename flag）。

用法：
    python3 Kernel/tools/pack_ipa.py <Payload 父目录> <输出.ipa> [Payload 子目录名]

示例：
    python3 Kernel/tools/pack_ipa.py build UU加速器.ipa Payload

问题背景：
    macOS 上的 Info-ZIP `zip -qry` 把中文文件名的 UTF-8 字节直接写进
    zip 条目，却不设置 0x800 flag。全能签等按 cp437 解读 →
    UU加速器.app 变成 UUσèáΘÇƒσÖ¿.app。
    Python zipfile 对非 ASCII 文件名自动设置 flag_bits & 0x800。
"""
import os
import sys
import zipfile


def pack(stage: str, out: str, subdir: str = "Payload") -> str:
    root = os.path.join(stage, subdir)
    if not os.path.isdir(root):
        raise SystemExit("ERROR: no directory: %s" % root)

    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    tmp = out + ".tmp"
    count = 0
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as z:
        for base, dirs, files in os.walk(root):
            dirs.sort()
            files.sort()
            for fn in files:
                full = os.path.join(base, fn)
                arc = os.path.relpath(full, stage).replace(os.sep, "/")
                z.write(full, arc)
                count += 1
    os.replace(tmp, out)

    # 自检：任何非 ASCII 条目必须设 UTF-8 flag (0x800)，且能正确往返解码。
    with zipfile.ZipFile(out) as z:
        for info in z.infolist():
            raw = info.filename.encode("utf-8") if (info.flag_bits & 0x800) else info.filename.encode("cp437", "replace")
            if not raw.isascii() and not (info.flag_bits & 0x800):
                raise SystemExit(
                    "ERROR: non-ASCII entry without UTF-8 flag: %s (raw=%r)"
                    % (info.filename, raw)
                )
    print("IPA=%s entries=%d utf8_flags_ok=yes" % (out, count))
    return out


if __name__ == "__main__":
    if len(sys.argv) < 3:
        raise SystemExit("usage: pack_ipa.py <stage dir> <out.ipa> [Payload]")
    pack(sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "Payload")
