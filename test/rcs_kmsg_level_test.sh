#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# The boot lines rcS writes to the kernel log carry a level (odi-oss #630).
# Written with no <N> prefix they got the kernel default, 4 (warning), so
# every progress line of a good boot showed as a warning in the web UI log.
#
# Checked: crumb and kmsg write at 6 (info), crumb_warn and kmsg_warn at 4;
# a PON step that returns 0 is info, one that returns an error or nothing
# is a warning; and the rcS.dev crumb keeps the same levels.
# shellcheck disable=SC2329 # the stubs are called by the sourced step
set -u
cd "$(dirname "$0")/.." || exit 1
LIB=$PWD/rootfs/skeleton/etc/scripts/rcs-lib.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "ok    $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; printf '        wanted: %s\n        got:    %s\n' "$2" "$3"; fail=$((fail + 1)); }
eq() { if [ "$3" = "$2" ]; then ok "$1"; else no "$1" "$2" "$3"; fi; }

export RCS_KMSG=$T/kmsg
# shellcheck source=/dev/null
. "$LIB"
# Each write replaces the file (the code writes with >, which is what
# /dev/kmsg wants), so the file holds the last line only.
last() { cat "$RCS_KMSG"; }

crumb "pon steps done"; eq "crumb is info" "<6>rcS: pon steps done" "$(last)"
kmsg "start"; eq "kmsg is info" "<6>rcS: start" "$(last)"
crumb_warn "watchdog NOT confirmed: x"; eq "crumb_warn is a warning" "<4>rcS: watchdog NOT confirmed: x" "$(last)"
kmsg_warn "required mount missing: /var"; eq "kmsg_warn is a warning" "<4>rcS: required mount missing: /var" "$(last)"

# pon_step with the /proc verb file stubbed: the ret line takes its level
# from the value the driver hands back.
# The verb write comes right after the start line: keep that line.
write_proc_bounded() { cat "$RCS_KMSG" > "$T/start"; }
STEP_RET=0
read_proc_bounded() { [ -n "$STEP_RET" ] || return 1; echo "$STEP_RET"; }
pon_step gponact; eq "a step that returns 0 is info" "<6>rcS: pon step gponact: ret 0" "$(last)"
STEP_RET=-5
pon_step gponact; eq "a step that returns an error is a warning" "<4>rcS: pon step gponact: ret -5" "$(last)"
STEP_RET=
if ( set -e; pon_step gponsn ); then
	ok "a failed read does not stop a set -e caller"
else
	no "a failed read does not stop a set -e caller" "exit 0" "exit $?"
fi
eq "a step with no ret is a warning" "<4>rcS: pon step gponsn: ret " "$(last)"
eq "the start line is info" "<6>rcS: pon step gponsn: start" "$(cat "$T/start")"

# rcS.dev redefines crumb (it also writes the flash breadcrumbs); its levels
# must be the same. Only the two functions are taken from it.
eval "$(sed -n '/^crumb_file() {/,/^}/p; /^crumb() {/p; /^crumb_warn() {/p' rootfs/skeleton/etc/init.d/rcS.dev)"
crumb "dev crumb"; eq "rcS.dev crumb is info" "<6>rcS: dev crumb" "$(last)"
crumb_warn "dev warn"; eq "rcS.dev crumb_warn is a warning" "<4>rcS: dev warn" "$(last)"

echo "rcs_kmsg_level: $pass ok, $fail failed"
[ "$fail" = 0 ]
