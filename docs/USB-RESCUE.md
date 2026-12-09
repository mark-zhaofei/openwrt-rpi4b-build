# U 盘救援盘：方案 A 失败后的退路

**目标**：当 SD 卡里的固件刷坏、启动不了、或者 WiFi 起不来导致远程失联时，
用一根 8 GB U 盘把板子救回"能启动、能 SSH、WiFi 能连上"的状态。

**核心结论先说**：RPi 4B 的 EEPROM 默认 `BOOT_ORDER=0xf41`，含义是
**SD 卡 → USB-MSD → 重试**，会自动循环。所以**拔掉 SD 卡，板子就自动从 U 盘启动**，
不需要改 EEPROM，不需要读卡器，不需要 u-boot 网络升级。

---

## 一、为什么这条路成立（证据）

Raspberry Pi 官方 bootloader 文档（`bcm2711_bootloader_config.md`）：

> `BOOT_ORDER` ... The bootmodes are attempted in lowest significant nibble
> to highest significant nibble order. E.g. `0xf41` means continuously trying
> SD card followed by USB mass storage.
>
> | 值 | 模式 | 说明 |
> | --- | --- | --- |
> | `0x1` | SD CARD | SD 卡（CM4 上是 eMMC） |
> | `0x4` | USB MSD | USB 大容量存储启动（2020-09-03 起） |
> | `0xf` | RESTART | 从第一个字段重新开始（2020-09-03 起） |
>
> **Default: `0xf41`**

`0xf41` 从右往左读 = `1`(SD) → `4`(USB-MSD) → `f`(RESTART)。
SD 卡不在位时直接落到 USB-MSD。这是 RPi 4B 出厂默认行为，**不需要任何配置**。

关键的三个前提：

1. **U 盘必须是有效的 RPi 启动介质**：即 FAT32 分区里有 `bootcode.bin` /
   `start4.elf` / `fixup4.dat` / `kernel8.img`（OpenWrt 的镜像已经自带这些）。
2. **SD 卡必须物理拔掉**（或卡内无有效启动文件）。留着 SD 卡会优先从 SD 启动。
3. **U 盘插在 USB 2.0 口更稳**（RPi 4B 的 USB 3.0 口在 UASP 下偶有兼容问题；
   我们的固件已编入 `kmod-usb-storage-uas`，两条路径都支持）。

---

## 二、制作 U 盘救援盘（PC 侧，Windows）

### 2.0 先把「写不写得下」这件事说准（实测，别猜）

这里原来写错了一次，必须纠正，因为结论直接决定你怎么做盘。

**关键事实：镜像文件的体积 ≠ 镜像里声明的分区体积。**

实测 `openwrt-bcm27xx-bcm2711-rpi-4-squashfs-factory.img.gz`（旧 64/512 版）：

| 项 | 实测值 |
| --- | --- |
| .gz 压缩包 | 105.4 MiB |
| 解压后 `.img` | **168.3 MiB**（176,454,428 字节） |
| MBR 里声明的 p1 | type=0x0c, startLBA=8192（4.0 MiB 处），131,072 扇区 = **64.0 MiB** |
| MBR 里声明的 p2 | type=0x83, startLBA=147456（72.0 MiB 处），1,048,576 扇区 = **512.0 MiB** |
| 分区表覆盖到 | 584.0 MiB（末扇区 (147456+1048576)×512 = 612,368,384 字节） |

所以 **168 MiB 的 .img 写进 8 GB U 盘完全没问题** —— 8 GB 标称盘实际
7,629 MiB（7.45 GiB），写 168 MiB 只占 2%。

那什么时候才会写不下？只有一种情况：**镜像里的分区表本身超出了 U 盘容量**。
新固件的 p1=256 + p2=28672，两者相加是 28,928 MiB，但 **MBR 实际跨度是
28,936.0 MiB**（多出 8 MiB，原因见下面 2.1）= 28.3 GiB ≫ 7,629 MiB，
这个**分区表**就放不进 8 GB 盘了，写盘工具会报错或截断。

一句话记住：**能不能写进 U 盘，看的是 MBR 分区表的总跨度，不是文件大小。**
而决定 MBR 跨度的是 `CONFIG_TARGET_KERNEL_PARTSIZE` 和
`CONFIG_TARGET_ROOTFS_PARTSIZE`。

另一条同样重要、之前也搞混过的事实：

