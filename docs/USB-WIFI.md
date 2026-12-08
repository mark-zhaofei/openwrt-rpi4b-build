# USB WiFi 适配：MT7601U 与 MT7612U

本文记录 2026-12-08 在 RPi 4B 上适配两颗 MediaTek USB 无线网卡的全过程与结论。
核心结论先说：**这两颗芯片都不可能用 `opkg install` 装上驱动，必须编进固件**；
其中 **MT7612U 能做 AP，MT7601U 绝对不能**。

## 一、两颗芯片分别是什么

| USB ID | 芯片 | 标准 | 频段 | 能否做 AP |
| --- | --- | --- | --- | --- |
| `0e8d:760c` | MT7601U | 802.11n | 2.4 GHz | **不能**（驱动层就不支持） |
| `0e8d:7612` | MT7612U | 802.11a/b/g/n/ac | 2.4 + 5 GHz | **能**，且是 2x2 ac |

### 怎么确认 760c 是 MT7601U 而不是 mt76x0u

不要靠 PID 猜。内核驱动表里 `0e8d:760c` 这个组合**根本不存在**：

- `mt7601u/usb.c` 的 ID 表里 MediaTek(0e8d) 只有 `760a`、`760b`；`760c` 出现在
  `148f:760c`（Ralink VID）那一行。
- `mt76x0/usb.c` 的 0e8d 只有 `7610`。
- `mt76x2/usb.c` 是 `7612`、`7632` 等。

所以刚插上时 `Driver=(none)`，系统不认识它。真正的判据是**端点布局**：

```
板上实测：  8 个 Bulk 端点，IN 0x84/0x85，OUT 0x04..0x09
mt7601u/usb.h 要求：  __MT_EP_IN_MAX=2  +  __MT_EP_OUT_MAX=6
   IN : PKT_RX, CMD_RESP
   OUT: INBAND_CMD, AC_BK, AC_BE, AC_VI, AC_VO, HCCA
```

这个 **2 IN + 6 OUT** 的组合是 MT7601 独有的。mt76x0u 的端点布局不同。
换句话说：`0e8d:760c` 只是这颗模组厂自己改的 VID/PID，芯片本身仍是 MT7601，
需要在 ID 表里补一行才能被驱动认领（本仓库的做法是直接编 mt7601u 驱动，
见下节）。

## 二、为什么不能 opkg 装：kernel 指纹对不上

这是本次最关键的一条，也是最容易误判成「网络问题」的一条。

板上 `opkg install kmod-mt76x2u` 的真实报错：

```
* pkg_hash_check_unresolved: cannot find dependency kernel (= 6.6.144~f99b5a30a0b92b52358d2c9b6a760213-r1) for kmod-mac80211
* pkg_hash_fetch_best_installation_candidate: Packages for kmod-mac80211 found,
  but incompatible with the architectures configured
...  整条依赖链每一条都是同一个错
* opkg_install_cmd: Cannot install package kmod-mt76x2u.
```

对照两边：

| | kernel build-id |
| --- | --- |
| 板上（自建固件） | `6.6.144~a26acad5e3df59374af9ab387e0383b5-r1` |
| 官方 kmod feed 要求 | `6.6.144~f99b5a30a0b92b52358d2c9b6a760213-r1` |

板上 `/etc/openwrt_release` 里 `DISTRIB_TAINTS='no-all'`，说明这是**自建固件**，
kernel 的 build-id 是本地算出来的，永远不可能等于官方 feed 里的值。
所以：

> **任何 kmod 都必须进固件一起编，没有刷完机再装的路。**

注意 `Packages.gz` 本身是能下载的、signature 也能过（先说「找不到包」的人
往往是没加 kmods feed，见下节），真正卡住的是依赖里的 kernel 版本精确匹配。

## 三、kmod 包在哪个 feed（容易找错）

OpenWrt 的 kmod 不在 `packages/<arch>/<feed>/` 下面，而在 target 专属的
`kmods/<kernel-build-id>/` 里。找错的典型症状是 `grep ^Package: kmod-` 返回 0。

