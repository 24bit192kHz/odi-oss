#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/mcast-drop.sh and its boot step in rcs-lib.sh
# (pon_step_mcastdrop), off the device (GPON_MCAST_DROP).
#
# diag is a stub that holds one word, 0x704080, in $T/reg: register get
# prints it in the layout of the real diag, register set replaces it. The
# GPON status file is a plain file. The real flash wrapper stores the key,
# in a temporary odi.conf.
#
# What is checked: the key parsing, the boot (drop clears bit 0 only, every
# other value changes nothing, a safe-mode boot and an unfinished boot replay
# change nothing), apply (drop, pass, other bits kept, unchanged, a diag that
# cannot read, cannot write or does not keep the write), status, the apply.sh
# verb, and where the boot step sits among the PON steps.
set -u
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=test/host-flock.sh
. test/host-flock.sh
S=$PWD/rootfs/skeleton/etc/scripts/mcast-drop.sh
F=$PWD/rootfs/skeleton/etc/scripts/flash
A=$PWD/rootfs/skeleton/etc/scripts/apply.sh
LIB=$PWD/rootfs/skeleton/etc/scripts/rcs-lib.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "ok    $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; fail=$((fail + 1)); }
# t NAME PATTERN TEXT: TEXT matches the extended regex PATTERN.
t() { if [[ $3 =~ $2 ]]; then ok "$1"; else no "$1" "wanted /$2/, got: $3"; fi; }
# n NAME PATTERN TEXT: TEXT does not match.
n() { if [[ $3 =~ $2 ]]; then no "$1" "did not want /$2/, got: $3"; else ok "$1"; fi; }

mkdir -p "$T/bin" "$T/config" "$T/run"
# The stub diag. $T/noread: reads print nothing; $T/nowrite: writes fail;
# $T/lostwrite: writes succeed and do not stick.
cat > "$T/diag" <<STUB
#!/bin/sh
while read -r a b c d; do
	if [ "\$a \$b" = "register get" ]; then
		[ -f "$T/noread" ] && continue
		printf '0x%08x 0x%08x\n' "\$((\$c))" "\$(cat "$T/reg")"
	elif [ "\$a \$b" = "register set" ]; then
		[ -f "$T/nowrite" ] && exit 1
		echo "\$c \$d" >> "$T/writes"
		[ -f "$T/lostwrite" ] || echo "\$((\$d))" > "$T/reg"
	fi
done
STUB
cat > "$T/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
chmod +x "$T/diag" "$T/bin/"*

export PATH="$T/bin:$PATH"
export FLASH=$F DIAG=$T/diag GPON_STATUS=$T/status SAFE_FLAG=$T/run/safe-mode KMSG=$T/kmsg TIMEOUT=$T/bin/timeout
export ODI_CONF=$T/config/odi.conf CS=$T/config/lastgood.xml HS=$T/config/lastgood_hs.xml TMPDIR_=$T

setkey() { "$F" set GPON_MCAST_DROP "$1" > /dev/null; }
reg() { printf '0x%x' "$(cat "$T/reg")"; }
# A fresh boot: the word as the replay leaves it, the replay done.
newboot() {
	rm -rf "$T/run" "$T/noread" "$T/nowrite" "$T/lostwrite" "$T/writes"
	mkdir -p "$T/run"
	echo $((0x59)) > "$T/reg"
	printf 'state 5 (O5)\nboot_replay done\nonu_id 1\n' > "$T/status"
	: > "$T/kmsg"
}

# ---- boot, key absent: nothing changes
newboot
out=$(sh "$S" boot); rc=$?
[ "$rc" = 0 ] && ok "default boot: exit 0" || no "default boot: exit 0" "rc $rc"
t "default boot: the word is untouched" "^0x59$" "$(reg)"
t "default boot: nothing written" "^$" "$(cat "$T/writes" 2>/dev/null)"
t "default boot: nothing logged" "^$" "$(cat "$T/kmsg")$out"

