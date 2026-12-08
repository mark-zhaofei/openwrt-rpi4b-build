#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从官方 Packages 索引用真实数据回答「装全套要多大空间」。

为什么要写这个：opkg info 在板上逐个查 9611 个包会超时，而且板上 opkg
有个坑 —— 之前被 SIGTERM 杀掉的循环会残留 /var/lock/opkg.lock，
之后所有 opkg 命令都报 "Could not lock ... Resource temporarily unavailable"，
看起来像 opkg 坏了，其实只是锁没释放。在本地解析索引就没有这个问题。
"""
import gzip
import os

HERE = os.path.dirname(os.path.abspath(__file__))
FEED = os.path.join(HERE, "_tmp", "feed")


def parse(path):
    """返回 {包名: (Size, Depends)}"""
    out = {}
    txt = gzip.open(path, "rt", encoding="utf-8", errors="replace").read()
    for blk in txt.split("\n\n"):
        if not blk.strip():
            continue
        name = size = None
        dep = ""
        for line in blk.splitlines():
            if line.startswith("Package:"):
                name = line.split(":", 1)[1].strip()
            elif line.startswith("Size:"):
                v = line.split(":", 1)[1].strip()
                size = int(v) if v.isdigit() else 0
            elif line.startswith("Depends:"):
                dep = line.split(":", 1)[1].strip()
        if name and size:
            out[name] = (size, dep)
    return out


def main():
    feeds = {}
    for f in ["core", "base", "packages", "luci", "routing", "telephony"]:
        p = os.path.join(FEED, f + ".gz")
        if os.path.exists(p):
            d = parse(p)
            feeds[f] = d
            tot = sum(v[0] for v in d.values())
            print(f"{f:10s} {len(d):5d} 个包   Size 合计 {tot/1048576:8.1f} MiB")

    allpk = {}
    for f, d in feeds.items():
        for k, v in d.items():
            # 同名包以先出现的为准（core/base 优先）
            allpk.setdefault(k, v)
    total = sum(v[0] for v in allpk.values())
    print()
    print(f"去重后 {len(allpk)} 个包名, ipk 合计 {total/1048576:.1f} MiB")

    # luci-app 单独统计
    apps = {k: v for k, v in allpk.items() if k.startswith("luci-app-")}
    print(f"其中 luci-app-* : {len(apps)} 个, {sum(v[0] for v in apps.values())/1048576:.2f} MiB")
    print("  ^ 这印证了 luci-app 本身很轻，占空间的是它们的后端依赖")

    # 最占空间的 20 个
    print()
    print("体积最大的 20 个包:")
    for name, (sz, _) in sorted(allpk.items(), key=lambda kv: -kv[1][0])[:20]:
        print(f"  {sz/1048576:8.2f} MiB  {name}")


if __name__ == "__main__":
    main()
