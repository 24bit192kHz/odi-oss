#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# Bring up management networking: br0 over eth0, carrying the LAN address.
# Without it dropbear and telnetd listen on a stick with no routable
# interface, and a good boot looks the same as a panic from outside.
#
# br0, not the address straight on eth0, because that is the configuration the
# stock image runs on this hardware. If any bridge step fails we fall back to
# eth0: being reachable beats matching the stock layout.
#
# The address is READ, not baked in. /var/config is the jffs2 partition that
# fwu.sh never writes, so each stick keeps its value across a reflash (one
# line answers on 192.168.1.1, another on 192.168.0.1). /etc/config/lan-ip overrides.
#
# No `set -e`: this runs from rcS as sysinit, which completes BEFORE init
# starts any shell, so a failed step must not abort the boot.
#
#     network.sh            the boot bring-up: SerDes (host-serdes.sh boot),
#                           MAC, br0, the addresses
#     network.sh addr       re-apply only the addresses, live: the primary
#                           (LAN_IP_ADDR/LAN_SUBNET, or /etc/config/lan-ip) and
#                           the second one (LAN_ENABLE_IP2, LAN_IP_ADDR2,
#                           LAN_SUBNET2). No link, MAC or SerDes is touched.
#     network.sh addr -n    say what `addr` would change, change nothing
#     network.sh vlan       re-apply only the management VLAN (MGMT_VLAN,
#                           MGMT_VLAN_ADDR, below), live; `addr` applies it too
#     network.sh vlan -n    say what `vlan` would change, change nothing
#     network.sh vlan-status  say whether the management VLAN is on, off, or
#                           suspended because the OLT uses its VID for a
#                           service
#     network.sh primary    print "ADDR MASK" of the address the primary device
#                           holds now, for mgmt-addr.sh; exit 1 when it has none
#     network.sh configured live check: exit 0 only if the address rcS's
#                           confirm_watchdog needs is BOTH a configured one
#                           (not the DEF_IP guess) AND actually applied right
#                           now on br0 (or eth0, if the bridge path failed).
#                           No flag file written at boot to trust later --
#                           recomputes the same IP this boot would have
#                           applied and reads it straight off the interface.
#
# `addr` is what /etc/scripts/apply runs after the web UI saves one of those
# keys, so they take effect without a reboot. Moving the primary moves every
# way in; the second address is the one to reach the stick on meanwhile.
#
# Static routes (LAN_ROUTES, an odi-only key in /etc/config/odi.conf, docs/
# SETTINGS.md): up to 8 "DEST via GW" entries, DEST `default` or a.b.c.d/len,
# GW inside the primary subnet, the second one, or the network of
# MGMT_VLAN_ADDR while the management VLAN is configured (MGMT_VLAN 2 to 4094
# and a valid MGMT_VLAN_ADDR, whether or not the VLAN is up right now). Both
# the boot and `addr` install them on the device that carries the primary
# address, after the addresses, with `ip route replace ... proto static`, and
# only after flushing the routes of `proto static` on that device: the routes
# the stick owns are exactly those. A route whose GW is on the management VLAN
# goes on the VLAN device (mgmt) instead, the same way, once the VLAN device
# is up: `vlan` re-applies those too, and a route is skipped, with one line,
# while the VLAN is off (refused, suspended at boot, no device) without
# touching the others. Anything malformed, a duplicate DEST, more than 8
# entries or a GW outside the subnets (the VLAN network counts only while it
# is configured) turns the whole key off, with one line saying why (an address
# trial refuses it instead, so a typo is never stored).
# A safe-mode boot does not apply them: the rescue address is the way in.
#
# An address trial (mgmt-addr.sh, docs/TOOLS.md) changes those addresses
# without storing them: while its file, /var/run/mgmt-addr.trial, exists,
# `addr` reads the five keys LAN_IP_ADDR, LAN_SUBNET, LAN_ENABLE_IP2,
# LAN_IP_ADDR2 and LAN_SUBNET2, and LAN_ROUTES, from it instead of the store, and keeps the
# address the primary had before on its own alias (br0:4), so the way in that
# worked stays up until the trial ends. The file is in /var/run, so a reboot
# ends the trial and the boot, which never reads it, comes up on the store.
set -u

MODE=${1:-boot}
DRY=0
case "$MODE" in
boot) ;;
addr|vlan) [ "${2:-}" = -n ] && DRY=1 ;;
vlan-status) ;;
configured) ;;
primary) ;;
*)    echo "usage: $0 [boot|addr [-n]|vlan [-n]|vlan-status|configured|primary]" >&2; exit 1 ;;
esac

CONF=${CONF:-/var/config/lastgood.xml}
HSCONF=${HSCONF:-/var/config/lastgood_hs.xml}
OVERRIDE=${OVERRIDE:-/etc/config/lan-ip}
IF=${IF:-eth0}
BR=${BR:-br0}
IFCONFIG=${IFCONFIG:-/sbin/ifconfig}
SYSNET=${SYSNET:-/sys/class/net}
# The second address is an alias of the device carrying the first, br0:2.
IP2_ALIAS=${IP2_ALIAS:-2}
# The previous primary address, kept while an address trial runs, as br0:4.
TRIAL_ALIAS=${TRIAL_ALIAS:-4}
TRIAL=${TRIAL:-/var/run/mgmt-addr.trial}
ODI_CONF=${ODI_CONF:-/etc/config/odi.conf}
IPROUTE=${IPROUTE:-/sbin/ip}
TIMEOUT=${TIMEOUT:-timeout}
IP_S=${IP_S:-5}                 # one ip call
ROUTES_MAX=8
TRIAL_KEYS=" LAN_IP_ADDR LAN_SUBNET LAN_ENABLE_IP2 LAN_IP_ADDR2 LAN_SUBNET2 "
# Per-port devices the multi-LAN driver creates; eth0.2 is the host port.
HOSTIFS=${HOSTIFS:-eth0.2}

# Last resort only: the stock firmware default. Reaching this on a stick that
# keeps another address gives the wrong one, but a stick whose config
# partition will not read, or holds an address the kernel refuses, is already a
# bigger problem, and a wrong address is a symptom you can see with arping
# from the other end.
# No address at all is silence, which is the one outcome worth engineering out.
DEF_IP=192.168.1.1
DEF_MASK=255.255.255.0
# The rescue address of a safe-mode boot: link-local, on its own alias (br0:3),
# whatever LAN_ENABLE_IP2 and LAN_IP_ADDR2 say. Not the stock second default
# 192.168.100.1: that is a management address cable and fibre modems use, and
# a duplicate on the LAN breaks both devices. 169.254.0.0/16 is not routed or
# handed out by any router or DHCP server, and a host with no lease picks its
# own address in it, so a computer plugged in with no configuration reaches
# 169.254.1.1 as it is.
RESCUE_IP=${RESCUE_IP:-169.254.1.1}
RESCUE_MASK=${RESCUE_MASK:-255.255.0.0}
RESCUE_ALIAS=${RESCUE_ALIAS:-3}
SAFE_FLAG=${SAFE_FLAG:-/var/run/safe-mode}

lower() {
	echo "$1" | tr "[:upper:]" "[:lower:]"
}

# The five address keys come from the trial file while a trial runs (`addr`
# only: the boot and `configured` always read the store). The file lists all
# five, so an empty value there is a value, not an absent key.
xmlval() {
	if [ "$MODE" = addr ] && [ -s "$TRIAL" ]; then
		case $TRIAL_KEYS in
		*" $1 "*) sed -n "s/^$1=//p" "$TRIAL" 2>/dev/null | head -n 1; return 0 ;;
		esac
	fi
	[ -f "$CONF" ] || return 1
	sed -n "s/.*Name=\"$1\" Value=\"\([^\"]*\)\".*/\1/p" "$CONF" 2>/dev/null | head -n 1
}

