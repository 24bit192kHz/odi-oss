#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# mcast-drop.sh -- the odi-only key GPON_MCAST_DROP (docs/SETTINGS.md): all
# downstream multicast on a multicast-flagged GEM flow dropped in the GPON
# MAC, for a line that carries no IPTV.
#
# Bit 0 of GPON_GEM_DS_MC_CFG (0x704080) says what the MAC multicast filter
# table means: set, the table lists the groups to drop; clear, it lists the
# groups to pass. The table is empty (the boot replay cleans it), so clearing
# the bit drops every group, joined ones included, and setting it passes
# every group. The other bits are kept: this is a read-modify-write.
#
#     mcast-drop.sh boot     the PON step (rcs-lib.sh), after gponact: with
#                            the key 1 clears bit 0; any other value changes
#                            nothing, the boot replay left the bit set. A
#                            safe-mode boot, and a boot whose replay did not
#                            finish, change nothing (the replay would write
#                            the word again).
#     mcast-drop.sh apply    the key again, live (apply.sh mcast): 1 clears
#                            bit 0, any other value sets it. Exit 1 when the
#                            word could not be read, written or confirmed, or
#                            when the boot replay has not finished.
#     mcast-drop.sh status   setting= (the key) bit0= (what the chip holds)
#
# Who writes 0x704080: only the replay of gpon_init.bin, inside the first
# gponact of a boot (and its retries, which replay the whole table again).
# A later gponact, a gpondeact, a re-registration and an OMCI MIB reset take
# the driver activate and deactivate paths, which never touch it. igmpd
# writes neither this word nor the filter table.
#
# The key: 1 drops; empty, absent, 0 or anything else passes (the default).
#
# Every outcome is one line to the kernel log (dmesg, the ramlog and syslog
# through klogd), at notice, and to stdout:
#     mcast-drop: event=NAME setting=drop|pass TEXT
set -u

# confd starts its children with no environment; export a PATH so that
# commands started through busybox timeout find /sbin and /usr/sbin too.
PATH=${PATH:+$PATH:}/sbin:/usr/sbin:/bin:/usr/bin
export PATH

FLASH=${FLASH:-/etc/scripts/flash}
DIAG=${DIAG:-/bin/diag}
GPON_STATUS=${GPON_STATUS:-/proc/odi_gpon/status}
KMSG=${KMSG:-/dev/kmsg}
SAFE_FLAG=${SAFE_FLAG:-/var/run/safe-mode}
TIMEOUT=${TIMEOUT:-timeout}
IO_S=${IO_S:-5}   # one flash get, one diag call, one status read
REG=0x704080

setting=''
raw=''

event() {
	name=$1
	shift
	line="event=$name setting=$setting $*"
	printf '<5>mcast-drop: %s\n' "$line" 2>/dev/null >> "$KMSG"
	echo "mcast-drop: $line"
}

read_key() {
	raw=$("$TIMEOUT" "$IO_S" "$FLASH" get GPON_MCAST_DROP 2>/dev/null | sed -n 's/^GPON_MCAST_DROP=//p' | head -n 1)
	if [ "$raw" = 1 ]; then setting=drop; else setting=pass; fi
	if [ -n "$raw" ] && [ "$raw" != 0 ] && [ "$raw" != 1 ]; then
		event bad_value "GPON_MCAST_DROP=$raw is neither 0 nor 1; passing multicast"
	fi
}

# reg_read: the word as hex digits, nothing when diag fails.
reg_read() {
	printf 'register get %s 1\n' "$REG" | "$TIMEOUT" "$IO_S" "$DIAG" 2>/dev/null |
		sed -n 's/^0x[0-9a-fA-F]* *0x\([0-9a-fA-F]*\).*/\1/p' | head -n 1
}

reg_write() {
	printf 'register set %s %s\n' "$REG" "$1" | "$TIMEOUT" "$IO_S" "$DIAG" > /dev/null 2>&1
}

# booted: the boot replay of gpon_init.bin finished, so nothing writes the
# word again until the next boot.
booted() {
	"$TIMEOUT" "$IO_S" cat "$GPON_STATUS" 2>/dev/null | grep -q '^boot_replay done$'
}

# set_bit0 1|0: read, change bit 0 only, write, read back.
set_bit0() {
	want=$1
	cur=$(reg_read)
	if [ -z "$cur" ]; then
		event apply_failed "could not read $REG"
		return 1
	fi
	if [ "$want" = 1 ]; then
		new=$(( 0x$cur | 1 ))
	else
		new=$(( 0x$cur & ~1 ))
	fi
	new=$(printf '0x%x' "$new")
	if [ $(( 0x$cur )) -eq $(( new )) ]; then
		event unchanged "$REG already holds $new"
		return 0
	fi
	if ! reg_write "$new"; then
		event apply_failed "could not write $REG"
		return 1
	fi
	back=$(reg_read)
	if [ -z "$back" ] || [ $(( 0x$back )) -ne $(( new )) ]; then
		event apply_failed "$REG reads ${back:-nothing} after writing $new"
		return 1
	fi
	event applied "$REG 0x$cur -> $new"
	return 0
}

boot() {
	read_key
	[ "$setting" = drop ] || return 0
	if [ -f "$SAFE_FLAG" ]; then
		event safe_mode_boot "a safe-mode boot does not activate the PON: multicast left as it is"
		return 0
	fi
	if ! booted; then
		event not_booted "the boot replay did not finish, so it would write $REG again; run apply.sh mcast once the PON is up"
		return 0
	fi
	set_bit0 0 || :
	return 0
}

apply() {
	read_key
	if ! booted; then
		event not_booted "the boot replay has not finished; nothing written"
		return 1
	fi
	if [ "$setting" = drop ]; then
		set_bit0 0
	else
		set_bit0 1
	fi
}

status() {
	read_key
	echo "setting=$setting"
	cur=$(reg_read)
	if [ -n "$cur" ]; then echo "bit0=$(( 0x$cur & 1 ))"; else echo "bit0="; fi
}

case ${1:-} in
boot)   boot ;;
apply)  apply || exit 1 ;;
status) status ;;
*)      echo "usage: $0 boot|apply|status" >&2; exit 2 ;;
esac
exit 0
