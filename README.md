# OpenWRT · Raspberry Pi 4B 构建环境

在 GitHub Actions 上交叉编译 OpenWRT 24.10，目标板为树莓派 4B。默认集成调试工具链、LuCI 中文管理界面和串口/网络调试预配置。

## 关键参数（已对照 OpenWRT 24.10.8 官方源码核对）

| 项目 | 值 |
| --- | --- |
| 默认版本 | `v24.10.8`（可在触发构建时切换） |
| Target | `bcm27xx` |
| Subtarget | `bcm2711` |
| Device profile | `rpi-4`（注意不是 `rpi-4b`） |
| 内核 | 6.6 |
| 串口 | `serial0,115200`（ cmdline 默认带 `console=tty1 console=serial0,115200`） |
| LAN | `192.168.1.1/24`，桥接 `eth0` |
| WiFi 模式 | **STA-only（默认，稳定）**。AP 为可选模式，默认关闭——CYW43455 无法稳定并发 AP+STA，详见 `docs/WIFI.md` |
| WiFi AP（可选） | SSID `OpenWRT-RPi4B` / 密码 `12345678`，桥入 LAN（192.168.1.0/24），启用前必须先禁用 STA |
| WiFi STA（默认） | 自动连接上级热点（wwan，DHCP），**双频自适应（优先 5 GHz）**，多热点按优先级自动切换 |
| STA 候选 | `mark-test`/`87654321`（优先）、`Xiaomi_hn1001`/`hnzf1007.`（备用） |
| 镜像 | `*-sdcard.img.gz`（完整 SD 卡）、`*-sysupgrade.img.gz`（升级） |

## 远程调试访问方式（开箱即用）

板子开机后作为 WiFi 客户端加入 `/etc/wifi-sta.conf` 中优先级最高且可见的热点，
在路由器客户端列表里查看板子 IP（MAC 前缀 `DC:A6:32`），然后：

| 用途 | 地址 | 端口 | 说明 |
| --- | --- | --- | --- |
| SSH shell | `ssh root@<板子IP>` | 22 | 公钥免密，或密码 `openwrt` |
| Web 终端 | `http://<板子IP>:7681` | 7681 | ttyd，浏览器里敲命令，等效 adb shell |
| LuCI 管理 | `http://<板子IP>` | 80 | Web 配置界面，root / `openwrt` |
| 传文件 | `scp file root@<板子IP>:/tmp/` | 22 | 或 rsync 增量同步 |
| gdb 远程调试 | `gdbserver 0.0.0.0:1234` | 1234 | 配合交叉 gdb 使用 |
| 带外管理 | 网线插 eth0 → `ssh root@192.168.1.1` | — | DHCP 服务器在此网段 |
| 救砖串口 | GPIO14/15，115200 8N1 | — | 最后手段 |

> **关于"无线 ADB"**：OpenWRT 官方 24.10 的 `adb` 包是**客户端**（用来连 Android 设备），没有 `adbd` 服务端，所以电脑无法 adb 连进板子。上面的 **SSH + ttyd Web 终端** 完整覆盖了 adb shell / push / forward 的能力，且是标准 Linux 工具链，更稳定。

**首次登录后务必执行 `passwd` 修改密码**，并建议设置 `SSH_PUBLIC_KEY` 仓库变量启用公钥登录。面板默认 root 密码 `openwrt` 仅用于首次接入。

## 目录结构

