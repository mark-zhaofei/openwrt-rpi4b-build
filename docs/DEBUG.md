# 树莓派 4B / OpenWRT 调试手册

## 1. 串口控制台

接线：USB-TTL 的 **TX → GPIO15 (RX)**、**RX → GPIO14 (TX)**、**GND → GND**，不要接 5V。

OpenWRT 内核命令行默认是：

```
console=tty1 console=serial0,115200 root=PARTUUID=... rootwait
```

参数：`115200 8N1`，无流控。

| 系统 | 命令 |
| --- | --- |
| Linux | `sudo minicom -D /dev/ttyUSB0 -b 115200` 或 `screen /dev/ttyUSB0 115200` |
| macOS | `screen /dev/tty.usbserial-xxxx 115200` |
| Windows | PuTTY / MobaXterm，Serial 115200 8N1 |

退出 screen：`Ctrl+A` 然后 `Ctrl+D`。

## 2. 基础信息采集

```sh
cat /etc/os-release
uname -a
dmesg | tail -80
logread -f                 # 实时系统日志
cat /proc/cmdline
ubus call system board
ip -br addr
lsusb; lspci 2>/dev/null
```

## 2.1 基线工具链：BusyBox 缺什么、怎么补

OpenWRT 自带的 BusyBox 是按「小」编译的，很多嵌入式调试必需的命令**不存在**或**被阉割**。
下列工具已编进 `config/diffconfig`，开箱即可用（无需 opkg）。

| 命令 | BusyBox 现状 | 基线做法 | 用途 |
| --- | --- | --- | --- |
| `top` | 只有一行全局 CPU，`-1` 报 `applet not found`，无 per-CPU 视图 | `procps-ng-top` 覆盖 `/usr/bin/top` | 看 4 核各自负载 |
| `lspci` | 没有 | `pciutils` + `libpci` + `pciids` | BCM2711 PCIe 桥、VL805 USB 控制器 |
| `lsusb` | 没有 | `usbutils` + `libusb-1.0-0` + `usbids` | USB 设备枚举（含厂商/型号名） |
| `ethtool` | 没有 | `ethtool` | 网卡驱动、链路速率、双工、协商 |
| `iostat` / `mpstat` | 没有 | `sysstat` | IO / 分核 CPU 统计 |
| `i2cdetect` | 没有 | `i2c-tools` | BSC/I2C 总线扫描（接传感器、EEPROM） |
| `mmc` | 没有 | `mmc-utils` | SD 卡寿命、分区、extcsd 读写 |

实测输出（RPi 4B / 24.10.8）：

```
$ lspci
00:00.0 PCI bridge: Broadcom BCM2711 PCIe Bridge (rev 10)
01:00.0 USB controller: VIA Technologies VL805/806 xHCI USB 3.0 Controller (rev 01)

$ lsusb
Bus 001 Device 002: ID 2109:3431 VIA Labs, Inc. Hub
Bus 002 Device 001: ID 1d6b:0003 Linux Foundation 3.0 root hub

$ top -b -n1 -1        # 真 procps top，per-CPU 视图
%Cpu0  :   1.0 us,  0.0 sy, 99.0 id
%Cpu1  :   0.0 us,  0.0 sy,100.0 id
...
```

### 为什么不用 busybox 的 SMP 开关（一条踩过的坑）

busybox 的 `FEATURE_TOP_SMP_CPU` 在 OpenWRT 的 `Config-defaults.in` 里默认是 **n**，
看起来只要在种子配置里打开它就能让 busybox top 支持按核显示。**不要这么做。**

`CONFIG_BUSYBOX_CUSTOM=y` 会让种子配置**整体接管** busybox 的 applet 选择：
未显式写出的 applet 会退回 `Config-defaults` 的默认值。而 RPi 4B 这版固件里
`udhcpc` 和 `ip` **都是 busybox applet**（实测板上没有 `ip-full`、没有独立
`udhcpc` 包），一旦 applet 选择被整体接管，很容易把它们裁掉 ——
`udhcpc` 正是 WiFi STA 从上游热点取 DHCP 地址的组件，丢了她板子就上不了网，
而 WiFi STA 又是这块板子**唯一的远程通道**，等于自锁在门外。

