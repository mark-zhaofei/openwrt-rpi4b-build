#!/bin/sh
# Shared logic for the USB WiFi dongles on this RPi4B build.
#
# SOURCED BY:
#   /etc/hotplug.d/usb/40-usb-wifi        (USB add/remove  -> load/unload driver)
#   /etc/hotplug.d/ieee80211/40-usb-wifi  (wiphy registered -> (re)write radio)
#   /etc/uci-defaults/40-mt7612u-ap       (boot-time reconcile)
#
# ---------------------------------------------------------------------------
# WHY NO USB TOPOLOGY NAME IS EVER STORED AS PERSISTENT STATE
# ---------------------------------------------------------------------------
# A topology name (`2-2`, `1-1.3`, ...) is derived from the socket the dongle
# sits in. Move it one port over and the name changes. If that string is written
# into uci once and never refreshed, the AP silently stops coming up after the
# next replug.
#
# The fix is not "find a more stable key than path" -- it is to stop treating
# the path as state at all:
#
#   * every kernel uevent recomputes the *current* path from sysfs,
#   * writes that current value into uci,
#   * and reloads.
#
# The config becomes a function of the present topology instead of a record of
# the topology at first boot. Unplug -> radio disabled; replug in any socket ->
# radio repopulated with the new path and re-enabled.
#
# The value comes from `iwinfo nl80211 path <phy>`, because that is exactly what
# netifd computes itself. In /lib/netifd/wireless/mac80211.sh, find_phy() does
#     path="$(iwinfo nl80211 path "$phy")"
# in its macaddr branch, and on this board the same command reverse-maps phy0 to
#     platform/soc/fe300000.mmcnr/mmc_host/mmc1/mmc1:0001/mmc1:0001:1
# which is byte-identical to the `option path` already in /etc/config/wireless.
# Do NOT hand-build "usb$topology": iwinfo is authoritative and the two strings
# are not guaranteed to agree (multi-phy-per-device cases append "+N").
#
# ---------------------------------------------------------------------------
# WHY MT7601U NEEDS new_id AND MT7612U DOES NOT
# ---------------------------------------------------------------------------
# Measured on both dongles:
#     0e8d:7612  present in mt76x2u_device_table[]  -> usb core auto-binds
#                (mediatek/mt76/mt76x2/usb.c, line 16 of the table)
#     0e8d:760c  ABSENT from mt7601u_device_table[] -> never probed
#                (mediatek/mt7601u/usb.c lists only 0e8d:760a / 760b; the 760c
#                 entry there is 148f:760c, a different vendor id)
# An unlisted VID:PID gets no driver, so no wiphy appears and `wifi config`
# cannot help. THE PROPER FIX IS A SOURCE PATCH, and this firmware carries one:
#   patches/mac80211/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch
# which build.yml drops into package/kernel/mac80211/patches/mt7601u/ and then
# verifies against the extracted backports source. With that in place the id is
# part of the driver's static table and binding happens on enumeration, exactly
# like the listed devices.
#
# The `new_id` write below is therefore a FALLBACK, not the primary mechanism.
# It is idempotent (EEXIST when already known) and it matters only for a board
# still running an image built before the patch. Do not delete it thinking the
# patch made it redundant -- the patch only helps images that contain it.
#
# Binding MT7601U still does not make it an AP. Its driver declares
#     wiphy->interface_modes = BIT(NL80211_IFTYPE_STATION)   (mt7601u/init.c:612)
# with no AP bit and no iface_combinations. It is registered as a station-only
# radio so it shows up in LuCI/iw as a spare uplink -- no BSS is built on it.
# ---------------------------------------------------------------------------

USB_WIFI_AP_SSID="${USB_WIFI_AP_SSID:-OpenWrt-USB-AP}"
USB_WIFI_AP_KEY="${USB_WIFI_AP_KEY:-openwrt2026}"
USB_WIFI_AP_CHANNEL="${USB_WIFI_AP_CHANNEL:-6}"

