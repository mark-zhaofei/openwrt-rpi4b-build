# build.yml 修订记录（2026-12-08）

本文记录 `.github/workflows/build.yml` 在本轮的**全部改动、原因与验证方法**。
之所以单独成文：这台机器可用的 GitHub 凭据是 `gho_` 开头的 OAuth App token，
`X-Oauth-Scopes: repo`，**没有 `workflow`**，而 GitHub 对缺该 scope 的
workflow 文件写入统一返回 **404（不是 403）**。所以 workflow 文件暂时推不上，
但改动本身必须可追溯、可复核。

---

## 一、最关键的一处：Verify 步骤查错了文件

### 现象（run 48017788253）

```
[11] Build firmware                                   success
[12] Verify mt7601u patch reached the build tree      FAIL
[14] Collect artifacts                                skipped
[15] Upload artifacts                                 skipped
[16] Create GitHub Release                            skipped
```

构建成功了，产物却一个都没发布。

### 当时的错误判断

第一版结论是「`CONFIG_AUTOREMOVE` 把 `build_dir/.../backports-6.12.96/` 删了，
所以 `find` 找不到源码」。**这个结论是错的**，虽然 `AUTOREMOVE` 确实会删目录
（`include/package.mk:285-290`）。

### 真实原因（有日志原文为证）

```
Applying .../package/kernel/mac80211/patches/mt7601u/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch using plaintext:
patching file drivers/net/wireless/mediatek/mt7601u/usb.c      ← 补丁确实应用成功
extracted source: build_dir/target-aarch64_cortex-a72_musl/linux-bcm27xx_bcm2711/linux-6.6.144/drivers/net/wireless/mediatek/mt7601u/usb.c
##[error]0e8d:760c NOT in build_dir/.../linux-6.6.144/.../mt7601u/usb.c - the mt7601u patch was silently dropped
16:	{ USB_DEVICE(0x0e8d, 0x760a) },
17:	{ USB_DEVICE(0x0e8d, 0x760b) },
```

`find build_dir -path '*mt7601u/usb.c' | head -1` 命中的是
**`build_dir/target-<arch>_<cpu>_musl/linux-<target>_<subtarget>/linux-6.6.144/`
下内核自带的同名文件**（本 target 实测值：
`build_dir/target-aarch64_cortex-a72_musl/linux-bcm27xx_bcm2711/linux-6.6.144`）。
那份是原始未打补丁的副本（补丁打在 backports 树，不在内核树），
所以 `grep 0x0e8d, 0x760c` 必然失败，而且 `head -1` 让它稳定复现。

**教训**：不要在 `build_dir` 里全局搜一个在多棵树中重名的文件。

### 修复后的验证逻辑

四条证据，全部来自「构建完成后仍然存在」的位置：

| 检查 | 依据 | 为什么可靠 |
| --- | --- | --- |
| 补丁钩子还在 | `package/kernel/mac80211/Makefile` 含 `PATCH_DIR)/mt7601u,mt7601u/` | 防上游漂移 |
| 补丁文件含目标 ID | `patches/mt7601u/002-*.patch` 含 `USB_DEVICE(0x0e8d, 0x760c)` | 防打包时被改坏 |
| **kpatch 确实跑了** | `build.log` 含 `Applying .*002-wifi-mt7601u-add-usb-id-0e8d-760c\.patch` | `make V=s` 必然记录；AUTOREMOVE 不碰 build.log |
| **确实改了 usb.c** | `build.log` 含 `patching file drivers/net/wireless/mediatek/mt7601u/usb.c` | 证明 hunk 没被丢弃 |
| 驱动进了产物 | `bin/targets/*/*/packages/kmod-mt7601u_*.ipk` 存在 | `.ipk` 在 bin 下，AUTOREMOVE 不碰 |

**用上一轮的真实日志回放**：正向 `rc=0`；分别删掉 `Applying` 行、`patching file` 行、
`.ipk` 后，三种情况全部 `rc=1`。验证有效。

---

## 二、产物不再被诊断步骤吞掉

原来的 `Collect artifacts` / `Upload artifacts` / `Job summary` 都没有 `if: always()`，
所以上面那次「构建成功但什么都没发布」。

改动：

```yaml
- name: Collect artifacts
  id: fw
  if: ${{ always() }}
```

同时给 `sha256sum` 加了空目录保护（空 `artifacts/` 会让 `sha256sum *` 报错，
掩盖真实原因），`Upload artifacts` 的 `if-no-files-found` 从 `error` 改为 `warn`
（真失败时不该叠加第二个误导性错误）。

**原则**：固件是目的，校验是诊断。诊断不该有权丢弃固件。

---

## 三、Generate .config 新增四组断言

这些断言检查的是 **`make defconfig` 之后 `.config` 的实际值**，
不是「我往 diffconfig 写了什么」——因为未在 OpenWrt
`config/*.in` 定义的符号会被 defconfig **静默丢弃**，无警告无报错。

### 3.1 分区与镜像

```
CONFIG_TARGET_KERNEL_PARTSIZE 必须 = 256    （原默认 64，bcm27xx 专用默认）
CONFIG_TARGET_ROOTFS_PARTSIZE 必须 = 28672
CONFIG_TARGET_ROOTFS_EXT4FS   必须不是 y
```

