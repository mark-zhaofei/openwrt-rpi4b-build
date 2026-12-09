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

## 11. STA 地址固定（解决「每次开机 IP 都变」）

### 11.1 问题

上游是 Windows 热点（Internet Connection Sharing，`192.168.137.1`）。
ICS 的 DHCP 池会轮换，且**没有任何 MAC 绑定 / 保留地址的界面**，所以板子
每次重启都换地址，实测走过 `.47 → .198 → …`。找板子的老办法是
`ping` 洪泛 254 个地址填满 ARP 表、再肉眼比对 6 字节 MAC —— 慢、吵、
而且容易认错：`eth0` 是 `…:7c`、STA 是 `…:7e`，`DC-A6-32` 前缀两者共享，
前缀匹配会拿到错的那一个。

### 11.2 解法：只固定**最后一字节**，网络段从租约里推导

> **先记一个走错的方案。** 我最初用 `network.wwan.ipaddr='192.168.137.37'`。
> netifd 会把它展开成 `udhcpc -r`（DHCPDISCOVER 带 option 50），ICS 确实接受，
> 实测跨冷启动保持 `.37`。**但它把网段写死了**：`192.168.1.0/24`、`10.20.x.x`
> 的热点上，板子会去请求一个在那个网段根本不存在的地址，严格的服务器回 NAK，
> ICS 直接忽略 —— 于是又回到「地址随机」。
> **固定网络段本身就是在错误的层做这件事。**

正确做法：**只固定最后一字节（`PIN_LAST=37`），网络段从真正拿到的租约里读**，
在 `files/usr/sbin/wifi-sta-failover` 里做：

| 实际租约 | 追加的固定地址 |
| --- | --- |
| `192.168.137.198/24` | `192.168.137.37/24` |
| `192.168.1.231/24` | `192.168.1.37/24` |
| `10.20.73.17/22` | **跳过**（不是 /24，掩码推算不可靠） |
| `172.20.5.9/24` | `172.20.5.37/24` |

- DHCP 租约**完全保持动态**，所以在任何热点上都合法；
- 固定地址是同一个接口上**第二个地址**（`scope global secondary`），
  与租约同时存在，脚本和 banner 都指向它；
- `network.wwan.ipaddr` 已**完全移除**，option 50 不会再毒化别人的网络；
- 只处理 `/24`：`/22`、`/16` 上推 `<前缀>.37` 需要算掩码，而且那种网络里
  多挂一个地址最容易撞上别人，不如老实回落到 DHCP + `find-board.sh`。

### 11.2b 实测（板子 192.168.137.81 租约）

```
$ ip -4 addr show phy1-sta0
    inet 192.168.137.81/24  scope global phy1-sta0          # DHCP 租约
    inet 192.168.137.37/24  scope global secondary phy1-sta0 # 固定别名
```

从 PC 侧 `ping` 得 8 ms、`ssh root@192.168.137.37` 成功。

跨网段清理（手工加了个 `192.168.1.37` 模拟切网）：
```
[LOG] removed stale pin 192.168.1.37/24 from phy1-sta0 (now on 192.168.137.x)
```
`192.168.137.37` 被保留。**没有这一步，从 ICS 热点切到公司 AP 后，接口上会
挂着一个旧网段的地址，成为静默黑洞路由。**

### 11.2c 两个在实机上抓到的真 bug

**bug 1：碰撞检测「假通过」，把网关抢了。**
原来的保护是 `ping -c 2 -W 1 <别名>`。这是**fail-open**：目标过滤 ICMP 就
看起来「空闲」，丢一个包也足以判「空闲」。测试时用 `PIN_LAST=1` 正好算到
默认网关 `192.168.137.1`，ping 没回，板子就把网关地址挂到自己身上 ——
**整个热点链路当场瘫痪，只能断电重启**。
改成 `pin_addr_free()`：用 ARP / `ip neigh` 在链路层问「有没有人应答」，
并**硬性拒绝**固定 `.1` 或当前默认网关。

**bug 2：`find-board.sh` 的 ping 扫描写死 `192.168.137`，到别的网段直接失效**，
正好和这个脚本存在的意义相反。改为从本机接口地址（`ip -4 -o addr`，Windows
上用 `ipconfig` 兜底）推导候选网段再扫；ARP 匹配改成全表按完整 MAC 查。
同时修掉一个 `set -u` 下崩溃：失败提示里还引用了已删除的 `$STA_HINT`。

### 11.3 实测（断电重启，无网线）

