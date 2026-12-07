# SD 卡分区布局与 PARTSIZE 的关系

本文记录 2026-12-07 在真机上测出的分区布局，以及
`CONFIG_TARGET_ROOTFS_PARTSIZE` 从 104 改到 512 之后会发生什么。
写这份文档的原因：这两件事直接相关，但在上游文档里都不明显，很容易在
「改了大小却不知道为什么 /overlay 还是小」之间反复。

改完之后的实测结果在下一节，推算部分保留在后面作对照。

## 改完之后的实测结果（run 33 产物，已刷板）

`PARTSIZE=512` 的效果在**两个层面**都拿到了证据，不需要靠推断。

### 证据一：镜像文件内的分区表（刷机前就能验）

直接读 sysupgrade 镜像的 MBR，改前改后差别一目了然：

```
p1: type=0x0c  start=8192    count=131072  =  64.0 MiB   (kernel, vfat)
p2: type=0x83  start=147456  count=1048576 = 512.0 MiB   (rootfs)   ← 关键
```

p2 从 104 MiB 的 212992 扇区变成 **1048576 扇区 = 536870912 字节 = 512 MiB**，
与 `CONFIG_TARGET_ROOTFS_PARTSIZE=512` 精确相等。

镜像文件本身只有 168.28 MiB，结构是：

| 位置 | 内容 | 实测 |
| --- | --- | --- |
| offset 8192 扇区 (4 MiB) | p1 起点 | `mkfs.fat` 签名 |
| offset 147456 扇区 (72 MiB) | p2 起点 | **`hsqs` 魔数**（squashfs） |
| 72 MiB 起，squashfs 实际长度 | rootfs 只读部分 | **96.28 MiB** |
| p2 声明 512 MiB，减去上面 96.28 | 未写入文件的空白区 | 约 415.7 MiB |

那个 96.28 MiB 和构建日志里的 `Filesystem size 98590.79 Kbytes (96.28 Mbytes)`
逐字一致，说明读到的就是同一段数据。

### 证据二：刷到板上之后的分区与 overlay

`sysupgrade -T` 干跑会先告诉你它打算走哪条路，这句是决定性的：

```
upgrade: Reading partition table from bootdisk...
upgrade: Reading partition table from image...
Partition layout has changed. Full image will be written.
```

然后刷入，重启后实测：

| 项 | 刷前 | 刷后 | 说明 |
| --- | --- | --- | --- |
| `/sys/class/block/mmcblk0p2/size` | 212992 | **1048576** | 104 MiB → 512 MiB |
| 换算字节 | 109051904 | **536870912** | 正好 512 MiB |
| `/proc/partitions` p2 | 106496 KB | **524288 KB** | 单位是 KB，不是扇区 |
| `df -h /overlay` 总量 | 80.1 M | **413.7 M** | 涨了 5.2 倍 |
| `df -h /overlay` 可用 | 59.7 M | **356.7 M** | |

**`/overlay` 是 413.7 M，不是 512 M** —— 这正好印证了下面「共用空间」那一节：
p2 涨到 512 MiB 后，squashfs（96.28 MiB）和可写层共用这 512 MiB，
可写层 ≈ 512 − 96.28 ≈ 415.7 MiB，减去 ext4 元数据后可用 413.7 M。
换句话说，**p2 有多大，squashfs 与 overlay 之和就只能有多大**。

另外，刷完后板子的 DHCP 地址从 `.60` 漂到 `.135`（分区表重写导致重新入网），
`~/.ssh/config` 里的 `rpi4b` 别名要跟着改，或者直接用
`sh scripts/verify-remote.sh` 自动解析。

## 改之前的布局（改前那版固件，板子在 192.168.137.60）

```
/dev/mmcblk0        31166976 扇区 = 30436 MB   (32GB 卡)
├── mmcblk0p1        65536 扇区 =    64 MB      vfat, 挂 /boot
└── mmcblk0p2       106496 扇区 =   104 MB      容器分区
    ├── [0 .. 12MB)                             squashfs 只读镜像 (魔数 hsqs)
    └── loop0  offset=13303808 (12MB)           剩余部分当 ext4 可写层
        size = 187008 扇区 = 91 MB               <- 104 - 12 = 92，吻合
        └── /overlay  挂载点，实测可用 80.1M
```

