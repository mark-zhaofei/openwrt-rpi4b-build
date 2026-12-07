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

## 9. 构建失败排查：samba4 与 musl 的冲突

CI 在 2026-12-05 引入「极客栈」NAS/下载栈后，连续 9 次构建失败（run 20–28）。
从失败 artifact 的 73MB `build.log` 定位到唯一硬卡点是 samba4：

```
source3/librpc/idl/ads.idl:2:10: fatal error: config.h: No such file or directory
make[2]: *** [package/Makefile:99: package/install] Error 255
make[1]: *** [.../.package_install] Error 2
make: *** [.../include/toplevel.mk:233: world] Error 2
```

**判读要点：**

- `package/install Error 255` 出现在 `make[2]`，说明失败发生在**单个包的 install 阶段**，
  不是工具链、不是内核、也不是 `Generate .config`。
- 真正的编译器报错是 `ads.idl` 找不到 `config.h` —— samba4 的 waf/autotools 混合构建在
  musl + aarch64 下没有按序生成 `config.h` 就开始编译 IDL，属上游打包缺陷。
- 用 `make -k V=s` 是能一次看清所有坏包的关键：不加 `-k` 只会在第一个坏包停下，
  不加 `V=s` 只剩一句 `failed to build.`，没有真实编译错误。

**处理（方案 A，2026-12-07 已落地，commit `23a5307`）：**

`config/diffconfig` 与 `.github/workflows/build.yml` 两处必须**同时**改，否则
`sanity check` 会因为找不到 `CONFIG_PACKAGE_samba4-server=y` 直接 `exit 1`：

```diff
 # config/diffconfig
-CONFIG_PACKAGE_samba4-server=y
-CONFIG_PACKAGE_luci-app-samba4=y
+# CONFIG_PACKAGE_samba4-server=y
+# CONFIG_PACKAGE_luci-app-samba4=y

 # .github/workflows/build.yml  (Package sanity check 的 for 循环清单)
-docker luci-app-dockerman samba4-server luci-app-samba4 aria2 luci-app-aria2 ...
+docker luci-app-dockerman aria2 luci-app-aria2 ...
```

恢复条件：上游修好 samba4 的 config.h 生成，或改用 `samba36` / `kmod-fs-cifs` 方案。
**注意 samba4 只是 NAS 栈里第一个撞墙的包**，`aria2`、`minidlna`、`luci-app-adguardhome`
仍在选中状态，再次失败时应继续按本节方法逐个定位（先看 `make[2]` 的包名，再看包内真实报错）。

**samba4 不影响 WiFi：** 摘除前后逐 blob 校验，`files/etc/wifi-sta.conf`、
`files/etc/uci-defaults/99-wifi-apsta`、`files/etc/init.d/wifi-sta-failover`、
`files/usr/sbin/wifi-sta-failover`、`docs/WIFI.md` 五个文件 SHA 全部未变。