> **主卡固件（p2=28672）绝对不能直接拿去当 U 盘救援盘。**
> 它的分区表跨度是 28,936.0 MiB（28.3 GiB），而 8 GB 盘只有 7,629 MiB ——
> 差 **21,307 MiB**，远远写不进去。
>
> 救援盘必须用**独立的小分区配置**（256+3072）单独构建，见下面 2.4。

### 2.1a 为什么「两个分区相加」永远差 8 MiB（这条是逐扇区验出来的）

上面表格里 `p1+p2` 和「MBR 实际跨度」总是差 **正好 8 MiB**，这不是笔误。
上游 `target/linux/bcm27xx/image/gen_rpi_sdcard_img.sh` 的分区生成是：

```sh
align=4096                       # 单位 KiB
set $(ptgen -o $OUTPUT -h 4 -s 63 -l $align \
        -t c  -p ${BOOTFSSIZE}M \
        -t 83 -p ${ROOTFSSIZE}M)
```

`ptgen` 收到 `-l 4096` 后换算成 **8192 扇区 = 4 MiB** 的对齐单位，而它对每个
分区的起始位置用的是 **(上一次结束位置 / 对齐单位 + 1) × 对齐单位** ——
注意那个 **+1**：即使上一分区刚好结束在对齐边界上，它也会**再前进一个单位**。
于是 p1 和 p2 各自的起点前都留了 4 MiB，合计 8 MiB 的「空隙」。

用真实 v24.10.8 镜像逐扇区对账（`squashfs-factory` 与 `ext4-factory` 两个
变体的 MBR 完全相同）：

| 项 | 公式推算 | 真实镜像 MBR |
| --- | --- | --- |
| p1 start | 8192 扇区 (4.0 MiB) | **8192** ✓ |
| p1 size | 131072 扇区 (64.0 MiB) | **131072** ✓ |
| p2 start | 147456 扇区 (72.0 MiB) | **147456** ✓ |
| p2 size | 1048576 扇区 (512.0 MiB) | **1048576** ✓ |
| span | 1196032 扇区 = 612,368,384 B = **584.0 MiB** | **612,368,384** ✓ |

所以「理论应 139264、实际 147456」这个 8192 扇区的差不是异常，是设计如此。
**这也解释了为什么 256 MiB 的 p1 会让 p2 从 264 MiB 而不是 256 MiB 开始。**

不想背公式时可以现场算，不用等构建出镜像：

```sh
python tools/check_image_fit.py --layout 256 3072
# p1: start=  8192 s ( 4.0 MiB) size=524288 s (256.0 MiB)
# p2: start=540672 s (264.0 MiB) size=6291456 s (3072.0 MiB)
# MBR span ends at 3,498,049,536 bytes (3336.0 MiB)
# NOT boot+root = 3328 MiB -- alignment adds 8.0 MiB
# VERDICT: FITS - margin 4,293.4 MiB
```

### 2.1 直接写镜像（推荐，只要有合尺寸的镜像就最省事）

用 Rufus 或 Balena Etcher 把 `openwrt-*-rpi-4-*-factory.img.gz` 写到 U 盘：

- Rufus：选 U 盘 → 选 `.img.gz`（Rufus 支持 gz 直读）→ **DD 模式**
- 写完后 U 盘上是
  - p1：FAT32（boot，放 `kernel8.img` / `bootcode.bin` / `dtb` / `overlays`）
  - p2：Linux（rootfs）
  - 分区表之后的空间**保持未分区**，不影响使用

**前提**：镜像的 `p1+p2` 必须 ≤ 7,629 MiB。所以（跨度一列是**实测/实算**的
MBR 末扇区，不是两个分区相加）：

| 镜像的分区配置 | p1+p2 | MBR 实际跨度 | 8 GB U 盘（7,629 MiB） |
| --- | --- | --- | --- |
| 256 + 28672（主卡新固件） | 28,928 MiB | **28,936.0 MiB** | ✗ 超出 **21,307 MiB** |
| 256 + 4096 | 4,352 MiB | 4,360 MiB | ✓ 余 3,269 MiB |
| **256 + 3072** | **3,328 MiB** | **3,336 MiB** | ✓ 余 4,293 MiB（**推荐**） |
| 64 + 512（旧固件，本文实测那只） | 576 MiB | 584 MiB | ✓ 余 7,045 MiB，但 p1 只有 64 MiB |

### 2.2 需要小分区镜像时怎么做（8 GB U 盘专用）

两条路，按你手头有什么选：

**路 A：已经有小分区的镜像 → 直接 2.1 写盘，跳过这一节。**

**路 B：只有主卡固件（p2=28672）→ 必须重新构建小分区镜像，或改用 2.4 的思路。**

