#!/bin/sh
#
# find-board.sh -- answer "where is the board right now?" in a fixed order.
#
# Why this exists
# ---------------
# The board's WiFi uplink sits on a Windows ICS hotspot (192.168.137.1).  ICS
# has a rotating DHCP pool and no MAC-binding UI, so the STA address moved on
# every reboot: .47 -> .198 -> ...  Hunting it meant flooding 255 pings to
# refill the ARP table and then matching a 6-byte MAC by eye, which is slow,
# noisy, and easy to get wrong (DC-A6-32 is shared by eth0 and the STA --
# they differ only in the last byte, so a prefix match can return either).
#
# Two fixes, both verified on hardware:
#   1. `network.wwan.ipaddr=192.168.137.37` -- netifd turns this into
#      `udhcpc -r`, i.e. DHCPDISCOVER carries option 50 (Requested IP
#      Address).  ICS honours it, so the STA normally lands on .37.
#      (files/etc/config/network)
#   2. avahi-daemon publishes `OpenWRT-RPi4B.local` on br-lan *and* phy1-sta0,
#      so the hostname survives whatever the lease does.
#
# This script is the third fix: a deterministic lookup order, so neither the
# address nor the hostname has to be remembered.
#
# Resolution order
# ---------------
#   1. $1 / $BOARD_IP / ~/.ssh/config alias `rpi4b`  (explicit wins)
#   2. wired 192.168.1.1        static br-lan -- works the instant a cable is in
#   3. STA hint 192.168.137.37   the requested-IP address
#   4. mDNS OpenWRT-RPi4B.local   survives any lease change
#   5. ARP cache by full STA MAC   no traffic at all
#   6. ping sweep + ARP           last resort, ~10 s
#
# Every candidate is validated with a real SSH handshake, not a ping: a host
# that answers ICMP but refuses SSH is not "found" for our purposes.
#
# Usage
# -----
#     sh scripts/find-board.sh                # print   IP  (e.g. 192.168.1.1)
#     sh scripts/find-board.sh -v             # print   "IP<TAB>how it was found"
#     sh scripts/find-board.sh --ssh          # print   root@IP
#     sh scripts/find-board.sh --probe <ip>   # validate one address only
#
# Exit 0 = found and SSH-verified.  Exit 1 = not reachable anywhere.

set -u

WIRED_IP="192.168.1.1"
# The fixed alias is <lease-prefix>.37, so its network part is NOT knowable
# up front -- it depends on which hotspot the board joined.  We therefore try
# the last octet PIN_LAST against every subnet we can discover, instead of
# hard-coding one address (that was the previous design and it only worked on
# 192.168.137.0/24).
PIN_LAST=37
# Extra candidates tried after the primary one.  Must match PIN_FALLBACK in
# files/usr/sbin/wifi-sta-failover: the board takes the first FREE address in
# <net>.37, <net>.38, <net>.39, so searching only ".37" would miss a board
# that fell back because a phone or printer already owns .37.
PIN_FALLBACK=2
MDNS_HOST="OpenWRT-RPi4B.local"
# Bare lowercase hex, no separators.  Full address on purpose: eth0 is
# ...:7c and the STA is ...:7e, so the DC-A6-32 prefix is ambiguous.
STA_MAC="dca63292337e"

verbose=0
emit="ip"

# Defined before any use: the `--probe` branch runs before the function
# definitions further down would have been reached (ash has no hoisting).
ssh_probe() {
	# BatchMode: never prompt.  ConnectTimeout keeps a dead address cheap.
	ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=no \
		-o UserKnownHostsFile=/dev/null "root@$1" true >/dev/null 2>&1
}

usage() {
	sed -n '2,40p' "$0" | sed 's/^#/ /;s/^  / /'
	exit 0
}