IP=""
MASK=""
# Set once we know the address came from the config partition or
# /etc/config/lan-ip, never from DEF_IP. `network.sh configured` (below)
# is what rcS's confirm_watchdog calls, live, as one of the gates before it
# confirms the watchdog: a fallback address is not management, it is a
# guess nobody configured.
NET_CONFIGURED=1

if [ -s "$OVERRIDE" ]; then
	IP=$(head -n 1 "$OVERRIDE" 2>/dev/null)
	echo "network: address from $OVERRIDE"
fi

if [ -z "$IP" ]; then
	IP=$(xmlval LAN_IP_ADDR || true)
	MASK=$(xmlval LAN_SUBNET || true)
fi

# A usable host address: four numbers without leading zeros (busybox ifconfig
# reads 010 as octal), first one 1 to 223 and not 127. And a netmask: ones then
# zeros, /8 to /30. Both are what the kernel accepts on an interface, no more:
# a value it refuses used to leave the stick with no address at all, at every
# boot, from a partition a reflash does not touch. The web UI refuses them too
# (odi-ui types ipv4host and netmask); this is for a value written by hand.
valid_quad() {   # valid_quad A.B.C.D: sets Q1..Q4
	case $1 in
	"" | *[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	_ifs=$IFS
	IFS=.
	# shellcheck disable=SC2086 # split on the dots, on purpose
	set -- $1
	IFS=$_ifs
	[ $# -eq 4 ] || return 1
	for _o in "$1" "$2" "$3" "$4"; do
		case $_o in
		0 | [1-9] | [1-9][0-9] | 1[0-9][0-9] | 2[0-4][0-9] | 25[0-5]) ;;
		*) return 1 ;;
		esac
	done
	Q1=$1 Q2=$2 Q3=$3 Q4=$4
}
valid_ip() {
	valid_quad "$1" || return 1
	[ "$Q1" -ge 1 ] && [ "$Q1" -le 223 ] && [ "$Q1" -ne 127 ]
}
# valid_host IP MASK: valid_ip, and neither the network address nor the
# broadcast address of MASK (192.168.1.0 and 192.168.1.255 on /24): the kernel
# takes them, but nothing routes to them. MASK is valid_mask-clean. The odi-ui
# type ipv4host applies the same rule, so the web UI and this script accept
# and refuse the same values.
valid_host() {
	valid_ip "$1" || return 1
	_a=$Q1 _b=$Q2 _c=$Q3 _d=$Q4
	valid_quad "$2" || return 1
	_net=1 _bc=1
	for _p in "$_a $Q1" "$_b $Q2" "$_c $Q3" "$_d $Q4"; do
		# shellcheck disable=SC2086 # two numbers, on purpose
		set -- $_p
		_host=$(( $1 & (255 - $2) ))
		[ "$_host" -eq 0 ] || _net=0
		[ "$_host" -eq $(( 255 - $2 )) ] || _bc=0
	done
	[ "$_net" = 0 ] && [ "$_bc" = 0 ]
}
valid_mask() {
	valid_quad "$1" || return 1
	[ "$Q1" = 255 ] || return 1
	_zeros=0
	for _o in "$Q2" "$Q3" "$Q4"; do
		if [ "$_zeros" = 1 ]; then
			[ "$_o" = 0 ] || return 1
			continue
		fi
		case $_o in
		255) ;;
		0 | 128 | 192 | 224 | 240 | 248 | 252 | 254) _zeros=1 ;;
		*) return 1 ;;
		esac
	done
	# Not /31 or /32: no host would be left.
	case $Q4 in
	254 | 255) return 1 ;;
	esac
	return 0
}

# BAD says why what the store holds cannot be used. The boot falls back to the
# stock default exactly as when the key is absent; `addr` changes nothing.
BAD=""
if [ -n "$IP" ] && ! valid_ip "$IP"; then
	BAD="$IP is not an address the kernel accepts"
elif [ -n "$IP" ] && [ -n "$MASK" ] && ! valid_mask "$MASK"; then
	BAD="$MASK is not a netmask the kernel accepts"
elif [ -n "$IP" ] && ! valid_host "$IP" "${MASK:-$DEF_MASK}"; then
	BAD="$IP is the network or broadcast address of ${MASK:-$DEF_MASK}"
fi
if [ -n "$BAD" ]; then
	echo "network: $BAD (LAN_IP_ADDR/LAN_SUBNET or $OVERRIDE), using the stock default $DEF_IP" >&2
	if [ "$MODE" = addr ]; then
		echo "network: nothing changed" >&2
		exit 1
	fi
	IP=""
	MASK=""
fi

if [ -z "$IP" ]; then
	IP=$DEF_IP
	# No address stored at all is a guess nobody configured, and a stick whose
	# partition did not read: rcS does not confirm the watchdog on it. A stored
	# value that was refused is different: the partition read fine, the stick
	# holds the documented fallback and is reachable on it, and not confirming
	# would reset it every two minutes instead, which only hides the address
	# it is trying to show. That one stays configured.
	if [ -z "$BAD" ]; then
		NET_CONFIGURED=0
		echo "network: no address in $CONF, falling back to $IP" >&2
	fi
fi
[ -n "$MASK" ] || MASK=$DEF_MASK

# The address a device holds now, as "ADDR MASK", or nothing.
addr_of() {
	$IFCONFIG "$1" 2>/dev/null |
		sed -n "s/.*inet addr:\([0-9.]*\).*Mask:\([0-9.]*\).*/\1 \2/p" | head -n 1
}

# The device that carries the primary address: br0 when the boot bridged,
# eth0 when it fell back to addressing it directly. The fallback can leave
# an empty br0 behind (brctl addbr worked, addif or the address did not), so
# that br0 exists does not decide it: br0 counts only when it holds an
# address, or when eth0 holds none either.
mgmt_dev() {
	if [ -d "$SYSNET/$BR" ] && { [ -n "$(addr_of "$BR")" ] || [ -z "$(addr_of "$IF")" ]; }; then
		echo "$BR"
	else
		echo "$IF"
	fi
}

# The second management address, on the alias of the device that carries the
# first. Off unless LAN_ENABLE_IP2 is 1, which is how both our sticks ship
# (0, with 192.168.100.1/24 stored); a fixed rescue address for when the
# primary is changed to one you cannot reach. Removing it is taking the alias
# down, which drops that address and nothing else.
# second_vals: en, ip2 and mask2 from the store (or the trial file), en forced
# to 0 when the second address is not usable. The route checks read them too,
# also in the `vlan` mode that never runs secondary.
second_vals() {
	en=$(xmlval LAN_ENABLE_IP2 || true)
	ip2=$(xmlval LAN_IP_ADDR2 || true)
	mask2=$(xmlval LAN_SUBNET2 || true)
	[ -n "$mask2" ] || mask2=$DEF_MASK
	SECOND_BAD=0
	if [ "$en" = 1 ] && { ! valid_mask "$mask2" || ! valid_host "$ip2" "$mask2"; }; then
		SECOND_BAD=1
		en=0
	fi
}

secondary() {   # secondary <dev>
	second_vals
	if [ "$SECOND_BAD" = 1 ]; then
		echo "network: LAN_IP_ADDR2/LAN_SUBNET2 are not usable (${ip2:-empty} ${mask2}), no second address" >&2
	fi
	alias=$1:$IP2_ALIAS
	cur2=$(addr_of "$alias")
	if [ "$en" = 1 ] && [ -n "$ip2" ] && [ "$ip2" != "$IP" ]; then
		if [ "$cur2" = "$ip2 $mask2" ]; then
			echo "network: $alias keeps $ip2 netmask $mask2"
		elif [ "$DRY" = 1 ]; then
			echo "network: would set $alias $ip2 netmask $mask2 (was ${cur2:-none})"
		else
			echo "network: $alias $ip2 netmask $mask2 (second address)"
			$IFCONFIG "$alias" "$ip2" netmask "$mask2" up 2>/dev/null ||
				echo "network: could not add the second address $ip2" >&2
		fi
	else
		[ "$en" = 1 ] && [ "$ip2" = "$IP" ] &&
			echo "network: LAN_IP_ADDR2 is the primary address, not adding it twice" >&2
		if [ -n "$cur2" ]; then
			if [ "$DRY" = 1 ]; then
				echo "network: would remove $alias ${cur2% *}"
			else
				echo "network: $alias ${cur2% *} removed (LAN_ENABLE_IP2 is not 1)"
				$IFCONFIG "$alias" down 2>/dev/null ||
					echo "network: could not remove the second address" >&2
			fi
		else
			echo "network: no second address"
		fi
	fi
}