重新构建的做法，在本地 OpenWrt 源码树里：

```bash
# 1. 取仓库
git clone https://github.com/mark-zhaofei/openwrt-rpi4b-build
cd openwrt-rpi4b-build

# 2. 按仓库里的 diffconfig 生成 .config，但把 p2 改小
cp config/diffconfig .config
sed -i 's/^CONFIG_TARGET_ROOTFS_PARTSIZE=.*/CONFIG_TARGET_ROOTFS_PARTSIZE=3072/' .config
sed -i 's/^CONFIG_TARGET_KERNEL_PARTSIZE=.*/CONFIG_TARGET_KERNEL_PARTSIZE=256/' .config

# 3. 构建（只需一次，之后救援盘随用随做）
make defconfig
grep -E '^CONFIG_TARGET_(KERNEL|ROOTFS)_PARTSIZE=' .config   # 确认 256 / 3072
make -j$(nproc) download
make -j$(nproc)
```

产物：`bin/targets/bcm27xx/bcm2711/openwrt-*-rpi-4-*-factory.img.gz`，
p1=256 + p2=3072，两个分区相加 3,328 MiB，**MBR 跨度 3,336 MiB**
（+8 MiB 对齐，见 2.1a），8 GB 盘（7,629 MiB）余 4,293 MiB，绰绰有余。

> **p2 改小会不会导致 rootfs 装不下？** 不会。rootfs 实际内容约 100 MiB，
> 3072 MiB 有 30 倍余量（见 `artifacts/config.buildinfo` 与 squashfs 实际尺寸）。
> 但要注意：**刷回主固件（p2=28672）时分区布局会变化**，
> `sysupgrade` 会提示 `Partition layout has changed` 并紧跟一句
> `Abort (y/N):`，**默认 N 即继续**；非交互下它不读输入，因此无需应答
> （见第六节末与 `docs/PARTITION.md`）。

**做法 C（改现成镜像内部的分区表）—— 不推荐**：用 `ptgen`/`parted` 改
`factory.img` 的分区大小，但 `gen_rpi_sdcard_img.sh` 生成镜像时已按原尺寸
`dd` 写入内容，改小会破坏 p2 上的 squashfs/ext4 文件系统。

### 2.3 只放救援最小集（更快，但需自己拼装）

如果你已经有任何一份 OpenWrt RPi4 镜像，可以只取它的 **boot 分区文件**，
再自己补一个能启动的最小 rootfs。但这需要手动准备
`kernel8.img` + `bootcode.bin` + rootfs，容易踩坑，不如 2.2 直接。

---

## 三、救援盘要保证的三件事

你说"让他能够启动 WIFI 连接即可"，对应三个硬指标：

| 指标 | 靠什么保证 | 本次 diffconfig 里的对应项 |
| --- | --- | --- |
| 能启动 | `kernel8.img` + `bootcode.bin` 在 p1 | 镜像自带 |
| 能进系统 | rootfs 可挂载且不崩 | squashfs 只读，最抗掉电 |
| WiFi 能连 | `kmod-brcmfmac`(板载) + `kmod-mt7601u`/`kmod-mt76x2u`(USB) + `wpad-basic-mbedtls` + `udhcpc` | 已在 diffconfig 全量勾选 |

**为什么一定要 squashfs 而不是 ext4 做救援盘**：
救援盘的使命是"在任何情况下都能起来"。ext4 在异常掉电后可能损坏、
触发 fsck 失败、进 emergency shell；squashfs 是只读压缩文件系统，
**结构上不可能被写坏**。所以救援盘固定用 squashfs 变体
（`openwrt-*-squashfs-factory.img.gz`）。

---

## 四、救援盘自带的最小 WiFi 救援配置

在仓库 `files/` 里已经有一套开机自动配 WiFi 的 overlay
（`etc/wifi-sta.conf` + `uci-defaults/99-wifi-apsta` +
`init.d/wifi-sta-failover`）。救援盘与主固件共用同一份 overlay，
所以插上救援 U 盘启动后，它会**自动尝试连你预设的热点**，连上就能 SSH。

如果连不上（比如热点改了密码），救援路径有三条，优先级从高到低：

1. **有线网口**（最稳，不依赖 WiFi）
   ```bash
   # RPi4B 只有一个千兆网口，默认 DHCP
   ssh root@<ip>       # 路由器后台看一下分到的地址
   ```
2. **串口控制台**（最底层的救命通道）
   接线：USB-TTL 的 GND→Pin6、RX→Pin8(TX)、TX→Pin10(RX)，
   115200 8N1。板子上电即出 u-boot 和内核日志。
