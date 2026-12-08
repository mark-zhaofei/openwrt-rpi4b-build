#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""下载指定 run 的固件产物并校验 sha256。

为什么要单独写：artifact 下载走一次 302 到 Azure Blob，Python urllib 会把
Authorization 头一起转发过去，导致 401。必须用 curl -L，且不要让 curl 泄漏 token。
产物解压后是 zip（GitHub artifact 总是 zip）。

用法:
    python tools/fetch_artifact.py <run_id> [输出目录]
"""
import io
import json
import os
import subprocess
import sys
import zipfile

REPO = "mark-zhaofei/openwrt-rpi4b-build"
API = f"https://api.github.com/repos/{REPO}"
TOKEN = os.environ["GH_TOKEN"]
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def api(path):
    out = subprocess.run(
        ["curl", "-sS", "--max-time", "60",
         "-H", f"Authorization: Bearer {TOKEN}",
         "-H", "Accept: application/vnd.github+json",
         f"{API}{path}"],
        capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    run_id = sys.argv[1]
    outdir = sys.argv[2] if len(sys.argv) > 2 else os.path.join(ROOT, "artifacts")
    os.makedirs(outdir, exist_ok=True)

    arts = api(f"/actions/runs/{run_id}/artifacts")["artifacts"]
    # 只要固件产物，不要 build-log-failure
    fw = [a for a in arts if a["name"].startswith("openwrt-rpi4b")]
    if not fw:
        print(f"没有固件产物。该 run 的 artifacts: "
              f"{[a['name'] for a in arts]}")
        return 1

    for a in fw:
        name = a["name"]
        size_mb = a["size_in_bytes"] / 1024 / 1024
        print(f"下载 {name} ({size_mb:.1f} MB, id={a['id']}) ...")
        # 关键：-L 跟随重定向；token 只发给 api.github.com（curl 默认会丢弃
        # 跨主机 Authorization，所以这里是安全的）
        zip_path = os.path.join(outdir, f"{name}.zip")
        subprocess.run(
            ["curl", "-sSL", "--max-time", "900", "--retry", "3",
             "-H", f"Authorization: Bearer {TOKEN}",
             "-o", zip_path,
             f"{API}/actions/artifacts/{a['id']}/zip"],
            check=True)

        with zipfile.ZipFile(zip_path) as z:
            names = z.namelist()
            z.extractall(outdir)
        os.remove(zip_path)
        print(f"  解开 {len(names)} 个文件: {names}")

    # 若产物里有 sha256sums.txt，就地校验
    sha_file = os.path.join(outdir, "sha256sums.txt")
    if os.path.exists(sha_file):
        print("\n=== sha256 校验 ===")
        r = subprocess.run(["sha256sum", "-c", "sha256sums.txt"],
                           cwd=outdir, capture_output=True, text=True)
        print(r.stdout or r.stderr)
        if r.returncode != 0:
            print("!!! 校验失败，不要刷这个包")
            return 2

    # 汇报关键事实：sysupgrade 镜像名字与 p2 预期
    print("\n=== 产物清单 ===")
    for f in sorted(os.listdir(outdir)):
        p = os.path.join(outdir, f)
        if os.path.isfile(p):
            print(f"  {os.path.getsize(p)/1024/1024:8.1f} MB  {f}")
    print("\nsysupgrade 镜像（用在线上刷的就是它）:")
    for f in sorted(os.listdir(outdir)):
        if "sysupgrade" in f:
            print(f"  {f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
