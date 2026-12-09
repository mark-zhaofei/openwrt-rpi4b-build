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
STA_HINT="192.168.137.37"
MDNS_HOST="OpenWRT-RPi4B.local"
# Bare lowercase hex, no separators.  Full address on purpose: eth0 is
# ...:7c and the STA is ...:7e, so the DC-A6-32 prefix is ambiguous.
STA_MAC="dca63292337e"
POOL="192.168.137"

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

# ---- 3. STA requested-IP hint ----------------------------------------------
try "$STA_HINT" "STA ipaddr hint"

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
		| grep -oE "$POOL\.[0-9]+[[:space:]]+[0-9a-fA-F:-]{11,17}" \
		| tr -d '-' | tr 'A-F' 'a-f' | tr -s ' ' \
		| awk -v m="$STA_MAC" '$2==m{print $1; exit}')
	[ -n "$arp_hit" ] && try "$arp_hit" "ARP cache (full STA MAC)"
fi

# ---- 6. ping sweep to repopulate ARP, then look again ----------------------
if [ -z "$found_ip" ]; then
	i=1
	while [ "$i" -le 254 ]; do
		# -n 1 on Windows ping, -c 1 elsewhere; both are fine to spam in
		# parallel, and we only need the ARP side-effect.
		ping -c 1 -W 1 "$POOL.$i" >/dev/null 2>&1 &
		i=$((i + 1))
	done
	wait
	sleep 1
	arp_hit=$(arp -a 2>/dev/null | tr -d '\r' \
		| grep -oE "$POOL\.[0-9]+[[:space:]]+[0-9a-fA-F:-]{11,17}" \
		| tr -d '-' | tr 'A-F' 'a-f' | tr -s ' ' \
		| awk -v m="$STA_MAC" '$2==m{print $1; exit}')
	[ -n "$arp_hit" ] && try "$arp_hit" "ping sweep + ARP"
fi

if [ -z "$found_ip" ]; then
	{
		echo "NOT FOUND. Tried, in order:"
		echo "  1. explicit argument / BOARD_IP / ssh alias rpi4b"
		echo "  2. wired   $WIRED_IP          (plug an Ethernet cable into the RPi4B)"
		echo "  3. STA hint $STA_HINT        (network.wwan.ipaddr)"
		echo "  4. mDNS    $MDNS_HOST"
		echo "  5. ARP cache for $STA_MAC"
		echo "  6. ping sweep of $POOL.0/24"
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