关键事实：

| 项 | 值 | 说明 |
| --- | --- | --- |
| p2 分区大小 | **104 MB** | 正是 `TARGET_ROOTFS_PARTSIZE` 上游默认值 |
| squashfs 只读部分 | 12 MB（`loop.offset`） | 压缩后的 /rom |
| loop0（可写层） | 91 MB，offset 12 MB | 直接在**同一个 p2 内部**切出来 |
| /overlay 可用 | 80.1 M（19% used） | 91 MB 减去 ext4 元数据 |
| 卡总容量 | 30436 MB | |
| 实际使用 | 64 + 104 = **168 MB** | 卡上约 **30 GB 闲置未分配** |

**这个结构是理解一切的关键**：`/overlay` 不是独立分区，而是 p2 **内部**
由 `loop.offset` 切出来的一个区间。squashfs 和 ext4 可写层**共用 p2 的
104 MB**，所以 p2 有多大，两者之和就只能有多大。

> 这张卡是 32GB 的，但系统只占了前面 168 MB。后面 30 GB 从未被分配。
> 所以 `/overlay` 只有 80 MB **不是卡小，是分区没长大**。

## 把 PARTSIZE 改成 512 之后（以下是改之前的推算，已被上一节实测证实）

这一节写改名之前的推理过程，留着是因为它解释了**为什么是 512 而不是 256**，
以及失败点为什么由这个符号控制。结论部分已由上面的实测取代：
overlay 实际 413.7 M，与这里推算的「约 400 MB 出头」一致。

`config/Config-images.in` 里 `TARGET_ROOTFS_PARTSIZE` 的默认值就是 104
（单位 MiB），此前 `.config` 里从未写过这个符号，因此一直吃默认值。run 32
的失败正是这个默认值造成的：

```
error: ext4_allocate_best_fit_partial: failed to allocate 1603 blocks, out of space?
    Size: 109051904                     <- 正好 104 MiB
23.98% of uncompressed filesystem size (411144.75 Kbytes)   <- rootfs 401 MiB
```

### 怎么确认「改 PARTSIZE 就是对的修法」

看 run 32 完整日志里 `root.ext4` 那条实际命令，`-l` 就是 PARTSIZE：

```
make_ext4fs -L rootfs -l 109051904 -b 4096 -m 0 -T 1784877710 \
    .../root.ext4   .../root-bcm27xx/

# 109051904 字节 = 104 MiB  ←  CONFIG_TARGET_ROOTFS_PARTSIZE
```

所以 `make[5]: *** [image.mk:399: .../root.ext4] Error 1` 这个失败点，
确实由 PARTSIZE 控制，改它就能解决。**不要**去删包或裁 rootfs。

### 为什么选 512 而不是 256

用 run 32 日志里的真实数字验算：

| PARTSIZE | make_ext4fs -l | 未压缩 rootfs | 余量 | 结论 |
| --- | --- | --- | --- | --- |
| 104 MiB | 109051904 | 401.5 MiB | −297.5 MiB | 不够（run 32 就死在这） |
| 256 MiB | 268435456 | 401.5 MiB | **−145.5 MiB** | 仍然不够 |
| 512 MiB | 536870912 | 401.5 MiB | **+110.5 MiB** | 够（约 27% 余量） |

256 是个容易踩的中间值：看起来翻了一倍多，实际依然装不下。选 512。

镜像总大小也不成问题：`p2 = KERNEL_PARTSIZE(默认 64) + ROOTFS_PARTSIZE(512)
= 576 MiB`，而卡是 30436 MiB。

### 对 /overlay 的影响

改成 512 后，构建出的镜像里 p2 就是 512 MiB。按上面测出的结构，
`/overlay` 的可写层也会随之变大：可写层 ≈ p2 − squashfs（压缩后约 96 MB，
即构建日志里的 `Filesystem size 98590.79 Kbytes (96.28 Mbytes)`）。
也就是**约 400 MB 出头**，而不是简单的「512 减去一点」。这**顺带解决了
「overlay 太小」这个一直存在的问题**，不需要额外的分区扩容脚本。