# A safe-mode boot (safe-mode.sh) carries the rescue address on its own alias,
# whatever LAN_ENABLE_IP2 says and whatever the primary is. Nothing is moved
# and nothing stored; it is the way back into a stick whose primary address is
# wrong, when the second address was never switched on.
rescue() {   # rescue <dev>
	[ -f "$SAFE_FLAG" ] || return 0
	[ "$RESCUE_IP" != "$IP" ] || return 0
	[ "$(addr_of "$1:$RESCUE_ALIAS")" != "$RESCUE_IP $RESCUE_MASK" ] || return 0
	[ "$DRY" = 0 ] || { echo "network: would add the rescue address $RESCUE_IP on $1:$RESCUE_ALIAS"; return 0; }
	echo "network: safe-mode boot, rescue address $RESCUE_IP on $1:$RESCUE_ALIAS"
	$IFCONFIG "$1:$RESCUE_ALIAS" "$RESCUE_IP" netmask "$RESCUE_MASK" up 2>/dev/null ||
		echo "network: could not add the rescue address $RESCUE_IP" >&2
}

# While an address trial runs, the primary the stick had before it stays up on
# its own alias, so the way in that worked is still there if the new address
# turns out to be wrong. It is the address the trial file records as KEEP_IP
# (mgmt-addr.sh read it off the device before the first move). Not added when
# it is the new primary or the second address, which already answer on it;
# taken down when the trial file is gone, which is how a trial ends.
trial_keep() {   # trial_keep <dev>
	alias=$1:$TRIAL_ALIAS
	kip='' kmask=''
	if [ -s "$TRIAL" ]; then
		kip=$(sed -n 's/^KEEP_IP=//p' "$TRIAL" 2>/dev/null | head -n 1)
		kmask=$(sed -n 's/^KEEP_MASK=//p' "$TRIAL" 2>/dev/null | head -n 1)
		[ -n "$kmask" ] || kmask=$DEF_MASK
		if [ -z "$kip" ] || [ "$kip" = "$IP" ] || { [ "${en:-0}" = 1 ] && [ "$kip" = "${ip2:-}" ]; }; then
			kip=''
		fi
	fi
	cur4=$(addr_of "$alias")
	if [ -n "$kip" ]; then
		if [ "$cur4" = "$kip $kmask" ]; then
			echo "network: $alias keeps the previous address $kip netmask $kmask (trial)"
		elif [ "$DRY" = 1 ]; then
			echo "network: would keep the previous address $kip netmask $kmask on $alias (trial)"
		else
			echo "network: $alias $kip netmask $kmask (the previous address, while the trial runs)"
			$IFCONFIG "$alias" "$kip" netmask "$kmask" up 2>/dev/null ||
				echo "network: could not keep the previous address $kip" >&2
		fi
	elif [ -n "$cur4" ]; then
		if [ "$DRY" = 1 ]; then
			echo "network: would remove $alias ${cur4% *} (the trial is over)"
		else
			echo "network: $alias ${cur4% *} removed (the trial is over)"
			$IFCONFIG "$alias" down 2>/dev/null ||
				echo "network: could not remove the previous address" >&2
		fi
	fi
}

# ---- static routes (LAN_ROUTES)

# in_net A B MASK: A and B are in one network under MASK (three valid quads).
in_net() {
	valid_quad "$1" || return 1
	_n1=$Q1 _n2=$Q2 _n3=$Q3 _n4=$Q4
	valid_quad "$2" || return 1
	_m1=$Q1 _m2=$Q2 _m3=$Q3 _m4=$Q4
	valid_quad "$3" || return 1
	[ $(( _n1 & Q1 )) -eq $(( _m1 & Q1 )) ] &&
	[ $(( _n2 & Q2 )) -eq $(( _m2 & Q2 )) ] &&
	[ $(( _n3 & Q3 )) -eq $(( _m3 & Q3 )) ] &&
	[ $(( _n4 & Q4 )) -eq $(( _m4 & Q4 )) ]
}

# route_dest D: D is `default` or a.b.c.d/len with len 0 to 32 and no host
# bits set. Sets RD to the form installed: 0.0.0.0/0 is `default`.
route_dest() {
	RD=""
	if [ "$1" = default ]; then
		RD=default
		return 0
	fi
	case $1 in
	*/*) ;;
	*) return 1 ;;
	esac
	_rip=${1%/*} _rlen=${1#*/}
	case $_rlen in
	0 | [1-9] | [12][0-9] | 3[0-2]) ;;
	*) return 1 ;;
	esac
	valid_quad "$_rip" || return 1
	_ri=0
	for _ro in $Q1 $Q2 $Q3 $Q4; do
		_rb=$(( _rlen - 8 * _ri ))
		[ "$_rb" -ge 0 ] || _rb=0
		[ "$_rb" -le 8 ] || _rb=8
		_rm=$(( (255 << (8 - _rb)) & 255 ))
		[ $(( _ro & (255 - _rm) )) -eq 0 ] || return 1
		_ri=$(( _ri + 1 ))
	done
	if [ "$_rlen" = 0 ]; then RD=default; else RD=$1; fi
	return 0
}

# vlan_cfg: VC_ON=1 with VC_IP and VC_MASK when the management VLAN is
# configured: MGMT_VLAN and MGMT_VLAN_ADDR pass every check of vlan_parse
# except the OLT service list, which changes while the stick runs and must not
# decide whether LAN_ROUTES is valid. VC_ON=0 otherwise. VLAN_VID, VLAN_IP and
# VLAN_LEN are left as they were: mgmt_vlan owns them.
vlan_cfg() {
	_cv=$(odi_val MGMT_VLAN)
	_cs_vid=${VLAN_VID:-0} _cs_ip=${VLAN_IP:-} _cs_len=${VLAN_LEN:-}
	VC_ON=0
	if [ -n "$_cv" ] && [ "$_cv" != 0 ] && vlan_parse "$_cv" "$(odi_val MGMT_VLAN_ADDR)" nosvc; then
		VC_ON=1 VC_IP=$VLAN_IP VC_MASK=$(len_mask "$VLAN_LEN")
	fi
	VLAN_VID=$_cs_vid VLAN_IP=$_cs_ip VLAN_LEN=$_cs_len
}

# route_gw GW: GW is a host address inside the primary subnet (IP, MASK) or
# the second one (ip2, mask2, when LAN_ENABLE_IP2 is on and it is not the
# primary) or the network of the management VLAN (VC_IP, VC_MASK, when
# vlan_cfg found it configured), and not one of the stick own addresses.
# RG_VLAN is 1 when it is the VLAN one, which routes on the VLAN device.
route_gw() {
	RG_VLAN=0
	valid_quad "$1" || return 1
	[ "$1" != "$IP" ] || return 1
	if in_net "$1" "$IP" "$MASK" && valid_host "$1" "$MASK"; then
		return 0
	fi
	if [ "${en:-0}" = 1 ] && [ -n "${ip2:-}" ] && [ "$ip2" != "$IP" ] && [ "$1" != "$ip2" ] &&
	   in_net "$1" "$ip2" "$mask2" && valid_host "$1" "$mask2"; then
		return 0
	fi
	# vlan_parse refuses a VLAN network that overlaps either subnet above,
	# so a gateway here is in no other.
	if [ "${VC_ON:-0}" = 1 ] && [ "$1" != "$VC_IP" ] &&
	   in_net "$1" "$VC_IP" "$VC_MASK" && valid_host "$1" "$VC_MASK"; then
		RG_VLAN=1
		return 0
	fi
	return 1
}

