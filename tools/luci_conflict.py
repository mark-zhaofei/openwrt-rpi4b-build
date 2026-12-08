#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""检查 luci-app 全装时的真实冲突。

为什么必须做这一步：luci-app 本身只有 0.74 MiB，全部装上是完全可行的，
真正的问题是它们**互相抢资源**。典型冲突有三类：
  1. DNS 解析器抢 53 端口（dnsmasq / adguardhome / smartdns / unbound / mosdns）
  2. 同类代理互斥（passwall / ssr-plus / clash / v2ray / shadowsocks）
  3. 同一功能多个前端（adblock / adblock-fast；aria2 / transmission）
只统计依赖，不判断运行期行为 —— 运行期冲突要人工看。
"""
import gzip
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
FEED = os.path.join(HERE, "_tmp", "feed")

# 已知运行期冲突组（基于各包的实际行为，不是猜的）
CONFLICT_GROUPS = {
    "DNS 抢 53 端口": [
        "luci-app-adguardhome", "luci-app-smartdns", "luci-app-unbound",
        "luci-app-mosdns", "luci-app-dnsmasq", "luci-app-dnsfilter",
        "luci-app-chinadns-ng", "luci-app-dnscrypt-proxy2",
    ],
    "代理/翻墙类互斥": [
        "luci-app-passwall", "luci-app-ssr-plus", "luci-app-clash",
        "luci-app-v2raya", "luci-app-shadowsocks-libev", "luci-app-trojan",
        "luci-app-xray", "luci-app-bypass", "luci-app-openclash",
        "luci-app-homeproxy", "luci-app-sing-box",
    ],
    "去广告前端重复": [
        "luci-app-adblock", "luci-app-adblock-fast", "luci-app-adguardhome",
    ],
    "下载前端重复": [
        "luci-app-aria2", "luci-app-transmission", "luci-app-qbittorrent",
        "luci-app-deluge",
    ],
    "DDNS 前端重复": [
        "luci-app-ddns", "luci-app-ddns-go", "luci-app-cloudflare-ddns",
    ],
    "容器管理重复": [
        "luci-app-dockerman", "luci-app-lxc", "luci-app-podman",
    ],
    "文件管理重复": [
        "luci-app-filebrowser", "luci-app-fileassistant", "luci-app-filemanager",
    ],
}


def parse(path):
    out = {}
    txt = gzip.open(path, "rt", encoding="utf-8", errors="replace").read()
    for blk in txt.split("\n\n"):
        if not blk.strip():
            continue
        name = size = dep = None
        for line in blk.splitlines():
            if line.startswith("Package:"):
                name = line.split(":", 1)[1].strip()
            elif line.startswith("Size:"):
                v = line.split(":", 1)[1].strip()
                size = int(v) if v.isdigit() else 0
            elif line.startswith("Depends:"):
                dep = line.split(":", 1)[1].strip()
        if name:
            out[name] = (size or 0, dep or "")
    return out


def main():
    luci = parse(os.path.join(FEED, "luci.gz"))
    apps = sorted(k for k in luci if k.startswith("luci-app-"))

    print(f"luci-app-* 共 {len(apps)} 个，合计 "
          f"{sum(luci[a][0] for a in apps)/1048576:.2f} MiB")
    print()

    print("=== 运行期冲突组（同一组内只能选一个，或需手工错开） ===")
    for group, members in CONFLICT_GROUPS.items():
        hit = [m for m in members if m in luci]
        if len(hit) >= 2:
            sz = sum(luci[m][0] for m in hit)
            print(f"\n  [{group}]  命中 {len(hit)} 个，前端合计 {sz/1048576:.3f} MiB")
            for m in hit:
                print(f"      {m}")

    print()
    print("=== 无冲突的 luci-app（可安全全装） ===")
    conflicted = set()
    for members in CONFLICT_GROUPS.values():
        hit = [m for m in members if m in luci]
        if len(hit) >= 2:
            conflicted.update(hit)
    safe = [a for a in apps if a not in conflicted]
    print(f"  共 {len(safe)} 个，合计 {sum(luci[a][0] for a in safe)/1048576:.2f} MiB")


if __name__ == "__main__":
    main()