3. **U 盘里的 `config.txt` 改 WiFi**：拔下 U 盘，在 PC 上编辑
   `p1/wifi-sta.conf`（纯文本，写 SSID/PSK），插回板子重启。

---

## 五、切换与验证

### 5.1 启动到救援盘

```bash
# 断电
# 拔出 SD 卡（关键！留着会优先从 SD 启动）
# 插入做好的救援 U 盘
# 上电
```

启动后确认走的是 U 盘：

```bash
# 看根设备是不是 U 盘（sda）而不是 mmcblk0
cat /proc/cmdline
mount | grep ' / '
lsblk

# 期望看到根挂在 /dev/sda2（U 盘），而不是 /dev/mmcblk0p2（SD 卡）
```

### 5.2 确认 WiFi 起来

```bash
iw dev                       # 应看到 wlan0 / wlan1
ip -br a                     # wlan0 是否拿到 IPv4
logread | grep -i 'wifi-sta\|wpa_supplicant' | tail -20
```

USB 网卡识别：

```bash
lsusb                        # 应有 0e8d:760c 和/或 0e8d:7612
dmesg | grep -i mt7601u | tail -20   # 期望 "registering new PHY" 或 wlan 出现
```

### 5.3 用板子上的向导走完整个流程（推荐）

固件里带了一个专门给这件事写的脚本：`usb-rescue-guide`。它做的事就是
"把当前状态查清楚，然后告诉你下一步敲什么"，**只读优先，不写任何配置**。

```bash
usb-rescue-guide               # 五步体检 + 下一步建议
usb-rescue-guide --list        # 只列出 U 盘上可刷的镜像
usb-rescue-guide --mount       # 探测到 U 盘但没挂载时，帮着挂上
usb-rescue-guide --flash [IMG] # 调 ota-upgrade --from-usb 真正刷写
```

五步体检输出的是这五件事，缺哪一步就停在哪儿：

| 步骤 | 查什么 | 没通过时告诉你的下一步 |
|---|---|---|
| 1) 从哪儿启动 | `/proc/cmdline` 的 `root=` + `/proc/mounts` 的根设备 | 判断现在跑在 SD / U 盘 / NAND 上 |
| 2) U 盘有没有认出来 | `/sys/block/sd*` 里 **device 路径落在 `.../usb...`** 的那些 | 给 a~d 四条排查（插口/驱动/供电/固件版本） |
| 3) 挂上了没有 | `/proc/mounts` 里该分区有没有挂载点 | 给出自动挂 / 手动挂两条命令 |
| 4) 有没有可刷的镜像 | 固定目录里 `*sysupgrade*.img[.gz]` / `*factory*.img[.gz]` | 告诉你要放哪种文件、Rufus 用 DD 模式 |
| 5) 无线起来了吗 | `/sys/class/ieee80211` + `iw dev` + 非 lo/eth 接口的 operstate | 指向 `logread` / `/etc/wifi-sta.conf` |

几个刻意做的选择，都对应过一个真实的坑：

- **按 USB 总线判定盘，不看设备名。** 判据是
  `readlink -f /sys/block/sda/device` 的结果落在 `*/usb*` 路径下。
  板子上 SD 卡是 `mmcblk0`、U 盘是 `sda`，但换台机器 `sda` 可能就是内置
  盘 —— 只按名字猜会把固件刷到不该刷的地方。
- **不依赖 `lsblk`。** 精简镜像里常常没有它，分区列表直接用
  `/sys/block/<dev>/<dev>*/partition` 读。
- **不用 `set -e`。** 这一条是用 shell 语义实测出来的：POSIX 规定
  `x=$(cmd)` 的退出码等于 `cmd` 的退出码，所以设备刚拔掉时
  `cat /sys/block/sda/size` 返回 1，`set -e` 会让脚本**在这一行静默
  终止** —— 而"设备刚拔掉"恰恰是最需要它开口说话的时刻。脚本里
  只开 `set -u`，所有取值赋值都带 `|| true` 并显式判空。

### 5.4 回到 SD 卡（救援完成）

```bash
# 断电 → 拔出 U 盘 → 插回（已修好的）SD 卡 → 上电
```

---

## 六、这张救援盘能做什么、不能做什么

**能做的事（这是它存在的意义）：**

- **让板子活着并联网。** U 盘里烧的是一个完整的 OpenWRT（不是裸内核），
  起来之后板载 `brcmfmac` 和 USB 网卡（`0e8d:760c` / `0e8d:7612`）按正常
  流程驱动，`wifi-sta-failover` 会去连 `/etc/wifi-sta.conf` 里的候选热点。
  网络一通，后面所有事都能做了。
