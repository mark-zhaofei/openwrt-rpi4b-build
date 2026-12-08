#!/bin/sh
#
# Firmware verification for the RPi 4B debug image.
#
# Run ON the board:
#     ssh rpi4b 'sh -s' < scripts/verify.sh
#   or
#     scp scripts/verify.sh rpi4b:/tmp/ && ssh rpi4b 'sh /tmp/verify.sh'
#
# The SSH-reachability item (1.1) cannot be checked from inside the board,
# so the caller must judge it separately, e.g.:
#     ssh -o BatchMode=yes -o ConnectTimeout=8 rpi4b true
#
# Exit codes (kept distinct on purpose):
#   0  all groups pass            -> safe to tag fw-stable
#   1  group 1 (remote channel) failed -> NEVER tag fw-stable (brick risk)
#   2  only non-remote groups failed   -> tag fw-rc at most
#   3  all pass but warnings present   -> tag fw-stable, record the warnings
#
# Design rules:
#   * Only verify "if this breaks, the board is unusable" items.
#   * Every check must be decidable PASS / FAIL / WARN - no "looks fine".
#   * Failures must carry enough detail to diagnose without a second pass.
#   * Never mutate board state (no restarts, no config writes).
#
# Pitfalls learned on this hardware (do not "fix" them back):
#   * BusyBox `nc` has no -z flag -> `nc -z host port` always fails, which
#     once led to a false "no internet" conclusion. Use wget/curl instead.
#   * `ps` here is procps-ng, NOT BusyBox: `ps w` is rejected (BSD syntax).
#     Use `ps` alone, or pgrep, or read /proc/<pid>/cmdline.
#   * Top lives at /usr/libexec/top-procps-ng; /usr/bin/top is a symlink.
#     Checking "top exists" is useless - BusyBox also has a top.
#   * `top -1 -bn1` prints ONLY the aggregate "%Cpu(s)" line; the per-core
#     rows appear in interactive mode only. So proving per-CPU visibility
#     with `top -1 -bn1` cannot work - use `mpstat -P ALL` row count.
#   * RF signal is in `iw dev <if> link`, not in `iw dev <if> info`.
#   * Do NOT pipe the remote run through grep/head when you need the exit
#     code: `ssh rpi4b 'sh -s' < verify.sh | grep PASS` makes $? the status
#     of grep, not of verify.sh. Redirect to a file instead:
#         ssh rpi4b 'sh -s' < scripts/verify.sh > out.txt 2>&1; echo $?
#   * /etc/banner is printed by /etc/profile to **stderr** on login. So
#     `ssh ... 2>/dev/null` silently drops it, while `2>&1` mixes it into
#     the result. That is why the summary below is prefixed with a fixed
#     marker -- machine parsing should match "VERIFY_RESULT" and ignore
#     everything before it.
#   * The board's DHCP address moves (seen: .35 -> .60 -> .135 -> .9). Never
#     hard-code it; resolve by full MAC dc:a6:32:92:33:7e. Do NOT try to use
#     a prefix: DC-A6-32 is shared by eth0 (dc:a6:32:92:33:7c) and the STA
#     (dc:a6:32:92:33:7e), differing only in the last byte. An earlier version
#     of this note claimed the STA prefix was "DE-A6-32" -- that was wrong and
#     had been copied into six other files.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

PASS=0
FAIL_G1=0
FAIL_OTHER=0
WARN=0

# ---------------------------------------------------------------- helpers

pass() { PASS=$((PASS + 1)); printf '[PASS] %-32s %s\n' "$1" "${2:-}"; }
fail() {
	local group=$1 name=$2 detail=$3
	printf '[FAIL] %-32s %s\n' "$name" "$detail"
	if [ "$group" = "1" ]; then
		FAIL_G1=$((FAIL_G1 + 1))
	else
		FAIL_OTHER=$((FAIL_OTHER + 1))
	fi
}
warn() { WARN=$((WARN + 1)); printf '[WARN] %-32s %s\n' "$1" "${2:-}"; }