- `KERNEL_PARTSIZE` 从 64 → 256 MiB，为后面扩展（第二个 kernel / 救援载荷）留空间。
- **代价**：p1 变大后 p2 的起始扇区整体后移，
  `sysupgrade` 会提示 `Partition layout has changed. Full image will be written.`
  并接着问一句 `Abort (y/N):`。这句来自
  `target/linux/bcm27xx/base-files/lib/upgrade/platform.sh` 的
  `ask_bool 0 "Abort" && exit 1` —— **问的是"要不要中止"，默认是 N（不中止）**。
  又因为 `common.sh` 里 `ask_bool` 只在 `INTERACTIVE=1` 时才读 stdin，
  而 `sysupgrade` 默认 `INTERACTIVE=0`（只有加 `-i` 才打开），
  **它在非交互下根本不读输入，直接取默认值继续刷写**。
  所以：不需要喂任何答案。早期文档说"Abort 默认为 YES、必须喂 `n`"是错的，
  已按上游源码更正（见 `docs/PARTITION.md` 与第十二节的复盘）。
- ext4 必须关：`make_ext4fs -l $PARTSIZE`，PARTSIZE=28672 下 root.ext4 会是 ~28 GiB，
  runner 磁盘和上传都撑不住。实测历史：PARTSIZE=512 时 ext4-sysupgrade 已是 584 MiB。
- **为什么是 28672**：`/overlay` = p2 减去 squashfs 内容，所以 overlay 大小完全由
  PARTSIZE 决定。板上**没有任何分区工具**（`fdisk`/`parted`/`sgdisk`/`sfdisk`/
  `resize2fs`/`resize.f2fs`/`blockdev` 全部不存在），p2 定死后只能重刷整盘才能变大，
  不存在「先小后扩」。而 squashfs 镜像不随 PARTSIZE 长大（见 PARTITION.md），
  所以把 28672 塞进这张 30,436.5 MiB 的卡对镜像大小是零成本。
  余量 1,500.5 MiB（5.0%），刻意不小于 1 GiB。
- **刻意不断言** `CONFIG_TARGET_IMAGES_GZIP=y`：它的 depends 是
  `TARGET_ROOTFS_EXT4FS || TARGET_x86 || TARGET_armsr || TARGET_malta || TARGET_loongarch64`，
  ext4 一关该符号直接不可见，断言必然失败（历史 run 36 就是这么败在第 8 步的）。
  而 rpi-4 的 `.img.gz` 后缀由 IMAGE 管线里显式的 `gzip` 步骤提供
  （`include/image-commands.mk:405` 的 `Build/gzip`，无条件存在），与该符号无关。

### 3.2 USB 存储（救援盘前提）

```
CONFIG_PACKAGE_kmod-usb-storage=y
CONFIG_PACKAGE_kmod-usb-storage-uas=y
CONFIG_PACKAGE_kmod-scsi-core=y
CONFIG_PACKAGE_kmod-fs-vfat=y
CONFIG_PACKAGE_dosfstools=y
```

依赖链（已对源码核实）：
- `kmod-usb-storage` → `kmod-scsi-core`（`usb.mk` 里 `DEPENDS:=+kmod-scsi-core`，
  `KCONFIG=CONFIG_USB_STORAGE`），再拉 `scsi_mod` / `sd_mod`（`block.mk`）
- `kmod-fs-vfat` → `AddDepends/nls` 自动拉 `nls_cp437` / `nls_iso8859-1` / `nls_utf8`
- `dosfstools` 提供 `mkfs.vfat` / `fsck.vfat`（板上自查用）

用途见 `docs/USB-RESCUE.md`；`kmod-fs-f2fs` 镜像本就带，不重复列。

### 3.3 内核可观测性

```
CONFIG_KERNEL_FTRACE=y
CONFIG_KERNEL_FUNCTION_TRACER=y
CONFIG_KERNEL_FUNCTION_GRAPH_TRACER=y
CONFIG_KERNEL_DYNAMIC_FTRACE=y
CONFIG_KERNEL_FTRACE_SYSCALLS=y
CONFIG_KERNEL_ENABLE_DEFAULT_TRACERS=y
CONFIG_KERNEL_HIST_TRIGGERS=y
CONFIG_KERNEL_PERF_EVENTS=y
CONFIG_KERNEL_KPROBES=y
CONFIG_KERNEL_KPROBE_EVENTS=y
CONFIG_KERNEL_BPF_EVENTS=y
CONFIG_KERNEL_XDP_SOCKETS=y
```

12 个符号**逐个 grep 确认都定义在 `config/Config-kernel.in`**
（`FTRACE:361`、`FUNCTION_TRACER:373`、`FUNCTION_GRAPH_TRACER:377`、
`DYNAMIC_FTRACE:381`、`FTRACE_SYSCALLS:365`、`ENABLE_DEFAULT_TRACERS:369`、
`HIST_TRIGGERS:423`、`PERF_EVENTS:84`、`KPROBES:543`、`KPROBE_EVENTS:555`、
`BPF_EVENTS:559`、`XDP_SOCKETS:1215`），依赖关系也闭合
（`FUNCTION_TRACER`/`DYNAMIC_FTRACE`/`FTRACE_SYSCALLS`/`ENABLE_DEFAULT_TRACERS`/
`HIST_TRIGGERS` 都 `depends on KERNEL_FTRACE`）。

**千万不要写成 `CONFIG_KERNEL_*` 的符号**（仓库里根本没有这些定义，写了会被静默丢弃）：
`NET_CLS_BPF`、`NET_ACT_BPF`、`NET_SCH_INGRESS`、`NET_CLS_ACT`、`UPROBES`、
`KALLSYMS_ALL`、`STACK_TRACER`、`BPF_SYSCALL`、`BPF_JIT`。
这些必须通过 kmod 的 `KCONFIG` 声明（见 3.4）。

### 3.4 tc / ip 的 BPF 变体