# ---- the key at boot
for v in 1 "" 0 yes on 2; do
	newboot
	if [ -n "$v" ]; then setkey "$v"; else setkey ""; fi
	sh "$S" boot > /dev/null
	case $v in
	1) t "key '1': bit 0 cleared, the rest kept" "^0x58$" "$(reg)"
	   t "key '1': event=applied at notice" "^<5>mcast-drop: event=applied setting=drop .*0x00000059 -> 0x58" "$(cat "$T/kmsg")" ;;
	*) t "key '$v': the word is untouched" "^0x59$" "$(reg)" ;;
	esac
	case $v in
	yes|on|2) t "key '$v': event=bad_value" "event=bad_value setting=pass GPON_MCAST_DROP=$v" "$(cat "$T/kmsg")" ;;
	*)        n "key '$v': no bad_value" "bad_value" "$(cat "$T/kmsg")" ;;
	esac
done
setkey ""
t "an empty value removes the key" "^$" "$(grep GPON_MCAST_DROP "$ODI_CONF" 2>/dev/null)"

# ---- other bits are kept
newboot
echo $((0x1d9)) > "$T/reg"
setkey 1
sh "$S" boot > /dev/null
t "other bits kept: 0x1d9 -> 0x1d8" "^0x1d8$" "$(reg)"

# ---- a safe-mode boot, and a boot replay that did not finish
newboot
setkey 1
: > "$T/run/safe-mode"
sh "$S" boot > /dev/null
t "safe-mode boot: the word is untouched" "^0x59$" "$(reg)"
t "safe-mode boot: event=safe_mode_boot" "event=safe_mode_boot setting=drop" "$(cat "$T/kmsg")"
newboot
setkey 1
printf 'boot_replay failed -5\n' > "$T/status"
sh "$S" boot > /dev/null
t "replay failed: the word is untouched" "^0x59$" "$(reg)"
t "replay failed: event=not_booted" "event=not_booted setting=drop" "$(cat "$T/kmsg")"
printf 'boot_replay not_run\n' > "$T/status"; : > "$T/kmsg"
sh "$S" boot > /dev/null
t "replay not run: event=not_booted" "event=not_booted" "$(cat "$T/kmsg")"
rm -f "$T/status"; : > "$T/kmsg"
sh "$S" boot > /dev/null
t "no status file: event=not_booted" "event=not_booted" "$(cat "$T/kmsg")"

# ---- apply
newboot
setkey 1
out=$(sh "$S" apply); rc=$?
[ "$rc" = 0 ] && ok "apply 1: exit 0" || no "apply 1: exit 0" "rc $rc"
t "apply 1: bit 0 cleared" "^0x58$" "$(reg)"
t "apply 1: says so" "event=applied setting=drop" "$out"
out=$(sh "$S" apply); rc=$?
[ "$rc" = 0 ] && ok "apply 1 again: exit 0" || no "apply 1 again: exit 0" "rc $rc"
t "apply 1 again: event=unchanged" "event=unchanged" "$out"
t "apply 1 again: written once in all" "^1$" "$(wc -l < "$T/writes" | tr -d ' ')"
setkey 0
out=$(sh "$S" apply); rc=$?
[ "$rc" = 0 ] && ok "apply 0: exit 0" || no "apply 0: exit 0" "rc $rc"
t "apply 0: bit 0 set again, the boot value" "^0x59$" "$(reg)"
t "apply 0: event=applied setting=pass" "event=applied setting=pass" "$out"
setkey ""
echo $((0x1d8)) > "$T/reg"
sh "$S" apply > /dev/null
t "apply with no key: bit 0 set, the rest kept" "^0x1d9$" "$(reg)"