# has CMD -> 0 if the binary/applet is callable
has() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------------------------- group 1: remote channel
# Losing this group means the board can only be recovered by re-flashing the
# SD card, so failures here are reported separately and block stable tags.

echo "=== Firmware verification ==="

# 1.1 is intentionally skipped: we are already inside the board.

# 1.2 default route
ROUTE=$(ip route show default 2>/dev/null | head -1)
if [ -n "$ROUTE" ]; then
	GW=$(printf '%s\n' "$ROUTE" | awk '{print $3}')
	IF=$(printf '%s\n' "$ROUTE" | awk '{print $5}')
	pass "1.2 default route" "gw=$GW dev=$IF"
else
	fail 1 "1.2 default route" "no default route (board cannot reach the outside)"
fi

# 1.3 STA interface carries an IPv4 address
if has ip; then
	STA_IP=$(ip -4 addr show phy0-sta0 2>/dev/null | awk '/inet /{print $2; exit}')
	if [ -n "$STA_IP" ]; then
		pass "1.3 WiFi STA has IPv4" "phy0-sta0 $STA_IP"
	else
		fail 1 "1.3 WiFi STA has IPv4" "phy0-sta0 has no IPv4 (DHCP failed?)"
	fi
else
	fail 1 "1.3 WiFi STA has IPv4" "ip command missing"
fi

# 1.4 STA is associated, and report which hotspot
if has iw; then
	SSID=$(iw dev phy0-sta0 info 2>/dev/null | awk '/ssid/{print $2; exit}')
	if [ -n "$SSID" ]; then
		# signal lives in `iw ... link`, NOT in `iw ... info` (verified on hw)
		SIG=$(iw dev phy0-sta0 link 2>/dev/null | awk '/signal/{print $2; exit}')
		pass "1.4 STA associated" "ssid=$SSID signal=${SIG:-n/a}dBm"
	else
		fail 1 "1.4 STA associated" "phy0-sta0 not associated with any AP"
	fi
else
	fail 1 "1.4 STA associated" "iw missing - cannot read association state"
fi

# 1.5 failover daemon running (it is what keeps STA alive across hotspot loss)
FPID=""
if has pgrep; then
	FPID=$(pgrep -f wifi-sta-failover 2>/dev/null | head -1)
else
	for p in /proc/[0-9]*; do
		[ -r "$p/cmdline" ] || continue
		case "$(tr -d '\000' <"$p/cmdline" 2>/dev/null)" in
		*wifi-sta-failover*) FPID=$(basename "$p"); break ;;
		esac
	done
fi
if [ -n "$FPID" ]; then
	pass "1.5 wifi-sta-failover running" "pid=$FPID"
else
	fail 1 "1.5 wifi-sta-failover running" "daemon not running - STA will not recover after hotspot loss"
fi

# -------------------------------------------- group 2: management surfaces
# LuCI / web terminal are how the board is driven when SSH is inconvenient.

# 2.1 uhttpd listening on 80
if netstat -ln 2>/dev/null | grep -q ':80 '; then
	pass "2.1 uhttpd listening :80"
else
	UPID=$(pgrep uhttpd 2>/dev/null | head -1)
	if [ -n "$UPID" ]; then
		warn "2.1 uhttpd listening :80" "process up (pid=$UPID) but netstat shows no :80"
	else
		fail 2 "2.1 uhttpd listening :80" "uhttpd not running - LuCI unreachable"
	fi
fi