- **刷写板子的内部闪存。** 注意这句话的准确含义：`ota-upgrade --from-usb`
  把 **U 盘上的镜像文件**读出来，写进**板子的 MMC/SPI 闪存**。它不会去
  写 U 盘本身。

**明确做不到的事：**

- **不能把镜像写回那张 SD 卡。** RPi4B 的 SD 卡槽在运行期不是一个普通
  可写块设备（Uboot/启动链占着它），所以"从 U 盘启动、顺手把镜像写回
  SD 卡"这条路不成立。SD 卡上的系统坏了，要么联网 `sysupgrade`，要么
  在 PC 上重新烧卡。板子上若另接 USB 读卡器，那是另一回事（等于多一块
  `sd*` 设备，此时**务必确认你要写的是哪一个**）。
- **不能救物理损坏的 SD 卡。** 卡坏了只能换。
- **不解决"分区表变了"这件事本身。** p1 从 64 MiB 变 256 MiB 后 SD 卡的
  p2 起始扇区整体后移，旧固件上做 `sysupgrade` 会提示
  `Partition layout has changed. Full image will be written.` 再跟一句
  `Abort (y/N):`

  **这里曾经写错过，值得记一笔。** 早期版本说"Abort 是默认答案，所以必须喂
  `n`"，`ota-upgrade` 里也真有一句 `printf 'n\n' | sysupgrade`。查上游源码后
  两半都反了：`platform.sh` 是 `ask_bool 0 "Abort"`（问"要不要中止"，默认
  **N=不中止**），而 `common.sh` 的 `ask_bool` 只在 `INTERACTIVE=1` 时读 stdin，
  `sysupgrade` 默认 `INTERACTIVE=0`，所以它**从不读**这个答案。喂 `n` 既多余、
  语义又相反（对 Abort 提问答 n = 是，请中止）。该管道已删除，
  `ota-upgrade` 现在直接 `sysupgrade -v`。细节见 `docs/PARTITION.md`。

---

## 七、一次性检查清单

制作前：

- [ ] U 盘容量 ≥ 3.5 GiB（做法 B 下 p1+p2 相加 3,328 MiB，MBR 跨度 3,336 MiB）
- [ ] U 盘里没有需要保留的数据（**写盘会全盘擦除**）
- [ ] 已确认镜像变体是 **squashfs-factory**（不是 ext4、不是 sysupgrade）
- [ ] `.config` 里 `TARGET_KERNEL_PARTSIZE=256`、`TARGET_ROOTFS_PARTSIZE=3072`

写盘后：

- [ ] p1（FAT32）里有 `bootcode.bin`、`start4.elf`、`fixup4.dat`、`kernel8.img`
- [ ] p1 里没有残留旧的 `*.elf` 冲突文件

上板后：

- [ ] 拔掉 SD 卡
- [ ] `/proc/cmdline` 里 root 指向 sda
- [ ] `lsusb` 能看到两颗网卡
- [ ] `iw dev` 有 wlan 接口
- [ ] 能 SSH 进来

---

## 八、附：为什么要 USB 存储编进固件

救援 U 盘要能启动，板上必须先能识别 U 盘。本次 diffconfig 已加入：

```
CONFIG_PACKAGE_kmod-usb-storage=y       # USB 存储核心
CONFIG_PACKAGE_kmod-usb-storage-uas=y   # UASP 协议（USB3.0 硬盘盒）
CONFIG_PACKAGE_kmod-scsi-core=y         # SCSI 中间层（上面两个依赖它）
CONFIG_PACKAGE_kmod-fs-vfat=y           # FAT32（救援盘 p1 就是 FAT32）
CONFIG_PACKAGE_dosfstools=y             # mkfs.vfat / fsck.vfat（板上自查）
```

依赖链：`kmod-usb-storage` → `kmod-scsi-core`（`CONFIG_USB_STORAGE` 在
`usb.mk` 里声明）→ `scsi_mod` / `sd_mod`（`block.mk`）；
`kmod-fs-vfat` 通过 `AddDepends/nls` 自动拉 `nls_cp437` / `nls_iso8859-1` / `nls_utf8`。

**注意**：`CONFIG_PACKAGE_kmod-fs-vfat=y` 在 bcm27xx 的 `DEFAULT_PACKAGES`
里本来就有，所以 guard 里它未必报错；但显式列出是为了防止将来有人改
`DEFAULT_PACKAGES` 时静默丢掉它。
