# SD 卡分区布局与 PARTSIZE 的关系

本文记录 2026-12-07 在真机上测出的分区布局，以及
`CONFIG_TARGET_ROOTFS_PARTSIZE` 从 104 改到 512 之后会发生什么。
写这份文档的原因：这两件事直接相关，但在上游文档里都不明显，很容易在
「改了大小却不知道为什么 /overlay 还是小」之间反复。

## 现状（run 32 之前那版固件，板子 192.168.137.60）

```
/dev/mmcblk0        31166976 扇区 = 30436 MB   (32GB 卡)
├── mmcblk0p1        65536 扇区 =    64 MB      vfat, 挂 /boot
└── mmcblk0p2       106496 扇区 =   104 MB      squashfs (魔数 hsqs)
    └── loop0       187008 扇区 =    91 MB      backing_file = /mmcblk0p2
        └── /overlay  ext4, 实测可用 80.1M
```

关键事实：

| 项 | 值 | 说明 |
| --- | --- | --- |
| p2 分区大小 | **104 MB** | 正是 `TARGET_ROOTFS_PARTSIZE` 上游默认值 |
| p2 文件系统 | squashfs (`hsqs`) | 只读压缩镜像 |
| /overlay 载体 | `loop0`，backing = `/mmcblk0p2` | p2 内部再切出可写层 |
| /overlay 可用 | 80.1 M（19% used） | 被 104 MB 分区**硬限制** |
| 卡总容量 | 30436 MB | |
| 实际使用 | 64 + 104 = **168 MB** | 卡上约 **30 GB 闲置未分配** |

> 这张卡是 32GB 的，但系统只占了前面 168 MB。后面 30 GB 从未被分配。
> 所以 `/overlay` 只有 80 MB **不是卡小，是分区没长大**。

## 把 PARTSIZE 改成 512 之后

`config/Config-images.in` 里 `TARGET_ROOTFS_PARTSIZE` 的默认值就是 104
（单位 MiB），此前 `.config` 里从未写过这个符号，因此一直吃默认值。run 32
的失败正是这个默认值造成的：

```
error: ext4_allocate_best_fit_partial: failed to allocate 1603 blocks, out of space?
    Size: 109051904                     <- 正好 104 MiB
23.98% of uncompressed filesystem size (411144.75 Kbytes)   <- rootfs 401 MiB
```

改成 512 后，构建出的镜像里 p2 就是 512 MiB，`/overlay` 随之从 80 MB
涨到约 430 MB（512 减去 squashfs 占用）。这**顺带解决了「overlay 太小」
这个一直存在的问题**，不需要额外的分区扩容脚本。

### sysupgrade 会不会因此失败？

不会，但要理解它做了什么。`/lib/upgrade/platform.sh` 的逻辑是：

```sh
# 若本次升级保留分区（默认行为），比较旧分区表与镜像内分区表
if [ -n "$diff" ]; then
    # 分区表不一致 -> 直接用镜像重写盘头，再重建分区
    get_image "$@" | dd of="/dev/$diskdev" bs=2M conv=fsync
    partx -d - "/dev/$diskdev"      # 先删
    partx -a - "/dev/$diskdev"      # 再加
    return 0
fi
# 分区表一致 -> 逐分区 dd 覆盖，不动分区表
```

104 → 512 属于「分区表不一致」，会走**重写盘头 + `partx` 重建**这条路。
这正是想要的结果：p2 被扩成 512 MiB。风险点在 `partx -d` 之后、`-a`
之前的那一瞬间分区不存在，**此时断电会留下一个没有分区表的卡**，只能
插读卡器重烧。

所以升级时的纪律是：**不要断电、不要拔卡、等它自己重启完**。

### 一个已知的良性现象

`platform.sh` 里那段注释解释了为什么 `partx` 要**先删后加**、不能直接重加：

```sh
# Separate removal and addtion is necessary; otherwise, partition 1
# will be missing if it overlaps with the old partition 2
```

也就是说重建期间 p1（/boot）可能短暂“消失”，这是预期行为，重启后恢复。

## 升级步骤（当前地址 192.168.137.60）

```sh
# 0. 找到板子当前地址（会漂移，别硬编码）
sh scripts/verify-remote.sh     # 第一行就会打印 board: <ip>

# 1. 备份配置并拉回电脑
ssh root@192.168.137.60 sysupgrade -b /tmp/backup.tar.gz
scp root@192.168.137.60:/tmp/backup.tar.gz ./

# 2. 传固件（必须是 squashfs-sysupgrade，不是 factory）
scp openwrt-bcm27xx-bcm2711-rpi-4-squashfs-sysupgrade.img.gz \
    root@192.168.137.60:/tmp/fw.img.gz

# 3. 校验（对比发布页 sha256sums.txt）
ssh root@192.168.137.60 sha256sum /tmp/fw.img.gz

# 4. 干跑一次，确认镜像和配置都能解析（不写盘）
ssh root@192.168.137.60 'sysupgrade -T /tmp/fw.img.gz'

# 5. 正式升级（保配置）。写入时 SSH 会主动断开，这是正常的
ssh root@192.168.137.60 'sysupgrade -v /tmp/fw.img.gz'

# 6. 等 1~3 分钟，确认回来，并核对新分区大小
sh scripts/verify-remote.sh
ssh root@192.168.137.60 'df -h /overlay; cat /sys/class/block/mmcblk0p2/size'
```

**第 6 步的 p2 扇区数应从 212992（104 MB）变成约 1048576（512 MB）**，
这是「PARTSIZE 确实生效了」最硬的证据，比看 `df` 更可靠。

## 别踩的坑

1. **不要用 `sysupgrade -p`**：它跳过分区表恢复，p2 会保持 104 MB，
   `/overlay` 依旧是 80 MB —— 等于白改 PARTSIZE。
2. **不要用 `ext4-sysupgrade`**：这个目标和本文的 squashfs+overlay 布局不兼容。
3. **卡上剩 30 GB 闲置**：目前没有自动扩容。等 p2 到 512 MB 后如果还想要更大，
   再单独做 growsd 方案；不要在改 PARTSIZE 的同一次里叠加，出问题无法区分。
4. **升级前先跑一遍 `verify.sh` 存档**：升级后配置虽会恢复，但若新固件把
   WiFi 弄坏，手上那份 PASS 报告就是「回到旧固件应该长什么样」的参照。
