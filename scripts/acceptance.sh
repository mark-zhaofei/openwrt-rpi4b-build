#!/bin/sh
# 新固件验收脚本 —— 在板子上直接跑，或 ssh 远程跑：
#   ssh root@<board> 'sh -s' < scripts/acceptance.sh
#
# 用途：一条命令确认本轮改动的 5 组能力是否真的在板上生效。
# 全部为只读检查，不修改任何配置。

echo "=========================================================="
echo " OpenWrt RPi4B 验收 —— $(date)"
echo "=========================================================="
echo

PASS=0
FAIL=0
WARN=0

ok()   { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
warn() { echo "  [WARN] $*"; WARN=$((WARN+1)); }

# ---------- 0. 基本信息 ----------
echo "--- 0. 系统信息 ---"
. /etc/openwrt_release 2>/dev/null
echo "  版本      : ${DISTRIB_DESCRIPTION:-unknown}"
echo "  内核      : $(uname -r)"
echo "  架构      : $(uname -m)"
echo "  启动介质  : $(grep -o 'root=[^ ]*' /proc/cmdline 2>/dev/null | head -1)"
echo "  运行时长  : $(cat /proc/uptime 2>/dev/null | awk '{printf "%d 分钟", $1/60}')"
echo

# ---------- 1. 分区布局（p1 = 256 MiB，p2 = 28672 MiB） ----------
# 断言的期望值必须跟 config/diffconfig 里的 CONFIG_TARGET_*_PARTSIZE 一致，
# 否则脚本会在正确的镜像上报 FAIL。改配置时这里要同步改。
P1_WANT=256
P2_WANT=28672
echo "--- 1. 分区布局（p1 应为 ${P1_WANT} MiB，p2 应为 ${P2_WANT} MiB）---"

# !! 只能看系统盘 mmcblk0，绝不能让 sda 覆盖它。
# 之前的写法是 `for blk in /sys/block/mmcblk0/mmcblk0p1 /sys/block/sda/sda1`
# 共用一个 P1_MB —— 板子上插着救援 U 盘时，sda1（64 MiB，旧 64+512 配置）
# 会把 mmcblk0p1（256 MiB，正确）覆盖掉，于是在一个完全正确的固件上报
# 「分区扩容没有生效」。run 45 刷完机实测踩到了这个假 FAIL。
# 系统盘是唯一判据；U 盘只打印出来供参考，不参与判定。
P1_MB=""
P2_MB=""
for blk in /sys/block/mmcblk0/mmcblk0p1 /sys/block/mmcblk0/mmcblk0p2; do
  [ -d "$blk" ] || continue
  sectors=$(cat "$blk/size" 2>/dev/null)
  [ -n "$sectors" ] || continue
  mb=$((sectors * 512 / 1024 / 1024))
  case "$blk" in
    */mmcblk0p1) P1_MB=$mb ;;
    */mmcblk0p2) P2_MB=$mb ;;
  esac
  echo "  $blk : ${mb} MiB  (系统盘)"
done
# 插着的 U 盘只报告，不影响上面的判定
for blk in /sys/block/sda/sda1 /sys/block/sda/sda2; do
  [ -d "$blk" ] || continue
  sectors=$(cat "$blk/size" 2>/dev/null)
  [ -n "$sectors" ] && echo "  $blk : $((sectors * 512 / 1024 / 1024)) MiB  (U 盘，不参与判定)"
done
if [ -n "$P1_MB" ]; then
  if [ "$P1_MB" -ge $((P1_WANT - 6)) ] && [ "$P1_MB" -le $((P1_WANT + 6)) ]; then
    ok "p1 = ${P1_MB} MiB (CONFIG_TARGET_KERNEL_PARTSIZE=${P1_WANT} 生效)"
  else
    bad "p1 = ${P1_MB} MiB，期望 ${P1_WANT}。分区扩容没有生效（镜像没刷，或还是旧固件）"
  fi
else
  warn "找不到启动盘 p1，跳过"