正确的路径（板上实测可访问）：

```
https://downloads.openwrt.org/releases/24.10.8/targets/bcm27xx/bcm2711/kmods/6.6.144-1-f99b5a30a0b92b52358d2c9b6a760213
```

该 feed 里 **1133 个包**，`kmod-mt7601u` / `kmod-mt76x2u` 都在。

> 顺带一条：feed 目录名里的 `6.6.144-1-f99b5a30…` 与包依赖里写的
> `6.6.144~f99b5a30…` **分隔符不同**（`-1-` vs `~`），这是正常的，
> 前者是目录名、后者是包的 kernel 版本字段，不要以为是两个东西。

## 四、MT7601U 为什么不能做 AP（硬结论）

驱动源码只有一位：

```c
/* drivers/net/wireless/mediatek/mt7601u/init.c:612 */
wiphy->interface_modes = BIT(NL80211_IFTYPE_STATION);
```

要点：

1. 只有 `STATION` 一位，没有 `AP` / `ADHOC` / `MESH`。
2. `wiphy->iface_combinations` **从未被赋值**，所以 `iw phy` 连一个 AP 组合
   都不会列出来 —— 不是「能建但不能用」，是「建都建不了」。
3. 把 `BIT(NL80211_IFTYPE_AP)` 补进那一行**也不够**：该驱动里没有
   beacon / `start_ap` 的实现路径（`bss_info_changed` 存在，但没有发 beacon
   的实现），接口能起来、然后发不出 beacon，客户端搜不到。
4. 它内置了 `WIPHY_FLAG_SUPPORTS_TDLS` 和 `NL80211_FEATURE_ACTIVE_MONITOR`，
   也支持 `IEEE80211_AMPDU_*` 聚合 —— 即「做 STA + 抓包」是好用的，
   这正是它该被用的方式。

结论：**把 MT7601U 当成只能做 STA 的上行网卡**。

## 五、MT7612U 为什么能做 AP

驱动源码有实打实的 AP 支持：

```c
/* drivers/net/wireless/mediatek/mt76/mt76x02_util.c:45 */
    BIT(NL80211_IFTYPE_AP)
```

它能同时给出 `ADHOC / STATION / MESH_POINT / AP` 这几种接口类型，说明 AP
是**实现了**的，不只是一个声明位。

这在本文这个板子上有额外意义：板载 CYW43455 **不能 AP+STA 并发**
（见 `docs/WIFI.md`），而 STA 上行是这块板唯一的远程通道。插上 MT7612U 之后，
终于可以「CYW43455 继续做 STA 上行 + MT7612U 开 AP」：

```
phy0   CYW43455（板载）  → STA 上行，承载 SSH / LuCI
phy?   MT7612U（USB）    → AP，802.11ac
phy?   MT7601U（USB）    → 闲置，只做 STA 用
```

## 六、802.11ac 要单独开，默认是关的

开了 `kmod-mt76x2u` 不等于有 ac AP。hostapd 这边是独立符号：

```
package/network/services/hostapd/Config.in:34
    config DRIVER_11AC_SUPPORT
        bool
        default n
package/network/services/hostapd/Makefile:75
    CONFIG_IEEE80211AC=$(HOSTAPD_IEEE80211AC)
```

不设 `CONFIG_DRIVER_11AC_SUPPORT=y`，hostapd 编译时就不带 ac 支持，
AP 会**静悄悄**以 802.11n 起来，而芯片本身是 ac 的。

> **纠错**：我曾以为「wpad-basic 不支持 ac，要换 wpad-mbedtls」。
> 这是错的 —— ac 由上面的 `DRIVER_11AC_SUPPORT` 控制，和 wpad 变体无关。
> 换 wpad 变体只会白白替换掉承载唯一远程通道的那个 wifi 二进制。
> 已撤回，并加了 guard 提醒。

## 七、固件不用单独选，驱动会带

