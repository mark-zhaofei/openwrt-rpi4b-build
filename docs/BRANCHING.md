# 分支与标签管理规范

本仓库同时承担三件事：**构建验证**、**新特性开发**、**交付可用固件**。
这三种职责的失败代价完全不同，混在一条分支上会导致「唯一可用的固件」
被每一次试错推离可构建状态。本文定义如何把它们分开。

## 现状问题（2026-12-07 实测）

| 指标 | 值 |
| --- | --- |
| 构建总次数 | 32 |
| 成功 | 5（15.6%） |
| 失败 | 13（40.6%） |
| 取消 | 13（40.6%，新提交顶掉旧任务） |
| tag 数量 | 1（`v1.0-debug`，指向 2026-12-05 的 `d71162b9`） |
| 该 tag 之后的提交 | 39 个，**无任何新 tag** |

典型模式：`feat` 提交 → 立即连挂 2–4 个 `fix` → 才可能出包。
根因不是技术难度，而是 **main 同时是开发分支、验证分支、交付分支**。

## 分支模型

```
dev   ──●──●──●──●──●       试验场：新包、新特性、允许连挂
         \       \
          \       ●──●      PR + 验证后合入
           \             \
main  ──────●──────────────●   交付线：任何时刻 checkout 都必须能构建
                            \
                             ●  tag fw-stable-v24.10.8-1
```

### 各分支职责

| 分支 | 允许什么 | 禁止什么 | 构建产物 |
| --- | --- | --- | --- |
| `dev` | 任意试验、连续失败、直接 push | 打 `fw-stable-*` tag | Artifact，保留 7 天 |
| `main` | 只接受已验证的合并（PR） | 直接 push 功能改动 | Artifact 30 天 + 可打 stable tag |

### 合并流程

```
1. 在 dev 上开发、提交、观察 CI
2. CI 通过后，把固件刷到板子上跑 scripts/verify.sh
3. verify.sh 退出码 0 或 3  → 提 PR: dev → main
4. main 上 CI 再绿一次     → 打 fw-stable tag
```

**为什么第 2 步不能省**：CI 只证明「能出包」，不证明「板子上能用」。
历史上出现过编译全绿、刷进去 WiFi 拿不到 IP 的情况，那时板子只能插卡重烧。

## 标签规范

| 前缀 | 用途 | 允许打的条件 | 是否建 Release |
| --- | --- | --- | --- |
| `fw-stable-v<owrt>-<n>` | 正式可用固件 | `verify.sh` 退出码 0/3 | 是（`prerelease=false`） |
| `fw-rc-v<owrt>-<n>-rc<m>` | 候选固件 | CI 绿即可 | 是（`prerelease=true`） |
| 其它 | 禁止 | — | — |

`<owrt>` 是上游 OpenWrt 版本（如 `24.10.8`）。**必须写进 tag 名**，因为上游
版本升级会同时改变全部 package 的行为，这个信息从 commit 看不出来。

示例：

```
fw-stable-v24.10.8-1
fw-stable-v24.10.8-2
fw-rc-v24.10.8-3-rc1
```

### 历史 tag 处理

`v1.0-debug` 保留不动，但要知道它**不含**以下后来的功能：

- NAS 栈（samba4 / aria2）
- 调试工具链补齐（lspci / lsusb / ethtool / procps-ng）
- MusicBox、OTA 升级、GitHub 加速
- 本文档及 verify.sh

它对应的源码是 `d71162b9`。后续若要追溯，请以 `/etc/firmware-version`（见下）为准。

## 固件身份溯源

问题：固件刷到板子上之后，无法知道它来自哪个 commit。

解决：构建时生成 `/etc/firmware-version`：

```
tag=fw-stable-v24.10.8-1
commit=e1f6e4b70e98b866fb8474fbdbab1701c8276fe3
build_time=2026-12-07T04:00:31Z
openwrt_ref=v24.10.8
run_number=32
branch=main
```

板上随时可查：

```sh
cat /etc/firmware-version
```

`verify.sh` 的第 6.2 项会校验它存在且含 tag/commit，缺失即 FAIL。这是标签
方案能真正落地的技术前提 —— 否则 tag 只是仓库侧标记，与手上的固件对不上号。

## 上板验证

**推荐用包装脚本**，因为它解决了一个高频坑：板子的地址走 WiFi DHCP，
已经实测漂移过两次（`.35` → `.60` → `.135`，最后一次是 sysupgrade 重写
分区表导致的）。写死在 `~/.ssh/config` 里的 IP 会让「板子是好的」变成
「我连不上板子」。

```sh
# 自动发现板子地址，然后跑 verify.sh（推荐）
sh scripts/verify-remote.sh

# 已知地址时直接指定（脚本接受任意 IP 作为第一个参数）
sh scripts/verify-remote.sh 192.168.137.135

# 把报告留住，方便贴进 tag 说明
KEEP_REPORT=1 sh scripts/verify-remote.sh          # 存到 reports/verify-<时间戳>.txt
KEEP_REPORT=verify-2026-12-07.txt sh scripts/verify-remote.sh
```

> `KEEP_REPORT=1` 以前会被当成文件名，在当前目录写出一个名叫 `1` 的文件，
> 而脚本照样打印 "report saved to 1"，看起来像输出被截断。现在 `1`/`true`/
> `yes`/`on` 都被识别为「存到 `reports/`」，其他值才当显式路径。