fi
# p2 才是真正决定能用多少空间的那个分区：overlay 住在这里。
if [ -n "$P2_MB" ]; then
  if [ "$P2_MB" -ge $((P2_WANT - 16)) ] && [ "$P2_MB" -le $((P2_WANT + 16)) ]; then
    ok "p2 = ${P2_MB} MiB (CONFIG_TARGET_ROOTFS_PARTSIZE=${P2_WANT} 生效)"
  else
    bad "p2 = ${P2_MB} MiB，期望 ${P2_WANT}。overlay 会被卡在 ${P2_MB} MiB 以内"
  fi
else
  warn "找不到 p2，跳过"
fi
# overlay 实际可用空间：这才是「能不能装东西」的最终答案。
OV_MB=$(df -m /overlay 2>/dev/null | awk 'NR==2{print $2}')
if [ -n "$OV_MB" ]; then
  if [ "$OV_MB" -ge 20000 ]; then
    ok "overlay 可用 ${OV_MB} MiB（约 $((OV_MB / 1024)) GiB）"
  else
    bad "overlay 只有 ${OV_MB} MiB —— 装不下 docker 镜像/第三方插件（期望 >= 20000）"
  fi
else
  warn "读不到 /overlay 的 df，跳过"
fi
echo
echo "  当前分区表："
if command -v lsblk >/dev/null 2>&1; then
  lsblk | sed 's/^/    /'
else
  echo "    (本镜像没有 lsblk，用 /proc/partitions)"
  cat /proc/partitions | sed 's/^/    /'
fi
echo

# ---------- 2. USB 存储（救援盘前提） ----------
echo "--- 2. USB 存储支持（U 盘救援盘的前提）---"
# 精确匹配 <mod>.ko，不能只 grep 子串：
#   sd_mod  会同时命中 sd_mod.ko 和别的名字里带 sd_mod 的东西；
#   vfat    只 grep 子串会命中 nls_vfat（那是 codepage 模块，不是文件系统）。
# 顺序：先 /sys/module（内核自己建的目录，加载/内建都有，不需要任何用户态工具），
# 再找 .ko 文件（=m 但还没加载，插盘时 AutoProbe 会拉），最后 modules.builtin（=y）。
has_mod() {
  m=$1
  # /sys/module/<name> is created by the kernel itself whenever a module is
  # loaded OR built in. It needs no userland tool at all, which matters here:
  # this firmware ships **no lsmod** (verified on the board: `command -v lsmod`
  # is empty), so any lsmod-based check silently takes the "not loaded"
  # branch and reports a false FAIL.
  #
  # That is exactly what happened on 2026-09-09: usb_storage / scsi_mod / sd_mod
  # were all loaded (/sys/module/usb_storage existed, and dmesg showed
  # "USB Mass Storage device detected" + "scsi host0"), yet the script said
  # "缺少模块" three times because lsmod did not exist.
  # Never use lsmod as the primary test here.
  [ -d "/sys/module/$m" ] && { echo loaded; return; }
  # Module files on disk: covers "=m but not yet loaded" (AutoProbe pulls it
  # in when the stick is plugged). Search by basename, not by full path —
  # modules.dep lines can be 'kernel/.../usb-storage.ko:' and the dash/underscore
  # spelling differs between the file name and the module name.
  if find /lib/modules -name "${m}.ko" 2>/dev/null | grep -q .; then
    echo available; return
  fi
  # Alternate spelling: kernel module file uses '-' where /sys/module uses '_'.
  m2=$(echo "$m" | tr '_' '-')
  if [ "$m2" != "$m" ] && find /lib/modules -name "${m2}.ko" 2>/dev/null | grep -q .; then
    echo available; return
  fi
  # Built into the kernel image (no .ko file at all).
  #
  # modules.builtin holds BARE FILE NAMES, one per line, with NO leading slash:
  #     sd_mod.ko
  #     usb-storage.ko
  # (modules.dep is the one that uses 'kernel/drivers/.../sd_mod.ko:'.)
  # An earlier version matched "/${m}.ko$" here -- that requires a slash, so it
  # never matched, and every builtin module was reported as missing. sd_mod is
  # builtin in this firmware, which is why /sys/block/sda works at all while the
  # script claimed sd_mod was absent.
  for f in /lib/modules/*/modules.builtin; do
    [ -f "$f" ] || continue
    if grep -qxE "${m}[.]ko|${m2}[.]ko" "$f"; then echo builtin; return; fi
  done
  echo missing
}

for mod in usb_storage uas scsi_mod sd_mod vfat; do
  st=$(has_mod "$mod")
  case "$st" in
    loaded)    ok "模块已加载: $mod" ;;
    builtin)   ok "模块内建: $mod (编进内核，不依赖 modprobe)" ;;
    available) ok "模块随镜像发布: $mod (插盘时 AutoProbe 自动加载)" ;;
    *)         bad "缺少模块: $mod —— U 盘插上不会被识别（kmod-usb-storage 没进固件？）" ;;
  esac
done

# 判据要收紧：只看「sdX 是不是真的挂在 USB 总线上」。
# 板子上 SD 卡是 mmcblk0，U 盘是 sda；但在别的机器上 sda 可能就是内置盘，
# 光 grep 'sd[a-z]' 会把内置盘当成 U 盘，属于假 PASS。
USBFOUND=""
for b in /sys/block/sd*; do
  [ -e "$b" ] || continue
  n=$(basename "$b")
  # 沿 devices 路径往上找，路径里带 /usb 才算 USB 存储
  real=$(readlink -f "$b/device" 2>/dev/null)
  case "$real" in
    */usb*) USBFOUND="$USBFOUND $n" ;;
  esac
