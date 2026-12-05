# GitHub 访问加速方案

> 背景：开发板直连 `github.com` / `raw.githubusercontent.com` 的 TCP（443/22）被网络出口过滤
> （ping 通、TCP 握手超时，SNI 级拦截），纯 DNS/hosts 修复无法解决。
> 本方案只用**合规的公开镜像站 + hosts 修正**，不使用任何代理信道类工具。

## 实测结论（2026-12-05，板子 → 家用宽带）

| 目标 | 结果 |
| --- | --- |
| `api.github.com` 直连 | ✅ HTTP 200（hosts 修正后） |
| `github.com` / `raw.githubusercontent.com` 直连 443/22 | ❌ 全部 IP 被拦（hosts 换 IP 也没用） |
| 镜像 `gh-proxy.com`（raw/小文件下载） | ✅ 可用 |
| 镜像 `gitclone.com`（git clone） | ✅ 可用，`git clone` 实测通过 |
| 镜站 `ghfast.top` / `ghproxy.net` / `bgithub.xyz` | ❌ 当前不可达（会变，用前先测） |

## 板子上已配置好的东西

1. **git + 镜像自动改写**（`git`、`git-http` 已装）：
   ```sh
   git config --global url."https://gitclone.com/github.com/".insteadOf "https://github.com/"
   ```
   之后在板子上 `git clone https://github.com/xxx/yyy.git` 会**自动**改写成镜像，无需任何手动前缀。
   取消改写：`git config --global --unset url.https://gitclone.com/github.com/.insteadOf`

2. **GitHub520 hosts**（`/etc/github.hosts`，dnsmasq addnhosts 挂载）：
   每天 04:30 由 cron 执行 `/usr/sbin/github-hosts-update` 自动刷新。
   好处：`api.github.com`、avatars 等未被拦的目标直连可用。

3. **首次启动自动配置**：`files/etc/uci-defaults/95-github-accel`。

## 下载文件（release / raw / zip）

给 GitHub 原始 URL 前面加镜像前缀（板子和电脑都适用）：

```sh
# raw 文件
curl -LO https://gh-proxy.com/https://raw.githubusercontent.com/OWNER/REPO/branch/path

# release 附件 / 仓库 zip
curl -LO https://gh-proxy.com/https://github.com/OWNER/REPO/releases/download/v1.0/file.zip
```

## 电脑上的 git 同样改写（一次性配置）

```sh
git config --global url."https://gitclone.com/github.com/".insteadOf "https://github.com/"
```

## 关于"透明自动代理"插件（OpenClash / passwall / nikki 等）

这类插件能把 github.com 流量自动转发到代理节点，体验最顺滑，但它们属于
**代理信道工具**，在国内自建/使用涉及合规风险，本仓库不集成、不提供配置支持。
如确有需要，在公司网络环境下使用公司统一提供的代理出口。

## 给接入板子的设备用

- 设备接板子有线口（br-lan）即可共用板子的 DNS（GitHub520 hosts 生效）。
- WiFi 接入受单射频硬件限制（见 WIFI.md：AP+STA 并发不可用），当前为 STA-only。
- 设备上按上面的"镜像前缀"方式下载即可，无需板子做任何转发。

## 升级 OpenWRT 后重新启用

```sh
opkg update && opkg install git git-http
git config --global url."https://gitclone.com/github.com/".insteadOf "https://github.com/"
/etc/uci-defaults/95-github-accel   # 或手动执行一次
```

镜像站时效性强（经常换域名），失效时先测：
`curl -s -o /dev/null -w "%{http_code}" https://gitclone.com/`（应为 200/301/302）。
