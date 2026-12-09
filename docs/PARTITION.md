# SD 卡分区布局与 PARTSIZE 的关系

本文记录 2026-12-07/09 在真机上测出的分区布局，以及
`CONFIG_TARGET_ROOTFS_PARTSIZE` 从 104 → 512 → 8192 → **28672** 的四次调整
各自会发生什么。
写这份文档的原因：这几件事直接相关，但在上游文档里都不明显，很容易在
「改了大小却不知道为什么 /overlay 还是小」之间反复。

推算部分保留在后面作对照。**当前基线是 `PARTSIZE=28672`（见下面第一节），
8192 是它的前身（从未刷板验证过），512 是更早一版且已实测。**

## ⚠️ 当前基线：PARTSIZE=28672（第四次调整，run 45 待刷板验证）

### 为什么从 8192 又提到 28672

8192 那一版的 `/overlay` 预期约 7.9 GiB，但它在**真正刷板前就被否掉了** ——
两个理由：

1. **板子上根本没有任何分区工具**。实测 `fdisk` / `parted` / `sgdisk` /
   `sfdisk` / `resize2fs` / `resize.f2fs` 全部不存在，`blockdev` 也没有。
   ⇒ p2 一旦定死，**只能重刷整盘**才能变大，不存在「先用小、以后扩容」。
   所以第一次就必须给足。
2. **卡上有 29.7 GiB，8192 会闲置 21 GiB**。而这些闲置空间一分钱不值，
   却换来「装不下就重刷」的风险。

28672 + 256 的跨度是 28,936.0 MiB，卡 30,436.5 MiB，余量 **1,500.5 MiB
（5.0%）**。刻意保留 ≥1 GiB：部分卡上标称容量虚高，且 `ptgen` 的 4096 字节
对齐每个分区要多吃 8 扇区。

### 关键约束：PARTSIZE 也决定 ext4 镜像大小

这是本次最容易踩的地方。`gen_rpi_sdcard_img.sh` 的写盘逻辑是：

```sh
set $(ptgen -o $OUTPUT ... -p ${BOOTFSSIZE}M -p ${ROOTFSSIZE}M ...)
dd bs=512 if="$BOOTFS" of="$OUTPUT" seek="$BOOTOFFSET"  conv=notrunc
dd bs=512 if="$ROOTFS" of="$OUTPUT" seek="$ROOTFSOFFSET" conv=notrunc
```

`ptgen` 只写盘头；两次 `dd` **只写各分区的实际内容**。因此：

| 镜像类型 | 内容大小 | 与 PARTSIZE 的关系 |
| --- | --- | --- |
| `squashfs-sysupgrade` | `p2 偏移 + 实际 squashfs 字节` | **无关**（下面有实测） |
| `ext4-sysupgrade` | `make_ext4fs -l $PARTSIZE` | **整个分区填满** |

run 33 产物实测印证了这一点（`zlib` 逐 member 解压，绕开 OpenWrt 尾部 metadata）：

```
squashfs-sysupgrade.img.gz   168.28 MiB（解压后）
ext4-sysupgrade.img.gz       584.00 MiB（解压后） = 64 + 512 + slack
```

⚠ **2026-12-09 修正**：早先这段把 squashfs 那行写成「96.28 MiB，与 PARTSIZE
无关，是分区填满后 gzip 压掉的」——**两半都不准**。168.28 MiB 的真实构成是：

```
72.0 MiB  = p2 偏移（ptgen -l 4096 把 p2 放在 LBA 147456）
96.5 MiB  = squashfs 实际内容（板上 /rom 实测）
```

72 + 96.5 ≈ 168.5，才对得上 168.28。所以 squashfs 镜像 = **p2 偏移 + 实际
squashfs 字节**，既不填满分区，也没有靠 gzip。

同一结论在救援镜像上再次验证：解压 88,796,685 B − p2 偏移 75,497,472 B
= 13,299,213 B，与 squashfs 超级块的 `bytes_used` 字段**精确相等**。