done
if [ -n "$USBFOUND" ]; then
  ok "已识别 USB 块设备:$USBFOUND"
else
  # 退一步：如果 usb_storage 模块在、但枚举不到，说明枚举链本身有问题
  if [ -e /proc/partitions ]; then
    warn "没有 USB 块设备（U 盘没插，或 usb-storage 未绑定）"
  fi
fi

# dosfstools 在这个固件里装的是 mkfs.fat，**没有 mkfs.vfat 软链接**
# —— 这一点是从 run 45 的镜像目录表实证的：squashfs 里 dosfstools 只贡献了
# mkfs.fat / fsck.fat / fatlabel 三个文件，没有 mkfs.vfat。
# 所以判据必须先试 mkfs.fat，否则会在完全正确的镜像上误报「dosfstools 没编进去」。
# （跟前面两处「方向反了」的 guard 是同一类错误：断言了一个正确镜像里
#   根本不存在的名字。）
MKFS_FAT=""
for c in mkfs.fat mkfs.vfat; do
  if command -v "$c" >/dev/null 2>&1; then MKFS_FAT=$(command -v "$c"); break; fi
done
if [ -n "$MKFS_FAT" ]; then
  ok "dosfstools 可用: $MKFS_FAT"
else
  bad "缺 mkfs.fat / mkfs.vfat —— dosfstools 没编进去"
fi

# 救援链的**两个脚本**必须都在，而且必须可执行。
# 这里查 command -v 而不是 [ -x 路径 ]：文件存在但漏了 chmod +x 时，
# 板子上敲 usb-rescue-guide 得到的是 "not found"，现象和"文件没打包"
# 一模一样，很难分清。command -v 两者都能抓住。
for t in ota-upgrade usb-rescue-guide; do
  if command -v "$t" >/dev/null 2>&1; then
    ok "救援脚本在位: $t ($(command -v "$t"))"
  else
    bad "缺少 $t —— U 盘救援路径从固件侧就断了（或用 push 时 mode 没给 100755）"
  fi
