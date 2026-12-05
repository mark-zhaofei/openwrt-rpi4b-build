# 通过 WiFi 在线升级固件（免 SD 卡）

本文档记录树莓派 4B OpenWRT **不经 SD 卡、直接通过网络升级固件**的完整验证过程与操作方法。

## 结论（2026-12-05 实测验证）

| 项 | 结果 |
|---|---|
| sysupgrade 支持 | ✅ bcm27xx 目标原生支持，squashfs+overlay 布局 |
| WiFi 传输固件 | ✅ scp 18.6MB 经 WiFi 到 /tmp（tmpfs，RPi4 4GB 内存充足） |
| sha256 校验 | ✅ 传输前后一致 |
| 升级耗时 | ✅ 约 60 秒完成写入并重启 |
| WiFi STA 自动恢复 | ✅ 重启后自动重连 Xiaomi_hn1001（-54dBm） |
| 配置保留 | ✅ wireless/network/firewall/dropbear key 等 40+ 配置文件自动恢复 |
| 静态 IP 保留 | ✅ 192.168.31.92 不变 |
| LuCI 网页升级 | ✅ 等价路径：系统 → 备份/升级 → 刷写固件（选 sysupgrade 镜像） |

## 两条升级路径

### 路径 1：一键 OTA（推荐，v后续版本内置 `ota-upgrade` 脚本）

固件发布到 GitHub Releases 后，板子直接自己下载升级：

```sh
ota-upgrade --check    # 只查看最新版本，不刷写
ota-upgrade            # 下载最新 Release 并 sysupgrade
```

脚本流程：取 Release 信息 → curl 下载 sysupgrade 镜像到 /tmp → sha256 校验 → sysupgrade。

> 注意：Actions 的 artifact 需要登录 token 才能下载，板子无法直接拉取；
> 所以正式发布走 **GitHub Releases**（公开下载），这也是 `ota-upgrade` 脚本的来源。

### 路径 2：电脑侧 scp + sysupgrade（本次实测验证的方法）

```sh
# 1. 升级前备份配置（拉回电脑保存）
ssh root@192.168.31.92 sysupgrade -b /tmp/backup.tar.gz
scp root@192.168.31.92:/tmp/backup.tar.gz ./

# 2. 传输固件（注意必须是 squashfs-sysupgrade 镜像，不是 factory！）
scp openwrt-bcm27xx-bcm2711-rpi-4-squashfs-sysupgrade.img.gz \
    root@192.168.31.92:/tmp/firmware.bin.gz

# 3. 板上校验
ssh root@192.168.31.92 sha256sum /tmp/firmware.bin.gz   # 与发布 sha256sums.txt 对比

# 4. 执行升级（保留配置）
ssh root@192.168.31.92 sysupgrade -v /tmp/firmware.bin.gz

# 5. 等待 1~3 分钟，板子自动重启并重连 WiFi
ssh root@192.168.31.92 uptime    # 确认回来
```

## 踩坑记录

1. **镜像选错类型会变砖（实际是丢定制）**：
   - `squashfs-factory.img.gz` → 只用于 **SD 卡全新烧录**（Raspberry Pi Imager）
   - `squashfs-sysupgrade.img.gz` → 用于 **在线升级**
   - 本次实测：拿旧构建（仅 149 包的基础版）的 sysupgrade 镜像刷了完整版系统，
     重启后 WiFi/静态 IP/配置都在（sysupgrade 备份恢复），但 debug 包、自定义脚本全丢。
     **升级前务必核对固件构建版本 ≥ 当前系统版本。**

2. **busybox 没有 nohup**：`nohup sysupgrade ... &` 会报 `nohup: not found`，
   直接前台执行 `sysupgrade -v /tmp/xxx.gz` 即可，写入时自动断开 SSH。

3. **升级中断开连接是正常的**：日志尾部出现
   `Command failed: ubus call system sysupgrade ... (Connection failed)`
   属预期行为（stage2 主动断开会话），不要重复执行升级。

4. **/tmp 是内存盘**：固件放 /tmp，断电即消失，正好适合临时镜像；
   RPi4 4GB 内存放 20MB 固件绰绰有余。

5. **CI 构建与固件版本对应**：`version.buildinfo`（r29233-xxxx）只表示 OpenWRT 基线，
   **同一基线的多次自定义构建完全不同**。自定义版本请用 GitHub Release 的 tag 区分。

## 升级检查清单

- [ ] 目标镜像是 `squashfs-sysupgrade`（不是 factory、不是 ext4-sysupgrade）
- [ ] sha256 与发布页 `sha256sums.txt` 一致
- [ ] 固件构建版本 ≥ 当前系统（自定义构建以 Release tag 为准）
- [ ] 配置备份已拉回电脑：`sysupgrade -b`
- [ ] 升级期间不断电（RAM 中断会写坏 SD 分区表）
