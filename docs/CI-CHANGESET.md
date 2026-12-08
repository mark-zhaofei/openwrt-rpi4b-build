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
extracted source: build_dir/toolchain-aarch64_cortex-a72_gcc-13.3.0_musl/linux-6.6.144/drivers/net/wireless/mediatek/mt7601u/usb.c
##[error]0e8d:760c NOT in .../toolchain-.../linux-6.6.144/.../usb.c - the mt7601u patch was silently dropped
16:	{ USB_DEVICE(0x0e8d, 0x760a) },
17:	{ USB_DEVICE(0x0e8d, 0x760b) },
```

`find build_dir -path '*mt7601u/usb.c' | head -1` 命中的是
**`build_dir/toolchain-*/linux-6.6.144/` 下内核自带的同名文件**。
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
CONFIG_TARGET_KERNEL_PARTSIZE 必须 = 256   （原默认 64，bcm27xx 专用默认）
CONFIG_TARGET_ROOTFS_PARTSIZE 必须 = 8192
CONFIG_TARGET_ROOTFS_EXT4FS   必须不是 y
```

- `KERNEL_PARTSIZE` 从 64 → 256 MiB，为后面扩展（第二个 kernel / 救援载荷）留空间。
- **代价**：p1 变大后 p2 的起始扇区整体后移，
  `sysupgrade` 会提示 `Partition layout has changed. Full image will be written.`
  且 **Abort 默认为 YES**，必须交互输入 `n`，或 `-F` 强制，或 `printf 'n\n' | sysupgrade`。
  详见 `docs/PARTITION.md`。
- ext4 必须关：`make_ext4fs -l $PARTSIZE`，PARTSIZE=8192 下 root.ext4 会是 ~8.1 GB，
  runner 磁盘和上传都撑不住。实测历史：PARTSIZE=512 时 ext4-sysupgrade 已是 584 MiB。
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