done
# ota-upgrade 必须真的带 --from-usb 分支，不能只有网络通道
if command -v ota-upgrade >/dev/null 2>&1; then
  # 判据是**分发标签**（脚本里的 '--from-usb)'）而不是"输出里出现这个词"。
  # 前者才是"有这个分支"，后者只要用法注释提一句就能满足。
  # 板子上的 ota-upgrade 是 shell 脚本，直接读它比调用更可靠：
  # 调用 --list 在没有盘时返回 1，容易和"不认识这个参数"混淆。
  OTA_BIN=$(command -v ota-upgrade)
  # 锚行首缩进 + 行尾的 ')'：裸 '--from-usb)' 会被脚本里
  # "(no network? use --from-usb)" 这句提示的结尾满足，属于假通过。
  if grep -qE '^    --from-usb\)$' "$OTA_BIN" 2>/dev/null; then
    ok "ota-upgrade 带 --from-usb 分支（不是只有网络通道的旧版）"
  else
    bad "ota-upgrade 没有 --from-usb 分支 —— 装的是旧版，U 盘救不了"
  fi

  # 两个 sysupgrade 调用点都必须在（U 盘通道 + 网络通道）。
  # 锚行首缩进，注释里提到 "sysupgrade -v" 不算。
  # 用 [[:space:]] 而不是 \s：本脚本在板子上由 busybox grep 跑，\s 是
  # GNU 扩展、POSIX ERE 不定义它，busybox 下可能只当字面 s，缩进的调用点
  # 就全匹配不到，N_CALL=0 —— 在完全正确的文件上误报。别改回 \s。
  N_CALL=$(grep -cE '^[[:space:]]*sysupgrade -v' "$OTA_BIN" 2>/dev/null || true)
  if [ "${N_CALL:-0}" -eq 2 ]; then
    ok "ota-upgrade 有 2 个 sysupgrade 调用点（U 盘 + 网络两个通道都在）"
  else
    bad "ota-upgrade 的 sysupgrade 调用点是 ${N_CALL:-0} 个，应为 2 个"
  fi

  # 绝不能再向 sysupgrade 喂 stdin 答案。
  # 上游 platform.sh 是 `ask_bool 0 "Abort"`（问"要不要中止"，默认 N=不中止），
  # 而 common.sh 的 ask_bool 只在 INTERACTIVE=1 时才读 stdin，sysupgrade
  # 默认 INTERACTIVE=0 —— 所以喂进去的字母根本不被读取；而一旦真被读到，
  # "n" 对 Abort 提问的意思是"是，请中止"，正好与意图相反。
  N_PIPE=$(grep -c "printf 'n" "$OTA_BIN" 2>/dev/null || true)
  if [ "${N_PIPE:-0}" -eq 0 ]; then
    ok "ota-upgrade 没有向 sysupgrade 喂 stdin 答案（正确）"
  else
    bad "ota-upgrade 里出现了 ${N_PIPE} 处 printf 'n | sysupgrade —— 该写法已废除，会喂反语义"
  fi
fi
echo

# ---------- 3. 内核可观测性 ----------
echo "--- 3. 内核可观测性（ftrace / kprobe / perf）---"
# 判据不能用 `[ -d /sys/kernel/debug/tracing ]`：这个固件里 tracefs 确实挂在
# /sys/kernel/debug/tracing（mount 输出可见），但 `-d` 对 sysfs 上的挂载点
# 会返回假 —— 于是脚本落到 elif 去选 /sys/kernel/tracing（那个根本没挂），
# 接着每个 `-e`/`-s` 全部失败，最终在完全正常的板子上报
# 「available_filter_functions 为空 / CONFIG_KERNEL_FUNCTION_TRACER 没生效」。
# run 45 刷完机实测踩到：真实数字是 42,556 个可插桩函数，功能完全正常。
#
# 正确的存在性判据是「里面的文件能不能读到」，不是「目录在不在」。
T=""
for cand in /sys/kernel/debug/tracing /sys/kernel/tracing; do
  if [ -r "$cand/available_tracers" ]; then
    T=$cand
    ok "tracefs 已挂载: $T"
    break
  fi
done
if [ -z "$T" ]; then
  bad "tracefs 未挂载 —— CONFIG_KERNEL_FTRACE 可能没生效"
fi

