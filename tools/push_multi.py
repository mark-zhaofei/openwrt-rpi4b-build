#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""用 Git Data API 一次提交多个文件（无需 clone）。

之前遇到的两个坑，这里都处理了：
  1. POST /git/blobs 之后 PATCH /git/refs/heads/main 会间歇性返回 502，
     必须重试。API 返回 502 时响体是空的，json.loads 会直接炸，
     所以先看 HTTP 码再决定是否解析。
  2. Git Bash 的 /tmp 对 Python 不可见，所有临时文件都用绝对 Windows 路径。

用法:
    python tools/push_multi.py <提交信息文件> <文件1> [文件2 ...]
    文件名用仓库内路径（如 files/etc/banner）；本地源路径由 MANIFEST 决定。
"""
import base64
import json
import os
import subprocess
import sys
import time

REPO = "mark-zhaofei/openwrt-rpi4b-build"
API = f"https://api.github.com/repos/{REPO}"
TOKEN = os.environ["GH_TOKEN"]
BRANCH = "main"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

# 仓库内路径 -> 本地源文件（相对 ROOT）；mode 显式给出，避免丢失 755
MANIFEST = {
    "files/etc/banner": ("files/etc/banner", "100644"),
    "files/etc/uci-defaults/21-fix-kenzok8-feed": ("files/etc/uci-defaults/21-fix-kenzok8-feed", "100644"),
    "files/etc/uci-defaults/40-mt7612u-ap": ("files/etc/uci-defaults/40-mt7612u-ap", "100644"),
    # --- USB WiFi, event-driven (no stored USB topology names) ------------
    # /lib/usb-wifi.sh is sourced by the two hotplug hooks below and by the
    # uci-defaults fallback. mode 100644 on the .sh is intentional: it is only
    # ever `.`-sourced, never exec'd directly.
    "files/lib/usb-wifi.sh": ("files/lib/usb-wifi.sh", "100644"),
    "files/etc/hotplug.d/usb/40-usb-wifi": ("files/etc/hotplug.d/usb/40-usb-wifi", "100644"),
    "files/etc/hotplug.d/ieee80211/40-usb-wifi": ("files/etc/hotplug.d/ieee80211/40-usb-wifi", "100644"),
    # --- source patch for 0e8d:760c (see build.yml "Patch mt7601u") ------
    "patches/mac80211/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch":
        ("patches/mac80211/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch", "100644"),
    ".github/workflows/build.yml": ("staging/build.yml", "100644"),
    "files/etc/uci-defaults/99-wifi-apsta": ("files/etc/uci-defaults/99-wifi-apsta", "100644"),
    "files/etc/uci-defaults/98-debug-access": ("files/etc/uci-defaults/98-debug-access", "100755"),
    "config/diffconfig": ("staging/diffconfig", "100644"),
    "scripts/verify-remote.sh": ("scripts/verify-remote.sh", "100755"),
    "scripts/verify.sh": ("scripts/verify.sh", "100755"),
    "docs/PARTITION.md": ("docs/PARTITION.md", "100644"),
    "docs/BRANCHING.md": ("docs/BRANCHING.md", "100644"),
    "docs/USB-WIFI.md": ("docs/USB-WIFI.md", "100644"),
    "docs/BRANCHING-WORKFLOW-PLAN.md": ("docs/BRANCHING-WORKFLOW-PLAN.md", "100644"),
    "docs/DEBUG.md": ("staging/DEBUG.md", "100644"),
    "README.md": ("staging/README.md", "100644"),
    "tools/flash_board.sh": ("tools/flash_board.sh", "100755"),
    "tools/dl_artifact.sh": ("tools/dl_artifact.sh", "100755"),
    "tools/feed_size.py": ("tools/feed_size.py", "100755"),
    "tools/luci_conflict.py": ("tools/luci_conflict.py", "100755"),
    "tools/fix_mac_prefix.py": ("tools/fix_mac_prefix.py", "100755"),
    "tools/push_multi.py": ("tools/push_multi.py", "100755"),
    "tools/fetch_artifact.py": ("tools/fetch_artifact.py", "100755"),
}


def req(method, path, payload=None, retries=6, raw=False):
    """发一个 API 请求；5xx/空响应重试。返回解析后的 JSON。"""
    data = None
    headers = [f"Authorization: Bearer {TOKEN}",
               "Accept: application/vnd.github+json"]
    if payload is not None:
        data = json.dumps(payload)
        headers += ["Content-Type: application/json"]

    for attempt in range(1, retries + 1):
        cmd = ["curl", "-sS", "-X", method, "--max-time", "120",
               "-w", "\n%{http_code}", "-o", "-"]
        for h in headers:
            cmd += ["-H", h]
        if data is not None:
            cmd += ["--data-binary", "@-"]
        cmd.append(f"{API}{path}")

        r = subprocess.run(cmd, input=(data or ""), capture_output=True, text=True)
        body, _, code = r.stdout.rpartition("\n")
        code = code.strip()

        if code == "200" or code == "201":
            if raw:
                return body
            try:
                return json.loads(body)
            except json.JSONDecodeError:
                print(f"  [{method} {path}] {code} 但响应不是 JSON，重试 {attempt}/{retries}")
                time.sleep(4)
                continue
        if code in ("500", "502", "503", "504", ""):
            print(f"  [{method} {path}] HTTP {code or '(empty)'}，重试 {attempt}/{retries}")
            time.sleep(4 * attempt)
            continue
        raise SystemExit(f"!!! [{method} {path}] HTTP {code}\n{body[:800]}")

    raise SystemExit(f"!!! [{method} {path}] 重试 {retries} 次仍失败")


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 1
    msg_file = sys.argv[1]
    targets = sys.argv[2:]

    msg = open(msg_file, encoding="utf-8").read().strip()
    print(f"提交信息 {len(msg)} 字符，{len(targets)} 个文件")

    ref = req("GET", f"/git/ref/heads/{BRANCH}")
    base_sha = ref["object"]["sha"]
    print(f"基点 {BRANCH} = {base_sha}")

    base_commit = req("GET", f"/git/commits/{base_sha}")
    base_tree = base_commit["tree"]["sha"]
    print(f"基点 tree = {base_tree}")

    entries = []
    for t in targets:
        if t.startswith("-"):
            # "-<path>" retires that path from the tree (sha=None, mode 0).
            # Used to remove push-baseline.sh, which cannot work on a machine
            # where git has no github credentials but curl does.
            entries.append({"path": t[1:], "mode": "100644", "type": "blob", "sha": None})
            print(f"  delete {t[1:]}")
            continue
        if t not in MANIFEST:
            raise SystemExit(f"!!! {t} 不在 MANIFEST 里")
        src, mode = MANIFEST[t]
        p = os.path.join(ROOT, src)
        content = open(p, "rb").read()
        b64 = base64.b64encode(content).decode()
        blob = req("POST", "/git/blobs", {"content": b64, "encoding": "base64"})
        print(f"  blob {t}  {len(content)} 字节  {blob['sha'][:12]}  mode={mode}")
        entries.append({"path": t, "mode": mode, "type": "blob", "sha": blob["sha"]})

    tree = req("POST", "/git/trees", {"base_tree": base_tree, "tree": entries})
    print(f"新 tree = {tree['sha']}")

    commit = req("POST", "/git/commits", {
        "message": msg, "tree": tree["sha"], "parents": [base_sha]})
    print(f"新 commit = {commit['sha']}")

    req("PATCH", f"/git/refs/heads/{BRANCH}", {"sha": commit["sha"]})
    print(f"\n已推送 {BRANCH} -> {commit['sha']}")
    print(f"https://github.com/{REPO}/commit/{commit['sha']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