case "${1:-}" in
	-h|--help) usage ;;
	-v) verbose=1; shift ;;
	--ssh) emit="ssh"; shift ;;
	--probe)
		[ $# -ge 2 ] || { echo "ERR: --probe needs an address" >&2; exit 2; }
		a="$2"
		if ssh_probe "$a"; then
			[ "$emit" = ssh ] && echo "root@$a" || echo "$a"
			exit 0
		fi
		echo "ERR: $a does not accept SSH" >&2
		exit 1
		;;
esac

found_ip=""
found_how=""

try() {  # try <ip> <label>
	[ -n "$found_ip" ] && return 0
	[ -n "$1" ] || return 0
	if ssh_probe "$1"; then
		found_ip="$1"
		found_how="$2"
	fi
}

# pinned_candidates -> "<prefix>.37", "<prefix>.38", "<prefix>.39" for every
# plausible /24 the board
# could be on, one per line.  Sources, cheapest first:
#
#   1. our own default route: the source address of that route IS the subnet
#      the board is reachable on (this is the common case, costs no traffic)
#   2. every interface address we hold on a /24 -- catches the case where the
#      board is multi-homed (wired + WiFi at once)
#   3. the hotspot subnets we know about, as a guess when we are routing
#      through a different NIC than the one the board sits behind
#
# Windows note: `ip route` is not available here, so this uses `ipconfig`
# output through `route print` semantics.  Both `ip` (Git Bash on Windows)
# and BusyBox `ip` print the same address lines we need, so one parser works.
pinned_candidates() {
	{
		# (1)+(2): every IPv4 address this host holds
		ip -4 -o addr show 2>/dev/null | awk '{print $4}' \
			| sed 's#/.*##' | awk -F. 'NF==4{print $1"."$2"."$3}'
		# Windows fallback: ipconfig lists "IPv4 Address . . . : x.x.x.x"
		if command -v ipconfig >/dev/null 2>&1; then
			ipconfig 2>/dev/null | tr -d '\r' \
				| awk -F': ' '/IPv4/{gsub(/ /,"",$2); print $2}' \
				| awk -F. 'NF==4{print $1"."$2"."$3}'
		fi
		# (3): known hotspot subnets, only useful as a guess
		echo "192.168.137"
		echo "192.168.31"
	} | sort -u | while read -r p; do
		[ -n "$p" ] || continue
		# Skip obviously useless prefixes.
		case "$p" in
		127.0.0|0.0.0|255.255.255) continue ;;
		esac
		k=0
		while [ "$k" -le "$PIN_FALLBACK" ]; do
			echo "$p.$((PIN_LAST + k))"
			k=$((k + 1))
		done
	done
}

# ---- 1. explicit ------------------------------------------------------------
if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
	try "$1" "argument"
   : "${BOARD_IP:=}"
fi
if [ -z "$found_ip" ] && [ -n "${BOARD_IP:-}" ]; then
	try "$BOARD_IP" "BOARD_IP env"
fi
if [ -z "$found_ip" ]; then
	alias_ip=$(ssh -G rpi4b 2>/dev/null | awk '$1=="hostname"{print $2; exit}')
	[ -n "$alias_ip" ] && try "$alias_ip" "ssh alias rpi4b"
fi

# ---- 2. wired: static br-lan, immune to DHCP --------------------------------
try "$WIRED_IP" "wired br-lan (static)"

# ---- 3. pinned alias: <subnet>.37 on any subnet we can find ----------------
# Candidates come from three sources, cheapest first:
#   a. the default route's interface address (that IS the current subnet)
#   b. every 192.168.x.1 gateway we are attached to
#   c. the known hotspots, as a last guess
if [ -z "$found_ip" ]; then
	for base in $(pinned_candidates); do
		try "$base" "pinned alias .$PIN_LAST"
		[ -n "$found_ip" ] && break
	done
fi

# ---- 4. mDNS ---------------------------------------------------------------
# Windows is the awkward case: `nslookup` sends a plain DNS query to its
# configured resolver (here 192.168.20.12, the corporate DNS), which knows
# nothing about .local -- verified: it returns NXDOMAIN.  Only the OS mDNS
# resolver (Dnscache, reached through the Win32 API) knows about Bonjour/mDNS.
# So try, in order: getent (Linux/macOS), PowerShell's Resolve-DnsName
# (Windows), then a plain ping and read the address back out of its banner,
# which works on every platform because ping itself uses the OS resolver.
mdns_ip=""
if [ -z "$found_ip" ]; then
	if command -v getent >/dev/null 2>&1; then
		mdns_ip=$(getent hosts "$MDNS_HOST" 2>/dev/null | awk '{print $1; exit}')
	fi
	if [ -z "$mdns_ip" ] && command -v powershell >/dev/null 2>&1; then
		mdns_ip=$(powershell -NoProfile -NonInteractive -Command \
			"(Resolve-DnsName -Name '$MDNS_HOST' -Type A -ErrorAction SilentlyContinue |
			  Where-Object { \$_.IPAddress -match '^\d+\.\d+\.\d+\.\d+$' } |
			  Select-Object -First 1).IPAddress" 2>/dev/null | tr -d '\r')
	fi
	if [ -z "$mdns_ip" ]; then
		# ping prints either "Pinging HOST [1.2.3.4]" (en) or
		# "正在 Ping HOST [1.2.3.4]" (zh).  Grab the first bracketed IPv4.
		mdns_ip=$(ping -c 1 -W 2 "$MDNS_HOST" 2>/dev/null | tr -d '\r' \
			| grep -oE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' \
			| grep -v '^127\.' | head -1)
	fi
	# Reject anything that is not a routable IPv4 (avahi also registers IPv6,
	# and link-local / ULA answers are useless for `ssh`).
	case "$mdns_ip" in
	""|[!0-9]*|fe80*|fdb4*|127.*) mdns_ip="" ;;
	esac
	[ -n "$mdns_ip" ] && try "$mdns_ip" "mDNS $MDNS_HOST"