```
.
├── .github/workflows/build.yml   # CI 工作流：拉源码→装依赖→缓存→配置→构建→上传
├── config/diffconfig             # 精简 seed 配置（只写非默认项，跨版本更稳）
├── files/                        # 覆盖到 rootfs 的自定义文件
│   └── etc/
│       ├── banner
│       ├── config/{network,system,dropbear,ttyd}
│       ├── wifi-sta.conf              # STA 候选热点列表（优先级切换）
│       ├── init.d/wifi-sta-failover    # 多热点自动切换守护进程
│       └── uci-defaults/
│           ├── 97-firewall-wwan       # 把 STA 的 wwan 加入 WAN zone（NAT 共享）
│           ├── 98-debug-access        # 设初始密码、注入公钥、启动服务
│           └── 99-wifi-apsta          # 首次启动生成 WiFi 配置（STA 启用，AP 预留但禁用）
├── scripts/
│   ├── setup.sh                  # Ubuntu/Debian 安装构建依赖
│   ├── build.sh                  # 本地一键构建（与 CI 步骤一致）
│   └── flash.sh                  # 安全烧录到 SD 卡（需显式 YES 确认）
├── Dockerfile                    # 可复现的本地构建容器
└── docs/
    ├── WIFI.md                   # ⚠️ 板载 WiFi 踩坑手册（AP/STA 模式矩阵，升级前必读）
    ├── DEBUG.md                  # 串口 / SSH / gdb / tcpdump 调试手册
    └── CONNECT.md                # WiFi + 串口连接快速上手
```

## 在 GitHub 上构建

1. 打开仓库 **Actions** → **Build OpenWRT · Raspberry Pi 4B** → **Run workflow**。
2. 可选参数：
   - `openwrt_ref`：标签或分支，默认 `v24.10.8`。
   - `extra_packages`：追加包，空格分隔，例如 `screen tcpdump-mini`。
   - `create_release`：勾选后自动创建 Release 并附上全部固件。
3. 构建约 30–90 分钟（命中缓存时更快）。结束后在 Artifacts 下载，包含：
   - `openwrt-bcm27xx-bcm2711-rpi-4-sdcard.img.gz`
   - `openwrt-bcm27xx-bcm2711-rpi-4-sysupgrade.img.gz`
   - `config.full`（完整 `.config`）、`*.buildinfo`、`profiles.json`、`sha256sums.txt`

推送 `config/`、`files/` 或工作流文件到默认分支也会自动触发构建。

### 配置 SSH 公钥登录（推荐）

固件默认 root 密码是 `openwrt`（首次登录后请立刻 `passwd` 修改）。要启用免密公钥登录：

1. 仓库 **Settings → Secrets and variables → Actions → Variables → New repository variable**
2. 名称：`SSH_PUBLIC_KEY`，值：你的公钥全文（`ssh-ed25519 AAAA...` 一行）
3. 重新触发构建。工作流把公钥写入 `files/root/.ssh/authorized_keys`，首次启动脚本再复制到 dropbear 的读取路径。

未设置公钥时仍可用密码 `openwrt` 登录，不会把板子锁在外面。

## 本地构建

```bash
./scripts/setup.sh          # 仅 Ubuntu / Debian
./scripts/build.sh          # 自动 clone OpenWRT 并构建
```

用 Docker（不改宿主机环境）：

```bash
docker build -t openwrt-rpi4b .
docker run --rm -v "$PWD/openwrt:/build/openwrt" openwrt-rpi4b
```

构建产物在 `openwrt/bin/targets/bcm27xx/bcm2711/`。

## 烧录到 SD 卡

```bash
./scripts/flash.sh openwrt-*-rpi-4-sdcard.img.gz /dev/sdX
```

脚本会拒绝非可移动设备路径、已挂载设备，并要求手动输入 `YES`。**务必用 `lsblk` 确认设备名**，选错会清空磁盘。