> 注意一个容易想错的地方：`/overlay` 不是「p2 剩下的全部空间」那么宽松。
> squashfs 和 ext4 可写层**共用 p2 内的同一块区域**，两者之和受 p2 上限约束。
> 所以 p2 从 104 涨到 512，可写层大约从 80 MB 涨到 400 MB 量级，
> 而不是涨到 512。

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

## 升级步骤（这套步骤实际跑通过一次，2026-12-07）

地址**每次都可能变**，下面写成 `$B`，不要硬编码：

```sh
B=$(sh scripts/verify-remote.sh | sed -n 's/^board: (\S+).*/\1/p')
# 脚本第一行就打印 "board: <ip>   (resolved via ...)"

# 1. 备份配置并拉回电脑（8304 字节 / 43 项实测）
ssh root@$B 'sysupgrade -b /tmp/backup.tar.gz'
scp root@$B:/tmp/backup.tar.gz ./backup-$(date +%Y%m%d-%H%M%S).tar.gz

# 2. 传固件（必须是 squashfs-sysupgrade，不是 factory）
#    实测 110 MB 在热点链路上约 11 秒
scp openwrt-bcm27xx-bcm2711-rpi-4-squashfs-sysupgrade.img.gz root@$B:/tmp/fw.img.gz

# 3. 两端校验 sha256（本地 vs 板上，必须一致才继续）
sha256sum openwrt-bcm27xx-bcm2711-rpi-4-squashfs-sysupgrade.img.gz
ssh root@$B 'sha256sum /tmp/fw.img.gz'

# 4. 干跑一次（不写盘），确认输出里有这两行才算能刷
ssh root@$B 'sysupgrade -T /tmp/fw.img.gz'
#   upgrade: Reading partition table from bootdisk...
#   upgrade: Reading partition table from image...
#   Partition layout has changed. Full image will be written.

# 5. 正式升级（保配置）。写入时 SSH 会主动断开，这是正常的
ssh root@$B 'sysupgrade -v /tmp/fw.img.gz'

# 6. 等它回来 —— 注意 IP 很可能变了，不要死等原地址
sh scripts/verify-remote.sh
ssh root@$B 'cat /sys/class/block/mmcblk0p2/size; df -h /overlay | tail -1'
```

**第 6 步的 p2 扇区数应从 212992（104 MiB）变成 1048576（512 MiB）**，
这是「PARTSIZE 确实生效了」最硬的证据，比看 `df` 更可靠。

### 实测踩到的两个时间坑

1. **刷完 IP 会变**：本次 `.60` → `.135`。板上 ARP 条目在 Windows 上可能是
   **静态**的（`arp -a` 显示"静态"），删不掉也不会刷新，所以"ARP 里有 .60"
   不等于板子在线。判断在线要用 `Test-Connection`/`ping`，不是看 ARP 表。
2. **`partx` 重建期间 p1 会短暂消失**：这期间板上 `mmcblk0p1` 可能不存在，
   属于预期行为，不要去干预。

## 别踩的坑

1. **不要用 `sysupgrade -p`**：它跳过分区表恢复，p2 会保持 104 MB，
   `/overlay` 依旧是 80 MB —— 等于白改 PARTSIZE。
2. **不要用 `ext4-sysupgrade`**：这个目标和本文的 squashfs+overlay 布局不兼容。
3. **卡上剩 30 GB 闲置**：目前没有自动扩容。p2 已到 512 MiB，若要更大再单独
   做 growsd 方案；不要在改 PARTSIZE 的同一次里叠加，出问题无法区分。
4. **升级前先跑一遍 `verify.sh` 存档**：升级后配置虽会恢复，但若新固件把
   WiFi 弄坏，手上那份 PASS 报告就是「回到旧固件应该长什么样」的参照。
   用 `KEEP_REPORT=1 sh scripts/verify-remote.sh`，报告会存到 `reports/`。
