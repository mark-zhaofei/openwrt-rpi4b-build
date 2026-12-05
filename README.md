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
| 镜像 | `*-sdcard.img.gz`（完整 SD 卡）、`*-sysupgrade.img.gz`（升级） |

## 目录结构

```
.
├── .github/workflows/build.yml   # CI 工作流：拉源码→装依赖→缓存→配置→构建→上传
├── config/diffconfig             # 精简 seed 配置（只写非默认项，跨版本更稳）
├── files/                        # 覆盖到 rootfs 的自定义文件
│   └── etc/
│       ├── banner
│       └── config/{network,system}
├── scripts/
│   ├── setup.sh                  # Ubuntu/Debian 安装构建依赖
│   ├── build.sh                  # 本地一键构建（与 CI 步骤一致）
│   └── flash.sh                  # 安全烧录到 SD 卡（需显式 YES 确认）
├── Dockerfile                    # 可复现的本地构建容器
└── docs/DEBUG.md                 # 串口 / SSH / gdb / tcpdump 调试手册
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

固件默认 **root 无密码**，只能通过串口登录。要启用 SSH：

1. 仓库 **Settings → Secrets and variables → Actions → Variables → New repository variable**
2. 名称：`SSH_PUBLIC_KEY`，值：你的公钥全文（`ssh-ed25519 AAAA...` 一行）
3. 重新触发构建。工作流会把公钥写入 `files/root/.ssh/authorized_keys`。

未设置时工作流会给出 warning，串口仍然可用。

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

## 首次启动

- 串口线接 GPIO 14/15（TX/RX），115200 8N1；上电后敲回车进入 shell。
- 或网线接 RPi4 的 RJ45，PC 设 `192.168.1.x/24`，浏览器打开 `http://192.168.1.1`（LuCI，用户名 root）。
- 若已注入公钥，可直接 `ssh root@192.168.1.1`。

## 切换版本 / 增减软件包

不要直接编辑完整 `.config`，只改 `config/diffconfig`：

```
CONFIG_PACKAGE_<包名>=y
```

改完提交即自动重构建。可用 `make menuconfig` 在 `openwrt/` 里探索后，用 `./scripts/diffconfig.sh` 导出差异再回填。包是否存在可用 CI 日志中的 `Package sanity check` 确认。

## 注意事项

- 固件默认 root 无密码且 LuCI 监听 LAN，**仅限隔离的实验网络使用**，不要直接暴露到公网。
- `CONFIG_TARGET_DEVICE_bcm27xx_bcm2711_DEVICE_rpi-4=y` 是 24.10 的正确设备符号；老教程里的 `rpi-4b` 是错误的。
- 24.10 的 `gdb`/`strace` 在 openwrt 核心仓库，`htop`/`vim`/`lsof`/`bash` 在 packages feed，`feeds update -a` 不可省略。
- 更换大版本（如 25.12）时建议先只改 `openwrt_ref` 跑一次，观察 sanity check 的 warning。
