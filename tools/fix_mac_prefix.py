#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""一次性纠正 DE-A6-32 -> DC-A6-32 的全局错误。

背景（这是本项目最典型的"错误推断滚雪球"案例）：
  某次在 ARP 表里看到 192.168.137.60 / de-a6-32-92-33-7f，据此推断
  "WiFi STA 前缀是 DE-A6-32，DC-A6-32 是 eth0"，并写进 7 个文件
  （banner / README / BRANCHING / verify.sh / verify-remote.sh）。

  2026-12-08 在板上直接实测，真相恰好相反：
      ip link show phy0-sta0 -> link/ether dc:a6:32:92:33:7e   <- STA
      ip link show eth0      -> link/ether dc:a6:32:92:33:7c   <- eth0
      ip link show br-lan    -> link/ether dc:a6:32:92:33:7c   <- eth0 桥接
  ARP 表当前条目也能印证：192.168.137.9 = dc-a6-32-92-33-7e。

  更关键的是：两者**前缀相同**（都是 DC-A6-32），只在末字节差 2。
  所以"按前缀区分 eth0 与 STA"根本不成立 —— 这是原推断的方法论错误。
  正确的区分依据是完整 MAC，而且一旦用 macaddr 固定下来，MAC 就是稳定的。

本脚本只做文本替换，不做语义改写；语义段落由调用者手工确认。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# (相对路径, 是否必须命中)
TARGETS = [
    "files/etc/banner",
    "scripts/verify.sh",
    "scripts/verify-remote.sh",
    "docs/BRANCHING.md",
    "staging/README.md",
]

# 统一替换：各种写法的 DE 前缀 -> DC 前缀
REPLACEMENTS = [
    ("DE-A6-32", "DC-A6-32"),
    ("de-a6-32", "dc-a6-32"),
    ("de:a6:32", "dc:a6:32"),
    ("dea632", "dca632"),
]


def main():
    dry = "--apply" not in sys.argv
    print("模式:", "DRY RUN（加 --apply 才真正写入）" if dry else "APPLY")
    print()
    total = 0
    for rel in TARGETS:
        p = os.path.join(ROOT, rel)
        if not os.path.exists(p):
            print(f"  跳过（不存在）{rel}")
            continue
        s = open(p, encoding="utf-8").read()
        orig = s
        hits = 0
        for a, b in REPLACEMENTS:
            n = s.count(a)
            if n:
                s = s.replace(a, b)
                hits += n
        if hits:
            print(f"  {rel}: 替换 {hits} 处")
            total += hits
            if not dry:
                open(p, "w", encoding="utf-8", newline="").write(s)
        else:
            print(f"  {rel}: 无命中")
    print()
    print(f"合计 {total} 处")
    if dry:
        print("确认无误后加 --apply 执行")


if __name__ == "__main__":
    main()