```
CONFIG_PACKAGE_ip-tiny=n            ← 必须 n
CONFIG_PACKAGE_tc-tiny=n            ← 必须 n
CONFIG_PACKAGE_ip-full=y
CONFIG_PACKAGE_tc-full=y
CONFIG_PACKAGE_kmod-sched-bpf=y
CONFIG_PACKAGE_kmod-sched-core=y
CONFIG_PACKAGE_bpftool-minimal=y
CONFIG_PACKAGE_bpftool-full=n       ← 必须 n
CONFIG_PACKAGE_perf=y
CONFIG_PACKAGE_trace-cmd=y
CONFIG_PACKAGE_ply=y
```

**为什么 tiny 必须置 n**（`package/network/utils/iproute2/Makefile` 实测）：

| 包 | DEFAULT_VARIANT | ALTERNATIVES | DEPENDS |
| --- | --- | --- | --- |
| `ip-tiny` | **1** | `200:/sbin/ip:/usr/libexec/ip-tiny` | `+libnl-tiny` |
| `ip-full` | — | `300:/sbin/ip:/usr/libexec/ip-full` | `+libnl-tiny +libbpf` |
| `tc-tiny` | **1** | `200:/sbin/tc:/usr/libexec/tc-tiny` | `+kmod-sched-core` |
| `tc-bpf` | — | `300:/sbin/tc:/usr/libexec/tc-bpf` | `+kmod-sched-core +libbpf` |
| `tc-full` | — | `400:/sbin/tc:/usr/libexec/tc-full` | `+kmod-sched-core +libbpf +libxtables` |

`ip-tiny` 和 `ip-full` 都是 `PROVIDES:=ip`，两个变体会争同一个
`/sbin/ip` 符号链接。上一版 `config.buildinfo` 里是 `CONFIG_PACKAGE_ip-tiny=y`
（默认 variant 自动选中），必须显式关掉。

`bpftool-minimal` 同样是 `DEFAULT_VARIANT:=1` / `ALTERNATIVES 200`，
`bpftool-full` 是 `300` 且 `DEPENDS+= +libbfd +libopcodes`（很重），显式置 n 省体积。

**`kmod-sched-bpf` 才是 `cls_bpf` / `act_bpf` 的来源**（`netsupport.mk:813`）：
`KCONFIG:=CONFIG_NET_CLS_BPF CONFIG_NET_ACT_BPF`，
`FILES:= net/sched/cls_bpf.ko act_bpf.ko`，`AUTOLOAD 72`。
`kmod-sched-core`（`netsupport.mk:716`）负责
`CONFIG_NET_SCHED=y` / `CONFIG_NET_SCH_INGRESS` / `CONFIG_NET_CLS=y` / `CONFIG_NET_CLS_ACT=y` 等基础项。

### 3.5 刻意不做的事：BTF

**本轮不开 `CONFIG_KERNEL_DEBUG_INFO_BTF`**。原因：

- `Config-kernel.in:446`：`KERNEL_DEBUG_INFO_BTF depends on KERNEL_DEBUG_INFO && !KERNEL_DEBUG_INFO_REDUCED`
- `Config-kernel.in:472`：`KERNEL_DEBUG_INFO_REDUCED default y`

即在当前配置下 **BTF 符号本身不可见**，单独写 `BTF=y` 会被静默丢弃。
要开它必须同时改三个符号，且需要 `dwarves`/`pahole` 工具，
`tools/` 里只提供 `dwarves`，没有独立 `pahole`。这会让构建明显变慢并且体积上涨，
远超本轮「先拿到可用的 XDP/eBPF 调试手段」的目标。

若将来要开，改这两处即可：

```
# CONFIG_KERNEL_DEBUG_INFO_REDUCED is not set
CONFIG_KERNEL_DEBUG_INFO=y
CONFIG_KERNEL_DEBUG_INFO_BTF=y     # 需要 dwarves(pahole)
```

---

## 四、libxdp 的 LLVM 账单（已确认，且已接受）

`CONFIG_PACKAGE_libxdp=y` 会连带触发 **LLVM 从源码编译**，链条：

```
libxdp  DEPENDS := +libbpf $(BPF_DEPENDS)
  include/bpf.mk:1   BPF_DEPENDS := @HAS_BPF_TOOLCHAIN +@NEED_BPF_TOOLCHAIN
    （开头的 "+" 把 NEED_BPF_TOOLCHAIN 置 y）
  toolchain/Config.in:58  BPF_TOOLCHAIN_BUILD_LLVM -> select USE_LLVM_BUILD if NEED_BPF_TOOLCHAIN
  toolchain/Config.in:339 USE_LLVM_BUILD default y if !DEVEL && NEED_BPF_TOOLCHAIN && (BUILDBOT || !HAS_PREBUILT_LLVM_TOOLCHAIN)
  tools/Makefile:87       tools-$(if $(BUILD_ALL_HOST_TOOLS)$(USE_LLVM_BUILD),y) += llvm-bpf
```

`HAS_PREBUILT_LLVM_TOOLCHAIN` 是个 `def_bool $(shell, [ -f llvm-bpf/.llvm-version ] && echo y || echo n)`。
仓库里**没有** `llvm-bpf/` 目录 ⇒ 判定为 n ⇒ 走 `USE_LLVM_BUILD` ⇒ 从源码编。

**没有预编译捷径可抄**：`build.yml` 里已经明确注释
「staging_dir (toolchain) is deliberately NOT cached ... causes make to rebuild every
tool and binutils fails」，所以 LLVM **每一轮都要重编**。

`tools/llvm-bpf/Makefile`：`PKG_VERSION:=18.1.7`，`LLVM_TARGETS_TO_BUILD=BPF`，
`LLVM_ENABLE_PROJECTS="clang;lld"`，`LLVM_INSTALL_TOOLCHAIN_ONLY=ON`。
这会让单轮构建从约 50-75 分钟升到 **3 小时以上**（实测社区经验：LLVM 单独就要 30 分钟+，
加上原有工具链与包，整体 3 小时量级）。用户已明确接受这个代价。