# route_own_net D: D (as route_dest wrote it) is the connected network of the
# primary address (IP, MASK), of the second one (ip2, mask2, when on) or of the
# management VLAN (VC_IP, VC_MASK, when configured): same network address and
# same length. A static route there would replace the
# kernel link route (same prefix and metric), and the flush that removes the
# static routes would then take the link route with it.
route_own_net() {
	[ "$1" != default ] || return 1
	_oip=${1%/*} _olen=${1#*/}
	valid_quad "$_oip" || return 1
	_od1=$Q1 _od2=$Q2 _od3=$Q3 _od4=$Q4
	_oset="$IP $MASK"
	if [ "${en:-0}" = 1 ] && [ -n "${ip2:-}" ] && [ "$ip2" != "$IP" ]; then
		_oset="$_oset $ip2 $mask2"
	fi
	if [ "${VC_ON:-0}" = 1 ]; then
		_oset="$_oset $VC_IP $VC_MASK"
	fi
	# The address a running trial keeps on its alias (trial_keep) has a link
	# route of its own: the way back that a route to its network would cut.
	if [ -s "$TRIAL" ]; then
		_okip=$(sed -n 's/^KEEP_IP=//p' "$TRIAL" 2>/dev/null | head -n 1)
		_okm=$(sed -n 's/^KEEP_MASK=//p' "$TRIAL" 2>/dev/null | head -n 1)
		[ -z "$_okip" ] || _oset="$_oset $_okip ${_okm:-$DEF_MASK}"
	fi
	# shellcheck disable=SC2086 # split on blanks, on purpose
	set -- $_oset
	while [ $# -ge 2 ]; do
		_oa=$1 _om=$2
		shift 2
		valid_quad "$_om" || continue
		_om1=$Q1 _om2=$Q2 _om3=$Q3 _om4=$Q4
		valid_quad "$_oa" || continue
		_osame=1 _obits=0
		for _oo in "$_od1:$_om1:$Q1" "$_od2:$_om2:$Q2" "$_od3:$_om3:$Q3" "$_od4:$_om4:$Q4"; do
			_ox=${_oo%%:*} _orest=${_oo#*:}
			_omk=${_orest%%:*} _oav=${_orest#*:}
			[ "$_ox" -eq $(( _oav & _omk )) ] || _osame=0
			_ob=0
			while [ "$_ob" -lt 8 ] && [ $(( _omk & (128 >> _ob) )) -ne 0 ]; do _ob=$(( _ob + 1 )); done
			_obits=$(( _obits + _ob ))
		done
		if [ "$_osame" = 1 ] && [ "$_obits" -eq "$_olen" ]; then
			return 0
		fi
	done
	return 1
}

# parse_routes VALUE: sets ROUTE_LIST (one "DEST GW" line per route, DEST as
# route_dest writes it) and ROUTE_TXT (the same for a log line), or returns 1
# with ROUTE_WHY. The routes whose gateway is on the management VLAN go to
# VROUTE_LIST and VROUTE_TXT instead: they belong on the VLAN device. Blank is
# no routes, and succeeds with empty lists.
parse_routes() {
	ROUTE_LIST="" ROUTE_TXT="" VROUTE_LIST="" VROUTE_TXT="" ROUTE_WHY=""
	vlan_cfg
	_pv=$1
	_pt=$(printf '%s' "$_pv" | tr -d ' \t')
	[ -n "$_pt" ] || return 0
	_pn=0 _pseen=" "
	_prest=$_pv
	while :; do
		case $_prest in
		*,*) _pe=${_prest%%,*} _prest=${_prest#*,} _pmore=1 ;;
		*)   _pe=$_prest _prest="" _pmore=0 ;;
		esac
		_pn=$(( _pn + 1 ))
		if [ "$_pn" -gt "$ROUTES_MAX" ]; then
			ROUTE_WHY="more than $ROUTES_MAX entries"
			return 1
		fi
		set -f
		# shellcheck disable=SC2086 # split on blanks, on purpose
		set -- $_pe
		set +f
		if [ $# -ne 3 ] || [ "$2" != via ]; then
			ROUTE_WHY="entry $_pn is not DEST via GW"
			return 1
		fi
		route_dest "$1" || { ROUTE_WHY="entry $_pn: $1 is not default or a.b.c.d/len with no host bits"; return 1; }
		_pd=$RD
		if route_own_net "$_pd"; then
			ROUTE_WHY="entry $_pn: $_pd is the network the stick is on, the kernel already routes it"
			return 1
		fi
		route_gw "$3" || { ROUTE_WHY="entry $_pn: gateway $3 is not a host address in the management subnets"; return 1; }
		_pvl=$RG_VLAN
		case $_pseen in
		*" $_pd "*) ROUTE_WHY="entry $_pn: destination $_pd twice"; return 1 ;;
		esac
		_pseen="$_pseen$_pd "
		if [ "$_pvl" = 1 ]; then
			VROUTE_LIST="$VROUTE_LIST$_pd $3
"
			VROUTE_TXT="${VROUTE_TXT:+$VROUTE_TXT, }$_pd via $3"
		else
			ROUTE_LIST="$ROUTE_LIST$_pd $3
"
			ROUTE_TXT="${ROUTE_TXT:+$ROUTE_TXT, }$_pd via $3"
		fi
		[ "$_pmore" = 1 ] || break
	done
	return 0
}

# lan_routes_val: LAN_ROUTES, from the trial file while `addr` runs a trial,
# else from odi.conf (the first line of the key wins, as flash get reads it).
lan_routes_val() {
	if [ "$MODE" = addr ] && [ -s "$TRIAL" ]; then
		sed -n 's/^LAN_ROUTES=//p' "$TRIAL" 2>/dev/null | head -n 1
	else
		sed -n 's/^LAN_ROUTES=//p' "$ODI_CONF" 2>/dev/null | head -n 1
	fi
}

# routes <dev>: the static routes of LAN_ROUTES on the device that carries the
# primary address, after the addresses. The routes the stick owns are the
# routes of `proto static` on that device: they are flushed, then the wanted
# ones are installed, so a re-apply drops what the key no longer lists, and
# nothing else (kernel, boot or any other device) is touched. A key that does
# not pass turns off, and in the dry run of an address trial refuses it.
# A safe-mode boot applies none. The routes whose gateway is on the management
# VLAN are not installed here: vlan_routes does, on the VLAN device, once it
# is up.
routes() {
	_rdev=$1
	_rv=$(lan_routes_val)
	if [ -f "$SAFE_FLAG" ]; then
		[ -z "$_rv" ] || echo "network: safe-mode boot, LAN_ROUTES not applied"
		return 0
	fi
	if ! parse_routes "$_rv"; then
		echo "network: LAN_ROUTES off: $ROUTE_WHY" >&2
		if [ "$DRY" = 1 ] && [ -s "$TRIAL" ]; then
			echo "network: nothing changed" >&2
			exit 1
		fi
		ROUTE_LIST="" ROUTE_TXT="" VROUTE_LIST="" VROUTE_TXT=""
	fi
	if [ ! -x "$IPROUTE" ]; then
		[ -z "$ROUTE_LIST$VROUTE_LIST" ] || echo "network: no $IPROUTE, LAN_ROUTES not applied" >&2
		return 0
	fi
	_rcur=$("$TIMEOUT" "$IP_S" "$IPROUTE" -4 route show proto static dev "$_rdev" 2>/dev/null)
	if [ "$DRY" = 1 ]; then
		if [ -n "$ROUTE_LIST" ]; then
			echo "network: would set the static routes on $_rdev: $ROUTE_TXT"
		elif [ -n "$_rcur" ]; then
			echo "network: would remove the static routes on $_rdev"
		else
			echo "network: no static routes"
		fi
		return 0
	fi
	if [ -z "$ROUTE_LIST" ] && [ -z "$_rcur" ]; then
		if [ -n "$VROUTE_LIST" ]; then
			echo "network: no static routes on $_rdev (the routes of LAN_ROUTES are on the management VLAN)"
		else
			echo "network: no static routes"
		fi
		return 0
	fi
	"$TIMEOUT" "$IP_S" "$IPROUTE" -4 route flush proto static dev "$_rdev" 2>/dev/null ||
		echo "network: could not flush the static routes on $_rdev" >&2
	if [ -z "$ROUTE_LIST" ]; then
		if [ -n "$VROUTE_LIST" ]; then
			echo "network: static routes on $_rdev removed (the routes of LAN_ROUTES are on the management VLAN)"
		else
			echo "network: static routes on $_rdev removed (LAN_ROUTES is empty or off)"
		fi
		return 0
	fi
	echo "network: static routes on $_rdev: $ROUTE_TXT"
	printf '%s' "$ROUTE_LIST" | while read -r _rd _rg; do
		"$TIMEOUT" "$IP_S" "$IPROUTE" -4 route replace "$_rd" via "$_rg" dev "$_rdev" proto static 2>/dev/null ||
			echo "network: could not add the route $_rd via $_rg" >&2
	done
	return 0
}

# ---- the management VLAN (MGMT_VLAN, MGMT_VLAN_ADDR)
#
# An opt-in way in on a VLAN of the host link (docs/SWITCH.md, "The
# management VLAN"): the switch takes the tagged frames of that VID from the
# host port to the CPU alone, and drops them from the PON (odi_switch.mgmt_vlan,
# fixed ACL rules no OLT provisioning writes); a Linux VLAN device on the host
# port device carries the address. Both odi-only keys, in odi.conf:
# MGMT_VLAN the VID (2 to 4094; empty, absent or 0 is off) and MGMT_VLAN_ADDR
# a.b.c.d/len (len 8 to 30), outside the management subnets of br0. The rule
# goes in before the device comes up and out after it goes. Anything that
# does not pass turns the VLAN off, with one line saying why. Not applied in
# a safe-mode boot, like LAN_ROUTES: the rescue address is the way in.
#
# The VID is never one the OLT provisions for a service: the rules would trap
# the service frames of that VID from the host port and drop them from the
# PON. omcid tells the switch driver the VIDs of the services after every
# rebuild of the bridge connections (odi_switch.service_vids), and this reads
# that list: a VID in it is refused here (but not the one the switch already
# holds, see vlan_parse), and the driver itself keeps the rules out while a
# service holds the VID (odi_switch.mgmt_vlan_clash), whatever set the VLAN.
# The list is empty at boot, before omcid has run, and after that it is what
# omcid wrote last (it stays in the driver when omcid restarts, until the new
# omcid has rebuilt), so the driver is the guard that does not depend on this
# check running at the right time.
VLAN_DEV=${VLAN_DEV:-mgmt}
VLAN_PARENT=${VLAN_PARENT:-eth0.2}
VLAN_PARAM=${VLAN_PARAM:-/sys/module/odi_switch/parameters/mgmt_vlan}
VLAN_SVC=${VLAN_SVC:-/sys/module/odi_switch/parameters/service_vids}
VLAN_CLASH=${VLAN_CLASH:-/sys/module/odi_switch/parameters/mgmt_vlan_clash}
VLAN_HELD=

# odi_val KEY: one odi-only key of odi.conf, the first line wins.
odi_val() { sed -n "s/^$1=//p" "$ODI_CONF" 2>/dev/null | head -n 1 | tr -d ' \t'; }

# ip_int A.B.C.D: the address as one number.
ip_int() {
	valid_quad "$1" || return 1
	echo $(( (Q1 << 24) | (Q2 << 16) | (Q3 << 8) | Q4 ))
}
# len_mask LEN: the dotted mask of a prefix length 1 to 32.
len_mask() {
	_lm=$(( (0xffffffff << (32 - $1)) & 0xffffffff ))
	echo "$(( _lm >> 24 )).$(( (_lm >> 16) & 255 )).$(( (_lm >> 8) & 255 )).$(( _lm & 255 ))"
}
# mask_len MASK: the prefix length of a valid_mask-clean mask.
mask_len() {
	_ml=$(ip_int "$1") || return 1
	_mn=0
	while [ "$_mn" -lt 32 ] && [ $(( (_ml >> (31 - _mn)) & 1 )) = 1 ]; do _mn=$((_mn + 1)); done
	echo "$_mn"
}
# nets_overlap A LA B LB: the networks A/LA and B/LB share an address.
nets_overlap() {
	_ol=$2
	[ "$4" -ge "$_ol" ] || _ol=$4
	_om=$(( (0xffffffff << (32 - _ol)) & 0xffffffff ))
	[ $(( $(ip_int "$1") & _om )) -eq $(( $(ip_int "$3") & _om )) ]
}

# vlan_service VID: 0 when the OLT provisions VID for a service, as the
# switch driver last heard ("2,100-110"); 1 when not, and when it has no
# list (a kernel without it, or nothing said yet).
vlan_service() {
	_vs=$(cat "$VLAN_SVC" 2>/dev/null) || return 1
	_vi=$IFS
	IFS=,
	for _vt in $_vs; do
		case $_vt in
		*[!0-9-]* | '') continue ;;
		*-*)	if [ "$1" -ge "${_vt%-*}" ] && [ "$1" -le "${_vt#*-}" ]; then IFS=$_vi; return 0; fi ;;
		*)	if [ "$1" = "$_vt" ]; then IFS=$_vi; return 0; fi ;;
		esac
	done
	IFS=$_vi
	return 1
}

