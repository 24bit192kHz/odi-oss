#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/svlan-tpid.sh and its call from network.sh,
# off the device (SVLAN_TPID_8100).
#
# The kernel parameter and /proc/odi_omci are plain files here. The real
# flash wrapper stores the key, in a temporary odi.conf.
#
# What is checked: the key parsing (absent, empty, 1, 0, anything else), the
# boot (default writes nothing, 1 writes Y, a safe-mode boot, no kernel
# parameter), status with the driver readback, that there is no live verb
# (the key is read at boot only), and the call from network.sh.
set -u
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=test/host-flock.sh
. test/host-flock.sh
S=$PWD/rootfs/skeleton/etc/scripts/svlan-tpid.sh
F=$PWD/rootfs/skeleton/etc/scripts/flash
A=$PWD/rootfs/skeleton/etc/scripts/apply.sh
N=$PWD/rootfs/skeleton/etc/scripts/network.sh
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
export FLASH=$F PARAM_DIR=$T/param SAFE_FLAG=$T/run/safe-mode KMSG=$T/kmsg ODI_OMCI=$T/odi_omci
export TIMEOUT=$T/bin/timeout
export ODI_CONF=$T/config/odi.conf CS=$T/config/lastgood.xml HS=$T/config/lastgood_hs.xml TMPDIR_=$T

setkey() { "$F" set SVLAN_TPID_8100 "$1" > /dev/null; }
# A fresh boot: the parameter as the kernel starts it, nothing logged.
newboot() {
	rm -rf "$T/run"
	mkdir -p "$T/run" "$T/param"
	echo N > "$T/param/stag8100"
	printf 'registered: type=1 pid=5\nstag8100 0\nframes_delivered 0\n' > "$T/odi_omci"
	: > "$T/kmsg"
}
param() { cat "$T/param/stag8100"; }

# ---- boot, key absent: nothing written, nothing logged
newboot
echo sentinel > "$T/param/stag8100"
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
	   t "key '1': event=applied at notice" "^<5>svlan-tpid: event=applied setting=on " "$(cat "$T/kmsg")" ;;
	*) t "key '$v': stays N" "^N$" "$(param)" ;;
	esac
	case $v in
	yes|on|2) t "key '$v': event=bad_value" "event=bad_value setting=off SVLAN_TPID_8100=$v" "$(cat "$T/kmsg")" ;;
	*)        n "key '$v': no bad_value" "bad_value" "$(cat "$T/kmsg")" ;;
	esac
done
setkey ""
t "an empty value removes the key" "^$" "$(grep SVLAN_TPID_8100 "$ODI_CONF" 2>/dev/null)"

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
rm -f "$T/param/stag8100"
sh "$S" boot > /dev/null; rc=$?
[ "$rc" = 0 ] && ok "no kernel: boot still exits 0" || no "no kernel: boot exits 0" "rc $rc"
t "no kernel: event=no_kernel" "event=no_kernel" "$(cat "$T/kmsg")"

# ---- status: the key, the parameter and the driver readback
newboot
setkey 1
echo Y > "$T/param/stag8100"
printf 'registered:\nstag8100 1\n' > "$T/odi_omci"
t "status: setting, param and active" "^setting=on"$'\n'"param=Y"$'\n'"active=1$" "$(sh "$S" status)"
printf 'registered:\nstag8100 0\n' > "$T/odi_omci"
t "status: the driver says it did not take" "active=0$" "$(sh "$S" status)"
printf 'registered:\n' > "$T/odi_omci"
t "status: an older driver has no line" "active=$" "$(sh "$S" status)"

# ---- REBOOT class: there is no live verb
t "apply.sh has no verb for it" "^$" "$(grep -i 'svlan' "$A" | grep -v '^[[:space:]]*#')"

# ---- placement and the key store
t "network.sh calls svlan-tpid.sh boot" "SVLAN_TPID_SH\" boot" "$(cat "$N")"
t "the flash wrapper lists the key" "SVLAN_TPID_8100" "$(grep '^ODI_KEYS=' "$F")"
setkey 1
t "flash get returns the key" "^SVLAN_TPID_8100=1$" "$("$F" get SVLAN_TPID_8100)"

echo "svlan_tpid_test: $pass ok, $fail failed"
[ "$fail" = 0 ]
