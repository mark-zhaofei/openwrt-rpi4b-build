# 树莓派 4B 板载 WiFi（CYW43455/brcmfmac）完整踩坑手册

> 本文档记录 OpenWRT 24.10（kernel 6.6）下树莓派 4B 板载 WiFi 的全部实测结论。
> 结论均通过在真机上抓 `logread`/`dmesg`/`iw` 验证，可直接作为升级到更高版本
> OpenWRT 时的对照清单。

## 0. 一句话结论

**这块板子只做 STA 模式（WiFi 客户端），稳定可靠；AP+STA 并发在当前
brcmfmac + CYW43455 固件组合下无法稳定工作，不要在生产配置中尝试。**
需要"板子自己发热点"时，先禁用 STA 再开 AP（二选一）。

## 1. 实测模式矩阵（OpenWRT 24.10 / kernel 6.6.144 / fw 7.45.250）

| 模式 | 结果 | 说明 |
| --- | --- | --- |
| **STA-only，5 GHz 上联** | ✅ **稳定** | 150 秒观察 0 断连，ping 外网 ~30ms。**推荐默认模式** |
| STA-only，2.4 GHz 上联 | ❌ 不稳定 | 每 10–30 秒 `Authentication timed out`，长时间失联 |
| AP-only，2.4 GHz 信道 1 | ✅ 稳定 | 手机/电脑可正常连接 |
| **AP+STA 并发（同 radio）** | ❌ **不可用** | 见 §3，所有固件/参数组合均失败 |

## 2. 坑 1：ACS 自动选信道会让 AP 起不来

- 现象：热点搜不到，`logread` 出现
  `hostapd: ACS: Unable to collect survey data` → `AP-DISABLED`。
- 根因：`wireless.radio0.channel='auto'` 触发 hostapd ACS，brcmfmac 不支持
  survey 数据采集。
- **修复**：AP 信道固定为 `1`（或 6/11），永远不要用 `auto`。
- 代码位置：`files/etc/uci-defaults/99-wifi-apsta`。

## 3. 坑 2：AP+STA 并发不可用（本次最大的坑）

在同一个 `radio0` 上同时建 AP 和 STA 接口，实测 3 个固件版本全部失败：

| 固件 | 版本 | AP+STA 表现 |
| --- | --- | --- |
| 通用（OpenWRT cypress 包） | 7.45.250 | `brcmf_link_down: WLC_DISASSOC failed (-52)`，AP 接口每秒 down/up，STA 每秒被本地断开，DHCP 永远拿不到 |
| minimal（RPi-Distro） | 7.45.241 | 不再刷屏报错，但 STA 每 10–30 秒 `Authentication timed out`，5 分钟 9 次断连，联网断续 |
| standard（RPi-Distro） | 7.45.286 | 更差：`CTRL-EVENT-ASSOC-REJECT status_code=16`，STA 完全无法关联 |

同时排除的可能性（都试过，均无效）：

- `brcmfmac roamoff=1` 模块参数 —— 无效
- 固定 `bssid` + `scan_ssid=0` —— 无效
- 换路由器 mesh 的另一个 2.4 GHz BSSID —— 无效
- STA 先连上再手动加 AP 接口 —— 无效（`iw` 创建 AP 接口直接报需要管理进程）

**结论：CYW43455 单射频在 Linux brcmfmac 上不具备可靠的 AP+STA 并发能力
（或该能力依赖未公开的固件/补丁）。不要在此硬件上做 WiFi 中继/双模。**

若确需两个角色：

1. 加一个 **USB WiFi 网卡**（STA 走 USB 网卡，AP 用板载），或
2. AP 模式时把上联改成 **以太网/USB 网卡**。

## 4. 坑 3：`band='2g'` 会把 STA 锁死在最差的频段

- `wireless.radio0.band='2g'` 只约束 **AP 侧**，但对排查人员有极强的误导性：
  我们最初据此以为 CYW43455 只支持 2.4 GHz，实际上它是**双频芯片**。
- STA 侧不受 `band` 约束，会扫描全部频段。对双频路由器，STA 通常会挂到
  5 GHz BSSID——实测这才是稳定模式（0 断连 vs 2.4 GHz 每 10–30 秒断连）。
- **修复**：STA 模式不要给 radio 限频段；要干预时用 `option bssid`
  固定到具体 BSSID（可选，通常不需要）。

## 5. 坑 4：UCI STA section 必须先创建再赋值