# vlan_parse VID ADDR [nosvc]: sets VLAN_VID, VLAN_IP and VLAN_LEN, or returns
# 1 with VLAN_WHY. With nosvc the OLT service list is not consulted (vlan_cfg). A VID the switch already holds (VLAN_HELD, set by mgmt_vlan from
# odi_switch.mgmt_vlan) is not refused for being in the service list: the
# driver suspended it, and turning the parameter off here would drop the VID
# the driver is keeping for when the OLT lets go of it.
vlan_parse() {
	VLAN_WHY=''
	case $1 in
	[1-9] | [1-9][0-9] | [1-9][0-9][0-9] | [1-9][0-9][0-9][0-9]) ;;
	*) VLAN_WHY="MGMT_VLAN=$1 is not a VLAN id 2 to 4094"; return 1 ;;
	esac
	if [ "$1" -lt 2 ] || [ "$1" -gt 4094 ]; then
		VLAN_WHY="MGMT_VLAN=$1 is not a VLAN id 2 to 4094"
		return 1
	fi
	if [ "${3:-}" != nosvc ] && [ "$VLAN_HELD" != "$1" ] && vlan_service "$1"; then
		VLAN_WHY="MGMT_VLAN=$1: VLAN $1 is used by the OLT for a service"
		return 1
	fi
	case $2 in
	*/*) ;;
	*) VLAN_WHY="MGMT_VLAN_ADDR=${2:-(empty)} is not a.b.c.d/len"; return 1 ;;
	esac
	_va=${2%/*} _vl=${2#*/}
	case $_vl in
	[89] | [12][0-9] | 30) ;;
	*) VLAN_WHY="MGMT_VLAN_ADDR=$2: the length must be 8 to 30"; return 1 ;;
	esac
	if ! valid_host "$_va" "$(len_mask "$_vl")"; then
		VLAN_WHY="MGMT_VLAN_ADDR=$2 is not a host address of its network"
		return 1
	fi
	# Not in a management subnet of br0: the stick would hold two routes to
	# one network, and answer on the wrong device.
	if nets_overlap "$_va" "$_vl" "$IP" "$(mask_len "$MASK")"; then
		VLAN_WHY="MGMT_VLAN_ADDR=$2 overlaps the management address $IP netmask $MASK"
		return 1
	fi
	_v2en=$(xmlval LAN_ENABLE_IP2 || true)
	_v2ip=$(xmlval LAN_IP_ADDR2 || true)
	_v2m=$(xmlval LAN_SUBNET2 || true)
	[ -n "$_v2m" ] || _v2m=$DEF_MASK
	if [ "$_v2en" = 1 ] && valid_mask "$_v2m" && valid_host "$_v2ip" "$_v2m" &&
	   nets_overlap "$_va" "$_vl" "$_v2ip" "$(mask_len "$_v2m")"; then
		VLAN_WHY="MGMT_VLAN_ADDR=$2 overlaps the second address $_v2ip netmask $_v2m"
		return 1
	fi
	VLAN_VID=$1 VLAN_IP=$_va VLAN_LEN=$_vl
	return 0
}