**要回退只需删四行**：

```
CONFIG_PACKAGE_libxdp=y
CONFIG_PACKAGE_xdp-filter=y
CONFIG_PACKAGE_xdp-loader=y
CONFIG_PACKAGE_xdpdump=y
```

删掉后 `ip-full` / `tc-full` / `bpftool` 仍然可用（它们只需要 `libbpf` 库，不需要 clang）。
`ip link set dev eth0 xdp obj prog.o` 依然能跑，只是不能**编译**新 BPF 程序。

**注意**：`xdp-tools` 不是包名，只是源码目录名
（`package/network/utils/xdp-tools/Makefile`）。它只 `BuildPackage` 四样：
`libxdp`、`xdp-filter`、`xdp-loader`、`xdpdump`（`Makefile:142-145`）。
写 `CONFIG_PACKAGE_xdp-tools=y` 会被静默丢弃。

---

## 五、ply 不需要 clang（澄清）

`package/devel/ply/Makefile:30-31` 的依赖是
`@KERNEL_BPF_EVENTS @KERNEL_DYNAMIC_FTRACE @KERNEL_DEBUG_FS`，全是 `@` 前缀（前置条件），
**不 include `bpf.mk`**，所以不需要 BPF 工具链。三个前置条件本轮均已满足。

---

## 六、如何自己推 build.yml

```bash
# 1) https://github.com/settings/tokens/new  勾选 repo（整块）+ workflow
# 2) 当前窗口设置环境变量
set GH_PAT=ghp_xxxxxxxx
# 3) 运行仓库里的助手脚本（会先校验 scope，缺 workflow 直接拒绝发请求）
python tools/push_build_yml.py
```

脚本的行为：
- token 的 `X-Oauth-Scopes` 里没有 `workflow` → **立即中止**，不发请求；
- 有 → 取现有 blob sha → PUT → 回读确认。

---

## 七、验证这份 workflow 的方法

```bash
# YAML 结构 + 每步 shell 语法
python -c "import yaml;d=yaml.safe_load(open('.github/workflows/build.yml'));print(len(d['jobs']['build']['steps']))"
# 逐步骤抽出来交给 git bash 的 bash -n（注意不要用 WSL 的 bash）
```

**陷阱**：这台机器的 `bash` 可能解析到 WSL 的 bash，
`bash -n` 会报「未安装适用于 Linux 的 Windows 子系统」而不是语法错误。
必须显式用 `C:\Program Files\Git\bin\bash.exe`。

本轮实测：17 个步骤，0 语法错误。

---

## 八、`tools/verify_config.py`：证明符号真的活下来了

「构建成功」证明不了 config 生效。`make defconfig` 有两类**静默丢弃**：

1. **未定义的符号**：Kconfig 树里根本没有这个名字 → 无警告、无 `is not set`，直接消失；
2. **`depends on` 不满足**：同样消失。典型是 `perf`（`@KERNEL_PERF_EVENTS`）
   和 `ply`（`@KERNEL_BPF_EVENTS`）——它们的 Kconfig 条目在依赖不满足时**整体不可见**，
   所以基线 `config.full` 里连 `# CONFIG_PACKAGE_perf is not set` 都没有。
   **「找不到这一行」可能是「=n」，也可能是「符号不存在」，两者含义完全不同。**

用法：

```bash
python tools/verify_config.py artifacts/config.full -v
```

三种判定：`PRESENT`（值符合）、`NOTSET`（`is not set`，对 `=n` 是正确）、
`ABSENT`（到处都没有 → FAIL）。只在前两种才 PASS。

写这个工具时踩到的两个解析 bug，都值得记：

- **别用 `\w+` 匹配 config 符号名**。包名里全是 `-` 和 `.`（`kmod-usb-storage`、
  `ip-tiny`、`libusb-1.0`、`luci-i18n-base-zh-cn`），`\w+` 会让它们全部落到
  `ABSENT`，于是永远误报失败。必须用 `[^ ]+`。
- **`is not set` 的判定必须放在「跳过 `#` 行」之前**。diffconfig 里刻意的
  `=n` 就是写成 `# CONFIG_X is not set`，先 `continue` 会把它们全部漏掉——
  漏掉的恰恰是最需要验证的那三个（`ip-tiny`、`tc-tiny`、`bpftool-full`）。
  修正前只解析出 55 个符号，修正后 108 个。

**它抓出的三个真实缺陷**（本轮已修）：

| 错误写法 | 正确写法 | 依据 |
|---|---|---|
| `CONFIG_PACKAGE_libusb-1.0-0` | `CONFIG_PACKAGE_libusb-1.0` | `package/libs/libusb/Makefile:28` 是 `define Package/libusb-1.0`；末尾的 `-0` 只是 `ABI_VERSION:=0` 给 .ipk **文件名**加的，不是符号名 |
| `CONFIG_TARGET_DEVICE_bcm27xx_bcm2711_DEVICE_rpi-4` | `CONFIG_TARGET_bcm27xx_bcm2711_DEVICE_rpi-4` | 实测 `artifacts/config.full:58` 的真实落盘形态；多出的 `DEVICE_` 前缀是 ImageBuilder 文件语法 |
| （`CONFIG_CCACHE=y` 是否该留） | **保留** | 见下方「第三类状态」 |

前两条在基线里是 `ABSENT` 而不是 `=n`，这正是 defconfig 对「不存在的符号」
的表现形式。

### 8.1 第三类状态：「没打印出来，但确实生效」

这是本轮最需要记住的一条，因为它会让校验器**永久误报**，而且是那种
「看起来像工具坏了、其实是自己不懂 Kconfig」的误报。

`CONFIG_CCACHE` 定义在 `config/Config-devel.in:81`：