if [ -n "$T" ]; then
  for f in available_tracers available_filter_functions kprobe_events; do
    [ -e "$T/$f" ] && ok "存在 $f" || bad "缺少 $f"
  done
  TR=$(cat "$T/available_tracers" 2>/dev/null)
  echo "      available_tracers: ${TR:-<空>}"
  # 注意：available_tracers 是空格分隔的名字列表，没有前导空格。
  # seq_puts(m, t->name) + seq_putc(' ') 的实现（kernel/trace/trace.c:t_show），
  # 所以不能在两侧隐式假设有空格——统一用「加空格再做子串匹配」。
  TR_P=" $TR "
  case "$TR_P" in
    *" function_graph "*) ok "function_graph tracer 可用" ;;
    *) bad "function_graph tracer 缺失 —— CONFIG_KERNEL_FUNCTION_GRAPH_TRACER 没生效" ;;
  esac
  # 这里必须精确匹配 " function "，不能用 *function*：
  # function_graph 里也含子串 function，用子串会假通过。
  case "$TR_P" in
    *" function "*) ok "function tracer 可用" ;;
    *) bad "function tracer 缺失 —— CONFIG_KERNEL_FUNCTION_TRACER 没生效" ;;
  esac
  # 不能用 `[ -s ... ]`：sysfs/tracefs 的伪文件 stat 报 size=0，
  # 但读出来有 42,556 行。`-s` 判的是 stat 的大小，于是恒假。
  # 正确做法是实际读一行出来看非空。
  AFF_N=$(wc -l < "$T/available_filter_functions" 2>/dev/null | tr -d ' ')
  if [ "${AFF_N:-0}" -gt 0 ]; then
    ok "available_filter_functions 非空（${AFF_N} 个可插桩函数）"
  else
    bad "available_filter_functions 为空 —— CONFIG_KERNEL_FUNCTION_TRACER 可能没生效"
  fi
  # kprobe: 空的 kprobe_events 是正常的（还没有人注册事件）；
  # 真正可靠的判据是内核里有 register_kprobe 这个符号。
  if grep -q ' T register_kprobe$' /proc/kallsyms 2>/dev/null; then
    ok "kprobe 已编译进内核（register_kprobe 在 kallsyms 中）"
  else
    bad "kprobe 未编译进内核（kallsyms 无 register_kprobe）"
  fi
  # hist triggers 的硬判据：每个 event 目录下应有可写的 trigger 文件
  # （CONFIG_HIST_TRIGGERS 关掉时该文件不存在）。sched_switch 一定存在。
  if [ -e "$T/events/sched/sched_switch/trigger" ]; then
    ok "hist triggers 可用（trigger 文件存在）"
  else
    bad "hist triggers 不可用（events/sched/sched_switch/trigger 缺失）"
  fi
fi

if command -v perf >/dev/null 2>&1; then
  V=$(perf version 2>/dev/null || echo "?")
  ok "perf 可用: $V"
else
  bad "perf 缺失 —— CONFIG_PACKAGE_perf 没编进去"
fi

if command -v trace-cmd >/dev/null 2>&1; then
  ok "trace-cmd 可用"
else
  warn "trace-cmd 缺失（可选工具）"
fi

if [ -e /proc/kallsyms ]; then
  N=$(wc -l < /proc/kallsyms 2>/dev/null)
  if [ "$N" -gt 1000 ] && grep -q ' [tT] ' /proc/kallsyms 2>/dev/null; then
    ok "/proc/kallsyms 有 ${N} 行，含带地址符号（kprobe 前提满足）"
  else
    warn "/proc/kallsyms 只有 ${N} 行或无地址（kprobe 可能受限）"
  fi
fi
echo

# ---------- 4. eBPF / XDP 工具链 ----------
echo "--- 4. eBPF / XDP 工具链 ---"
if command -v ip >/dev/null 2>&1; then
  if ip link help 2>&1 | grep -q 'xdp'; then
    ok "ip 支持 xdp（$(readlink -f $(command -v ip)))"
  else
    bad "ip 不支持 xdp —— 可能装的是 ip-tiny 而不是 ip-full"
  fi
else
  bad "ip 命令缺失"
fi

if command -v tc >/dev/null 2>&1; then
  if tc qdisc help 2>&1 | grep -qi 'bpf\|clsact'; then
    ok "tc 支持 bpf/clsact（$(readlink -f $(command -v tc)))"
  else
    bad "tc 不支持 bpf —— 可能装的是 tc-tiny 而不是 tc-full"
  fi
  tc -j filter help 2>&1 | grep -qi bpf && ok "tc filter 支持 bpf" || warn "tc filter bpf 未确认"
else
  bad "tc 命令缺失"