USB_WIFI_LOG_TAG='usb-wifi'
USB_WIFI_VID=0e8d
USB_WIFI_PID_AP=7612
USB_WIFI_PID_STA=760c
USB_WIFI_SEC_AP=radio_mt76x2u
USB_WIFI_IF_AP=ap_usbwifi
USB_WIFI_SEC_STA=radio_mt7601u

uw_log() {
	logger -t "$USB_WIFI_LOG_TAG" "$*" 2>/dev/null
	echo "$USB_WIFI_LOG_TAG: $*" >&2
}

# ---------------------------------------------------------------- discovery
# Walk *up* from a sysfs node to the usb_device level. /sys/class/ieee80211/
# <phy>/device resolves to the usb *interface* (e.g. .../2-2/2-2:1.0), which has
# no idVendor -- checking only one level up would always fail.
uw_usbdev_of_node() {
	local d n
	[ -n "$1" ] || return 1
	d=$(readlink -f "$1" 2>/dev/null) || return 1
	[ -n "$d" ] || return 1
	while [ "$d" != "/" ]; do
		if [ -e "$d/idVendor" ] && [ -e "$d/idProduct" ]; then
			echo "$d"
			return 0
		fi
		n=$(dirname "$d")
		[ "$n" = "$d" ] && break
		d="$n"
	done
	return 1
}

uw_phy_vidpid() {
	local d
	d=$(uw_usbdev_of_node "/sys/class/ieee80211/$1/device") || return 1
	printf '%s:%s\n' "$(cat "$d/idVendor" 2>/dev/null)" \
			  "$(cat "$d/idProduct" 2>/dev/null)"
}

# `option path` value for a phy, as netifd itself computes it.
uw_phy_path() {
	iwinfo nl80211 path "$1" 2>/dev/null
}

