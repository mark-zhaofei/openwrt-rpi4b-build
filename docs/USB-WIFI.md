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

`files/lib/usb-wifi.sh` + 两个 hotplug 钩子 + 一个开机兜底：首次启动配 AP。
设计要点见第九章（专门讲为什么不能把 USB 端口写进配置）。这里只说结论：

1. **任何地方都不保存 USB 拓扑名**。`path` 每次事件现算现写，换端口自动跟随。
2. **只配 2.4 GHz 信道 6**：不需要 DFS，任何客户端都连得上。5 GHz 是文档里
   给出的加项（`band '5g'` + `channel '36'`），不是默认。
3. **MT7601U 只注册成 station-only radio**，绝不建 BSS —— 驱动层面就没有 AP 能力（见第四章）。
4. 重启用 `wifi reload` 而不是整栈重启，避免打断 STA 上行。

设备不在时整套逻辑**什么都不做**（既不建也不改 section），所以没插网卡的板子
照样正常启动。

## 九、为什么不能把 USB 端口写进配置

这是这套适配里最容易做错、而且错了还看不出来的地方。

### 9.1 错在哪

第一版脚本是这么写的：遍历 `/sys/bus/usb/devices/*`，按 `idVendor=0e8d` +
`idProduct=7612` 找到设备，拿到拓扑名，然后

```sh
set wireless.radio_mt7612u.path='usb2-2'      # ← 结果被冻结进配置
```

查找是动态的，**但结论是静态的**。`usb2-2` 的含义是「Bus 2 的 root port 2」，
换个插座就变成 `usb2-3`、`usb1-1.4`。配置里那条 path 指向一个不存在的设备，
AP 就静默起不来 —— 没有报错，`wifi reload` 只说 `Failed to locate phy`。

### 9.2 正解：路径是「观测量」，不是「状态」

不要去找一个「更稳定的键」来替代 path，而是**别把它当状态存**：

```
每个内核 uevent  →  从 sysfs 重算当前 path  →  必要时写 uci  →  reload
```

配置变成「当前拓扑的函数」，而不是「首次启动那一刻拓扑的快照」。
拔掉 → radio 置 disabled（section 保留，LuCI 还能看到它去哪了）；
插到任意插座 → 用新 path 重填并重新 enable。

### 9.3 为什么分两层 hotplug

| 层 | 文件 | 触发时机 | 做什么 |
| --- | --- | --- | --- |
| USB | `/etc/hotplug.d/usb/40-usb-wifi` | 设备枚举 | `modprobe` + `new_id` |
| cfg80211 | `/etc/hotplug.d/ieee80211/40-usb-wifi` | wiphy 注册成功 | 写 radio + reload |

**不能合并**：USB `add` 事件发生在驱动 probe **之前**，那会儿
`/sys/class/ieee80211/<phy>` 根本不存在，没有 path 可写；而 cfg80211 的 `add`
只在 probe 成功后触发，是第一个「有 phy 名」的时刻。在 USB 层里写配置，
要么写到不存在的东西，要么得在 hotplug 里 sleep 轮询 —— 阻塞 uevent。

顺带说明：OpenWrt 自带 `/etc/hotplug.d/ieee80211/10-wifi-detect`，内容就是
`[ "$ACTION" = "add" ] && /sbin/wifi config`。同目录按文件名排序，`10-` 先跑，
所以轮到我们时 `/etc/board.json` 已经刷新过了。但我们**不依赖**它 —— path 来自
`iwinfo`，不来自 board.json。

### 9.4 path 的值从哪来

```sh
iwinfo nl80211 path <phy>
```

这不是随便挑的命令，而是 **netifd 自己算 path 用的那条**。
`/lib/netifd/wireless/mac80211.sh` 的 `find_phy()` 里，macaddr 分支就是
`path="$(iwinfo nl80211 path "$phy")"`。板上实测，同一条命令把 phy0 反查成

```
platform/soc/fe300000.mmcnr/mmc_host/mmc1/mmc1:0001/mmc1:0001:1
```

与 `/etc/config/wireless` 里的 `option path` **逐字节一致**。

**不要手拼 `usb$topology`**：官方字符串不保证一样（一个 USB 设备暴露多个 phy 时
`phy_path()` 会追加 `+N`），手拼迟早对不上。

### 9.5 顺带确认：`macaddr` 能不能替代 path

`mac80211.sh:29` 确实接受三个匹配键：

```sh
config_add_string path phy 'macaddr:macaddr'
```

`find_phy()` 的匹配顺序是 **`phy` → `path` → `macaddr`**，且 `macaddr` 命中后会
自动反查并**回填** path。所以它可用，但不是首选，原因有二：