```
config CCACHE
    bool "Use ccache" if DEVEL
```

注意那个 `if DEVEL`。当 `DEVEL=n`（本项目就是）时，这个符号的 **prompt 不可见**。
Kconfig 对 prompt 不可见、且没有 `default` 的符号，行为是：

> **值会被保留、会生效，但不会写进输出的 `.config` 文件。**

于是出现了看起来很矛盾的一组事实，我用三份独立证据确认过：

| 证据 | 内容 |
|---|---|
| `config/diffconfig`（commit `d870bb70`） | 里面有 `CONFIG_CCACHE=y` |
| 同一 commit 的 `artifacts/config.full` | **完全找不到 CCACHE 这一行**（既无 `=y` 也无 `is not set`） |
| 同一 run 的 `build.log` | `C compiler...ccache aarch64-openwrt-linux-musl-gcc` |

生效机制在 `rules.mk:340`：

```make
ifneq ($(CONFIG_CCACHE),)
  TARGET_CC:= ccache $(TARGET_CC)
  ...
endif
```

它读的是 make 变量，不是文件，所以 `.config` 里有没有那一行无关紧要。

**结论**：`INVISIBLE_BUT_ACTIVE` 这类符号不能判 `ABSENT`，工具里单列一栏
「NOT PRINTED BUT ACTIVE (expected)」。目前名单里只有 `CCACHE` 一个，
加新条目必须同时具备三个条件：Kconfig 定义（prompt 有条件）、
makefile 消费者（说明值为什么有用）、日志实证（证明确实生效）。
**不要凭猜测往里加**——加错了就等于自己把工具的眼睛蒙上了。

---

## 九、⚠ 别在构建跑到一半时推送（会自杀）

`build.yml` 顶部有：

```yaml
concurrency:
  group: openwrt-rpi4b-${{ github.ref }}
  cancel-in-progress: true
```

含义是：**同一个 ref 上只要来了新的 run，正在跑的那个立刻被取消。**

本轮实际发生了一次：#40（`workflow_dispatch`，跑了 41 分钟，`Generate .config`
已成功）在我推送 `config/diffconfig` 之后被 #41 直接取消，结果是
`concl=cancelled`，第 11 步 `Build firmware` 中断，**一份产物都没有**。

所以：

- 想改 config / docs / scripts 又要等构建时，**先等它出包，或者推到别的分支**；
- 用 `workflow_dispatch` 起的 run 同样受这条规则约束，`event` 不同不代表豁免；
- 判断是否被取消，看 `conclusion` 是不是 `cancelled`（步骤列表里对应步骤会显示
  `cancelled`，而不是 `failure`）。

---

## 十、CRLF 不是玄学，但「怎么检测 CRLF」很容易搞错

本轮踩了一次假警报，值得单独写下来，因为它差点导致一次错误的「修复」。

### 10.1 真问题：CI 里的 shell 脚本必须是 LF

GitHub Runner 是 Linux，`/bin/sh`（dash 或 bash）读到 `\r\n` 时，
`if ... then\r` 的 `then\r` 不等于 `then`，直接报
`Syntax error: end of file unexpected (expecting "then")`。
`.config` / `diffconfig` 带 CRLF 更隐蔽：值会变成 `256\r`，
`make defconfig` 解析数字失败或按字符串比较，**分区尺寸静默出错**。

所以这些文件**必须**是 LF：
`staging/build.yml`、`staging/diffconfig`、`scripts/*.sh`、
`files/usr/sbin/*`、`files/etc/**/*`（凡是在 Linux 上被执行的）。

### 10.2 假问题：`grep -c $'\r' file` 会骗你

我一开始用这个判断行尾，结果三个文件都报 CRLF（245 / 364 / 658 个）。
差点就去「修复」它们。实际全是纯 LF。

原因是 Git Bash 里 `$'\r'` 常常展开成**空串**（不是回车），
于是命令变成 `grep -c '' file`，也就是「匹配每一行」，
返回的恰好是该文件的行数（245/364/658 都对得上）。
**数字看着很像 CRLF 计数，其实是行数。**

正确的检测方式：

```bash
python3 -c "
import sys
b = open(sys.argv[1], 'rb').read()
crlf = b.count(b'\r\n')
lone = b.count(b'\r') - crlf
lf = b.count(b'\n')
print(f'CRLF={crlf} lone_CR={lone} LF={lf}')
" FILE
```

（或 `od -c FILE`，但 Python 最稳。）
判据：**CRLF=0 且 lone_CR=0** 才算干净。

### 10.3 换算工具：批量转 LF

```bash
python3 -c "
import sys
p=sys.argv[1]; b=open(p,'rb').read()
b=b.replace(b'\r\n', b'\n')
open(p,'wb').write(b)
" FILE
```

本轮实测四个关键文件的真实状态（全部干净）：

| 文件 | 字节 | CRLF | 孤立 CR | LF |
|---|---|---|---|---|
| `files/usr/sbin/ota-upgrade` | 9,887 | 0 | 0 | 245 |
| `scripts/acceptance.sh` | 13,259 | 0 | 0 | 364 |
| `staging/diffconfig` | 35,944 | 0 | 0 | 658 |
| `staging/build.yml` | 36,940 | 0 | 0 | 640 |

### 10.4 顺带一个测试隔离教训

做 guard 负向测试时，我用**符号链接**把「仓库副本」指到真实目录，
结果 `sed -i` 穿透软链接，把**真实文件**里的 `--from-usb` 全改成了
`--from-XX`，还差点以为备份是干净的（因为备份发生在污染之后）。

规则：**负向测试必须复制真文件，不能用软链接指回去。**
（`cp -a` 建真实副本，测完删掉。）