# phy names backed by vid:pid, one per line.
uw_phys_for_vidpid() {
	local want="$1" p d
	for p in /sys/class/ieee80211/*; do
		[ -e "$p" ] || continue
		d=$(uw_usbdev_of_node "$p/device") || continue
		[ "$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)" = "$want" ] \
			&& basename "$p"
	done
	return 0
}

# Does the *device* exist in the tree at all, regardless of whether a phy has
# been created yet? This separates "unplugged" from "plugged in, probe pending"
# -- a distinction that matters, because treating a mid-probe gap as unplug
# makes the radio flap on every replug.
uw_device_present() {
	local want="$1" d
	for d in /sys/bus/usb/devices/*; do
		[ -e "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)" = "$want" ] \
			&& return 0
	done
	return 1
}

# ------------------------------------------------------------ driver loading
uw_driver_for() {
	case "$1" in
	0e8d:7612|0e8d:7632|0b05:1833|0b05:17eb|0b05:180b|057c:8503|7392:b711|\
	2c4e:0103|0846:9053|045e:02e6|045e:02fe) echo mt76x2u ;;
	0e8d:760c|0e8d:760a|0e8d:760b|148f:7601|148f:760a|148f:760b|148f:760c|\
	148f:760d|0b05:17d3|13d3:3431|13d3:3434|2001:3d04|2717:4106|2955:0001|\
	2955:1001|2955:1003|2a5f:1000|7392:7710) echo mt7601u ;;
	esac
	return 1
}

uw_ensure_driver() {
	local vidpid="$1" mod
	mod=$(uw_driver_for "$vidpid") || return 1

	if ! lsmod 2>/dev/null | grep -q "^${mod} "; then
		modprobe "$mod" 2>/dev/null || {
			uw_log "modprobe $mod failed -- kmod-$mod not in this firmware"
			return 1
		}
		uw_log "modprobe $mod"
	fi

	case "$vidpid" in
	0e8d:760c)
		# The firmware now ships a patched mt7601u table
		# (patches/mac80211/002-wifi-mt7601u-add-usb-id-0e8d-760c.patch),
		# so on this build the id is already known and writing it again just
		# returns EEXIST. It is kept as a fallback because it costs nothing
		# and it rescues a board still running an image built before the
		# patch -- there the dongle would otherwise stay dark forever.
		# new_id also rescans connected devices, which covers the case where
		# the dongle was already plugged in when the module loaded.
		local nd="/sys/bus/usb/drivers/${mod}/new_id"
		if [ -w "$nd" ]; then
			echo "${USB_WIFI_VID} ${USB_WIFI_PID_STA}" > "$nd" 2>/dev/null
			if uw_phys_for_vidpid "$vidpid" | grep -q .; then
				uw_log "new_id ${vidpid} accepted (unpatched kernel fallback)"
			fi
		fi
		;;
	esac
	return 0
}

# ------------------------------------------------------------------ uci I/O
uw_sec_exists() {
	uci -q get "wireless.$1" >/dev/null 2>&1
}

uw_ap_is_disabled() {
	[ "$(uci -q get "wireless.${USB_WIFI_SEC_AP}.disabled")" = '1' ]
}

uw_set_bool() { # uw_set_bool <section> <key> <0|1>
	# Deliberately NOT `uci -q set "wireless.$1.$2='$3'"`: when the quoting is
	# passed as one shell word, uci stores the quotes literally, so the value
	# becomes "'1'" and every later string comparison against "1" fails. Only
	# `uci batch` strips quotes. Two separate arguments avoid the whole issue.
	uci -q set "wireless.$1" "$2" "$3" 2>/dev/null
}

# Refresh uci so the radio points at the phy's *current* path. `path` is passed
# in by the caller, which always recomputed it from live sysfs.
uw_apply_ap_radio() {
	local phy="$1" path="$2" cur

	[ -n "$path" ] || return 1
	cur=$(uci -q get "wireless.${USB_WIFI_SEC_AP}.path")

	# Fast path: same port as last time and nothing was disabled meanwhile.
	# The disabled check matters -- after an unplug the section still exists
	# (we keep it, only flagged disabled), so "path unchanged + section exists"
	# alone would return early and never bring the AP back on replug.
	if [ "$cur" = "$path" ] && uw_sec_exists "$USB_WIFI_IF_AP" && ! uw_ap_is_disabled; then
		return 0
	fi

	uw_log "AP radio -> path=$path (was '${cur:-unset}')"
	uci -q batch <<EOF
set wireless.${USB_WIFI_SEC_AP}=wifi-device
set wireless.${USB_WIFI_SEC_AP}.type='mac80211'
set wireless.${USB_WIFI_SEC_AP}.path='${path}'
set wireless.${USB_WIFI_SEC_AP}.band='2g'
set wireless.${USB_WIFI_SEC_AP}.channel='${USB_WIFI_AP_CHANNEL}'
set wireless.${USB_WIFI_SEC_AP}.htmode='HT40'
set wireless.${USB_WIFI_SEC_AP}.country='CN'
set wireless.${USB_WIFI_SEC_AP}.disabled='0'
set wireless.${USB_WIFI_IF_AP}=wifi-iface
set wireless.${USB_WIFI_IF_AP}.device='${USB_WIFI_SEC_AP}'
set wireless.${USB_WIFI_IF_AP}.mode='ap'
set wireless.${USB_WIFI_IF_AP}.ssid='${USB_WIFI_AP_SSID}'
set wireless.${USB_WIFI_IF_AP}.encryption='psk2'
set wireless.${USB_WIFI_IF_AP}.key='${USB_WIFI_AP_KEY}'
set wireless.${USB_WIFI_IF_AP}.network='lan'
set wireless.${USB_WIFI_IF_AP}.isolate='0'
EOF
	uci -q commit wireless
	# reload, not restart: must not drop the STA uplink we are connected over.
	wifi reload 2>/dev/null || true
	return 0
}

uw_disable_ap_radio() {
	local why="$1"

	# Never create the section just to disable it. `uci set` on a missing
	# section creates an orphan wifi-device with only disabled=1 and no
	# type/path -- netifd then logs a bogus "Failed to locate phy" on every
	# reload, and LuCI shows a broken radio. Only disable what already exists
	# (i.e. the dongle was provisioned at some point and has since been pulled).
	uw_sec_exists "$USB_WIFI_SEC_AP" || return 0

	uw_ap_is_disabled && return 0
	uw_log "AP radio disabled: $why"
	uw_set_bool "$USB_WIFI_SEC_AP" disabled 1 || return 0
	uw_sec_exists "$USB_WIFI_IF_AP" && uw_set_bool "$USB_WIFI_IF_AP" disabled 1
	uci -q commit wireless 2>/dev/null || true
	wifi reload 2>/dev/null || true
	return 0
}

uw_apply_sta_radio() {
	local phy="$1" path="$2" cur
	[ -n "$path" ] || return 1
	cur=$(uci -q get "wireless.${USB_WIFI_SEC_STA}.path")
	[ "$cur" = "$path" ] && return 0

	uw_log "STA-only radio -> path=$path (was '${cur:-unset}')"
	uci -q batch <<EOF
set wireless.${USB_WIFI_SEC_STA}=wifi-device
set wireless.${USB_WIFI_SEC_STA}.type='mac80211'
set wireless.${USB_WIFI_SEC_STA}.path='${path}'
set wireless.${USB_WIFI_SEC_STA}.band='2g'
set wireless.${USB_WIFI_SEC_STA}.channel='${USB_WIFI_AP_CHANNEL}'
set wireless.${USB_WIFI_SEC_STA}.htmode='HT20'
set wireless.${USB_WIFI_SEC_STA}.country='CN'
set wireless.${USB_WIFI_SEC_STA}.disabled='0'
EOF
	uci -q commit wireless
	wifi reload 2>/dev/null || true
	return 0
}

# ------------------------------------------------------------------- reconcile
# Converge the whole state against what is physically present now. Called from
# every uevent and from the boot fallback, so a missed event (or a cold boot
# where modules arrive before/after the dongles) still ends up correct.
uw_reconcile() {
	local src="${1:-reconcile}" d vidpid phy path found_ap=0 found_sta=0

	# 1. bind drivers for anything supported that is plugged in
	for d in /sys/bus/usb/devices/*; do
		[ -e "$d/idVendor" ] || continue
		vidpid="$(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null)"
		case "$vidpid" in
		$USB_WIFI_VID:$USB_WIFI_PID_AP|$USB_WIFI_VID:$USB_WIFI_PID_STA)
			uw_ensure_driver "$vidpid" ;;
		esac
	done

	# 2. MT7612U -> AP (path recomputed from the live phy, never remembered)
	for phy in $(uw_phys_for_vidpid "$USB_WIFI_VID:$USB_WIFI_PID_AP"); do
		path=$(uw_phy_path "$phy")
		if [ -n "$path" ]; then
			uw_apply_ap_radio "$phy" "$path"
			uw_log "$src: MT7612U $phy ($path) -> AP '${USB_WIFI_AP_SSID}'"
			found_ap=1
		fi
		break
	done

	if [ "$found_ap" = 0 ]; then
		if uw_device_present "$USB_WIFI_VID:$USB_WIFI_PID_AP"; then
			# plugged in but no wiphy yet: driver probing, or it failed.
			uw_log "$src: MT7612U present but no phy yet (probe pending/missing kmod)"
		else
			uw_disable_ap_radio "$src: MT7612U unplugged"
		fi
	fi

	# 3. MT7601U -> station-only radio; never an AP (BIT(STATION) only)
	for phy in $(uw_phys_for_vidpid "$USB_WIFI_VID:$USB_WIFI_PID_STA"); do
		path=$(uw_phy_path "$phy")
		if [ -n "$path" ]; then
			uw_apply_sta_radio "$phy" "$path"
			uw_log "$src: MT7601U $phy ($path) -> station-only radio"
			found_sta=1
		fi
		break
	done
	[ "$found_sta" = 0 ] && \
		uw_device_present "$USB_WIFI_VID:$USB_WIFI_PID_STA" && \
		uw_log "$src: MT7601U present but no phy yet (probe pending/new_id not applied)"

	return 0
}