# vlan_param VALUE: odi_switch.mgmt_vlan, bounded like an ip call.
vlan_param() {
	"$TIMEOUT" "$IP_S" sh -c 'echo "$1" > "$2"' sh "$1" "$VLAN_PARAM" 2>/dev/null
}

# The VID the device has, "?" when it exists and says none, nothing when
# there is no device.
vlan_dev_vid() {
	[ -d "$SYSNET/$VLAN_DEV" ] || return 0
	_dvid=$("$TIMEOUT" "$IP_S" "$IPROUTE" -d link show dev "$VLAN_DEV" 2>/dev/null |
		sed -n 's/.*vlan protocol 802\.1Q id \([0-9]*\).*/\1/p' | head -n 1)
	echo "${_dvid:-?}"
}

vlan_dev_addr() {
	"$TIMEOUT" "$IP_S" "$IPROUTE" -4 -o addr show dev "$VLAN_DEV" 2>/dev/null |
		awk '$3 == "inet" { print $4; exit }'
}

vlan_dev_del() {
	if "$TIMEOUT" "$IP_S" "$IPROUTE" link del "$VLAN_DEV" 2>/dev/null; then
		echo "network: $VLAN_DEV removed (management VLAN $1)"
	else
		echo "network: could not remove $VLAN_DEV" >&2
	fi
}

# vlan_status: one line, whether the management VLAN is on, off or suspended.
vlan_status() {
	_sk=$(cat "$VLAN_PARAM" 2>/dev/null)
	_sc=$(cat "$VLAN_CLASH" 2>/dev/null)
	_sv=$(odi_val MGMT_VLAN)
	if [ -n "$_sc" ] && [ "$_sc" != 0 ]; then
		echo "network: management VLAN $_sc suspended: VLAN $_sc is used by the OLT for a service; MGMT_VLAN stays set and the VLAN comes back when the OLT stops using it"
	elif [ -n "$_sk" ] && [ "$_sk" != 0 ]; then
		_sd=$(vlan_dev_vid)
		echo "network: management VLAN $_sk on ($VLAN_DEV ${_sd:-no device} $(vlan_dev_addr))"
	elif [ -n "$_sv" ] && [ "$_sv" != 0 ]; then
		echo "network: management VLAN off, though MGMT_VLAN=$_sv is set: see the network lines of the services log"
	else
		echo "network: management VLAN off"
	fi
}

# mgmt_vlan_dev: the switch rule, the VLAN device and its address. Sets VLAN_UP
# to 1 when the VLAN is (or, in the dry run, would be) up with its address.
mgmt_vlan_dev() {
	_vv=$(odi_val MGMT_VLAN)
	VLAN_VID=0
	VLAN_HELD=$(cat "$VLAN_PARAM" 2>/dev/null)
	if [ -n "$_vv" ] && [ "$_vv" != 0 ]; then
		if [ -f "$SAFE_FLAG" ]; then
			echo "network: safe-mode boot, MGMT_VLAN not applied"
		elif ! vlan_parse "$_vv" "$(odi_val MGMT_VLAN_ADDR)"; then
			echo "network: MGMT_VLAN off: $VLAN_WHY" >&2
			VLAN_VID=0
		fi
	fi
	# The kernel VID (nothing on a kernel without the rules) and the device.
	_kv=$(cat "$VLAN_PARAM" 2>/dev/null)
	_dv=$(vlan_dev_vid)

	if [ "$VLAN_VID" = 0 ]; then
		# Nothing set and nothing to take down: say nothing, as the boot
		# of every stick without the key.
		[ -z "$_dv" ] && { [ -z "$_kv" ] || [ "$_kv" = 0 ]; } && return 0
		if [ "$DRY" = 1 ]; then
			echo "network: would remove the management VLAN ${_dv:-$_kv}"
			return 0
		fi
		[ -z "$_dv" ] || vlan_dev_del "$_dv"
		if [ -n "$_kv" ] && [ "$_kv" != 0 ]; then
			vlan_param 0 && echo "network: management VLAN $_kv off in the switch" ||
				echo "network: could not take the management VLAN $_kv out of the switch" >&2
		fi
		return 0
	fi

	if [ -z "$_kv" ]; then
		echo "network: MGMT_VLAN off: this kernel has no $VLAN_PARAM" >&2
		return 0
	fi
	if [ ! -d "$SYSNET/$VLAN_PARENT" ]; then
		echo "network: MGMT_VLAN off: no $VLAN_PARENT" >&2
		return 0
	fi
	_ca=''
	[ -z "$_dv" ] || _ca=$(vlan_dev_addr)
	_want="$VLAN_IP/$VLAN_LEN"
	if [ "$_kv" = "$VLAN_VID" ] && [ "$_dv" = "$VLAN_VID" ] && [ "$_ca" = "$_want" ]; then
		echo "network: $VLAN_DEV keeps VLAN $VLAN_VID $_want"
		VLAN_UP=1
		return 0
	fi
	if [ "$DRY" = 1 ]; then
		echo "network: would set $VLAN_DEV to VLAN $VLAN_VID $_want (was ${_dv:-none} ${_ca:-no address})"
		VLAN_UP=1
		return 0
	fi
	# The switch first: no device on the VLAN without the rule that keeps
	# its frames off the fibre.
	if [ "$_kv" != "$VLAN_VID" ] && ! vlan_param "$VLAN_VID"; then
		echo "network: MGMT_VLAN off: the switch did not take VLAN $VLAN_VID" >&2
		[ -z "$_dv" ] || vlan_dev_del "$_dv"
		return 0
	fi
	if [ -n "$_dv" ] && [ "$_dv" != "$VLAN_VID" ]; then
		vlan_dev_del "$_dv"
		_dv='' _ca=''
	fi
	if [ -z "$_dv" ] &&
	   ! "$TIMEOUT" "$IP_S" "$IPROUTE" link add link "$VLAN_PARENT" name "$VLAN_DEV" type vlan id "$VLAN_VID" 2>/dev/null; then
		echo "network: could not create $VLAN_DEV on $VLAN_PARENT" >&2
		return 0
	fi
	if [ "$_ca" != "$_want" ]; then
		"$TIMEOUT" "$IP_S" "$IPROUTE" -4 addr flush dev "$VLAN_DEV" 2>/dev/null
		"$TIMEOUT" "$IP_S" "$IPROUTE" -4 addr add "$_want" dev "$VLAN_DEV" 2>/dev/null ||
			echo "network: could not add $_want to $VLAN_DEV" >&2
	fi
	"$TIMEOUT" "$IP_S" "$IPROUTE" link set "$VLAN_DEV" up 2>/dev/null ||
		echo "network: $VLAN_DEV would not come up" >&2
	echo "network: $VLAN_DEV VLAN $VLAN_VID $_want (management VLAN, on $VLAN_PARENT)"
	VLAN_UP=1
	return 0
}

