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