fi

# ---- 5. ARP cache, full MAC ------------------------------------------------
if [ -z "$found_ip" ]; then
	arp_hit=$(arp -a 2>/dev/null | tr -d '\r' \
		| grep -oE '\b[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}[[:space:]]+[0-9a-fA-F:-]{11,17}' \
		| tr -d '-' | tr 'A-F' 'a-f' | tr -s ' ' \
		| awk -v m="$STA_MAC" '$2==m{print $1; exit}')
	[ -n "$arp_hit" ] && try "$arp_hit" "ARP cache (full STA MAC)"
fi

# ---- 6. ping sweep to repopulate ARP, then look again ----------------------
if [ -z "$found_ip" ]; then
	# Sweep every /24 we might be attached to.  `$POOL` used to be a single
	# hard-coded 192.168.137; that fails outright once the board joins any
	# other hotspot, which is the whole point of this script.
	# Strip the last octet with parameter expansion, NOT sed: `sed "s#.$PIN_LAST##"`
	# treats "." as a wildcard, so a prefix that itself contains "37"
	# (192.168.137!) gets mangled into "192.168..37" and the sweep silently
	# targets a nonexistent network.  Verified the hard way.
	for pfx in $( { pinned_candidates | awk -F. 'NF==4{print $1"."$2"."$3}' | sort -u; } ); do
		i=1
		while [ "$i" -le 254 ]; do
			# -n 1 on Windows ping, -c 1 elsewhere; both can be spammed in
			# parallel, and we only need the ARP side-effect.
			ping -c 1 -W 1 "$pfx.$i" >/dev/null 2>&1 &
			i=$((i + 1))
		done
		wait
	done
	sleep 1
	# One pass over the whole ARP table; the full-MAC match identifies the
	# board regardless of which subnet the sweep touched.
	arp_hit=$(arp -a 2>/dev/null | tr -d '\r' \
		| grep -oE '\b[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}[[:space:]]+[0-9a-fA-F:-]{11,17}' \
		| tr -d '-' | tr 'A-F' 'a-f' | tr -s ' ' \
		| awk -v m="$STA_MAC" '$2==m{print $1; exit}')
	[ -n "$arp_hit" ] && try "$arp_hit" "ping sweep + ARP"
fi

if [ -z "$found_ip" ]; then
	{
		echo "NOT FOUND. Tried, in order:"
		echo "  1. explicit argument / BOARD_IP / ssh alias rpi4b"
		echo "  2. wired   $WIRED_IP          (plug an Ethernet cable into the RPi4B)"
		echo "  3. pinned  <subnet>.$PIN_LAST .. <subnet>.$((PIN_LAST + PIN_FALLBACK))   (wifi-sta-failover alias)"
		echo "  4. mDNS    $MDNS_HOST"
		echo "  5. ARP cache for $STA_MAC"
		echo "  6. ping sweep of every local /24 + ARP by full MAC"
		echo
		echo "If the board is powered but unreachable:"
		echo "  * serial console: GPIO14/15 (ttyS0) 115200 8N1"
		echo "  * rescue disk:    pull the SD card, boot the USB rescue image"
	} >&2
	exit 1
fi

[ "$verbose" -eq 1 ] && printf '%s\t%s\n' "$found_ip" "$found_how" && exit 0
[ "$emit" = ssh ] && echo "root@$found_ip" || echo "$found_ip"
exit 0
