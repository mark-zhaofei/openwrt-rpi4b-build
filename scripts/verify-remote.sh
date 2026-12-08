#!/bin/sh
#
# Resolve the board's current address, then run verify.sh on it.
#
# Why this wrapper exists: the board gets its address over WiFi DHCP, and it
# has already moved three times (.35 -> .60 -> .135 -> .9). A hard-coded IP in
# ~/.ssh/config turns "board is fine" into "I cannot reach the board". So
# resolve by MAC first, and only fall back to the configured alias.
#
# ⚠ MAC prefix: this file used to claim the STA prefix was DE-A6-32 and that
# DC-A6-32 was eth0. That was WRONG, and the mistake was copied into six other
# files. Measured on the board (2026-12-08):
#     phy0-sta0 (WiFi STA) link/ether dc:a6:32:92:33:7e
#     eth0                 link/ether dc:a6:32:92:33:7c
#     br-lan               link/ether dc:a6:32:92:33:7c
# Both use the SAME prefix DC-A6-32 and differ only in the last byte, so a
# prefix match cannot tell them apart at all. The match below therefore uses
# the FULL address. That also stays correct now that the build pins the STA
# MAC via macaddr in /etc/uci-defaults/99-wifi-apsta.
#
# Usage (run on the PC, not on the board):
#     sh scripts/verify-remote.sh                    # auto-discover
#     sh scripts/verify-remote.sh <ip>               # force an address
#     KEEP_REPORT=1 sh scripts/verify-remote.sh      # save to reports/
#     KEEP_REPORT=report.txt sh scripts/verify-remote.sh   # save to a named file
#
# Exit codes are those of verify.sh (0/1/2/3). If the board cannot be reached
# at all this exits 1, the same code as "remote channel failed", because
# being unable to reach the board IS a remote-channel failure.

set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# repo root, for writing reports/ -- normalised so the path printed back to the
# user does not contain "scripts/../reports".
ROOT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
# Full MAC, bare lowercase hex (arp_entries() strips the separators). Using the
# full address is deliberate: DC-A6-32 is shared by eth0 (.7c) and the STA
# (.7e), so a prefix match is ambiguous.
STA_MAC="dca63292337e"
POOL="192.168.137"

# arp_entries -> "IP MAC" lines from the local ARP cache, MAC as bare hex.
# `arp -a` output is localised (Chinese Windows prints a header line), so
# match on the address + MAC pattern rather than on column positions.
#
# The broadcast entry (192.168.137.255 / ffffffffffff) must never win: with a
# full-MAC comparison that is automatic, but the "[0-9a-fA-F:-]{11,17}" grab
# still lets it through, hence the explicit full-address equality test.
arp_entries() {
	arp -a 2>/dev/null | tr -d '\r' \
		| grep -oE "$POOL\.[0-9]+[[:space:]]+[0-9a-fA-F:-]{11,17}" \
		| tr -d '-' | tr 'A-F' 'a-f' | tr -s ' '
}

# ---------------------------------------------------------------- resolve

BOARD_IP=""
HOW=""

if [ $# -ge 1 ] && [ -n "$1" ]; then
	BOARD_IP="$1"
	HOW="argument"
else
	# 1. ARP cache by full STA MAC (fastest, no traffic)
	hit=$(arp_entries | awk -v m="$STA_MAC" '$2 == m {print $1; exit}')
	if [ -n "$hit" ]; then
		BOARD_IP="$hit"
		HOW="arp ($STA_MAC)"
	fi

	# 2. configured alias, if it still answers
	if [ -z "$BOARD_IP" ] && ssh -o BatchMode=yes -o ConnectTimeout=6 \
		rpi4b true >/dev/null 2>&1; then
		BOARD_IP=$(ssh -G rpi4b 2>/dev/null | awk '$1=="hostname"{print $2; exit}')
		HOW="ssh alias rpi4b"
	fi

	# 3. ping sweep to repopulate the ARP cache, then look again.
	#    Deliberately does NOT try SSH on every host: 254 SSH handshakes
	#    take minutes and trip fail2ban-style lockouts. A sweep only needs
	#    the ARP entry, and the full-MAC match identifies the board.
	if [ -z "$BOARD_IP" ]; then
		i=1
		while [ "$i" -le 254 ]; do
			ping -c 1 -W 1 "$POOL.$i" >/dev/null 2>&1 &
			i=$((i + 1))
		done
		wait
		sleep 1
		hit=$(arp_entries | awk -v m="$STA_MAC" '$2 == m {print $1; exit}')
		[ -n "$hit" ] && { BOARD_IP="$hit"; HOW="ping sweep + arp"; }
	fi
fi

if [ -z "$BOARD_IP" ]; then
	echo "ERROR: cannot find the board on $POOL.0/24." >&2
	echo "  * the PC side of the hotspot should be $POOL.1 -- check it is up" >&2
	echo "  * if the board just booted, DHCP may still be in progress" >&2
	echo "  * serial console GPIO14/15 (ttyS0) 115200 8N1 is the rescue path" >&2
	exit 1
fi

echo "board: $BOARD_IP   (resolved via $HOW)"

if ! ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$BOARD_IP" true 2>/dev/null; then
	echo "ERROR: $BOARD_IP answers but SSH does not. Board is up, channel is broken." >&2
	exit 1
fi

# ----------------------------------------------------------------- verify
# Redirect to a file rather than piping: a pipe replaces the exit status with
# that of grep/head, silently turning a FAIL into a success.
#
# The temp file is created under the repo (not mktemp's default) because
# mktemp on Git Bash/Windows hands back a path with a drive prefix, and the
# sandbox refuses to delete those. Keeping it repo-local is also handy when a
# run dies halfway and you want to see what the board actually printed.

mkdir -p "$ROOT_DIR/.tmp"
OUT="$ROOT_DIR/.tmp/verify-out.$$"
ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$BOARD_IP" 'sh -s' \
	< "$SCRIPT_DIR/verify.sh" > "$OUT" 2>&1
RC=$?

cat "$OUT"

if [ -n "${KEEP_REPORT:-}" ]; then
	# KEEP_REPORT=1 used to be taken literally as a filename, so the report
	# landed in a file called "1" in the current directory -- easy to miss and
	# impossible to tell apart from a typo. Treat the boolean-ish values as
	# "save under reports/" and anything else as an explicit path.
	case "$KEEP_REPORT" in
	1|true|yes|on)
		mkdir -p "$ROOT_DIR/reports"
		DEST="$ROOT_DIR/reports/verify-$(date +%Y%m%d-%H%M%S).txt"
		;;
	*)
		DEST="$KEEP_REPORT"
		;;
	esac
	mkdir -p "$(dirname "$DEST")" 2>/dev/null || true
	if cp "$OUT" "$DEST" 2>/dev/null; then
		echo "report saved to $DEST"
		rm -f "$OUT"
	else
		echo "WARNING: could not save the report to $DEST (kept at $OUT)" >&2
	fi
else
	rm -f "$OUT"
fi

exit $RC
