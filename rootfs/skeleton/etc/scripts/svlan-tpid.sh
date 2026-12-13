#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# svlan-tpid.sh -- the S-VLAN TPID 0x8100 setting, from the odi-only key
# SVLAN_TPID_8100 (docs/SETTINGS.md, docs/SWITCH.md "S-VLAN TPID 0x8100").
# The kernel does the work; this only writes its parameter,
# odi_switch.stag8100. The driver stores it, applies it after the
# module-load replay of the switch_init write (which sets every port an
# S-VLAN uplink again) and reads the registers back; /proc/odi_omci then
# says "stag8100 1" only when it took. So the order against switch_init
# does not matter, and a later switch_init keeps the setting.
#
#     svlan-tpid.sh boot     network.sh: writes Y when the key is 1, and
#                            nothing in any other case (the kernel default
#                            is N, the registers untouched). A safe-mode
#                            boot leaves it off. Returns at once.
#     svlan-tpid.sh status   setting= (the key) param= (the parameter)
#                            active= (the driver readback, /proc/odi_omci)
#
# The key: 1 means Y; empty, absent, 0 or anything else means N. Boot only
# (REBOOT class): omcid plans a rule table from the state it finds when the
# OLT provisions, so a change is read at the next boot.
#
# Every outcome is one line to the kernel log (notice) and to stdout:
#     svlan-tpid: event=NAME setting=on|off TEXT
set -u

# confd starts its children with no environment; export a PATH so that
# commands started through busybox timeout find /sbin and /usr/sbin too.
PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH

FLASH=${FLASH:-/etc/scripts/flash}
PARAM_DIR=${PARAM_DIR:-/sys/module/odi_switch/parameters}
ODI_OMCI=${ODI_OMCI:-/proc/odi_omci}
KMSG=${KMSG:-/dev/kmsg}
SAFE_FLAG=${SAFE_FLAG:-/var/run/safe-mode}
TIMEOUT=${TIMEOUT:-timeout}
IO_S=${IO_S:-5}              # one flash get, one parameter write or read

setting=off

say() { echo "svlan-tpid: $*"; }

# event NAME TEXT: one line to the kernel log and to stdout.
event() {
	name=$1
	shift
	line="event=$name setting=$setting $*"
	printf '<5>svlan-tpid: %s\n' "$line" 2>/dev/null >> "$KMSG"
	say "$line"
}

key_raw() {
	"$TIMEOUT" "$IO_S" "$FLASH" get SVLAN_TPID_8100 2>/dev/null | sed -n 's/^SVLAN_TPID_8100=//p' | head -n 1
}

# parse VALUE: only 1 is on.
parse() {
	case $1 in
	1) echo on ;;
	*) echo off ;;
	esac
}

param_ok() { [ -w "$PARAM_DIR/stag8100" ]; }

param_write() {
	# shellcheck disable=SC2016 # the inner shell expands them
	"$TIMEOUT" "$IO_S" sh -c 'echo "$1" > "$2"' _ "$1" "$PARAM_DIR/stag8100" 2>/dev/null
}

param_read() {
	"$TIMEOUT" "$IO_S" cat "$PARAM_DIR/stag8100" 2>/dev/null | head -n 1
}

# active: the driver readback, 1, 0 or empty when the line is absent.
active() {
	"$TIMEOUT" "$IO_S" cat "$ODI_OMCI" 2>/dev/null | sed -n 's/^stag8100 //p' | head -n 1
}

boot() {
	raw=$(key_raw)
	setting=$(parse "$raw")
	if [ -n "$raw" ] && [ "$raw" != 0 ] && [ "$raw" != 1 ]; then
		event bad_value "SVLAN_TPID_8100=$raw is neither 0 nor 1; the S-VLAN TPID stays as the boot sets it"
	fi
	if [ "$setting" = off ]; then
		return 0
	fi
	if [ -f "$SAFE_FLAG" ]; then
		event safe_mode_boot "a safe-mode boot: S-VLAN TPID left as the boot sets it (SVLAN_TPID_8100=$raw)"
		return 0
	fi
	if ! param_ok; then
		event no_kernel "this kernel has no odi_switch.stag8100"
		return 0
	fi
	if param_write Y; then
		event applied "S-VLAN TPID 0x8100 asked of the driver; the driver reports whether it took in /proc/odi_omci (stag8100)"
	else
		event apply_failed "could not write odi_switch.stag8100"
	fi
	return 0
}

status() {
	raw=$(key_raw)
	setting=$(parse "$raw")
	echo "setting=$setting"
	echo "param=$(param_read)"
	echo "active=$(active)"
}

case ${1:-} in
boot)   boot ;;
status) status ;;
*)      echo "usage: $0 boot|status" >&2; exit 2 ;;
esac
exit 0