- 这颗 MT7612U 的 `serial` 是 `000000000`（板上实测），**没有可信的硬件唯一标识**；
- MAC 本身由 netifd 从 phy base MAC 派生，`phy0` 的 STA 实测是 `de:a6:32:92:33:7f`
  而 permaddr 是 `dc:a6:32:92:33:7e` —— 拿它当主键容易和「同一 phy 的多个 VIF」打架。

**结论：用 path，但每次重算。** 这比换一个「更稳的键」更简单，也没有副作用。

## 十、0e8d:760c 必须打源码补丁（不只是选 kmod）

### 10.1 问题

板上实测两颗网卡的 VID:PID，与驱动 ID 表对照：

| 设备 | 在驱动 `usb_device_id` 表里？ | 后果 |
| --- | --- | --- |
| `0e8d:7612` MT7612U | **在**（`mt76x2u/usb.c`，表第 4 条） | 枚举即自动绑定 |
| `0e8d:760c` MT7601U | **不在** | **永不 probe，永远没有 phy** |

`mt7601u/usb.c` 的表里只有 `0e8d:760a` / `0e8d:760b`；表里那条 `760c` 是
**`148f:760c`**（Ralink 的 VID），不是 MediaTek 的 `0e8d`。所以**只选
`CONFIG_PACKAGE_kmod-mt7601u=y` 是不够的** —— 驱动装上了，但这颗网卡不归它管。

### 10.2 正解 vs 兜底

| 方案 | 生效范围 | 评价 |
| --- | --- | --- |
| `echo "0e8d 760c" > new_id` | 仅本次运行，重启即失效（除非 hotplug 重放） | **兜底** |
| 往 ID 表加一行 | 固化进镜像，冷启动即生效 | **正解** |

补丁位置（关键，容易找错）：

```
patches/mac80211/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch
   ↓ build.yml 拷到
package/kernel/mac80211/patches/mt7601u/
```

**为什么打在这里而不是主内核**：OpenWrt 的 `mt7601u` 来自 **backports**，
不是主内核源码树。`package/kernel/mac80211/Makefile` 里 `PKG_VERSION:=6.12.96`，
`PKG_SOURCE:=backports-6.12.96.tar.zst`。`patches/mt7601u/` 目录上游就存在，
里面已有 `001-wifi-mt7601u-update-firmware-path.patch`，所以我们编号 `002`。

补丁只加一行：

```diff
@@ -15,6 +15,7 @@ static const struct usb_device_id mt7601u_device_table[] = {
 	{ USB_DEVICE(0x0b05, 0x17d3) },
 	{ USB_DEVICE(0x0e8d, 0x760a) },
 	{ USB_DEVICE(0x0e8d, 0x760b) },
+	{ USB_DEVICE(0x0e8d, 0x760c) },
 	{ USB_DEVICE(0x13d3, 0x3431) },
```

已在本地用 `git apply --check` 验证：**offset 0**，干净应用。

### 10.3 为什么这行是安全的（不是乱加 ID）

只加 ID 不加判据，风险是把一颗 layout 完全不同的芯片强行塞给驱动。
实测判据是**端点布局**：板上 `0e8d:760c` 报 8 个端点（IN `0x84`/`0x85`，
OUT `0x04..0x09`），而 `mt7601u/usb.h` 要求 `__MT_EP_IN_MAX=2`（PKT_RX、
CMD_RESP）+ `__MT_EP_OUT_MAX=6`（INBAND_CMD、AC_BK/BE/VI/VO、HCCA）
⇒ **2 IN + 6 OUT，正是 MT7601 独有布局**。所以它不是换个标的 mt76x0
（那颗 pipe 数不同），加进 ID 表是安全的。

### 10.4 构建期怎么防「补丁没生效还绿灯」

拷文件成功 ≠ 补丁被应用。所以 build.yml 在编译之后多一步硬验证。

**这一步曾经写错过，写法本身会误报，务必不要改回去。** 早期版本是：

```sh
# 错的，别用
SRC=$(find build_dir -path '*mt7601u/usb.c' | head -1)
grep -q '0x0e8d, 0x760c' "$SRC" || { echo "::error::patch silently dropped"; exit 1; }
```

问题在于 `find build_dir -path '*mt7601u/usb.c' | head -1` 命中的**不是**
backports 树里的那份，而是内核树里的原版副本，本 target 实测路径：

```
build_dir/target-aarch64_cortex-a72_musl/linux-bcm27xx_bcm2711/linux-6.6.144/drivers/net/wireless/mediatek/mt7601u/usb.c
```

补丁打在 backports（`build_dir/.../backports-6.12.96/`）树上，内核树那份
**永远不含** `0e8d:760c`。于是 guard 在补丁完全正常时也判失败 → 构建红 →
`Collect artifacts` 被跳过 → 已经编好的镜像被丢掉。run 48118935333 就是这样
白跑 3h11m。

正确做法是**不猜路径，直接查一手日志**（编译期必然打印）：