| 包 | 负责装什么 |
| --- | --- |
| `kmod-mt76x2-common` | `/lib/firmware/mt7662.bin`、`mt7662_rom_patch.bin` |
| `kmod-mt76x2u` | 软链 `mt7662u.bin -> ../mt7662.bin`、`mt7662u_rom_patch.bin` |
| `kmod-mt7601u` | 依赖 `mt7601u-firmware`（纯数据包，无 kernel pin） |

所以 `config/diffconfig` 里只需要两个 `CONFIG_PACKAGE_kmod-*`，中间那些
`-common` / `-usb` 是 HIDDEN 包，**不能手工列**（列了会因 HIDDEN 报错）。

## 八、配置改动清单

`config/diffconfig`：

```
CONFIG_PACKAGE_kmod-mt7601u=y
CONFIG_PACKAGE_kmod-mt76x2u=y
CONFIG_PACKAGE_kmod-mac80211=y      # 板载 brcmfmac 只带 cfg80211，soft-MAC 需要它
CONFIG_DRIVER_11AC_SUPPORT=y        # 否则 AP 只能是 11n
```

`files/etc/uci-defaults/40-mt7612u-ap`：首次启动配 AP，两个设计要点：

1. **按 USB 拓扑路径绑定**（`path='usb2-2'`），不用 wiphy 索引。
   uci 的 `path` 是**设备路径**，板载 radio 用的是
   `platform/soc/fe300000.mmcnr/mmc_host/mmc1/mmc1:0001/mmc1:0001:1`；
   USB 设备对应的就是拓扑名。用 wiphy 索引错两次：它不是合法的 `path`
   取值，而且 cfg80211 按探测顺序分配，插拔任何网卡都会变。
   （第一版脚本就写成了 `${WIPHY}`，已在板上用 uci 实测修正。）
2. **只配 2.4 GHz 信道 6**：不需要 DFS，任何客户端都连得上。5 GHz 是文档里
   给出的加项（`band '5g'` + `channel '36'`），不是默认。

脚本在设备不在、或驱动没建出 wiphy 时**直接 exit 0**，所以没有这颗网卡的板子
照样能正常启动。重启用 `wifi reload` 而不是整栈重启，避免打断 STA 上行。

## 九、供电：这是硬件问题，改配置解决不了

| 项 | 值 |
| --- | --- |
| MT7612U 请求 | `MaxPower=800mA` |
| 挂载位置 | VIA USB2 hub（`2109:3431`）后面，Bus 001 |
| RPi 4B USB 总上限 | 1.2A（除非电源够好，5V/3A） |

本次调试期间两颗网卡一直稳定在线、`dmesg` 无 over-current，但这不代表
开 AP 满载也没事。**症状**：扫描或传输时网卡突然重新枚举
（`dmesg` 出现 `new high-speed USB device ... 0e8d:7612`），那是掉压，
换带供电的 hub，不要当驱动 bug 查。

## 十、刷机后怎么验

```sh
B=$(sh scripts/verify-remote.sh | sed -n 's/^board: \((\S+).*/\1/p')

# 1. 驱动是否加载，两个 wiphy 是否出现
ssh root@$B 'lsmod | grep -E "mt7601u|mt76x2u|mac80211"; ls /sys/class/ieee80211/'

# 2. 每颗 phy 的接口模式（决定性）
ssh root@$B 'for p in /sys/class/ieee80211/*; do
   echo "$(basename $p) $(cat $p/macaddress)"; iw phy $(basename $p) info | grep -A2 "Supported interface modes"; done'

#     MT7601U 应只有 "managed"
#     MT7612U 应有 "managed" + "AP"   ← 少了 AP 就是 11AC/编译没生效

# 3. AP 是否真的起来了
ssh root@$B 'iw dev; uci show wireless | grep -E "radio_mt7612u|ap_mt7612u"'

# 4. 从 PC 侧扫一下，看 SSID 出没出现
#     netsh wlan show networks | findstr OpenWrt-USB-AP
```

判据一句话：**`iw phy <mt7612u> info` 里必须出现 `AP`**。没出现就回头看
第六节的 `CONFIG_DRIVER_11AC_SUPPORT` 和 kmod 是否真的进了镜像
（`opkg list-installed | grep mt76`）。
