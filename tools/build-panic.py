#!/usr/bin/env python3
"""打 DSH Panic Button 模块 zip：确定性、可校验。

Panic 是**独立模块**（自己的 module.prop / versionCode），不参与 DSH-Chroot 的
版本真源（version.env 与 bake-ledger.json 都不管它），所以单独一个打包器：
版本号只从 panic/module.prop 读，改一处。

用法:
    python3 tools/build-panic.py            # 生成 build/DSH-Panic-<version>.zip
    python3 tools/build-panic.py --check    # 与磁盘上的包逐字节比对，漂移 exit 1

退出码: 0 成功；1 漂移（--check）；2 输入不合规
"""

import hashlib
import io
import os
import re
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(ROOT, "panic")
BUILD = os.path.join(ROOT, "build")
PROP = os.path.join(SRC, "module.prop")

FIXED_DT = (1980, 1, 1, 0, 0, 0)
# 包里必须可执行的文件（其余 644）。用白名单而不是靠文件系统 mode：
# Windows 上 checkout 出来的文件没有 x 位，靠 mode 打包会得到刷不进去的包。
EXEC = {
    "customize.sh",
    "service.sh",
    "uninstall.sh",
    "bin/dsh-panic.sh",
    "META-INF/com/google/android/update-binary",
}
# 必须存在于包里的条目（少一个就是坏包）
REQUIRED = EXEC | {"module.prop", "webroot/index.html"}
SKIP_DIRS = {".git", "__pycache__", "build"}


def die(msg):
    sys.stderr.write("build-panic: %s\n" % msg)
    raise SystemExit(2)


def read_version():
    if not os.path.isfile(PROP):
        die("找不到 %s" % PROP)
    txt = open(PROP, encoding="utf-8").read()
    m = re.search(r"^version=(\S+)$", txt, re.M)
    if not m:
        die("module.prop 里读不到 version=")
    code = re.search(r"^versionCode=(\d+)$", txt, re.M)
    if not code:
        die("module.prop 里读不到 versionCode=")
    return m.group(1), int(code.group(1))


def collect():
    out = []
    for dirpath, dirnames, filenames in os.walk(SRC):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            arc = os.path.relpath(full, SRC).replace("\\", "/")
            if arc.startswith("build/"):
                continue
            out.append((arc, full))
    out.sort()
    return out


def build_bytes(entries):
    bio = io.BytesIO()
    with zipfile.ZipFile(bio, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for arc, full in entries:
            zi = zipfile.ZipInfo(arc, date_time=FIXED_DT)
            mode = 0o755 if arc in EXEC else 0o644
            zi.external_attr = (0o100000 | mode) << 16
            zi.create_system = 3
            zi.compress_type = zipfile.ZIP_DEFLATED
            with open(full, "rb") as fh:
                data = fh.read()
            if b"\r\n" in data:
                die("%s 含 CRLF —— Android 上 mksh 会报语法错误" % arc)
            z.writestr(zi, data)
    return bio.getvalue()


def main(argv):
    version, code = read_version()
    entries = collect()
    arcs = {a for a, _ in entries}
    missing = sorted(REQUIRED - arcs)
    if missing:
        die("包内缺少必需条目：%s" % ", ".join(missing))

    blob = build_bytes(entries)
    name = "DSH-Panic-%s.zip" % version
    out = os.path.join(BUILD, name)
    os.makedirs(BUILD, exist_ok=True)

    if "--check" in argv:
        if not os.path.isfile(out):
            die("%s 不存在，先跑一次不带 --check 的" % name)
        old = open(out, "rb").read()
        if old != blob:
            sys.stderr.write(
                "build-panic: 漂移 —— build/ 里的包与源码不一致（旧 %d B / 新 %d B）\n"
                % (len(old), len(blob))
            )
            raise SystemExit(1)
        print("一致：%s  %d B" % (name, len(blob)))
        return 0

    with open(out, "wb") as fh:
        fh.write(blob)
    print("版本：%s (versionCode %d)" % (version, code))
    print("条目：%d" % len(entries))
    for arc, _ in entries:
        print("  %s%s" % (arc, "  [755]" if arc in EXEC else ""))
    print("产物：build/%s" % name)
    print("大小：%d B" % len(blob))
    print("sha256：%s" % hashlib.sha256(blob).hexdigest())
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
