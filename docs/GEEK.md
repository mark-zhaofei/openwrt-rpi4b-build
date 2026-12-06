# 极客玩法指南（Geek/Fun Stack）

本固件在 debug 版基础上追加了一整套"玩具箱"，全部为合规的自托管/网络管理工具。
**不包含任何代理翻墙插件（合规红线）。**

## 玩具箱清单

| 类别 | 组件 | LuCI 菜单 | 干什么用 |
|---|---|---|---|
| Docker | docker + luci-app-dockerman | Docker | 容器全家桶（青龙/HA/Jellyfin/迅雷容器随装） |
| NAS | samba4 + luci-app-samba4 | 网络共享 | Windows/手机直接访问板子上的共享目录 |
| 下载站 | aria2 + luci-app-aria2 | Aria2 | HTTP/BT/磁力离线下载，AriaNg 前端 |
| 网盘挂载 | **用 Docker 跑 alist**（不再编进固件） | Docker → 容器 | 把阿里云盘/OneDrive 挂成 WebDAV。kenzok8 的 openlist2 是 Go 包，在 24.10 上编译必失败（详见下方"第三方 Go 包"），改为 `docker run -d --restart always -p 5244:5244 -v /mnt/alist:/opt/alist/data xhofe/alist:latest` |
| 文件管理 | fileassistant (+filebrowser) | 文件助手 | Web 文件管理器 |
| 自建 VPN | WireGuard | 网络 → 接口 | 手机在外安全连回家（点对点加密，合规自用） |
| DNS 加速 | smartdns + luci-app-smartdns | SmartDNS | 多上游并发解析、优选最快 IP |
| 广告过滤 | AdGuardHome + banip | AdGuardHome / BanIP | 全网广告拦截 + 恶意 IP 黑名单 |
| 流量监控 | nlbwmon + statistics | 带宽监控 / 统计 | 每设备流量账单、rrd 图表 |
| 性能监控 | netdata | http://板子IP:19999 | 每秒级 CPU/内存/磁盘/网络实时仪表盘 |
| 限速 | eqos | EQOS | 按网段/设备限速 |
| 访客网络 | guest-wifi | 访客网络 | 一键隔离访客 SSID |
| 微信推送 | ❌ 未编入（luci-app-wechatpush 在 24.10 依赖不满足） | — | 需要推送可用 ddns-scripts 的事件脚本或 Docker 容器实现 |
| DDNS | ddns-scripts + luci-app-ddns | 服务 → 动态 DNS | 家庭宽带动态域名（配合 WireGuard 回家）。**不是 ddns-go**：kenzok8 的 ddns-go 硬编码了 23.05 之前的 golang include 路径，在 24.10 上编译瞬间失败，已改用官方 ddns-scripts |
| 主题 | argon + argon-config | 主题配置 | 登录背景/毛玻璃/暗色模式可视化配置 |
| 系统增强 | luci-app-advanced | 高级设置 | 系统信息/分区/各种隐藏设置 |
| 原有 | ttyd/htop/vim/gdb/rsync/ttyd | 终端 | debug 版全套保留 |

## 第三方 Go 包坑（kenzok8 feed）

**不要把 kenzok8 的 Go 包加进 24.10 构建。** 实测两个都炸：

| 包 | 版本 | 现象 |
|---|---|---|
| ddns-go | 6.18.0 | 编译 0.3 秒失败，日志零输出 |
| openlist2 | 4.2.10 | 编译 5 秒失败，日志零输出 |

原因：它们的 Makefile 硬编码 `include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk`
（23.05 之前的布局）+ 使用 24.10 已变更的 Go 构建宏。因为失败发生在 **make 解析阶段**，
`make -j` 并行构建只会打印一句 `ERROR: package/... failed to build.`，真实原因被完全吞掉，
必须等 70 分钟全量构建跑完才知道——这是最坑的地方。

**现在的防护**：workflow 里新增 `Preflight - compile community packages verbosely`，
在正式编译前先 `make -j1 V=s` 单独编译每个 kenzok8 包，坏包在几分钟内就带着完整报错退出。

替代方案：
- DDNS → 官方 `ddns-scripts` + `luci-app-ddns`
- alist/openlist → Docker（`docker run xhofe/alist`）

## Docker 使用须知（重要）

树莓派 SD 卡的 /overlay 只有 ~80MB，**Docker 镜像必须放外接存储**：

1. 插 USB 硬盘/U盘（ext4 格式化）
2. LuCI → 系统 → 挂载点 → 挂载到 /mnt/sda1
3. Docker → 设置 → 数据根目录改为 `/mnt/sda1/docker`
4. 之后容器随便玩：

```sh
# 例：跑一个青龙面板
docker run -d --restart=always -v /mnt/sda1/ql:/ql/data -p 5700:5700 whyour/qinglong
```

## WireGuard 回家配置三步走

1. LuCI → 网络 → 接口 → 添加：协议选 WireGuard VPN，生成密钥对，监听 51820
2. 防火墙放行 UDP 51820（wan zone）
3. 手机装 WireGuard App，扫码/导入客户端配置（需要 ddns-scripts 绑一个域名）

## 构建信息

- 来源 commit：`f60d666`（kenzok8 feed + 全部玩具箱包）
- 构建方式：GitHub Actions（config/diffconfig 声明，硬失败校验防包名静默丢失）
- 升级方式：沿用 `docs/OTA.md` 的 WiFi sysupgrade 流程，无需 SD 卡