# vlan_routes: the routes of LAN_ROUTES whose gateway is on the management
# VLAN, on the VLAN device, after mgmt_vlan_dev: the same flush of proto static
# on that device and replace as routes() does on the primary one, so a re-apply
# drops what the key no longer lists. Installed when VLAN_UP; with the VLAN off
# (refused, kernel without the rule, no device) they are skipped with one line
# and the routes of the other device are untouched. A device that goes takes
# its routes with it. A safe-mode boot has no VLAN and applies none. The VLAN
# suspended by the switch driver (mgmt_vlan_clash) keeps its device, so the
# routes stay in place and work again when the OLT lets go of the VID.
vlan_routes() {
	[ ! -f "$SAFE_FLAG" ] || return 0
	[ -x "$IPROUTE" ] || return 0
	if ! parse_routes "$(lan_routes_val)"; then
		# routes() says so in the modes that run it; vlan alone does not.
		[ "$MODE" != vlan ] || echo "network: LAN_ROUTES off: $ROUTE_WHY" >&2
		VROUTE_LIST="" VROUTE_TXT=""
	fi
	_vhave=0
	[ ! -d "$SYSNET/$VLAN_DEV" ] || _vhave=1
	_vcur=""
	[ "$_vhave" = 0 ] || _vcur=$("$TIMEOUT" "$IP_S" "$IPROUTE" -4 route show proto static dev "$VLAN_DEV" 2>/dev/null)
	if [ "${VLAN_UP:-0}" != 1 ] || [ -z "$VROUTE_LIST" ]; then
		[ -z "$VROUTE_LIST" ] || echo "network: LAN_ROUTES via the management VLAN not applied, it is off: $VROUTE_TXT" >&2
		[ -n "$_vcur" ] || return 0
		if [ "$DRY" = 1 ]; then
			echo "network: would remove the static routes on $VLAN_DEV"
		else
			"$TIMEOUT" "$IP_S" "$IPROUTE" -4 route flush proto static dev "$VLAN_DEV" 2>/dev/null ||
				echo "network: could not flush the static routes on $VLAN_DEV" >&2
			echo "network: static routes on $VLAN_DEV removed"
		fi
		return 0
	fi
	if [ "$DRY" = 1 ]; then
		echo "network: would set the static routes on $VLAN_DEV: $VROUTE_TXT"
		return 0
	fi
	"$TIMEOUT" "$IP_S" "$IPROUTE" -4 route flush proto static dev "$VLAN_DEV" 2>/dev/null ||
		echo "network: could not flush the static routes on $VLAN_DEV" >&2
	echo "network: static routes on $VLAN_DEV: $VROUTE_TXT"
	printf '%s' "$VROUTE_LIST" | while read -r _rd _rg; do
		"$TIMEOUT" "$IP_S" "$IPROUTE" -4 route replace "$_rd" via "$_rg" dev "$VLAN_DEV" proto static 2>/dev/null ||
			echo "network: could not add the route $_rd via $_rg" >&2
	done
	return 0
}

# The management VLAN and then the routes that need it.
mgmt_vlan() {
	VLAN_UP=0
	mgmt_vlan_dev
	vlan_routes
}

if [ "$MODE" = primary ]; then
	dev=$(mgmt_dev)
	cur=$(addr_of "$dev")
	[ -n "$cur" ] || exit 1
	echo "$cur"
	exit 0
fi

if [ "$MODE" = addr ]; then
	dev=$(mgmt_dev)
	cur=$(addr_of "$dev")
	if [ "$cur" = "$IP $MASK" ]; then
		echo "network: $dev keeps $IP netmask $MASK"
	elif [ "$DRY" = 1 ]; then
		echo "network: would move $dev to $IP netmask $MASK (was ${cur:-none})"
	else
		echo "network: $dev $IP netmask $MASK (was ${cur:-none})"
		# An alias of the device can hold the address the primary is
		# about to take: the previous primary on the trial alias when a
		# trial ends, or the second address when the two swap. The kernel
		# refuses one local address twice on a device, and when the mask
		# is not the classful one it drops the address altogether while
		# ifconfig still reports success, which left no IPv4 address at
		# all. That alias goes down first; secondary and trial_keep below
		# put back whatever is still wanted. When it stays up, the move
		# is not made: the device keeps the address it has. When the
		# primary then cannot take it, the alias gets it back: it may be
		# the address the client on the other end is using.
		_pb_al='' _pb=''
		for _al in "$dev:$TRIAL_ALIAS" "$dev:$IP2_ALIAS"; do
			_ca=$(addr_of "$_al")
			if [ -n "$_ca" ] && [ "${_ca%% *}" = "$IP" ]; then
				echo "network: $_al $IP taken down first (the primary moves to it)"
				$IFCONFIG "$_al" down 2>/dev/null
				_pb_al=$_al _pb=$_ca
				_ca=$(addr_of "$_al")
				if [ -n "$_ca" ] && [ "${_ca%% *}" = "$IP" ]; then
					echo "network: could not take $IP off $_al; $dev stays on ${cur:-none}" >&2
					exit 1
				fi
			fi
		done
		# The move counts once the device reads back with the address:
		# the exit status of ifconfig alone missed the case above, an
		# address dropped with success reported. A device left with no
		# address at all gets the old one back first. The way back is
		# read back the same way.
		$IFCONFIG "$dev" "$IP" netmask "$MASK" up 2>/dev/null
		_now=$(addr_of "$dev")
		if [ "$_now" != "$IP $MASK" ]; then
			echo "network: could not set $IP on $dev (it holds ${_now:-no address})" >&2
			if [ -z "$_now" ] && [ -n "$cur" ]; then
				if $IFCONFIG "$dev" "${cur%% *}" netmask "${cur#* }" up 2>/dev/null &&
				    [ "$(addr_of "$dev")" = "$cur" ]; then
					echo "network: $dev is back on ${cur%% *}" >&2
				else
					echo "network: could not put ${cur%% *} back on $dev either" >&2
				fi
				_now=$(addr_of "$dev")
			fi
			if [ -n "$_pb_al" ]; then
				if $IFCONFIG "$_pb_al" "${_pb%% *}" netmask "${_pb#* }" up 2>/dev/null &&
				    [ "$(addr_of "$_pb_al")" = "$_pb" ]; then
					echo "network: $_pb_al is back on ${_pb%% *}; $dev stays on ${_now:-none}" >&2
				else
					echo "network: could not put ${_pb%% *} back on $_pb_al either" >&2
				fi
			fi
			exit 1
		fi
	fi
	secondary "$dev"
	rescue "$dev"
	trial_keep "$dev"
	routes "$dev"
	mgmt_vlan
	exit 0
fi

if [ "$MODE" = vlan ]; then
	second_vals
	mgmt_vlan
	exit 0
fi

if [ "$MODE" = vlan-status ]; then
	vlan_status
	exit 0
fi

if [ "$MODE" = configured ]; then
	dev=$(mgmt_dev)
	cur=$(addr_of "$dev")
	if [ "$NET_CONFIGURED" = 1 ] && [ "$cur" = "$IP $MASK" ]; then
		echo "network: $dev holds the configured address $IP"
		exit 0
	fi
	echo "network: $dev does not hold a configured address (has ${cur:-none}, want $IP, configured=$NET_CONFIGURED)" >&2
	exit 1
fi

# The host-side SerDes, before anything else touches the link.
#
# MAC0 on this chip is the electrical side of the SFP, the only way into the
# device. The stock image sets its mode from a kernel module with no /proc
# interface here, so host-serdes.sh applies it register for register: the
# mode HOST_SERDES names, Fiber 1G (the stock "option 1", the mode every
# DFP-34X-2C2 reports) by default, 2500BASE-X or HiSGMII when set, Fiber 1G
# on a safe-mode boot. Every register is read first, and nothing is written
# when they already hold the mode; otherwise the whole sequence is applied,
# in order. It also starts the boot watch of 2500BASE-X. The same sequence
# is what a trial of another mode runs live (host-serdes.sh, docs/TOOLS.md).
# /etc/config/sds.off skips all of it. No per-register override: a wrong
# value here takes the host link away until the next boot.
#
# PON_SERDES_MODE 0x1d0 is not part of this mode set; the 8 it holds is not
# the mode.
HOST_SERDES_SH=${HOST_SERDES_SH:-/etc/scripts/host-serdes.sh}
if [ -f "$HOST_SERDES_SH" ]; then
	sh "$HOST_SERDES_SH" boot || echo "network: host-serdes.sh boot failed" >&2