⇒ 若只把 PARTSIZE 改成 28672 而不动别的，ext4 镜像会变成 **≈ 28 GiB**，
runner 磁盘和上传时间都撑不住。所以 28672 必须和「关掉 ext4」绑在一起。

而 `config/Config-images.in` 的依赖链是：

```
TARGET_ROOTFS_EXT4FS      default y if USES_EXT4
TARGET_ROOTFS_PARTSIZE    depends on USES_ROOTFS_PART || TARGET_ROOTFS_EXT4FS
TARGET_IMAGES_GZIP        depends on TARGET_ROOTFS_EXT4FS || TARGET_x86 || ... || TARGET_loongarch64
```

⇒ **关掉 EXT4FS 会连带让 `TARGET_IMAGES_GZIP` 失去唯一满足的依赖**，
镜像就不再压缩。必须显式补 `CONFIG_TARGET_IMAGES_GZIP=y`。`config/diffconfig`
里这两行是成对出现的，改一个必须改另一个。

### 容量验算

```
卡：62333952 个 512B 扇区 = 30436.5 MiB（板上 /sys/block/mmcblk0/size 实测）
p1（kernel vfat）：256 MiB
p2（rootfs）：  28672 MiB，起于 264 MiB（ptgen 对齐后）
跨度：          28936.0 MiB，余量 1500.5 MiB
```

`squashfs` 与 overlay 共用 p2，所以预期 `/overlay` ≈ 28672 − 96.5 ≈
**28 GiB**（f2fs 元数据会略占）。刷板后要验的硬指标：

| 检查项 | 期望值 |
| --- | --- |
| `/sys/class/block/mmcblk0p1/size` | **524288** 扇区（256 MiB） |
| `/sys/class/block/mmcblk0p2/size` | **58720256** 扇区（28672 MiB） |
| `df -m /overlay` 总量 | **≥ 20000 MiB** |
| 镜像内 MBR p2 `count` | 与上面一致 |

> ⚠️ **不要把 PARTSIZE 再加到接近 30436**。余量只有 1500.5 MiB，再往上
> 就几乎没有缓冲。`ptgen -p` 的值若超出剩余空间，镜像内分区表会指向卡外，
> 刷进去等于把卡写坏。
>
> ⚠️ 8192 那一版里写「p2 已到 8 GiB，覆盖了装插件的需求」——**这个判断
> 后来被推翻了**。实测板上没有任何扩容工具，8 GiB 一旦不够只能重刷。

## 上一版基线：PARTSIZE=8192（从未刷板验证，已被 28672 取代）

这一版**没有**刷过板就被替换掉了：它的 `/overlay` 预期 7.9 GiB，但在
「板上无任何分区工具」这一事实面前，7.9 GiB 和 28 GiB 的差别不是偏好问题，
而是「够用 vs 要重刷」的区别。下面保留当时的推算过程作对照。

### 当时的推算

`squashfs` 与 overlay 共用 p2，预期 `/overlay` ≈ 8192 − 96.28 ≈ **7.9 GiB**。
要验的硬指标是 `/sys/class/block/mmcblk0p2/size` ≈ 16777216 扇区、
`df -h /overlay` ≈ 7.9 G。

### 证据一：镜像文件内的分区表（刷机前就能验）

直接读 sysupgrade 镜像的 MBR，改前改后差别一目了然：

```
p1: type=0x0c  start=8192    count=131072  =  64.0 MiB   (kernel, vfat)
p2: type=0x83  start=147456  count=1048576 = 512.0 MiB   (rootfs)   ← 关键
```