还有第二个坑，同样来自那次测试：**相对路径 `../build-repo` 是相对
当前工作目录解析的。** 我把 cwd 设在 `sandbox/wd`，本意是让
`../build-repo` 落到 `sandbox/build-repo`（我放被改动副本的地方），
但实际落到了上一层的另一个目录 —— 一个**干净的原件**。于是所有负向
测试都读到了没被改过的文件，"预期失败" 的用例全部通过，看起来像是
guard 完全失效。

规则：**sandbox 的目录层级必须和 CI 里一模一样**（CI 中 cwd 是
`openwrt/`，`../build-repo` 是仓库根）。cwd 放错了，测的就不是你想
测的那个文件。判定方法：在测试里先 `echo $PWD` + `ls ../build-repo`
确认落点，别靠假设。

## 十一、guard 的四种假通过（都是实测踩出来的）

这一节值得单独列出来，因为「写了一条 grep」和「这条 grep 真的在检查
东西」之间差了四种失败模式。它们的共同点是：**负向测试（把功能真删掉）
之后 guard 仍然通过**。

### 11.1 注释满足裸字符串（最常犯）

`grep -q -- '--from-usb' ota-upgrade` 看似在检查"有没有 U 盘通道"，
但这个字符串在文件里出现 5 次：

```
16:  #   ota-upgrade --from-usb [PATH]        # 用法注释
17:  #   ota-upgrade --from-usb --list        # 用法注释
19:  # --from-usb semantics                  # 小节标题
211:    ... (no network? use --from-usb) ...  # 错误提示文字
255:    --from-usb)                           # ← 唯一真正干活的
```

把第 255 行的 `case` 标签改成 `--from-usX)`（功能彻底消失），裸 grep
**照样通过**。同理 `usb-rescue-guide` 里 `--flash` / `--mount` / `--list`
也都被文件头部的用法注释满足。

修法：锚定到**承担功能的语法位置**。
- case 分发标签 → `grep -qE '^    --from-usb\)$'`（行首 + 右括号 + 行尾）
- 函数定义 → `grep -qF "show_images() {"`（查定义而不是查调用点：
  调用点还在、定义没了，正是要抓的那种"跑起来 not found"）

注意 `--from-usb)` 这个锚定还不够：文件第 211 行的提示文字
`(no network? use --from-usb)` **以 `--from-usb)` 结尾**，所以裸配
`--from-usb)` 依旧假通过。必须加行首缩进锚 `^    `。

### 11.2 只查"某处存在"而不是"每一处都在"

这一条原本针对 `printf 'n\n' | sysupgrade` 的两个调用点（U 盘通道 + 网络通道）。

**但那个写法本身后来被证明是错的**（上游 `ask_bool 0 "Abort"` 默认 N、且
`INTERACTIVE=0` 时根本不读 stdin），两处管道已被删除。这条教训依然成立，
只是对象换了：现在要保证"两个 `sysupgrade -v` 调用点都在，且谁都不许再挂管道"。
用 `grep -c '^ *sysupgrade -v'` 数个数（应为 2），并断言
`grep -c "printf 'n"` 为 0。

```sh
N_CALL=$(grep -cE '^\s*sysupgrade -v' "$OTA" || true)
[ "${N_CALL:-0}" -ne 2 ] && echo "::error::expected 2 sysupgrade call sites, found ${N_CALL}"
N_PIPE=$(grep -c "printf 'n" "$OTA" || true)
[ "${N_PIPE:-0}" -ne 0 ] && echo "::error::a piped answer to sysupgrade came back - see the Abort note in the header"
```

注意这条断言的方向已经**反过来**了。旧版要证明"两个通道都喂了 `n`"，
新版要证明"没有任何通道喂答案"。后者才是对的，理由见本文件关于
`ask_bool 0 "Abort"` 的更正。

### 11.3 两个独立 grep 各查各的（拆开就失去关联）

这一条讲的仍然是一个真实陷阱，只是适用对象变了。

早先的写法是两个 grep：一个找 `printf 'n`，一个找 `sysupgrade -v`。
看着是"两个必要条件都检查了"，实际它们可以在**不同行**分别满足：
把 U 盘通道的 `printf` 删掉后，`sysupgrade -v` 仍能在**网络通道**那行
匹配到，两个 grep 都成功 —— 于是"U 盘通道也喂了 n"这个结论是假的。

**现在这个陷阱平移到了"计数"上**：用 `grep -c 'sysupgrade -v'` 数出 2，
并不代表两处都是同一个通道里的正确调用 —— 注释里提一句
`sysupgrade -v` 也会被算进去。所以计数要锚定行首缩进与命令位置
（`^\s*sysupgrade -v`），并且与"没有管道"的断言**成对**使用：
单看任何一个都可能被误满足。

### 11.4 成功信息无条件打印

负向测试失败时，日志里仍会出现一行

```
ota-upgrade: --from-usb present, layout prompt answered, sh -n clean
```

紧跟着一串 `::error::`。读日志的人（尤其是三个月后的自己）先看到的是
那句"clean"，会直接跳过下面的错误。

修法：引入 `OTA_BAD` / `GUIDE_BAD` 计数器，只在计数为 0 时打印成功行：

```sh
if [ "$OTA_BAD" -eq 0 ]; then
  echo "ota-upgrade: ... clean"
else
  echo "ota-upgrade: $OTA_BAD check(s) FAILED (see ::error:: above)"
  MISSING=$((MISSING+OTA_BAD))
fi
```

### 11.5 怎么证明 guard 不是摆设

每加一条 guard，**必须**配一组"把功能真删掉"的负向测试，并且期望
`rc=1`。判定表长这样（`ota-upgrade` 实测 8/8）：