else
	echo "network: no $HOST_SERDES_SH, the host SerDes is left as the boot loader set it" >&2
fi

# PAUSE toward the host (HOST_PAUSE, docs/SETTINGS.md): written after the
# mode, as a mode change does not touch it. Nothing is written unless the
# key is 1; bounded and returns at once.
HOST_PAUSE_SH=${HOST_PAUSE_SH:-/etc/scripts/host-pause.sh}
if [ -f "$HOST_PAUSE_SH" ]; then
	sh "$HOST_PAUSE_SH" boot > /dev/null 2>&1 || echo "network: host-pause.sh boot failed" >&2
fi

# The S-VLAN TPID 0x8100 setting (SVLAN_TPID_8100, docs/SETTINGS.md): only
# hands the key to the driver, which writes the registers after the
# switch_init replay and reads them back. Nothing is written unless the key
# is 1; bounded and returns at once.
SVLAN_TPID_SH=${SVLAN_TPID_SH:-/etc/scripts/svlan-tpid.sh}
if [ -f "$SVLAN_TPID_SH" ]; then
	sh "$SVLAN_TPID_SH" boot > /dev/null 2>&1 || echo "network: svlan-tpid.sh boot failed" >&2
fi

# The resolver (DNS_SERVERS, docs/SETTINGS.md): /etc/resolv.conf is written
# here, before any service that resolves a name (ntpd, syslogd) starts, as
# init runs the respawn entries only after rcS. Bounded and returns at once;
# it needs no address, only the store.
DNS_SH=${DNS_SH:-/etc/scripts/dns.sh}
if [ -f "$DNS_SH" ]; then
	sh "$DNS_SH" boot > /dev/null 2>&1 || echo "network: dns.sh boot failed" >&2
fi

# The time zone (POSIX_TZ_STRING, docs/SETTINGS.md): /etc/TZ is written here,
# before init starts the respawn entries, so the first syslog line already
# carries it. Bounded and returns at once; it needs only the store.
TZ_SH=${TZ_SH:-/etc/scripts/tz.sh}
if [ -f "$TZ_SH" ]; then
	sh "$TZ_SH" boot > /dev/null 2>&1 || echo "network: tz.sh boot failed" >&2
fi

# The MAC, before the interface comes up.
#
# Whatever the EEPROM holds, every interface the NIC driver creates starts
# as 00:00:00:01:00:02; on the stock image only userland assigns eth0 another.
#
# Left alone, the stick is unreachable until the far end ages out its ARP
# entry for the OLD MAC, and two sticks could never share a segment.
#
# ELAN_MAC_ADDR is an HS key, so it is in lastgood_hs.xml and not the CS file
# the address comes from, and it is stored without separators.
MAC=""
if [ -f "$HSCONF" ]; then
	RAW=$(sed -n "s/.*Name=\"ELAN_MAC_ADDR\" Value=\"\([0-9a-fA-F]*\)\".*/\1/p" \
	      "$HSCONF" 2>/dev/null | head -n 1)
	if [ ${#RAW} -eq 12 ]; then
		MAC=$(echo "$RAW" | sed "s/../&:/g; s/:$//")
	fi
fi

if [ -n "$MAC" ]; then
	# Only when it differs, and only with the link DOWN: Linux refuses
	# SIOCSIFHWADDR on an interface that is up, so a second run would
	# report a failure for a MAC that is already correct.
	cur=$(/sbin/ifconfig "$IF" 2>/dev/null |
	      sed -n "s/.*HWaddr \([0-9A-Fa-f:]*\).*/\1/p" | head -n 1)
	if [ "$(lower "$cur")" = "$(lower "$MAC")" ]; then
		echo "network: $IF already has $MAC"
	else
		echo "network: $IF hw ether $MAC"
		/sbin/ifconfig "$IF" down 2>/dev/null
		/sbin/ifconfig "$IF" hw ether "$MAC" 2>/dev/null || \
			echo "network: could not set the MAC, continuing on the driver default" >&2
	fi
else
	echo "network: no ELAN_MAC_ADDR in $HSCONF -- the driver default 00:00:00:01:00:02 stands" >&2
fi

echo "network: $IF -> $BR $IP netmask $MASK"

/sbin/ifconfig "$IF" up 2>/dev/null || echo "network: $IF would not come up" >&2

bridged=0
if /sbin/brctl addbr "$BR" 2>/dev/null || /sbin/brctl show "$BR" >/dev/null 2>&1; then
	# STP off and forward delay 0: with the defaults a one-port bridge
	# still spends about fifteen seconds learning before it forwards, and
	# that is fifteen seconds of a boot looking like a failure.
	/sbin/brctl stp "$BR" off 2>/dev/null || true
	/sbin/brctl setfd "$BR" 0 2>/dev/null || true
	# Already a port of this bridge counts as success; brctl addif errors
	# on it, and a rerun would otherwise fall back to eth0 needlessly.
	#
	# Our NIC driver demuxes ingress by switch port into eth0.2 (port 0,
	# the host-side MAC) and eth0.3 (port 1); host frames arrive on eth0.2.
	# With eth0 also in br0, the switch returns our own frames on it and
	# the bridge floods out of it. So the per-port devices are the bridge
	# ports and eth0, their parent, stays up and outside; eth0 is the port
	# only when no per-port device exists (a kernel without MULTI_LAN_DEV).
	PORTS=""
	for hif in $HOSTIFS; do
		[ -d "/sys/class/net/$hif" ] && PORTS="$PORTS $hif"
	done
	[ -n "$PORTS" ] || PORTS=$IF
	for hif in $PORTS; do
		# Same MAC as eth0: the per-port devices keep the driver default
		# 00:00:00:01:00:02 otherwise, and a bridge takes the lowest MAC of
		# its ports. Set with the link down, then up.
		if [ -n "$MAC" ]; then
			/sbin/ifconfig "$hif" down 2>/dev/null
			/sbin/ifconfig "$hif" hw ether "$MAC" 2>/dev/null || \
				echo "network: could not set the MAC on $hif" >&2
		fi
		/sbin/ifconfig "$hif" up 2>/dev/null || echo "network: $hif would not come up" >&2
		if [ -d "/sys/class/net/$BR/brif/$hif" ] || /sbin/brctl addif "$BR" "$hif" 2>/dev/null; then
			echo "network: $hif -> $BR"
			bridged=1
		else
			echo "network: could not add $hif to $BR" >&2
		fi
	done
	if [ "$bridged" = 1 ]; then
		/sbin/ifconfig "$BR" "$IP" netmask "$MASK" up 2>/dev/null || bridged=0
	fi
fi

if [ "$bridged" = 0 ]; then
	echo "network: bridge path failed, addressing $IF directly" >&2
	/sbin/ifconfig "$IF" "$IP" netmask "$MASK" up 2>/dev/null || {
		echo "network: COULD NOT ASSIGN AN ADDRESS -- no way in over the network" >&2
		exit 1
	}
	secondary "$IF"
	rescue "$IF"
	routes "$IF"
else
	secondary "$BR"
	rescue "$BR"
	routes "$BR"
fi
mgmt_vlan

# Reaching here means an address applied -- either from config/lan-ip
# (NET_CONFIGURED) or the DEF_IP guess, bridged or direct. Only the former
# is worth rcS confirming the watchdog on, and rcS asks that live
# (`network.sh configured`, above), by re-deriving IP/NET_CONFIGURED and
# reading the interface, not by trusting a flag written here.

exit 0