地址发现顺序：ARP 表按 **完整 STA MAC `dc:a6:32:92:33:7e`** 匹配 →
`~/.ssh/config` 里的 `rpi4b` 别名 → ping 扫 `192.168.137.0/24` 后重新查 ARP 表。

> **必须按完整 MAC 匹配，不能按前缀。** 板上实测：
>
> | 接口 | MAC |
> | --- | --- |
> | `phy0-sta0`（WiFi STA） | `dc:a6:32:92:33:7e` |
> | `eth0` | `dc:a6:32:92:33:7c` |
> | `br-lan` | `dc:a6:32:92:33:7c` |
>
> 前两者**前缀相同**（都是 `DC-A6-32`），只在末字节差 `2`。所以「按前缀区分
> eth0 和 STA」这个思路从一开始就不成立。
>
> 此前本仓库有 7 个文件写着「STA 前缀是 `DE-A6-32`、`DC-A6-32` 是 eth0」，
> 那是**错的** —— 起因是某次只在 ARP 表里看到过一条 `de-a6-32-92-33-7f` 就
> 下了结论，没有上板用 `ip link` 核实。现已全部纠正，并把纠正过程记在
> `tools/fix_mac_prefix.py` 的文件头里。

**手工方式**（调试脚本本身时用）：

```sh
# 先确认 SSH 可达（脚本内部无法自检这一项）
ssh -o BatchMode=yes -o ConnectTimeout=8 rpi4b true && echo "SSH OK"

# 再送进去执行。注意必须重定向到文件，不能接管道：
#   ssh rpi4b 'sh -s' < scripts/verify.sh | grep PASS
# 上面这种写法 $? 拿到的是 grep 的退出码，FAIL 会被静默吞掉。
ssh rpi4b 'sh -s' < scripts/verify.sh > out.txt 2>&1; echo $?
```

**解析输出**：登录时 `/etc/profile` 会把 `/etc/banner` 打到 **stderr**，
`2>&1` 之后会混进结果。脚本因此用固定标记包住汇总段，机器解析只认这一段：

```
VERIFY_RESULT_BEGIN
--- Summary: 16 pass, 1 fail, 0 warn ---
Group 1 (remote channel): PASS
provenance: NONE (image not traceable to a commit)
board_ip: 192.168.137.135/24
uptime: ...
VERIFY_RESULT_END
```

退出码含义：

| 退出码 | 含义 | 可否打 stable |
| --- | --- | --- |
| 0 | 全部通过 | 可以 |
| 1 | **远程通道（第 1 组）失败**，或板子根本连不上 | **绝对不可以**，刷进去等于变砖 |
| 2 | 仅非远程组失败 | 不可以，最多打 rc |
| 3 | 全部通过但有 WARN | 可以，WARN 记进 tag 说明 |

## 当前基线（2026-12-07 实测，run 33 固件已刷板）

在刷了 **run 33 产物**（`config/diffconfig` 含 `PARTSIZE=512`）的板子上跑
`verify.sh`，板子地址 `.135`：

```
16 pass, 1 fail, 0 warn   ->  exit 2
唯一 FAIL: 6.2 firmware-version  (/etc/firmware-version missing)
```

同一次刷机顺带验证了 PARTSIZE：

| 项 | 刷前 | 刷后 |
| --- | --- | --- |
| `mmcblk0p2/size` | 212992（104 MiB） | **1048576（512 MiB）** |
| `/overlay` 总量 | 80.1 M | **413.7 M** |
| `/overlay` 可用 | 59.7 M | **356.7 M** |

这个 FAIL 是**预期的**：改动 3（构建时注入 `/etc/firmware-version`）还没落地。
它同时说明了这个检查项的价值 —— 现在手上的固件确实无法溯源到某个 commit。

新固件刷上去且改动 3 生效后，这一项应转为 PASS，整体退出码变为 **0 或 3**，
那时才可以打第一个 `fw-stable-v24.10.8-1`。

> 注意：run 33 的构建产物里**没有**新版 banner 和修好的 `98-debug-access`，
> 因为 `files/**` 的三个文件在 run 33 之后才推送（commit `52f9b521`，
> 触发 run 34）。所以刷 run 33 之后，板上 banner 仍然写着 `DC-A6-32` 和
> `password "openwrt"`，这是旧镜像的正常现象，不是刷机失败。

## 不该被 verify.sh 卡住的东西

以下项坏了不影响远程调试，属于功能验证，不进放行门槛：

- samba4 / aria2 / Docker 是否正常工作
- WireGuard 能否握手（依赖外部对端）
- MusicBox / DLNA 投送（依赖客户端）
- 网速、延迟等波动指标
- 长期稳定性（单独做观察期，另议）

## 常用命令

```sh
# 建 dev 分支（从当前 main 切出）
git switch -c dev main && git push -u origin dev

# 打候选 tag
git tag -a fw-rc-v24.10.8-3-rc1 -m "rc1: <一句话说明>" && git push origin fw-rc-v24.10.8-3-rc1

# 验证通过后打正式 tag
git tag -a fw-stable-v24.10.8-2 -m "verified: <verify.sh 结论摘要>" && git push origin fw-stable-v24.10.8-2

# 列出所有固件 tag 及其指向
git tag -l 'fw-*' --format='%(refname:short) %(objectname:short) %(creatordate:short)'
```