Windows 下可用 [Raspberry Pi Imager](https://www.raspberrypi.com/software/) 或 balenaEtcher 选择自定义镜像写入。

## 首次启动（电脑没有网口也能用）

1. 板子插电开机，等约 1 分钟（首次启动要生成 SSH 主机密钥、拉起 WiFi）。
2. 电脑 WiFi 搜索并连接 `OpenWRT-RPi4B`，密码 `12345678`。
3. 直接 `ssh root@192.168.1.1`（密码 `openwrt`）或浏览器开：
   - `http://192.168.1.1`（LuCI）
   - `http://192.168.1.1:7681`（Web 终端，等效 adb shell）
4. 登录后第一件事：`passwd` 改密码。

串口线（GPIO14/15，115200 8N1）保留作救砖手段，日常用不上。详见 `docs/CONNECT.md`。

## WiFi 模式说明（重要）

**默认 STA-only**：板子开机后作为 WiFi 客户端加入候选列表中优先级最高且可见的热点，
双频自适应（双频路由器下实测 5 GHz 最稳定，150 秒观察 0 断连）。

**AP 是可选模式且默认关闭**。板载 CYW43455 单射频在 Linux brcmfmac 上**无法稳定
并发 AP+STA**（固件 7.45.241/7.45.250/7.45.286 三版本实测全部失败），完整实验
矩阵、日志特征和替代方案见 **`docs/WIFI.md`**。

- 需要"板子自己发热点"时，先禁用 STA 再启用 AP（二选一）：
  ```sh
  uci set wireless.wifista.disabled='1'
  uci set wireless.default_radio0.disabled='0'
  uci commit wireless && wifi reload
  ```
- AP 信道固定为 `1`，**永远不要用 `channel=auto`**（brcmfmac 不支持 hostapd ACS，
  热点会起不来）。
- 若确实需要同时"连上游 + 发热点"，加一个 **USB WiFi 网卡**（STA 走 USB，
  AP 用板载）。

### 多热点自动切换（STA failover）

OpenWRT 的 UCI 一个 STA 接口只能配一个 SSID，所以固件里跑了一个守护进程
`wifi-sta-failover`：它每 30 秒扫描一次，从候选列表里挑**优先级最高且当前可见**
的热点自动连接；当前热点还在范围内就不切（避免抖动），消失了才切到下一个。

候选列表在板子的 `/etc/wifi-sta.conf`，格式 `优先级|SSID|密码`（数字越小越优先）：

```
1|mark-test|87654321
2|Xiaomi_hn1001|hnzf1007.
```

**增删热点不用重编译**，SSH 进板子编辑这个文件即可，30 秒内生效：

```sh
vi /etc/wifi-sta.conf
/etc/init.d/wifi-sta-failover restart
logread -f | grep wifi-sta-failover    # 观察切换日志
```

要改固件默认值（重编译生效），编辑 `files/etc/wifi-sta.conf`。原理：OpenWRT 24.10 的 `wpa_supplicant_add_network` 每个 sta 只生成一个 network 块、`wpa-cli` 又默认不装，所以用守护进程切换 UCI 配置而非 wpa_supplicant 多 network。

### 验证 STA 是否连上

```sh
iw dev wlan0 station dump       # 或看 wifi-iface 对应的 ifname
ifstatus wwan                   # 应显示 "up"，有 IP
ip addr show | grep -A3 wlan    # STA 接口拿到上级网段的地址
logread -f | grep -i wpa        # 看认证过程
```

## 切换版本 / 增减软件包

不要直接编辑完整 `.config`，只改 `config/diffconfig`：

```
CONFIG_PACKAGE_<包名>=y
```

改完提交即自动重构建。可用 `make menuconfig` 在 `openwrt/` 里探索后，用 `./scripts/diffconfig.sh` 导出差异再回填。包是否存在可用 CI 日志中的 `Package sanity check` 确认。

## 注意事项

- 固件默认 root 密码 `openwrt`、WiFi 密码 `12345678`，**仅限隔离的实验网络使用**，不要直接暴露到公网；首次登录后立即改密码。
- `CONFIG_TARGET_DEVICE_bcm27xx_bcm2711_DEVICE_rpi-4=y` 是 24.10 的正确设备符号；老教程里的 `rpi-4b` 是错误的。
- 包来源：`gdb`/`strace`/`dropbear` 在 openwrt 核心仓库；`htop`/`vim`/`lsof`/`bash`/`ttyd`/`socat`/`rsync` 在 packages feed；`luci-app-ttyd` 在 luci feed。`feeds update -a` 不可省略。
- OpenWRT 官方 `adb` 包是客户端、无 `adbd` 服务端，无法电脑 adb 连板；用 SSH + ttyd 替代。
- 更换大版本（如 25.12）时建议先只改 `openwrt_ref` 跑一次，观察 sanity check 的 warning。