| 项 | 值 |
| --- | --- |
| 重启前 | `192.168.137.37` |
| 重启后 `uptime` | 373 s（确认是全新启动） |
| 重启后 STA | **`192.168.137.37`（未漂移）** |
| `eth0` | `carrier=0`、`operstate=down`（网线确实拔了） |
| 默认路由 | `via 192.168.137.1 … src 192.168.137.37` |
| `dropbear`/`uhttpd`/`ttyd`/`avahi` | 全部 `running` |

> **这是「请求」不是「保证」**：ICS 若地址池耗尽或 `.37` 被别的设备占用，
> 仍会分配别的地址。所以 `.37` 是**优化**，不是唯一通道 —— 见 11.4。

### 11.4 三层兜底：`scripts/find-board.sh`

不再依赖「记住 IP」。脚本按固定顺序探测，每个候选都用**真实 SSH 握手**
验证（能 ping 通但拒绝 SSH 不算找到）：

```
1. 显式参数 / $BOARD_IP / ~/.ssh/config 别名 rpi4b
2. 有线 192.168.1.1      br-lan 静态，插上网线即刻可用，与 DHCP 无关
3. STA  .37              network.wwan.ipaddr 请求地址
4. mDNS  OpenWRT-RPi4B.local
5. ARP 缓存按完整 MAC    不产生任何流量
6. ping 洪泛 + ARP       最后手段，约 10 秒
```

```bash
sh scripts/find-board.sh          # 打印 IP
sh scripts/find-board.sh -v       # 打印 "IP<TAB>命中方式"
sh scripts/find-board.sh --ssh    # 打印 root@IP
```

实测：网线插着时命中「wired br-lan (static)」；网线拔掉直连「STA ipaddr
hint」；死地址返回 1 并给出串口 / 救援盘的下一步。

> **这里修掉过一个真 bug**：`ssh_probe` 原本定义在 `--probe` 分支**之后**，
> 而 `--probe` 在函数定义前就 `return` 了，ash 没有函数提升，于是报
> `ssh_probe: command not found`。三种场景（活/活/死）全测过才算通过。

### 11.5 mDNS：可用但不该当主通道

`avahi-daemon` 会在每个接口（`br-lan` 和 `phy1-sta0`）发布主机名，实测
板子日志确实注册了两条：

```
Registering new address record for 192.168.1.1 on br-lan.IPv4
Registering new address record for 192.168.137.37 on phy1-sta0.IPv4
```

但**在 Windows 热点下不可靠**，原因有二：

1. Windows 的「移动热点 / ICS」网卡是 **Microsoft Wi-Fi Direct Virtual
   Adapter**，不是真正的以太网适配器，Bonjour/mDNS 组播支持残缺。
   实测 `ping OpenWRT-RPi4B.local` 时而解析、时而
   `Ping 请求找不到主机`，`ipconfig /flushdns` 后仍然失败。
2. `nslookup` 走的是配置的 DNS（这里是公司 DNS `192.168.20.12`），它不认识
   `.local`，必然 NXDOMAIN。只有 OS 的 mDNS 解析器（Dnscache / Win32 API）
   才认识 —— 所以在 Windows 上别用 `nslookup` 判断 mDNS 是否工作。

结论：**mDNS 是加分项，不是保底手段**。保底靠 11.4 的第 2、3 条。

`avahi-dbus-daemon` 与 `dbus` 已**显式**写进 `config/diffconfig`。它原先只是
某个包的传递依赖，一旦上游改依赖就会静默消失 —— 不能把唯一的「按名字找板子」
能力建在这种隐式关系上。

### 11.6 串口 / 救援盘（最后的最后）

- 串口：GPIO14/15（`ttyS0`）115200 8N1
- 救援盘：抽掉 SD 卡，插 USB 救援盘启动（见 `docs/USB-RESCUE.md`）

### 11.6b 一次差点毁掉固件的失误：从本地副本推 diffconfig

这条必须留着，因为它差点让板子被刷成一个残缺固件。

推 `config/diffconfig` 时，我用的是**本地工作副本**（142 行 / 5,963 B），
而 run 45 真正成功构建用的是 **682 行 / 36,325 B**。
**87% 的配置被静默丢掉**，构建 #48 在 `Generate .config` 阶段报出 25 个缺失符号：