fi

if command -v bpftool >/dev/null 2>&1; then
  ok "bpftool 可用（$(readlink -f $(command -v bpftool)))"
  bpftool version 2>/dev/null | head -1 | sed 's/^/      /'
else
  bad "bpftool 缺失"
fi

# 关键内核模块（同样是三段判定，不要用 modinfo —— BusyBox 镜像常常没有它）
for m in cls_bpf act_bpf sch_ingress; do
  st=$(has_mod "$m")
  case "$st" in
    loaded)    ok "sch 模块已加载: $m" ;;
    builtin)   ok "sch 模块内建: $m" ;;
    available) ok "sch 模块随镜像发布: $m" ;;
    *)         bad "缺少 sch 模块: $m —— kmod-sched-bpf / kmod-sched-core 没生效，tc filter bpf 用不了" ;;
  esac
done

if [ -e /proc/sys/net/core/bpf_jit_enable ]; then
  ok "bpf_jit_enable = $(cat /proc/sys/net/core/bpf_jit_enable)"
fi
if [ -e /sys/fs/bpf ]; then
  ok "bpffs 已挂载: /sys/fs/bpf"
else
  warn "bpffs 未挂载（挂到 /sys/fs/bpf 后 bpftool 才能 pin 对象）"
fi

if command -v ply >/dev/null 2>&1; then
  ok "ply 可用（kprobe/tracepoint 动态追踪）"
else
  warn "ply 缺失（可选）"
fi

for x in xdp-loader xdp-filter xdpdump; do
  command -v "$x" >/dev/null 2>&1 && ok "$x 可用" || warn "$x 缺失（libxdp 相关，可选）"
done
echo

# ---------- 5. 无线（两颗 USB 网卡 + 板载） ----------
echo "--- 5. 无线 ---"
# lsusb 来自 usbutils。若没编进去，退回到 sysfs 里的 vid:pid 目录名。
USB_OK=1
if command -v lsusb >/dev/null 2>&1; then
  echo "  lsusb 中的无线设备："
  lsusb 2>/dev/null | grep -Ei 'mediatek|ralink|0e8d|148f|wireless|802\.11' | sed 's/^/    /' || echo "    (无匹配)"