所以基线选择：**不开 `BUSYBOX_CUSTOM`**，per-CPU 视图交给 `procps-ng-top` 提供。
CI 里新增了 `WiFi STA guard` 步骤，会校验 busybox / wpad-basic-mbedtls /
kmod-brcmfmac / iw / iwinfo 五个包和三个无线配置文件都在，缺任何一个直接中止构建，
避免"刷完机才发现连不上"。

> 注意：`procps-ng` 主包只装库（`libproc2.so`），**不含任何命令**。
> `top`/`ps`/`pgrep` 各自是独立子包（`procps-ng-top` 等），必须单独选，
> 否则装了主包 `top` 还是 busybox 的。这是最容易踩的坑。

## 3. SSH / Web 终端登录

板子开机后电脑连 WiFi `OpenWRT-RPi4B`（密码 `12345678`），然后任选：

- **SSH**：`ssh root@192.168.1.1`，端口 22。若设了仓库变量 `SSH_PUBLIC_KEY` 则免密；否则用密码 `openwrt`。登录后立即 `passwd` 改密码。
- **Web 终端**：浏览器开 `http://192.168.1.1:7681`（ttyd），root / `openwrt`。等效 `adb shell`，但不用装 adb。
- **LuCI**：`http://192.168.1.1`，root / `openwrt`。
- **传文件**：`scp file root@192.168.1.1:/tmp/`（含 `openssh-sftp-server`）；大目录增量同步用 `rsync -avz /local/ root@192.168.1.1:/remote/`。
- **端口转发**：板端 `socat TCP-LISTEN:9000,fork TCP:目标:端口`，PC 端 `ssh -L 9000:127.0.0.1:9000 root@192.168.1.1`，等效 `adb forward`。

> 没有 `adbd`：OpenWRT 官方 `adb` 包只是客户端。SSH + ttyd 已覆盖 adb 的 shell / push / forward 能力。

## 4. 网络抓包

```sh
tcpdump -i eth0 -nn -s0 -w /tmp/capture.pcap
tcpdump -i br-lan -nn host 192.168.1.100
tcpdump -i wlan0 -nn -e -s0   # 看 802.11 帧（需 monitor 模式）
```

把 pcap 拷回 PC：`scp root@192.168.1.1:/tmp/capture.pcap .`，用 Wireshark 分析。

## 5. strace 跟踪系统调用

```sh
strace -f -tt -o /tmp/trace.log <command>
strace -p <pid> -f -tt       # 附着到已运行进程
strace -e trace=network -f <command>
```

## 6. gdb / gdbserver 远程调试

板端（aarch64 用户态）：

```sh
gdbserver 0.0.0.0:1234 /usr/bin/your_program
# 或附着到进程
gdbserver 0.0.0.0:1234 --attach <pid>
```

PC 端用 OpenWRT 工具链里的交叉 gdb：

```bash
GDB=$(find openwrt/staging_dir/toolchain-aarch64*/bin -name '*gdb' | head -1)
"$GDB" -q
(gdb) target remote 192.168.1.1:1234
(gdb) set sysroot openwrt/staging_dir/target-aarch64_cortex-a72_musl/root-bcm27xx
(gdb) file openwrt/build_dir/target-aarch64_cortex-a72_musl/your_program/your_program
(gdb) continue
```

编译被调试程序时加 `-g -O0`，否则看不到源码级符号。

## 7. 内核调试

- 动态打印：`echo -n 'file drivers/usb/core/hub.c +p' > /sys/kernel/debug/dynamic_debug/control`
- 查看中断：`cat /proc/interrupts`
- 查看 GPIO：`cat /sys/kernel/debug/gpio`
- 若需要 ftrace/perf，在 `config/diffconfig` 加 `CONFIG_PACKAGE_perf=y` 或 `CONFIG_PACKAGE_trace-cmd=y` 后重新构建。

## 8. 常见故障

| 现象 | 排查 |
| --- | --- |
| 上电无串口输出 | 检查 TX/RX 是否接反、GND 是否共地、波特率 115200 |
| 串口有输出但卡在 boot | cmdline 的 root PARTUUID 与 SD 卡分区不一致，重烧完整 sdcard 镜像 |
| 网口不通 | `ip link`、`ethtool eth0`；确认烧的是 sdcard 镜像而非 sysupgrade |
| LuCI 打不开 | `/etc/init.d/uhttpd status`；检查 192.168.1.1 是否被 PC 占用 |
| SSH 连不上 | dropbear 是否运行、公钥是否正确写入 `/root/.ssh/authorized_keys`（权限 600） |