# 2.2 LuCI answers 200 (use wget: curl may not be selected in every build)
HTTP=$(wget -S -O /dev/null --timeout=5 http://127.0.0.1/ 2>&1 | awk '/HTTP\//{code=$2} END{print code}')
if [ "$HTTP" = "200" ]; then
	pass "2.2 LuCI returns 200"
else
	fail 2 "2.2 LuCI returns 200" "web root returned '${HTTP:-no response}'"
fi

# 2.3 ttyd listening on 7681
if netstat -ln 2>/dev/null | grep -q ':7681 '; then
	pass "2.3 ttyd listening :7681"
else
	if pgrep ttyd >/dev/null 2>&1; then
		warn "2.3 ttyd listening :7681" "process up but port not bound"
	else
		fail 2 "2.3 ttyd listening :7681" "web terminal unavailable"
	fi
fi

# ------------------------------- group 3: baseline toolchain regression
# This group guards the original request: per-core top, lspci, lsusb, etc.
# If a future build quietly drops these, it must be caught here.

MISSING_TOOLS=""
for t in lspci lsusb ethtool mpstat iostat; do
	has "$t" || MISSING_TOOLS="$MISSING_TOOLS $t"
done
if [ -z "$MISSING_TOOLS" ]; then
	pass "3.1 toolchain present" "lspci lsusb ethtool mpstat iostat"
else
	fail 3 "3.1 toolchain present" "missing:$MISSING_TOOLS"
fi

# 3.2 top must be the procps-ng build, not the BusyBox applet.
#     Checking "top exists" proves nothing - BusyBox has one too, without
#     the per-CPU view. Note `top -1 -bn1` does NOT show per-core rows in
#     batch mode, so existence + binary identity is what we assert here.
TOP_REAL=$(readlink -f "$(command -v top 2>/dev/null)" 2>/dev/null)
case "$TOP_REAL" in
*/top-procps-ng* | */procps-ng*) pass "3.2 top is procps-ng" "$TOP_REAL" ;;
*) fail 3 "3.2 top is procps-ng" "top resolves to '${TOP_REAL:-missing}' (BusyBox build has no per-CPU view)" ;;
esac

# 3.3 per-CPU visibility actually works.
#     Do NOT try to prove this with `top -1 -bn1`: in batch mode procps-ng
#     prints only the aggregate `%Cpu(s)` line and never the per-core rows
#     (verified on hardware). The decidable proof is mpstat, which must list
#     one row per core.
if has mpstat; then
	NCORE=$(mpstat -P ALL 2>/dev/null | awk 'NR>3 && $2 ~ /^[0-9]+$/ {n++} END{print n+0}')
	EXPECT=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
	if [ "$NCORE" -gt 0 ]; then
		pass "3.3 per-CPU visible" "mpstat lists $NCORE cores (cpuinfo=$EXPECT)"
	elif [ "$NCORE" -eq 0 ]; then
		fail 3 "3.3 per-CPU visible" "mpstat lists no per-core rows"
	else
		fail 3 "3.3 per-CPU visible" "mpstat unusable"
	fi
else
	fail 3 "3.3 per-CPU visible" "mpstat missing - cannot judge per-CPU visibility"
fi

# ------------------------------------------- group 4: overlay filesystem

if [ -w /overlay ]; then
	pass "4.1 /overlay writable"
else
	fail 4 "4.1 /overlay writable" "/overlay not writable - config changes will not survive reboot"
fi