| 用例 | 期望 rc | 命中的断言 |
|---|---|---|
| 原样 | 0 | （全部通过） |
| 文件缺失 | 1 | `missing - no offline upgrade path` |
| 删 `--from-usb)` 标签 | 1 | `lost its --from-usb dispatch branch` |
| 删 U 盘通道 printf 管道 | 1 | `only 1 of 2 channels` |
| 删网络通道 printf 管道 | 1 | `only 1 of 2 channels` |
| 两处管道都删 | 1 | `only 0 of 2 channels` |
| 追加 `if true; then` | 1 | `shell syntax error` |
| 恢复原样 | 0 | （全部通过） |

最后一行「恢复原样 → 0」很重要：它证明前面的 1 是**被这次改动**触发
的，而不是某个一直存在的既有错误。

## 十二、`set -e` 会吃掉你最需要的那条错误信息

这是本轮最值得记的一条，因为它的表现是「脚本静默退出」而不是报错。

### 12.1 机制

POSIX 规定**简单赋值**的退出码等于命令替换的退出码：

```sh
size=$(wc -c < "$img")     # 退出码 = wc 的退出码
```

所以在 `set -e` 下，只要 `wc` 返回 1（文件读不了、设备被拔掉），脚本
在**这一行**就终止了，后面精心写的 `echo "ERROR: ..."` 一行都执行不到。
实测（dash 与 bash 行为一致）：

```sh
set -e
echo "A"                                   # 打印
size=$(wc -c < /nonexistent/x 2>/dev/null) # 死在这里
echo "B size=[$size]"                      # 永远不打印
```

输出只有 `A`，退出码 1。

`case` 分支里的**裸函数调用**也不豁免：

```sh
case "$1" in
  --list) show_images; echo "should print" ;;
esac
```

`show_images` 内部的 `imgs=$(find_images)` 一旦让 `find` 返回 1
（搜索目录不存在时 find 就是这么返回的），整脚本直接死，`should print`
不打印。这正是 `usb-rescue-guide --list` 在「U 盘上没镜像」时的场景 ——
**用户最需要看到"没找到镜像"这句话的时候，脚本什么都不说就退出了。**

### 12.2 两类脚本要用不同策略

| 脚本类型 | 策略 | 理由 |
|---|---|---|
| 写盘类（`ota-upgrade`） | **保留** `set -e`，但把探测取值全部 `|| true` | 刷 flash 必须 fail-fast；但读 size/hash 失败要自己出提示 |
| 诊断类（`usb-rescue-guide`） | **去掉** `set -e`，只留 `set -u` | 它存在的意义就是把异常态讲清楚，任何"提前退出"都违背目的 |

`usb-rescue-guide` 的注释里写明了原因，防止后来者"顺手加回 set -e"：

```sh
# 为什么**不能**用 set -e（这一条是用真机语义验证出来的，别改回去）：
#   POSIX 规定简单赋值的退出码 = 命令替换的退出码 ...
#   也就是说救援向导最该输出提示的那些"异常态"，恰好全被 set -e 掐死。
#   所以这里只开 set -u（抓未定义变量），所有取值的赋值都显式 || true。
set -u
```

### 12.3 加固模板

```sh
size=$(wc -c < "$img" 2>/dev/null || true)
if [ -z "$size" ]; then
    echo "ERROR: cannot read $img (unreadable / bad sector / pulled out?)"
    return 1
fi
```

要点是 `|| true` **加空值自检**。只加 `|| true` 而不检查空值，后面
`$((size / 1024 / 1024))` 会把空串当 0 算，输出 "0 MiB" —— 又是一个
看起来正常、实际是错的结果。

### 12.4 另一个坑：`sha256sum` 会加反斜杠前缀

GNU coreutils 在文件名含反斜杠或换行时，会在哈希前加一个 `\` 作为
转义标记。Git Bash 处理 `C:\Users\...` 路径时就会这样：

```
ERROR: sha256 mismatch (want 3e656a64... got \3e656a64...)
```

哈希值本身是正确的，只是多了个前缀 —— 但这会让**每一个合法镜像都被
判定为校验失败**，是最坏的那种 bug（功能整个不可用，而错误信息看起来
像是文件坏了）。

板子上路径是 `/mnt/usb/...`，无反斜杠，通常不会触发；但剥掉它零风险，
因为 sha256 是十六进制，不可能以 `\` 开头：

```sh
want=$(printf '%s' "$want" | tr -d '\\')
got=$(printf '%s' "$got" | tr -d '\\')
```

### 12.5 验证"喂 n"真的送达了

这一节演示"证明某个 stdin 应答真的送达"的手法。**当前脚本已不再向
`sysupgrade` 喂任何应答**（上游 `ask_bool 0 "Abort"` 默认 N，且
`INTERACTIVE=0` 时 ask_bool 不读 stdin），方法保留、结论作废。
真正要证明的变成了"没有管道"：`grep -c "printf 'n"` 必须为 0。
下面的 shim 依然有用——正好证实"根本没有东西写进 stdin"：

```sh
#!/bin/sh
echo "ARGV:$*" >> "$SHLOG"
if [ "$1" = "-T" ]; then exit 0; fi
read -r line || true
echo "STDIN:[$line]" >> "$SHLOG"
```

实测日志：

```
ARGV:-T /media/openwrt-...img.gz     ← dry run
ARGV:-v /media/openwrt-...img.gz     ← 真刷
STDIN:[n]                            ← 'n' 确实送达
```

三行齐了才算通过。只看到 `ARGV:-v` 而没看到 `STDIN:[n]`，说明管道被
拆了或者被重定向吃了。

---

## 十三、MBR 跨度多出来的那 8 MiB（`ptgen` 的 `+1`）

这一节存在的原因很直接：**我先按「两个分区相加」算过一遍，全算错了**，
而且错得很隐蔽 —— 只差 8 MiB，落在「究竟能不能写进 8 GB U 盘」这个
判定边界上时，结论会正好反过来。

### 13.1 规则来自 upstream，不是猜的

`target/linux/bcm27xx/image/gen_rpi_sdcard_img.sh`：

```sh
align=4096                    # 单位 KiB，不是扇区
set $(ptgen -o $OUTPUT -h 4 -s 63 -l $align \
        -t c  -p ${BOOTFSSIZE}M \
        -t 83 -p ${ROOTFSSIZE}M)