## 9. 构建失败排查：从并行日志里找出真正的失败包

> 本节内容经过一次自我更正。初版曾把失败的锅扣在 samba4 头上，事后逐行复核证伪，
> 真正的元凶是 `luci-app-fileassistant` 与 `luci-app-advanced` 的文件冲突。
> 这一节的排查方法比结论更重要 —— 并行日志非常容易骗人。

### 9.1 并行日志的三个陷阱

构建用 `make -j$(nproc) -k V=s`，日志是**多任务交错**的：

1. **相邻即因果是错觉**。Python 扩展的编译行常常紧挨着 samba 的报错出现，
   看起来像"Python 编译导致 samba 失败"，实际两者在不同子进程里跑，毫无关系。
2. **`fatal error` 不等于构建失败**。waf/meson 这类并行构建器里，单个 task 内的
   `fatal error` 可能只是非致命分支，构建器会继续跑完其余步骤并**正常产出包**。
3. **真正的致命行可能在几万行之后**。本次 `make` 失败行（`package/install Error 255`）
   与可疑包（samba4）的编译日志隔了 9000+ 行，肉眼断章取义几乎必然出错。

### 9.2 正确的排查顺序（务必按序执行）

```bash
# 第 1 步：opkg 汇总块，一眼看到真凶（不要先搜 "error"！）
grep -n "Collected errors" build.log
grep -n "Cannot install package" build.log

# 第 2 步：正向确认包到底有没有装上
grep -n "Installing .* to root" build.log | grep X
grep -n "Configuring X" build.log

# 第 3 步：确认"编译"是否真的成功 —— 看 ipk 是否生成，而非看有无 error
grep -n "Generating index for package ./X_" build.log
```

判断口诀：

| 想确认 | 看什么 |
| --- | --- |
| 包编译成功了吗 | `Generating index for package ./X_*.ipk` 是否出现 |
| 包安装成功了吗 | `Installing X (...) to root...` |
| 包配置成功了吗 | `Configuring X.` |
| 真正的失败原因 | `Collected errors` 之后的 `* ...` 明细行 |

### 9.3 本次实例：samba4 是被冤枉的

同一份 run 28 日志里，samba4 的正向证据齐备：

```
Generating index for package ./samba4-server_4.18.11-r1_aarch64_cortex-a72.ipk
Installing samba4-server (4.18.11-r1) to root...
Configuring samba4-server.
```

而 `ads.idl:2:10: fatal error: config.h` 只是 waf 并行 task 内的非致命报错，
waf 随后照常跑完 `[605/667]` 并产出完整 ipk。**samba4 本身完全可用。**

参照 LEDE（`coolsnowwolf/packages@master:net/samba4`，版本 4.24.6）也印证了这点：
它相比 OpenWrt 24.10 feeds（4.18.11）只多了两处，且都不是本病根 ——
① 多一个 `104-fix-build-on-aarch64-and-riscv64.patch`，只改 ldb 测试里的
`discard_const` 强转，与 `config.h` 无关；② `Build/Compile` 里多两行
`$(LN)`，把 `compile_et_samba` / `asn1_compile_samba` 软链进 `$(PKG_BUILD_DIR)/bin/`。

### 9.4 真正的元凶：LuCI 包文件冲突

```
ConfCollected errors:
 * check_data_file_clashes: Package luci-app-fileassistant wants to install file
     .../usr/lib/lua/luci/controller/fileassistant.lua
     But that file is already provided by package * luci-app-advanced
 * opkg_install_cmd: Cannot install package luci-app-fileassistant.
```

共 7 个文件撞车，全部由 `luci-app-advanced` 重复提供。原因是 kenzok8 源里
`luci-app-advanced` 的定位就是 "Advanced Settings **and File Manager**"，
它内建了 fileassistant 全套文件：

```
luasrc/controller/fileassistant.lua
luasrc/view/fileassistant.htm
htdocs/luci-static/resources/fileassistant/fb.css
htdocs/luci-static/resources/fileassistant/fb.js
htdocs/luci-static/resources/fileassistant/file-icon.png
htdocs/luci-static/resources/fileassistant/folder-icon.png
htdocs/luci-static/resources/fileassistant/link-icon.png
```

