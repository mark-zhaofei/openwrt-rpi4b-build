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
echo "  运行时长  : $(uptime | sed 's/.*up //;s/,.*//')"
echo

# ---------- 1. 分区布局（p1 应为 256 MiB） ----------
echo "--- 1. 分区布局（p1 应从 64 变 256 MiB）---"
P1_MB=""
for blk in /sys/block/mmcblk0/mmcblk0p1 /sys/block/sda/sda1; do
  [ -d "$blk" ] || continue
  sectors=$(cat "$blk/size" 2>/dev/null)
  [ -n "$sectors" ] && P1_MB=$((sectors * 512 / 1024 / 1024))
  echo "  $blk : ${P1_MB} MiB"
done
if [ -n "$P1_MB" ]; then
  if [ "$P1_MB" -ge 250 ] && [ "$P1_MB" -le 260 ]; then
    ok "p1 = ${P1_MB} MiB (CONFIG_TARGET_KERNEL_PARTSIZE=256 生效)"
  else
    bad "p1 = ${P1_MB} MiB，期望 256。分区扩容没有生效"
  fi
else
  warn "找不到启动盘 p1，跳过"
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
for mod in usb_storage uas scsi_mod sd_mod vfat; do
  if lsmod 2>/dev/null | grep -q "^${mod} "; then
    ok "模块已加载: $mod"
  elif grep -q "${mod}" /lib/modules/*/modules.builtin 2>/dev/null; then
    ok "模块内建: $mod (.ko 已编入)"
  else
    bad "缺少模块: $mod —— U 盘插上不会被识别"
  fi
done

if [ -e /proc/partitions ]; then
  SD=$(grep -E '^ +[0-9]+ +[0-9]+ +[0-9]+ +sd[a-z]$' /proc/partitions 2>/dev/null | awk '{print $4}' | head -3)
  if [ -n "$SD" ]; then
    ok "已识别 U 盘块设备: $SD"
  else
    warn "当前没有 sd* 设备（如果 U 盘没插就正常）"
  fi
fi

if command -v mkfs.vfat >/dev/null 2>&1; then
  ok "dosfstools 可用: $(command -v mkfs.vfat)"
else
  bad "缺少 mkfs.vfat —— dosfstools 没编进去"
fi
echo

# ---------- 3. 内核可观测性 ----------
echo "--- 3. 内核可观测性（ftrace / kprobe / perf）---"
if [ -d /sys/kernel/debug/tracing ]; then
  ok "tracefs 已挂载: /sys/kernel/debug/tracing"
  T=/sys/kernel/debug/tracing
elif [ -d /sys/kernel/tracing ]; then
  ok "tracefs 已挂载: /sys/kernel/tracing"
  T=/sys/kernel/tracing
else
  bad "tracefs 未挂载 —— CONFIG_KERNEL_FTRACE 可能没生效"
  T=""
fi

if [ -n "$T" ]; then
  for f in available_tracers available_filter_functions kprobe_events; do
    [ -e "$T/$f" ] && ok "存在 $f" || bad "缺少 $f"
  done
  TR=$(cat "$T/available_tracers" 2>/dev/null)
  echo "      available_tracers: ${TR:-<空>}"
  case "$TR" in
    *function_graph*) ok "function_graph tracer 可用" ;;
    *) bad "function_graph tracer 缺失" ;;
  esac
  case "$TR" in
    *function*) ok "function tracer 可用" ;;
    *) bad "function tracer 缺失" ;;
  esac
  if [ -s "$T/available_filter_functions" ]; then
    ok "available_filter_functions 非空（$(wc -l < "$T/available_filter_functions") 个可插桩函数）"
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

# 关键内核模块
for m in cls_bpf act_bpf sch_ingress; do
  if lsmod 2>/dev/null | grep -q "^${m} " || modinfo "$m" >/dev/null 2>&1; then
    ok "内核模块可加载: $m"
  else
    bad "缺少内核模块: $m —— kmod-sched-bpf / kmod-sched-core 没生效"
  fi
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
  if lsmod 2>/dev/null | grep -q mt7601u || [ -d /sys/module/mt7601u ]; then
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
  if lsmod 2>/dev/null | grep -q mt76x2u || [ -d /sys/module/mt76x2u ]; then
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
if lsmod 2>/dev/null | grep -q brcmfmac || [ -d /sys/module/brcmfmac ]; then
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
  timeout 5 ping -c 1 -W 3 "$GW" >/dev/null 2>&1 && ok "网关可达" || bad "网关不可达"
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