```
CONFIG_PACKAGE_kmod-usb-storage missing
CONFIG_PACKAGE_kmod-scsi-core missing
CONFIG_PACKAGE_dosfstools missing
CONFIG_TARGET_KERNEL_PARTSIZE is '64', expected 256
CONFIG_KERNEL_FTRACE missing / DYNAMIC_FTRACE / KPROBES / BPF_EVENTS / PERF_EVENTS
CONFIG_PACKAGE_ip-full / tc-full / kmod-sched-bpf / bpftool-minimal / perf missing
```

如果当时没有这些 guard，刷出来的板子会是 **64 MiB 的 /boot**、
没有 USB 存储与救援能力、没有任何 ftrace/eBPF 可观测性 —— 而且要等刷完连不上
才会发现。

**这是 CI 里那些「啰嗦的校验」唯一的价值所在：它把「刷错固件」变成「构建失败」。**

修复做法（也是以后必须遵守的规则）：

1. **绝不**从本地工作副本推 `config/**`。
2. 从**成功构建的那次 commit** 取文件（本次是 `a44f4c5f910d`）。
3. 只在末尾**追加**本次需要的行（后端 avahi 两行）。
4. 推之前必查：行数对不对、`diff <成功版> <新版>` 是否**纯追加**（只有 `a` 没有 `d`）。

本次修复后：697 行 / 38,348 B（sha256 `c4b1f68d…`），
`diff` 输出只有 `682a683,697`，即除了追加的 15 行之外**零改动**。
落地前用 Contents API 回读比对过：`ref=8bb9887d4eaf` 与 `main` 上的
`config/diffconfig` 都是 38,348 B / 697 行 / 同一 sha256，字节级一致。

### 11.7 一个让整个守护进程在板子上起不来的字符：CRLF

改完 `wifi-sta-failover` 后本地 `sh -n` 全绿，`scp` 到板子上却直接报：

```
/usr/sbin/wifi-sta-failover: line 89: syntax error: unexpected "|"
```

第 89 行是这么一句续行：

```sh
if ip neigh show "$ip" dev "$iface" 2>/dev/null \
		| grep -qE 'REACHABLE|STALE|DELAY|PERMANENT'; then
```