**`luci-app-fileassistant` 是 `luci-app-advanced` 的真子集，二者只能选一个。**
保留 `luci-app-advanced` 即可，文件管理器功能不损失。

### 9.5 选包前的检查清单（血泪版）

加任何社区包（尤其 kenzok8 这种聚合源）之前，先做四件事：

1. **查上游是否还在维护** —— 用正确的 ref。`openwrt/packages` 默认分支是 `master`，
   没有 `main`；用错 ref 拿到的 404 会让人误判"上游已移除"。查不到 ≠ 不存在。
2. **查版本与分支是否匹配** —— feeds 是 `openwrt-24.10` 分支，就不要拿 master 的
   行为做推断（本次 samba4 两分支版本差 4.18.11 vs 4.24.6）。
3. **查包与包之间是否文件重叠** —— 把各包 `htdocs/`→`www/`、`luasrc/`→`usr/lib/lua/luci/`、
   `root/`→`/` 映射成**安装目标路径**再交叉比对。本次对 6 个 kenzok8 包做了这个比对，
   82 个目标路径零重叠（fileassistant 那处是唯一冲突）。
4. **查是否有架构相关 patch** —— aarch64/riscv64 在 musl 下常需额外补丁。

排查包冲突的可靠做法：用一次 `git/trees/<branch>?recursive=1` 拉整仓文件清单，
比逐包调 API 稳（逐包查容易被限流 403，误报成"包不存在"）。

### 9.6 判定「包 A 是包 B 的子集」的具体做法

文件冲突的根源常常不是打架的两个包"都坏"，而是**其中一个把另一个整个包含进来了**。
kenzok8 源这种聚合仓尤其常见（`luci-app-advanced` 就内建了 fileassistant）。

判定步骤（三步，全部用命令，别靠猜）：

**第一步：把包源码路径映射成安装目标路径。** LuCI 包目录有固定映射规则：

| 源码目录 | 安装到 |
| --- | --- |
| `htdocs/` | `www/` |
| `luasrc/` | `usr/lib/lua/luci/` |
| `root/` | `/`（去掉 `root/` 前缀） |
| `po/`、`LICENSE`、`README*`、`tests/` | 不进包，忽略 |

**第二步：一次拉整仓文件清单**（不要逐包调 API，会被限流 403 误报成"包不存在"）：

```bash
curl -sS -H "Authorization: Bearer $TOKEN" \
  "https://api.github.com/repos/<owner>/<repo>/git/trees/<branch>?recursive=1"
```

**第三步：按映射后的目标路径做交集**，交集非空的包组合必然在 opkg 阶段撞车：

```python
import collections
owner = collections.defaultdict(list)
for pkg in candidates:                 # 例如 6 个 kenzok8 包
    for f in files_of(pkg):
        t = to_target(pkg, f)          # 按上表映射
        if t: owner[t].append(pkg)
for target, pkgs in owner.items():
    if len(pkgs) > 1:
        print("CLASH", target, "<=", pkgs)
```

本次实测结果：6 个 kenzok8 包（advanced / eqos / guest-wifi / adguardhome /
smartdns / argon-config）共 **82 个目标路径，零重叠**；唯一的冲突就是
fileassistant 与 advanced 那 7 个文件。做完这一步才能确信"摘掉一个就够了"，
否则修完一个还会有下一个。

### 9.7 配置与校验清单必须双向一致（否则被自己的守卫拦下）

CI 的 `Package sanity check` 是"校验清单 ⊆ 实际选中"的守卫。它的反面同样致命：
**校验清单里要求、但配置里没选中 → 构建在 `Generate .config` 阶段直接 abort。**

一次真实翻车：commit message 写了"恢复 samba4 两行"，实际只改了 `build.yml`
的校验清单，`config/diffconfig` 里的 samba4 还是注释状态，于是：

```
##[error]Package 'samba4-server' was NOT selected - build will miss it
##[error]Package 'luci-app-samba4' was NOT selected - build will miss it
Missing required packages: 2
Aborting: required packages missing from .config
```

守卫没错，错在改动不完整。**推任何配置改动前，脚本化跑一遍双向断言：**