```sh
grep -aq 'Applying .*002-wifi-mt7601u-add-usb-id-0e8d-760c\.patch' build.log \
  || { echo "::error::patch was not applied"; exit 1; }
grep -aq 'patching file drivers/net/wireless/mediatek/mt7601u/usb\.c' build.log \
  || { echo "::error::patch did not touch usb.c"; exit 1; }
```

日志里同时还有 `CC [M] .../backports-6.12.96/.../usb.o` 与 `LD [M] ...mt7601u.ko`，
说明确实重编、确实链接。三件事都对不上才失败，而不是把一个「第二颗网卡是死的」
镜像发出去。

### 10.5 兜底为什么还留着

`files/lib/usb-wifi.sh` 里仍然写 `new_id`。它现在是**幂等兜底**：
打完补丁的内核里 id 已存在，写入返回 `EEXIST`，无副作用；
而板上如果还跑着**补丁之前**的镜像，这行就是那颗网卡唯一的救命通道。
不要因为「已经打了补丁」就删掉它。

## 十一、供电：这是硬件问题，改配置解决不了

| 项 | 值 |
| --- | --- |
| MT7612U 请求 | `MaxPower=800mA` |
| 挂载位置 | VIA USB2 hub（`2109:3431`）后面，Bus 001 |
| RPi 4B USB 总上限 | 1.2A（除非电源够好，5V/3A） |

本次调试期间两颗网卡一直稳定在线、`dmesg` 无 over-current，但这不代表
开 AP 满载也没事。**症状**：扫描或传输时网卡突然重新枚举
（`dmesg` 出现 `new high-speed USB device ... 0e8d:7612`），那是掉压，
换带供电的 hub，不要当驱动 bug 查。

## 十二、刷机后怎么验

```sh
B=$(sh scripts/verify-remote.sh | sed -n 's/^board: \((\S+).*/\1/p')

# 1. 驱动是否加载，两个 wiphy 是否出现
ssh root@$B 'lsmod | grep -E "mt7601u|mt76x2u|mac80211"; ls /sys/class/ieee80211/'

#    0e8d:760c 是否被驱动接管（补丁生效的铁证：不写 new_id 也应出现 phy）
ssh root@$B 'for d in /sys/bus/usb/devices/*; do
   [ -e $d/idVendor ] || continue
   echo "$(basename $d) $(cat $d/idVendor):$(cat $d/idProduct) driver=$(basename $(readlink -f $d/driver) 2>/dev/null || echo NONE)"
   done'

# 2. 每颗 phy 的接口模式（决定性）
ssh root@$B 'for p in /sys/class/ieee80211/*; do
   echo "$(basename $p) $(cat $p/macaddress)"; iw phy $(basename $p) info | grep -A2 "Supported interface modes"; done'

#     MT7601U 应只有 "managed"
#     MT7612U 应有 "managed" + "AP"   ← 少了 AP 就是 11AC/编译没生效

# 3. AP 是否真的起来了
ssh root@$B 'iw dev; uci show wireless | grep -E "radio_mt76x2u|ap_usbwifi"'

# 4. 从 PC 侧扫一下，看 SSID 出没出现
#     netsh wlan show networks | findstr OpenWrt-USB-AP
```

判据一句话：**`iw phy <mt7612u> info` 里必须出现 `AP`**。没出现就回头看
第六节的 `CONFIG_DRIVER_11AC_SUPPORT` 和 kmod 是否真的进了镜像
（`opkg list-installed | grep mt76`）。

### 换端口验证（这是第九章那个缺陷的验收动作）

**必须真的换插座**，不能只看配置：

```sh
# 记下换之前的 path
ssh root@$B 'logger -t t "before: $(uci get wireless.radio_mt76x2u.path)"'
# 把 dongle 从当前 USB 口拔下，插到另一个口
sleep 6
ssh root@$B 'uci get wireless.radio_mt76x2u.path; iw dev | grep Interface'
# 这两条要同时成立：
#   a) path 变了（变成新的拓扑名）
#   b) AP 仍然起来了（iw dev 里有 AP 模式的接口）
```

再看日志确认是事件驱动而非偶然：

```sh
ssh root@$B 'logread | grep usb-wifi | tail -20'
```

正常应能看到 `usb-add` / `ieee80211-add` / `AP radio -> path=...` 这类行。
如果拔掉后 AP 消失、插回后重现，且 path 跟着变，第九章的缺陷就算修完了。

⚠️ **验证时别拿 phy0（板载 CYW43455）当试验品**：它是唯一的 WiFi 上行通道，
把 USB radio 配成和它同一个 path 会直接把 STA 挤进 AP 模式、断掉远程连接。
（这个坑真的踩过：恢复要 `wifi down && wifi up`，而那时已经连不上了，
只能靠以太网救。板载 eth0 是 `192.168.1.1`。）
