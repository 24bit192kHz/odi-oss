#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/host-pause.sh, its apply.sh verb and its call
# from network.sh, off the device (HOST_PAUSE).
#
# The kernel parameter is a plain file here. The real flash wrapper stores
# the key, in a temporary odi.conf.
#
# What is checked: the key parsing (absent, empty, 1, 0, anything else), the
# boot (default writes nothing, 1 writes Y, a safe-mode boot, no kernel
# parameter), apply (1, 0, absent), status, the apply.sh verb, that the
# boot sits after the host mode in network.sh, and that the mode scripts
# never write the parameter (so a mode change keeps the setting).
set -u
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=test/host-flock.sh
. test/host-flock.sh
S=$PWD/rootfs/skeleton/etc/scripts/host-pause.sh
F=$PWD/rootfs/skeleton/etc/scripts/flash
A=$PWD/rootfs/skeleton/etc/scripts/apply.sh
N=$PWD/rootfs/skeleton/etc/scripts/network.sh
D=$PWD/rootfs/skeleton/etc/scripts
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "ok    $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; fail=$((fail + 1)); }
# t NAME PATTERN TEXT: TEXT matches the extended regex PATTERN.
t() { if [[ $3 =~ $2 ]]; then ok "$1"; else no "$1" "wanted /$2/, got: $3"; fi; }
# n NAME PATTERN TEXT: TEXT does not match.
n() { if [[ $3 =~ $2 ]]; then no "$1" "did not want /$2/, got: $3"; else ok "$1"; fi; }

mkdir -p "$T/bin" "$T/config" "$T/run" "$T/param"
# The timeout stub: drop the seconds, run the command.
cat > "$T/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
chmod +x "$T/bin/timeout"

export PATH="$T/bin:$PATH"
export FLASH=$F PARAM_DIR=$T/param SAFE_FLAG=$T/run/safe-mode KMSG=$T/kmsg
export TIMEOUT=$T/bin/timeout HOST_PAUSE_SH=$S
export ODI_CONF=$T/config/odi.conf CS=$T/config/lastgood.xml HS=$T/config/lastgood_hs.xml TMPDIR_=$T

setkey() { "$F" set HOST_PAUSE "$1" > /dev/null; }
# A fresh boot: the parameter as the kernel starts it, nothing logged.
newboot() {
	rm -rf "$T/run"
	mkdir -p "$T/run" "$T/param"
	echo N > "$T/param/host_pause"
	: > "$T/kmsg"
}
param() { cat "$T/param/host_pause"; }

# ---- boot, key absent: nothing written, nothing logged
newboot
echo sentinel > "$T/param/host_pause"
out=$(sh "$S" boot); rc=$?
[ "$rc" = 0 ] && ok "default boot: exit 0" || no "default boot: exit 0" "rc $rc"
t "default boot: the parameter is not touched" "^sentinel$" "$(param)"
t "default boot: nothing logged" "^$" "$(cat "$T/kmsg")$out"

# ---- the key
for v in 1 "" 0 yes on 2; do
	newboot
	setkey "$v"
	sh "$S" boot > /dev/null
	case $v in
	1) t "key '1': Y" "^Y$" "$(param)"
	   t "key '1': event=applied at notice" "^<5>host-pause: event=applied setting=on " "$(cat "$T/kmsg")" ;;
	*) t "key '$v': stays N" "^N$" "$(param)" ;;
	esac
	case $v in
	yes|on|2) t "key '$v': event=bad_value" "event=bad_value setting=off HOST_PAUSE=$v" "$(cat "$T/kmsg")" ;;
	*)        n "key '$v': no bad_value" "bad_value" "$(cat "$T/kmsg")" ;;
	esac
done
setkey ""
t "an empty value removes the key" "^$" "$(grep HOST_PAUSE "$ODI_CONF" 2>/dev/null)"

# ---- a safe-mode boot leaves it off whatever the key says
newboot
setkey 1
: > "$T/run/safe-mode"
sh "$S" boot > /dev/null
t "safe-mode boot: left N" "^N$" "$(param)"
t "safe-mode boot: event=safe_mode_boot" "event=safe_mode_boot setting=on " "$(cat "$T/kmsg")"

# ---- a kernel without the parameter
newboot
setkey 1
rm -f "$T/param/host_pause"
sh "$S" boot > /dev/null; rc=$?
[ "$rc" = 0 ] && ok "no kernel: boot still exits 0" || no "no kernel: boot exits 0" "rc $rc"
t "no kernel: event=no_kernel" "event=no_kernel" "$(cat "$T/kmsg")"
sh "$S" apply > /dev/null; rc=$?
[ "$rc" = 1 ] && ok "no kernel: apply exits 1" || no "no kernel: apply exits 1" "rc $rc"

# ---- apply: on, then off again live
newboot
setkey 1
out=$(sh "$S" apply); rc=$?
[ "$rc" = 0 ] && ok "apply 1: exit 0" || no "apply 1: exit 0" "rc $rc"
t "apply 1: Y" "^Y$" "$(param)"
t "apply 1: event=applied" "event=applied setting=on " "$out"
setkey 0
out=$(sh "$S" apply); rc=$?
[ "$rc" = 0 ] && ok "apply 0: exit 0" || no "apply 0: exit 0" "rc $rc"
t "apply 0: back to N" "^N$" "$(param)"
t "apply 0: event=applied setting=off" "event=applied setting=off " "$out"
setkey ""
echo Y > "$T/param/host_pause"
sh "$S" apply > /dev/null
t "apply, key absent: N" "^N$" "$(param)"

# ---- status
newboot
setkey 1
echo Y > "$T/param/host_pause"
t "status: setting and param" "^setting=on"$'\n'"param=Y$" "$(sh "$S" status)"

# ---- the apply.sh verb
newboot
setkey 1
sh "$A" pause > /dev/null; rc=$?
[ "$rc" = 0 ] && ok "apply.sh pause: exit 0" || no "apply.sh pause: exit 0" "rc $rc"
t "apply.sh pause: Y" "^Y$" "$(param)"
setkey 0
sh "$A" pause > /dev/null
t "apply.sh pause with the key 0: N" "^N$" "$(param)"
t "apply.sh usage lists pause" "sfp\|pause" "$(sh "$A" bogus 2>&1)"

# ---- placement: network.sh runs it after the host mode, and the mode
# scripts never write host_pause, so a mode change keeps the setting
t "network.sh: the pause boot follows the host-serdes boot" "HOST_SERDES_SH\" boot.*HOST_PAUSE_SH\" boot" \
	"$(tr '\n' ' ' < "$N")"
n "host-serdes.sh never writes host_pause" "host_pause" "$(cat "$D/host-serdes.sh")"
n "host-autoneg.sh never writes host_pause" "host_pause" "$(cat "$D/host-autoneg.sh")"
t "the flash wrapper lists the key" "HOST_PAUSE" "$(grep '^ODI_KEYS=' "$F")"
setkey 1
t "flash get returns the key" "^HOST_PAUSE=1$" "$("$F" get HOST_PAUSE)"

echo "host_pause_test: $pass ok, $fail failed"
[ "$fail" = 0 ]