```python
sel = 从 config 抽 ^CONFIG_PACKAGE_X=y          # 实际选中集
req = 从 build.yml 的 for pkg in ...; do 抽      # 校验清单
assert not (req - sel), f"校验要求但配置没有: {sorted(req-sel)}"
```

两个容易踩的坑：

- **抽校验清单要按行定位**：找"同时含 `for pkg in` 和 `dropbear`"的那一行再向后拼接续行。
  用全文正则会误匹配到前面 `EXTRA_PACKAGES` 那个循环，只得到一个 `$EXTRA_PACKAGES`，结论完全错。
- **判断包是否生效要用行首严格匹配**：`'CONFIG_PACKAGE_x=y' in text` 会被注释行
  `# CONFIG_PACKAGE_x=y` 命中，产生假的 FAIL。写成 `line.strip().startswith('CONFIG_PACKAGE_x=y')`。

推送后还要**从远端 contents API 重新拉回文件再跑一遍**，不能只信本地副本 ——
本地改对了但推错版本的情况真实发生过。

### 9.8 不影响 WiFi

上述改动逐 blob 校验，`files/etc/wifi-sta.conf`、`files/etc/uci-defaults/99-wifi-apsta`、
`files/etc/init.d/wifi-sta-failover`、`files/usr/sbin/wifi-sta-failover`、`docs/WIFI.md`
五个文件 SHA 全部未变。

### 9.9 判别「包坏了」还是「镜像生成坏了」：五个关键字的全文计数

这是整个排查流程里最省时间的一步：先把 72MB 日志做全文计数，再决定往哪个方向查。
**不要靠 grep 到第一个 `error:` 就下结论** —— 并行构建里大量 `error:` 是非致命的。

```sh
# 取失败 run 的完整 build.log（artifact 名形如 build-log-failure）
python tools/fetch_artifact.py <run_id> <outdir>
```

然后统计这五个关键字：

| 关键字 | 命中说明 | 该查什么 |
| --- | --- | --- |
| `ERROR: package/.* failed to build` | 有包真的编译失败 | 按 9.2 的方法定位具体包 |
| `Collected errors` | opkg 安装期有错 | 看紧邻的下一行，通常是文件冲突 |
| `Cannot install package` | 某包被 opkg 拒装 | 与上一条成对出现，指向冲突来源 |
| `check_data_file_clashes` | 包间文件冲突 | 找到"wants to install X / already provided by Y" |
| `ext4_allocate_best_fit_partial` | **镜像生成期空间不足** | 改 `CONFIG_TARGET_ROOTFS_PARTSIZE`，别删包 |

**判读规则**：若前三个关键字全部为 **0**，`ERROR: package/` 也为 0，而
`ext4_allocate_best_fit_partial` 出现 ≥1，那么结论是确定的：**所有包都编译并
安装成功了，失败纯粹发生在镜像生成阶段，与包无关。** 此时继续查包是纯浪费。

run 32（head `e1f6e4b`）的实测计数，可直接照此判读：

```
机房日志：build.log 72.9 MB / 305521 行
  Collected errors                 0   <- 没有任何安装错误
  Cannot install package           0
  check_data_file_clashes          0
  ERROR: package/                  0   <- 没有任何包编译失败
  ext4_allocate_best_fit_partial   1   <- 唯一失败点
```

由于前四个都是 0，run 32 的包层是干净的。它死在 `include/image.mk:399` 的
`root.ext4` 规则上，因为 `make_ext4fs -l 109051904`（104 MiB）装不下 401 MiB
的未压缩 rootfs。细节见 `docs/PARTITION.md`。

**同一个日志里的正向证据也要看**，否则容易把成功的包误判为失败。run 32 的
samba4 完整走完了四步，说明它是好的：

```
Generating index for package ./samba4-server_4.18.11-r1_aarch64_cortex-a72.ipk
Installing samba4-server (4.18.11-r1) to root...
Configuring samba4-server.
```

> 早期一度把 samba4 判成"musl+aarch64 下编译不过"，正是因为只看到
> `ads.idl: fatal error: config.h: No such file or directory` 这一行就下结论。
> 那行来自 waf 的并行子任务，waf 随后跑完 667 个目标并产出了有效 ipk。
> **判据是最终 ipk 是否生成、是否 Installing/Configuring 成功，不是中间某一行 error。**