p2 从 104 MiB 的 212992 扇区变成 **1048576 扇区 = 536870912 字节 = 512 MiB**，
与 `CONFIG_TARGET_ROOTFS_PARTSIZE=512` 精确相等。（8192 版按同样算法应为
16777216 扇区，届时用同样方法复核。）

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
Abort (y/N):
```

第二行由 `ask_bool 0 "Abort"` 打印（`target/linux/bcm27xx/base-files/
lib/upgrade/platform.sh`）。**默认 N = 不中止 = 继续刷写**；且
`INTERACTIVE=0` 时 `ask_bool` 不读 stdin，所以非交互执行会直接往下走，
既不需要、也不能靠喂一个字母来控制它。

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

## 把 PARTSIZE 改成 512 之后（以下是第一次改之前的推算，已被实测证实）

这一节写第一次改名之前的推理过程，留着是因为它解释了**为什么当时选 512
而不是 256**，以及失败点为什么由这个符号控制。结论部分已由上面的实测取代：
overlay 实际 413.7 M，与这里推算的「约 400 MB 出头」一致。
（**注意：512 已被 8192 取代，8192 又被 28672 取代，本节的数值对当前基线
不再适用**，只作为方法对照保留；「PARTSIZE 怎么起作用」的机制说明保留。）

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
B=$(sh scripts/verify-remote.sh | awk '/^board: /{print $2; exit}')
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
#   Abort (y/N):     <- 默认 N=继续；非交互下不读输入，无需应答

# 5. 正式升级（保配置）。写入时 SSH 会主动断开，这是正常的
ssh root@$B 'sysupgrade -v /tmp/fw.img.gz'

# 6. 等它回来 —— 注意 IP 很可能变了，不要死等原地址
sh scripts/verify-remote.sh
ssh root@$B 'cat /sys/class/block/mmcblk0p2/size; df -h /overlay | tail -1'
```

**第 6 步的 p2 扇区数应变成期望值**（104→512 那两次是
`212992 → 1048576`；512→8192 应是 `→ 16777216`；**8192→28672 应是
`→ 58720256`**），这是「PARTSIZE 确实生效了」最硬的证据，比看 `df` 更可靠。
p1 同时应从 `131072`（64 MiB）变成 `524288`（256 MiB）。

### 实测踩到的两个时间坑

1. **刷完 IP 会变**：本次 `.60` → `.135`。板上 ARP 条目在 Windows 上可能是
   **静态**的（`arp -a` 显示"静态"），删不掉也不会刷新，所以"ARP 里有 .60"
   不等于板子在线。判断在线要用 `Test-Connection`/`ping`，不是看 ARP 表。
2. **`partx` 重建期间 p1 会短暂消失**：这期间板上 `mmcblk0p1` 可能不存在，
   属于预期行为，不要去干预。

## 别踩的坑

1. **不要用 `sysupgrade -p`**：它跳过分区表恢复，p2 会保持旧尺寸，
   `/overlay` 不会长大 —— 等于白改 PARTSIZE。
2. **不要用 `ext4-sysupgrade`**：这个目标和本文的 squashfs+overlay 布局不兼容。
   而且 PARTSIZE 越大，ext4 镜像就越大（28672 时约 28 GiB），这是 28672 必须
   搭配 `# CONFIG_TARGET_ROOTFS_EXT4FS is not set` 的原因。
3. **~~8192 之后卡上仍剩约 22 GiB 闲置~~（已被推翻）**：这条原写「p2 已到
   8 GiB，覆盖了装插件的需求，剩下的空间以后再吃」。实际结论相反 ——
   板上**没有任何分区工具**（`fdisk`/`parted`/`sgdisk`/`sfdisk`/`resize2fs`/
   `resize.f2fs`/`blockdev` 全缺），p2 定死后**只能重刷整盘才能变大**。
   所以不能「先留一点、以后再扩」，必须在第一次就给足：28672。
4. **升级前先跑一遍 `verify.sh` 存档**：升级后配置虽会恢复，但若新固件把
   WiFi 弄坏，手上那份 PASS 报告就是「回到旧固件应该长什么样」的参照。
   用 `KEEP_REPORT=1 sh scripts/verify-remote.sh`，报告会存到 `reports/`。