```sh
# ❌ 错误：section 不存在时 -q 会静默吞掉错误，STA 凭空消失
uci -q set wireless.wifista.device='radio0'

# ✅ 正确：先创建命名 section
uci -q set wireless.wifista='wifi-iface'
uci -q set wireless.wifista.device='radio0'
```

位置：`files/etc/uci-defaults/99-wifi-apsta`。

## 6. 坑 5：failover 守护进程缓存了失效的接口名

`wifi-sta-failover` 最初把第一次发现的 STA 接口名缓存住（开机早期是
`wlan0`），netifd 随后把它重建为 `phy0-sta0`，守护进程却一直扫描不存在的
`wlan0`，永远报 "no candidate hotspot in range"。

**修复**：每轮循环重新执行 `find_sta_iface`，禁止缓存。位置：
`files/usr/sbin/wifi-sta-failover`。

## 7. 固件替换方法（如需尝试 minimal/standard 变体）

当前镜像使用 OpenWRT `cypress-firmware-43455-sdio` 包自带的通用固件
（7.45.250），STA/AP 单模式均已验证稳定，**不需要替换**。

如需实验 RPi-Distro 的变体：

```sh
# 下载（trixie 分支）
curl -fLO https://raw.githubusercontent.com/RPi-Distro/firmware-nonfree/trixie/debian/added-firmware/cypress/cyfmac43455-sdio-minimal.bin
scp cyfmac43455-sdio-minimal.bin root@<board>:/tmp/

# 板子上安装
cp /tmp/cyfmac43455-sdio-minimal.bin /lib/firmware/cypress/
ln -sf ../cypress/cyfmac43455-sdio-minimal.bin /lib/firmware/brcm/brcmfmac43455-sdio.bin
ln -sf ../cypress/cyfmac43455-sdio-minimal.bin /lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,4-model-b.bin
sync && reboot

# 验证加载版本
dmesg | grep "Firmware: BCM4345"
```

> minimal 变体为 AP 模式优化（最多 19 客户端），移除了漫游/DFS/ACS/天线分集。
> **AP+STA 并发问题用任何变体都解决不了**，不要为此折腾固件。

## 8. 排错速查表

| 症状 | 日志特征 | 结论/修复 |
| --- | --- | --- |
| 热点搜不到 | `ACS: Unable to collect survey data` | AP 信道改固定值，不要 `auto` |
| STA 有 WPA 握手但立刻断开 | `CTRL-EVENT-DISCONNECTED ... locally_generated=1` + `WLC_DISASSOC failed (-52)` | AP+STA 并发，去掉一个接口 |
| STA 反复认证超时 | `Authentication ... timed out` 每 10–30 秒 | 换 5 GHz 上联（确认没有 `band='2g'` 锁定 STA 时的误导） |
| failover 永远找不到热点 | `no candidate hotspot in range` 但热点明明可见 | 接口名缓存失效，检查 `find_sta_iface` 是否每轮重查 |
| STA 配置凭空消失 | `uci show wireless` 无 wifista | 命名 section 未先创建（§5） |
| 找不到板子 IP | — | 路由器客户端列表，或 PC 上 `arp -a | grep -i DC-A6-32` |

## 9. 升级到更高版本 OpenWRT 时的检查清单

1. **STA-only 是默认且唯一推荐模式**（`99-wifi-apsta` 已固化此配置）。
2. 确认 uci-defaults 里：AP section **存在但 disabled**；STA section 先
   创建再赋值；AP 信道固定非 auto。
3. 确认 `wifi-sta-failover` 每轮重新探测接口名。
4. 若要重新尝试 AP+STA（新内核/新固件可能修复）：先跑本文 §1 的矩阵，
   用 `logread | grep -c DISCONNECTED` + `iw dev phy0-sta0 link` 采样 5 分钟，
   断连数 > 0 即判定失败，不要上线。
5. 候选热点列表在板子 `/etc/wifi-sta.conf`（`优先级|SSID|密码`），
   增删热点无需重编译。

## 10. 最终交付形态

- 板子开机后作为 STA 加入 `/etc/wifi-sta.conf` 中优先级最高且可见的热点，
  在上游网络中通过 DHCP 获得 IP。
- 调试通道全部通过该 IP：SSH(22) / Web 终端(7681) / LuCI(80) / gdbserver(1234)。
- 以太网口仍桥接在 LAN（192.168.1.1），插网线时可作为带外管理通道。