# ---- apply failures
newboot
setkey 1
: > "$T/noread"
out=$(sh "$S" apply); rc=$?
[ "$rc" = 1 ] && ok "no read: exit 1" || no "no read: exit 1" "rc $rc"
t "no read: event=apply_failed" "event=apply_failed.*could not read" "$out"
newboot
setkey 1
: > "$T/nowrite"
out=$(sh "$S" apply); rc=$?
[ "$rc" = 1 ] && ok "no write: exit 1" || no "no write: exit 1" "rc $rc"
t "no write: event=apply_failed" "event=apply_failed.*could not write" "$out"
newboot
setkey 1
: > "$T/lostwrite"
out=$(sh "$S" apply); rc=$?
[ "$rc" = 1 ] && ok "write not kept: exit 1" || no "write not kept: exit 1" "rc $rc"
t "write not kept: event=apply_failed" "event=apply_failed.*reads 00000059 after writing 0x58" "$out"
newboot
setkey 1
printf 'boot_replay not_run\n' > "$T/status"
out=$(sh "$S" apply); rc=$?
[ "$rc" = 1 ] && ok "apply before the replay: exit 1" || no "apply before the replay: exit 1" "rc $rc"
t "apply before the replay: nothing written" "^$" "$(cat "$T/writes" 2>/dev/null)"
t "apply before the replay: event=not_booted" "event=not_booted" "$out"
# a boot with a failing diag never fails the boot
newboot
setkey 1
: > "$T/nowrite"
sh "$S" boot > /dev/null; rc=$?
[ "$rc" = 0 ] && ok "boot with a failing diag: exit 0" || no "boot with a failing diag: exit 0" "rc $rc"

# ---- status
newboot
setkey 1
out=$(sh "$S" status)
t "status: setting" "setting=drop" "$out"
t "status: bit0 set" "bit0=1" "$out"
sh "$S" apply > /dev/null
t "status: bit0 clear" "bit0=0" "$(sh "$S" status)"
: > "$T/noread"
t "status: no read" "bit0=$" "$(sh "$S" status)"

# ---- apply.sh mcast
newboot
setkey 1
out=$(MCAST_DROP_SH=$S sh "$A" mcast); rc=$?
[ "$rc" = 0 ] && ok "apply.sh mcast: exit 0" || no "apply.sh mcast: exit 0" "rc $rc"
t "apply.sh mcast: runs mcast-drop.sh apply" "event=applied setting=drop" "$out"
newboot
setkey 1
: > "$T/nowrite"
MCAST_DROP_SH=$S sh "$A" mcast > /dev/null; rc=$?
[ "$rc" = 1 ] && ok "apply.sh mcast: a failure is exit 1" || no "apply.sh mcast: a failure is exit 1" "rc $rc"
t "apply.sh usage lists mcast" "mcast" "$(sh "$A" bogus 2>&1)"

# ---- the boot step
steps=$(sed -n '/^pon_steps_default()/,/^}/p' "$LIB" | grep -v '^}' | sed 's/^[[:space:]]*//')
t "boot step: right after gponact" "pon_step_gponact
pon_step_mcastdrop" "$steps"
[ "$(printf '%s\n' "$steps" | tail -n 1)" = pon_step_mcastdrop ] && ok "boot step: last in the list" || no "boot step: last in the list"
step() {
	(
		# shellcheck source=/dev/null
		. "$LIB"
		crumb() { echo "crumb $*"; }
		crumb_warn() { echo "crumb_warn $*"; }
		MCAST_DROP_SH=$S pon_step_mcastdrop
	)
}
newboot
setkey ""
out=$(step)
t "boot step, key absent: silent" "^$" "$out"
t "boot step, key absent: word untouched" "^0x59$" "$(reg)"
setkey 1
out=$(step)
t "boot step, key 1: runs boot, quietly" "^crumb pon step mcast-drop: start
crumb pon step mcast-drop: done$" "$out"
t "boot step, key 1: the word is changed" "^0x58$" "$(reg)"
grep -q 'GPON_MCAST_DROP' "$F" && ok "flash lists GPON_MCAST_DROP as an odi-only key" || no "flash lists GPON_MCAST_DROP" "missing"

echo "mcast_drop_test: $pass passed, $fail failed"
[ "$fail" = 0 ]
