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

### 2.1 直接写 OpenWrt 镜像（推荐，最省事）

用 Rufus 或 Balena Etcher 把 `openwrt-*-rpi-4-*-factory.img.gz` 直接写到 U 盘。

- Rufus：选 U 盘 → 选 `.img.gz`（Rufus 支持 gz 直读）→ 开始 → **DD 模式**
- 结果：U 盘上自动出现
  - p1：FAT32，约 256 MiB（`CONFIG_TARGET_KERNEL_PARTSIZE=256`）
  - p2：Linux，8192 MiB
  - 剩余 ~0.6 GiB（8 GB 盘放得下，见下方容量核算）

**注意**：8 GB U 盘实际可用约 7.45 GiB（7,629 MiB，按标称 8×10⁹ 字节折算）。
而 p1+p2 = 256+8192 = 8448 MiB = 8.25 GiB > 7.45 GiB，**写不下**。

所以 U 盘救援盘**必须用更小的分区尺寸**，见 2.2。

### 2.2 定制小分区镜像（8 GB U 盘专用，推荐）

单靠 Rufus 写现成镜像是写不进 8 GB U 盘的，因为镜像的 p2 就有 8192 MiB。

**先看实际占用，避免误判**（本次实测 `squashfs-factory.img.gz`，旧的 64/512 版）：

| 项 | 值 |
| --- | --- |
| 压缩后 | 105.4 MiB |
| 解压后原始大小 | 168.3 MiB |
| MBR 声明的 p1 | startLBA=8192（4.0 MiB 处），64.0 MiB |
| MBR 声明的 p2 | startLBA=147456（72.0 MiB 处），512.0 MiB |
| 分区表结束位置 | 584.0 MiB |

即**分区表决定镜像必须占多大**，与实际使用了多少无关。rootfs 实际内容
只有 ~100 MiB 左右，却被 512 MiB 的分区"撑"成了 584 MiB 的镜像。
所以救援盘的正确做法是**把 p2 调小到刚好够用**：

| p2 取值 | p1+p2 | 占 8 GB 盘比例 | 结论 |
| --- | --- | --- | --- |
| 8192 MiB | 8448 MiB (8.25 GiB) | 111% | ✗ 写不下 |
| 4096 MiB | 4352 MiB (4.25 GiB) | 57% | ✓ 可行，余量大 |
| **3072 MiB** | **3328 MiB (3.25 GiB)** | **44%** | ✓ **推荐**（rootfs 实测 ~100 MiB，3072 足够且留 30 倍余量） |
| 2048 MiB | 2304 MiB (2.25 GiB) | 30% | ✓ 更省，但装软件包会紧张 |

**做法 B（本地构建出小分区镜像）** —— 在本地 OpenWrt 源码树里：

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

产物：`bin/targets/bcm27xx/bcm2711/openwrt-*-rpi-4-*-factory.img.gz`
此时 p1=256 + p2=3072 = 3328 MiB ≈ 3.25 GiB，8 GB U 盘绰绰有余。

> **p2 改小会不会导致 rootfs 装不下？** 不会。本次实测 rootfs 内容约 100 MiB
> （见 `artifacts/config.buildinfo` 与 squashfs 实际尺寸），3072 MiB 有 30 倍余量。
> 但要注意：**改小 p2 后，刷回主固件（p2=8192）时分区布局会变化**，
> `sysupgrade` 会提示 `Partition layout has changed`，需交互确认（见第六节末）。

**做法 C（改镜像内部的分区表，最省编译）** —— 用 `ptgen` 或直接
`parted` 改 `factory.img` 的分区大小，但对新手不友好，且 `gen_rpi_sdcard_img.sh`
生成的镜像里 p2 是 ext4/squashfs，改小会破坏文件系统。**不推荐**。

> 结论：8 GB U 盘上做救援盘，**做法 B 是唯一可靠的**。
> 一次编译约 45-75 分钟，产物留着手边，以后刷坏随时重写 U 盘。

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

### 5.3 回到 SD 卡（救援完成）

```bash
# 断电 → 拔出 U 盘 → 插回（已修好的）SD 卡 → 上电
```

---

## 六、这张救援盘不能做的事（明确边界）

- **不能刷写 SD 卡**：RPi4B 没有把 U 盘镜像写回 SD 的能力（SD 卡槽不是可写块设备）
  —— 除非板上另接 USB 读卡器。救援盘的作用是"让板子活着并联网"，
  修 SD 卡要靠联网后用 `sysupgrade` 或重新烧卡。
- **不能救 SD 卡物理损坏**：卡坏了必须换卡。
- **p1 从 64 MiB 变 256 MiB 后，SD 卡的 p2 起始扇区会整体后移**：
  旧固件上做 `sysupgrade` 会提示 `Partition layout has changed. Full image
  will be written.` 且 **Abort 默认是 YES**，必须交互输入 `n`
  （或加 `-F` 强制、或 `printf 'n\n' | sysupgrade ...`）。这一点见 `docs/PARTITION.md`。

---

## 七、一次性检查清单

制作前：

- [ ] U 盘容量 ≥ 3.5 GiB（做法 B 下 p1+p2 = 3328 MiB）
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