```

`-l 4096` KiB ⇒ `4096 * 1024 / 512 = 8192` 扇区 = **4 MiB** 对齐单位。
`ptgen` 给每个分区算起点用的是：

```text
start = (prev_end / ALIGN + 1) * ALIGN
```

关键是那个 **`+1`**：即使 `prev_end` 正好落在对齐边界上，它也会**再前进
一个完整单位**。于是 p1 前面留 4 MiB、p2 前面再留 4 MiB，合计 **8 MiB**
的固定空隙，与分区大小无关。

### 13.2 逐扇区核对（这才是「验证过」的定义）

真实镜像 `openwrt-bcm27xx-bcm2711-rpi-4-squashfs-factory.img.gz`（v24.10.8，
`ext4-factory` 变体的 MBR 与它**逐字节相同**）：

| 项 | `ptgen(64, 512)` 推算 | 真实 MBR |
| --- | --- | --- |
| p1 start | 8192 | **8192** |
| p1 size | 131072 | **131072** |
| p2 start | 147456 | **147456** |
| p2 size | 1048576 | **1048576** |
| span | 1196032 扇区 = 612,368,384 B | **612,368,384 B（584.0 MiB）** |

对得上，才能说这条规则是实测的而不是推理的。**注意 p2 起点是 147456
而不是 139264**，差的正是那 8192 扇区 —— 早期文档把它当成异常，其实
这才是正常值。

### 13.3 现成的算尺，不用等构建

```sh
python tools/check_image_fit.py --layout 256 3072
```

输出直接给出预测 MBR，并明说「相加 ≠ 跨度」：

```
p1: start=  8192 s ( 4.0 MiB) size=524288 s (256.0 MiB)
p2: start=540672 s (264.0 MiB) size=6291456 s (3072.0 MiB)
MBR span ends at 3,498,049,536 bytes (3336.0 MiB)
NOT boot+root = 3328 MiB -- alignment adds 8.0 MiB
VERDICT: FITS - margin 4,293.4 MiB
```

### 13.4 为什么必须写进 CI guard（以及一个差点自己挖的坑）

这种失效**不报错**：p2 从 3072 改回 8192，构建照样成功、板子照样能跑，
只有到「插 8 GB U 盘做救援盘」那天才会发现写不进去 —— 而那正好是最需要
救援盘的时刻。

但第一版 guard 我写错了，而且错法很典型：**拿 8 GB U 盘去卡主固件**。
主固件 p2=28672 本来就是给 32 GB SD 卡设计的，它必然超出 8 GB ——
那是设计如此。如果按那个版本提交，**每一次正常构建都会被自己的 guard
判成失败**，比不加 guard 更糟。修正后的职责划分：

| 谁 | 判什么 | 由谁判 |
| --- | --- | --- |
| 主固件（p2=28672） | 跨度 ≤ 板上实测的 32 GB 卡（30,436.5 MiB） | `build.yml` |
| 救援盘（p2=3072） | 跨度 ≤ 8 GB 标称盘（7,629 MiB） | `tools/check_image_fit.py` |
| 对齐模型是否漂移 | 64+512 必须仍是 612,368,384 B | `build.yml` |

`build.yml` 里那段的最终形态：

1. **正向**：算出 span，超过 32 GB 卡容量就 `::error::` 并计入 `MISSING`；
   —— 这才是真会坏的情形：分区表指向卡外，`sysupgrade` 会把卡写坏。
2. **提示（不是错误）**：跨度超过 8 GB 时打一行 `note:`，说明「这个包
   不能直接做 8 GB 救援盘」；
3. **反向**：若配置恰为 64+512，则 span 必须等于 `612368384`，否则说明
   上游改了 `align` 或 `ptgen` 行为。

第 3 条是重点。只写第 1 条的话，guard 依赖的是「我此刻对 `ptgen` 的
理解」；加了第 3 条，它依赖的是「这个理解必须持续复现一个已知的真实
镜像」。前者会随上游漂移而**静默失效**，后者不会。

实测四种配置（`MISSING` 应为 0/0/0/1）：

| 配置 | 跨度 | 结果 |
| --- | --- | --- |
| **256 + 28672（当前主固件）** | **28,936.0 MiB** | `MISSING=0` + 一行 8 GB note ✓（余 1,500.5 MiB） |
| 256 + 8192（上一版，已弃用） | 8,456 MiB | `MISSING=0` + 一行 8 GB note ✓ |
| 256 + 3072（救援盘） | 3,336 MiB | `MISSING=0` ✓ |
| 64 + 512（旧镜像） | 584 MiB | `MISSING=0` ✓ |
| 256 + 32768（故意越界） | 33,032 MiB | `::error::` 超出 30,436.5 MiB，`MISSING=1` ✓ |

### 13.5 一句话备忘

> 8 GB 盘 = 7,629 MiB。`256+3072` 实际要 **3,336 MiB**，
> `256+8192` 实际要 **8,456 MiB**（超 826.6 MiB），
> `256+28672` 实际要 **28,936.0 MiB**（32 GB 卡上余 1,500.5 MiB）。
> 相加永远少算 8 MiB，别再用相加去判容量。