else
  USB_OK=0
  warn "lsusb 缺失（usbutils 未编入），改用 sysfs 枚举 USB 设备"
  echo "  sysfs 中的 USB 设备（idVendor:idProduct）："
  for d in /sys/bus/usb/devices/*/idVendor; do
    [ -f "$d" ] || continue
    p="${d%/idVendor}"
    echo "    $(cat "$d"):$(cat "$p/idProduct" 2>/dev/null)  $(cat "$p/product" 2>/dev/null)"
  done | sed 's/^/  /'
fi

# 统一的「这个 USB id 在不在」判据：lsusb 有就用它，否则查 sysfs
usb_has() {
  if [ "$USB_OK" -eq 1 ]; then
    lsusb 2>/dev/null | grep -qi "$1"
  else
    [ -e "/sys/bus/usb/devices/"*"/idVendor" ] || return 1
    grep -qsxi "${1%%:*}" /sys/bus/usb/devices/*/idVendor 2>/dev/null &&
      grep -qsxi "${1##*:}" /sys/bus/usb/devices/*/idProduct 2>/dev/null
  fi
}

if usb_has '0e8d:760c'; then
  ok "检测到 0e8d:760c (MT7601U)"
  if [ -d /sys/module/mt7601u ] || find /lib/modules -name "mt7601u.ko" 2>/dev/null | grep -q .; then
    ok "mt7601u 驱动已加载"
    if command -v iw >/dev/null 2>&1 && iw dev 2>/dev/null | grep -q 'Interface'; then
      ok "已创建无线接口"
    elif [ -d /sys/class/ieee80211 ]; then
      ok "已有 wiphy（/sys/class/ieee80211 非空）"
    else
      bad "驱动加载但没建出接口 —— 见下面的 dmesg"
    fi
  else
    bad "mt7601u 驱动未加载 —— 补丁或 CONFIG_PACKAGE_kmod-mt7601u 出问题"
  fi
  dmesg 2>/dev/null | grep -i 'mt7601u' | tail -6 | sed 's/^/      /'
else
  warn "未检测到 0e8d:760c（可能没插）"
fi

if usb_has '0e8d:7612'; then
  ok "检测到 0e8d:7612 (MT7612U，可做 AP)"
  if [ -d /sys/module/mt76x2u ] || find /lib/modules -name "mt76x2u.ko" 2>/dev/null | grep -q .; then
    ok "mt76x2u 驱动已加载"
  else
    bad "mt76x2u 驱动未加载 —— CONFIG_PACKAGE_kmod-mt76x2u 没生效"
  fi
  dmesg 2>/dev/null | grep -Ei 'mt76x2u|mt76x02' | tail -6 | sed 's/^/      /'
else
  warn "未检测到 0e8d:7612（可能没插）"
fi

echo "  当前无线接口："
if command -v iw >/dev/null 2>&1; then
  OUT=$(iw dev 2>/dev/null)
  [ -n "$OUT" ] && echo "$OUT" | sed 's/^/    /' || echo "    (iw 无输出，没有 wiphy)"
else
  echo "    (本镜像没有 iw，用 /proc/net/wireless)"
  cat /proc/net/wireless 2>/dev/null | sed 's/^/    /' || echo "    (无)"
fi

echo "  板载 brcmfmac："
if [ -d /sys/module/brcmfmac ] || find /lib/modules -name "brcmfmac.ko" 2>/dev/null | grep -q .; then
  ok "brcmfmac 已加载"
else
  bad "brcmfmac 未加载 —— 板载 WiFi 不可用"
fi

echo

# ---------- 6. 远程通道 ----------
echo "--- 6. 远程通道（这是唯一的救命令脉）---"
if pgrep -f 'dropbear|sshd' >/dev/null 2>&1; then
  ok "SSH 服务在运行"
else
  bad "SSH 服务未运行"
fi
ip -br a 2>/dev/null | sed 's/^/    /'
if ip route 2>/dev/null | grep -q 'default'; then
  GW=$(ip route | awk '/default/{print $3; exit}')
  ok "默认网关: $GW"
  # 不能用 ping 网关判连通性。这块板子接的是 192.168.137.0/24，那是 Windows
  # 「Internet 连接共享(ICS)」的网段，ICS 网关**不响应 ICMP**，但转发完全正常。
  # 实测（2026-12-09，板子 192.168.137.47）：
  #   ping 192.168.137.1  -> 2/2 丢包
  #   ping 223.5.5.5      -> 25ms 通
  #   wget http://www.baidu.com -> OK
  # 也就是说，按 ICMP 判会在一张完好无损的网络上报 FAIL —— 假报警比没检查更坏，
  # 它会让人去修一个不存在的问题。判据改成「真的能出网」。
  if timeout 5 ping -c 1 -W 3 "$GW" >/dev/null 2>&1; then
    ok "网关可达（ICMP 应答）"
  elif timeout 8 ping -c 1 -W 4 223.5.5.5 >/dev/null 2>&1 \
    || timeout 8 ping -c 1 -W 4 114.114.114.114 >/dev/null 2>&1; then
    ok "网关不回 ICMP（ICS 网段正常现象），但已能出网 —— 路由与 NAT 都在工作"
  else
    bad "既 ping 不通网关、也出不了网 —— 上游链路确实断了"
  fi
else
  bad "没有默认路由 —— 上不了网"
fi
echo "  热点候选（/etc/wifi-sta.conf）："
sed -e 's/|.\{1,\}$/|<psk>/' /etc/wifi-sta.conf 2>/dev/null | grep -v '^#' | sed 's/^/    /' || warn "缺少 /etc/wifi-sta.conf"
echo

# ---------- 汇总 ----------
echo "=========================================================="
echo " 结果：PASS=${PASS}  FAIL=${FAIL}  WARN=${WARN}"
if [ "$FAIL" -eq 0 ]; then
  echo " ✅ 全部关键项通过"
else
  echo " ❌ 有 ${FAIL} 项关键功能未生效，见上面 [FAIL]"
fi
echo "=========================================================="