原因：文件被写成了 **CRLF 行尾**。`\` 续行符后面紧跟的是 `\r`，
ash 不认为那是续行，于是 `\r` 成为行尾、下一行的 `|` 成了句子开头 —— 语法错误。
**Git Bash 的 `sh -n` 恰好容忍这个，BusyBox ash 不容忍**，所以本地检查全绿
是个假信号。

排查办法（不要靠眼睛，直接数字节）：

```bash
python -c "print(open('files/usr/sbin/wifi-sta-failover','rb').read().count(b'\r\n'))"
# 输出 284 == 全部行数 → 整个文件都是 CRLF
```

修复：把整个 `rpi4b-build/` 树扫一遍并统一成 LF，然后用 `ssh ... sh -n` 在
**板子上**复核语法，而不是只在本地复核。

教训：**curl / Python 在 Windows 上写文件时默认可能带上 CRLF。**
凡是会被 BusyBox 执行的脚本（`files/usr/sbin/*`、`uci-defaults/*`、
`scripts/*.sh`），提交前必须确认 `CRLF=0`。

### 11.8 固定地址的三个真实缺陷，以及现在的行为

「只固定最后一字节」上线后，靠 mock 把 `ensure_stable_alias()` 从脚本里
原样抠出来，配上假 `ip` 命令，跨多个 DHCP 网段跑了一遍（见 `mock/`）。
一开始的版本有三个真问题：

**缺陷 1：网段前缀提取用了 sed，`.` 被当成通配符。**
`find-board.sh` 第 6 级 ping 扫描需要从 `192.168.137.37` 拿到 `192.168.137`，
原来写的是 `sed "s#.$PIN_LAST##"`。实测：

```
$ printf '192.168.137.37\n' | sed "s#.37##"
192.168..37        ← 吃掉了 137 里的 "37"，前缀彻底错
```

`192.168.31.37` 恰好是对的（`31` 里没有 `37`），所以这个 bug 藏了很久。
后果：一旦走到第 6 级，扫描的是**不存在的网段**，等于这一步一直没生效。
改为 `awk -F. 'NF==4{print $1"."$2"."$3}'`。

**缺陷 2：`.37` 被别人占用时直接放弃，退化回动态 IP。**
手机上先连了热点、恰好拿到 `.37`，板子就退回随机 DHCP 地址 ——
**又变回需要猜地址**，正是这套机制要消灭的问题。
改为候选链 `<net>.37 → .38 → .39`，取第一个「没人应答」的。

**缺陷 3：一旦回退到 `.38`，就永远停留在 `.38`。**
原来的幂等检查是「这个网段上有没有别名」，有就认为完事。
于是那个手机走了以后 `.37` 空出来了，板子也不会回去，
你只能记着「可能是 .37，也可能是 .38」。
改为：只有在**首选地址确实仍被占用**时才保留回退地址；首选一空出来就迁回去。
真机日志实录：

```
17:21:50  pin already in place: 192.168.137.38/24 (preferred 192.168.137.37 still taken)
17:22:04  preferred pin 192.168.137.37 is free again, reclaiming it (was 192.168.137.38/24)
```

现在的判决表（全部实机或 mock 验证过）：

| 场景 | 行为 |
|---|---|
| 任意 /24 热点，`.37` 空 | 用 `<net>.37`（192.168.31、10.20.73、172.20.10、192.168.0 都验过） |
| `.37` 被占 | 退到 `<net>.38`，日志写明原因 |
| `.37`/`.38` 都被占 | 退到 `<net>.39` |
| 三个都被占 | 不动接口，保持 DHCP，日志明确说明 |
| 从 A 网段换到 B 网段 | 删掉 A 网段的别名（**整前缀匹配**，不管最后一字节是几） |
| 首选地址重新空出 | 自动从 `.38`/`.39` 迁回 `.37` |
| 网段不是 /24 | 完全不动，避免在没有掩码计算的情况下乱加地址 |
| 候选地址正好是网关或 `.1` | **硬拒绝**（那晚抢占网关、整条链路瘫痪的教训） |
| 板子上的别名被手动删掉 | 30 秒内自动重建（实机验证：删掉后 `17:16:04` 重建成功） |

碰撞探测仍然只用 ARP/邻居表，不用 ping —— 理由见脚本内注释：
ICMP 可能被过滤，一个丢包就足以让 ping 误判「地址空闲」，而这台硬件上
向被占地址发包**根本不会有回应**，所以 ping 恰好在最危险的时候说「空闲」。

### 11.9 MAC 到底固定没有？分三层，结论是「全固定」

这个必须说清楚，因为 `brcmfmac` 的 STA MAC 默认确实**来自芯片随机数**，
不 pin 的话每次开机都可能变，那样 `ipaddr`/`PIN_LAST` 全都白搭。

| 层 | 值 | 来源 | 固定？ |
| --- | --- | --- | --- |
| eth0 / br-lan | `dc:a6:32:92:33:7c` | OTP（出厂烧写） | ✅ 硬件级 |
| 无线 STA（`phy1-sta0`） | `dc:a6:32:92:33:7e` | `uci wireless.wifista.macaddr` | ✅ 配置级 |
| 无线 AP（可选，默认关） | 未 pin | — | ❌ 开启时会随机 |

证据（板子上实测）：

```
# eth0 的 MAC 是熔丝里来的，bootloader 通过 cmdline 注入：
/proc/cmdline -> smsc95xx.macaddr=DC:A6:32:92:33:7C
/proc/device-tree/serial-number -> 100000006a9e0fcc
vcgencmd otp_dump -> 28:6a9e0fcc        # 序列号后 4 字节，与 MAC 尾段对应

# 无线 STA 的 MAC 是配置 pin 的：
uci show wireless | grep macaddr
   wireless.wifista.macaddr='dc:a6:32:92:33:7e'
```

关键点：`dc:a6:32:92:33:7e` **不是**无线芯片自己生成的，是
`/etc/uci-defaults/99-wifi-apsta` 里 `set wireless.wifista.macaddr` 写进去的。
`macaddr` 是 per-interface 选项，只影响 STA 那个 BSS，不动 AP 侧、不动 eth0。

> **易踩的坑**：`rpi4b-build` 的**本地工作副本**曾经落后于远端，缺少这段 pin，
> 看上去像是「MAC 没固定」。判断标准只有一个：看**远端实际被构建的那个 commit**
> 里的 `99-wifi-apsta` 有没有 `set wireless.wifista.macaddr`，不要看本地文件。
> run 45 的镜像（commit `a44f4c5f910d`）是**有**的，所以这块板子的 WiFi MAC
> 是固定的，跨重启不变。

顺带说明：`dc:a6:32` 是树莓派基金会 OUI，`eth0` 的 `…:7c` 与 STA 的 `…:7e`
**只差最后一字节**，所以任何「按前缀匹配 MAC」的做法都会认错设备 ——
`find-board.sh` 用的是**完整 6 字节**比较。