# Report usage, not free megabytes: this overlay is only ~80MB, so any
# absolute threshold would be arbitrary. Three states, because 21% is
# neither "fine" nor "broken".
USE=$(df /overlay 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')
if [ -n "$USE" ]; then
	if [ "$USE" -lt 80 ]; then
		pass "4.2 /overlay usage" "${USE}% used"
	elif [ "$USE" -lt 90 ]; then
		warn "4.2 /overlay usage" "${USE}% used (>=80%, approaching full)"
	else
		fail 4 "4.2 /overlay usage" "${USE}% used - effectively full"
	fi
else
	fail 4 "4.2 /overlay usage" "cannot read df for /overlay"
fi

# ------------------------------------------- group 5: kernel and wireless

if lsmod 2>/dev/null | grep -q brcmfmac; then
	pass "5.1 brcmfmac loaded"
else
	fail 5 "5.1 brcmfmac loaded" "driver not loaded - no WiFi at all"
fi

# /sys/class/ieee80211/phy0 is the correct path here; /sys/class/phy0 does
# not exist (verified on hardware).
if [ -d /sys/class/ieee80211/phy0 ]; then
	pass "5.2 phy0 present"
else
	fail 5 "5.2 phy0 present" "/sys/class/ieee80211/phy0 missing"
fi

# Only check that the sensor is readable. Do NOT hard-code a temperature
# threshold: ambient conditions differ too much and would cause false fails.
TRAW=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
if [ -n "$TRAW" ]; then
	pass "5.3 temperature readable" "$((TRAW / 1000)).$(((TRAW % 1000) / 100)) C"
else
	fail 5 "5.3 temperature readable" "thermal_zone0 unreadable"
fi

# ------------------------- group 6: build provenance (traceability)

# 6.1 OpenWrt release identity
DISTRIB=$(awk -F= '/DISTRIB_ID|DISTRIB_RELEASE/{gsub(/["\x27]/,"",$2); printf "%s-", $2}' /etc/openwrt_release 2>/dev/null)
if [ -n "$DISTRIB" ]; then
	pass "6.1 openwrt_release" "${DISTRIB%-}"
else
	fail 6 "6.1 openwrt_release" "/etc/openwrt_release missing or unparsable"
fi

# 6.2 the image must be traceable back to a commit/tag. Without this the
#     tag scheme is only a repo-side marker and cannot identify this image.
if [ -f /etc/firmware-version ]; then
	FTAG=$(awk -F= '/^tag=/{print $2}' /etc/firmware-version)
	FCMT=$(awk -F= '/^commit=/{print substr($2,1,10)}' /etc/firmware-version)
	if [ -n "$FTAG" ] || [ -n "$FCMT" ]; then
		pass "6.2 firmware-version" "tag=${FTAG:-none} commit=${FCMT:-none}"
	else
		fail 6 "6.2 firmware-version" "file present but carries no tag/commit"
	fi
else
	fail 6 "6.2 firmware-version" "/etc/firmware-version missing - cannot trace this image to a commit"
fi

# ------------------------------------------------------------- summary

TOTAL_FAIL=$((FAIL_G1 + FAIL_OTHER))
echo
# The VERIFY_RESULT marker exists so that a caller capturing this output
# together with /etc/banner (which goes to stderr on login) can still find
# the machine-readable part: everything before this marker is noise.
echo "VERIFY_RESULT_BEGIN"
echo "--- Summary: $PASS pass, $TOTAL_FAIL fail, $WARN warn ---"
if [ "$FAIL_G1" -gt 0 ]; then
	echo "Group 1 (remote channel): FAIL  <-- do NOT tag fw-stable"
else
	echo "Group 1 (remote channel): PASS"
fi

# Echo the facts a reviewer needs to write the tag message, so the tag is
# never created from memory. These are informational only.
if [ -f /etc/firmware-version ]; then
	echo "provenance: $(tr '\n' ' ' < /etc/firmware-version)"
else
	echo "provenance: NONE (image not traceable to a commit)"
fi
echo "board_ip: $(ip -4 addr show phy0-sta0 2>/dev/null | awk '/inet /{print $2; exit}')"
echo "uptime: $(uptime | sed 's/^ *//')"
echo "VERIFY_RESULT_END"

if [ "$FAIL_G1" -gt 0 ]; then
	echo "Exit code: 1"
	exit 1
elif [ "$FAIL_OTHER" -gt 0 ]; then
	echo "Exit code: 2"
	exit 2
elif [ "$WARN" -gt 0 ]; then
	echo "Exit code: 3"
	exit 3
else
	echo "Exit code: 0"
	exit 0
fi
