#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

#
# rootfs/skeleton/etc/scripts/slot-state.sh, off the device. nv is a stub
# that prints the two environment copies in the shape the real one does
# (nv getenv: "Valid environment: N" then the pairs; nv fallback:
# "Fallback environment: N" then the pairs, or an error and exit 1 when
# there is no valid second copy); /proc/cmdline and /proc/mtd are
# fixtures. Checks the state file, the motd and the syslog line for every
# shape the environment can take. `nv commit` itself is tested in
# src/nv/test.
set -u
cd "$(dirname "$0")/.." || exit 1
S=$PWD/rootfs/skeleton/etc/scripts/slot-state.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { echo "ok    $1"; pass=$((pass + 1)); }
no() {
	echo "FAIL  $1"
	for f in state motd log; do [ -f "$T/$f" ] && sed "s/^/        $f: /" "$T/$f"; done
	fail=$((fail + 1))
}
# st <what> <KEY=value>: that line is in the state file.
st()    { if grep -qx -- "$2" "$T/state"; then ok "$1"; else no "$1 (wanted '$2' in the state file)"; fi; }
motd()  { if grep -q -- "$2" "$T/motd"; then ok "$1"; else no "$1 (wanted /$2/ in the motd)"; fi; }
quiet() { if [ ! -s "$T/motd" ] && [ ! -s "$T/log" ]; then ok "$1"; else no "$1 (wanted an empty motd and no log line)"; fi; }
logged() { if grep -q -- "$2" "$T/log" 2>/dev/null; then ok "$1"; else no "$1 (wanted /$2/ in syslog)"; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/nv" <<EOF
#!/bin/sh
p=\$(cat "$T/primary"); f=\$((3 - p))
case "\$1" in
getenv)
	# \$T/primary_rc: a failed read that printed the copy all the same.
	[ -f "$T/primary_rc" ] && { echo "Valid environment: \$p"; cat "$T/env\$p"; echo; exit "\$(cat "$T/primary_rc")"; }
	# \$T/primary_nohead: an exit 0 with the pairs and no header line.
	[ -f "$T/primary_nohead" ] && { cat "$T/env\$p"; echo; exit 0; }
	[ -s "$T/env\$p" ] || { echo "nv: no valid environment in env or env2"; exit 1; }
	echo "Valid environment: \$p"; cat "$T/env\$p"; echo; exit 0 ;;
fallback)
	# \$T/fallback_rc: a read that gave no dump to go by, with that status.
	[ -f "$T/fallback_rc" ] && { echo "Fallback environment: \$f"; cat "$T/env\$f"; echo; exit "\$(cat "$T/fallback_rc")"; }
	[ -s "$T/env\$f" ] || { echo "nv: no valid second copy of the environment"; exit 1; }
	echo "Fallback environment: \$f"; cat "$T/env\$f"; echo; exit 0 ;;
slotcheck)
	echo "\$2" > "$T/slotcheck.asked"
	# What the state file says while nv would be reading the flash.
	cp "$T/state" "$T/state.during" 2>/dev/null
	cp "$T/motd" "$T/motd.during" 2>/dev/null
	# \$T/slotcheck: the exit status on line 1, what nv prints after it
	# (SLOT is the slot asked about); absent, the slot passes.
	if [ -f "$T/slotcheck" ]; then
		sed 1d "$T/slotcheck" | sed "s/SLOT/\$2/"
		exit "\$(head -n 1 "$T/slotcheck")"
	fi
	echo "nv: slot \$2: passes the partial check (uImage 1172619 bytes, header and data CRC match; squashfs superblock, 1542606 bytes); this is not proof that it boots"
	exit 0 ;;
esac
exit 1
EOF
cat > "$T/bin/logger" <<EOF
#!/bin/sh
shift 4
echo "\$*" >> "$T/log"
EOF
# Only where the host has none (macOS): the bounds are a device concern.
if ! command -v timeout >/dev/null 2>&1; then
	printf '#!/bin/sh\nshift\nexec "$@"\n' > "$T/bin/timeout"
fi
chmod +x "$T/bin/"*
printf 'mtd5: 00300000 00001000 "r0"\nmtd7: 00300000 00001000 "r1"\n' > "$T/mtd"
: > "$T/devlog"

# env1 / env2: the pairs of each copy; $T/primary: which one U-Boot boots.
setup() {
	rm -f "$T/state" "$T/motd" "$T/log" "$T/slotcheck" "$T/slotcheck.asked" "$T/state.during" "$T/motd.during" \
	    "$T/fallback_rc" "$T/primary_rc" "$T/primary_nohead"
	envs "$@"
}
# The same, leaving the state file alone: the stick after the boot.
envs() {
	printf 'bootdelay=1\nsw_active=%s\nsw_commit=%s\nsw_tryactive=%s\n' "$2" "$3" "$4" > "$T/env1"
	printf 'bootdelay=1\nsw_active=%s\nsw_commit=%s\nsw_tryactive=%s\n' "$5" "$6" "$7" > "$T/env2"
	echo "$1" > "$T/primary"
	echo "console=ttyS0,115200 root=31:7 rootfstype=squashfs" > "$T/cmdline"
}
run() {
	env PATH="$T/bin:$PATH" NV="$T/bin/nv" LOGGER="$T/bin/logger" \
	    PROC_CMDLINE="$T/cmdline" PROC_MTD="$T/mtd" STATE="$T/state" \
	    MOTD="$T/motd" DEV_LOG="$T/devlog" RCS_DEV="$PWD/rootfs/skeleton/etc/init.d/rcS.dev" \
	    CONFIRM_ARP_FILE="$T/confirm-arp" BREADCRUMBS_ON="$T/breadcrumbs.on" \
	    SAFE_FLAG="$T/safe-mode" \
	    sh "$S" > "$T/out" 2>&1
	echo $? > "$T/rc"
}

echo "== a trial: slot 1 running, both copies still commit slot 0"
#     primary  env1: active commit try    env2: active commit try
setup 2        0 0 1                      1 0 2
run
st "running slot from root=31:7" "running=1"
st "sw_active from the primary copy" "sw_active=1"
st "the primary copy is named" "primary_copy=2"
st "primary sw_commit" "primary_sw_commit=0"
st "the fallback copy is named" "fallback_copy=1"
st "fallback sw_commit" "fallback_sw_commit=0"
st "the next reset boots slot 0" "next_boot=0"
st "uncommitted=1" "uncommitted=1"
motd "the motd says TRIAL BOOT" "TRIAL BOOT: running slot 1, which is not committed (sw_commit=0 in both copies)"
motd "and where the next reboot goes" "The next reboot returns to slot 0"
motd "and how to commit" "Commit with: nv commit 1 && slot-state.sh"
logged "and it goes to syslog" "TRIAL BOOT: running slot 1"
if [ "$(cat "$T/rc")" = 0 ]; then ok "exit 0"; else no "exit 0"; fi

echo "== committed in both copies: nothing to say"
setup 2        1 1 2                      1 1 2
run
st "uncommitted=0" "uncommitted=0"
st "next_boot is the running slot" "next_boot=1"
quiet "empty motd, no syslog line"

echo "== committed in the primary copy only (a plain nv setenv)"
setup 2        0 0 1                      1 1 2
run
st "uncommitted=1" "uncommitted=1"
st "next_boot is still this slot" "next_boot=1"
motd "HALF COMMITTED, naming the fallback copy" "HALF COMMITTED: running slot 1 is committed in the primary copy (2), but the fallback copy (1) still says sw_commit=0"
motd "and the fix" "Fix with: nv commit 1"

echo "== committed in the fallback copy only"
setup 2        1 1 2                      1 0 2
run
st "uncommitted=1" "uncommitted=1"
motd "says which copy disagrees" "committed only in the fallback copy (1); the primary copy (2) says sw_commit=0"
motd "and where the next reboot goes" "The next reboot returns to slot 0"

echo "== the two copies disagree with each other and with the running slot"
setup 1        1 0 2                      0 2 2
run
st "an invalid sw_commit reads as empty" "fallback_sw_commit="
motd "both values named" "sw_commit=0 in the primary copy (1), unset in the fallback copy (2)"

echo "== a new trial already armed: next_boot follows sw_tryactive"
setup 2        1 1 2                      1 1 0
run
st "committed" "uncommitted=0"
st "but the next reset boots the armed trial" "next_boot=0"

echo "== slot 0 running"
setup 1        0 1 2                      1 1 0
echo "console=ttyS0 root=31:5" > "$T/cmdline"
run
st "running=0" "running=0"
motd "TRIAL BOOT of slot 0" "TRIAL BOOT: running slot 0, which is not committed (sw_commit=1 in both copies). The next reboot returns to slot 1. Commit with: nv commit 0"

echo "== no valid fallback copy"
setup 2        0 0 1                      1 1 2
: > "$T/env1"
run
st "fallback_copy is empty" "fallback_copy="
st "committed, on the one copy there is" "uncommitted=0"
quiet "nothing to say"
setup 2        0 0 1                      1 0 2
: > "$T/env1"
run
motd "a trial with one copy says so" "sw_commit=0, and there is no valid fallback copy"

echo "== the state cannot be told"
setup 2        0 0 1                      1 0 2
echo "console=ttyS0 rdinit=/init" > "$T/cmdline"
run
st "no running slot" "running="
st "uncommitted is empty, not 0 or 1" "uncommitted="
motd "the motd says unknown" "SLOT STATE UNKNOWN: no root=31:N"
setup 2        0 0 1                      1 0 2
echo "console=ttyS0 root=31:9" > "$T/cmdline"
run
st "root= naming neither r0 nor r1" "running="
setup 2        0 0 1                      1 0 2
: > "$T/env1"; : > "$T/env2"
run
st "no environment: running slot still recorded" "running=1"
st "and uncommitted is empty" "uncommitted="
motd "the motd says so" "nv could not read a valid U-Boot environment"

echo "== a read that gave no dump to go by"
# A committed slot whose fallback read fails: exit 3, or the bound. What nv
# printed first is not taken, and the state is unknown, not committed.
for rc in 3 124 143; do
	setup 2        0 0 1                      1 1 2
	echo "$rc" > "$T/fallback_rc"
	run
	st "fallback exit $rc: no fallback copy taken" "fallback_copy="
	st "fallback exit $rc: uncommitted is empty, not 0" "uncommitted="
	motd "fallback exit $rc: the motd says unknown" "no usable answer for the fallback copy"
done
setup 2        0 0 1                      1 1 2
echo 1 > "$T/fallback_rc"
run
st "fallback exit 1 without its line: unknown too" "uncommitted="
for rc in 3 124; do
	setup 2        0 0 1                      1 1 2
	echo "$rc" > "$T/primary_rc"
	run
	st "getenv exit $rc: no primary copy taken" "primary_copy="
	st "getenv exit $rc: uncommitted is empty" "uncommitted="
	st "getenv exit $rc: no sw_active from what it printed" "sw_active="
	st "getenv exit $rc: no sw_tryactive either" "sw_tryactive="
	st "getenv exit $rc: no primary sw_commit" "primary_sw_commit="
	st "getenv exit $rc: and no next_boot" "next_boot="
done
setup 2        0 0 1                      1 1 2
echo 3 > "$T/fallback_rc"
run
st "fallback exit 3: no fallback sw_commit from what it printed" "fallback_sw_commit="
setup 2        0 0 1                      1 1 2
touch "$T/primary_nohead"
run
st "getenv exit 0 without its header: no primary copy" "primary_copy="
st "  no sw_commit from its pairs" "primary_sw_commit="
st "  and no next_boot" "next_boot="

echo "== files are replaced by rename and nothing else is left behind"
setup 2        0 0 1                      1 0 2
run
if [ -z "$(find "$T" -maxdepth 1 -name '*.tmp.*')" ]; then ok "no temp files left"; else no "no temp files left"; fi
if [ "$(wc -l < "$T/state" | tr -d ' ')" = 12 ]; then ok "the state file has its twelve keys"; else no "the state file has its twelve keys"; fi

# After `nv commit` the web UI runs this again. confd starts its children
# with NO environment, and the script must neither depend on a PATH it was not
# given nor sit out the boot-time wait for syslogd a second time.
echo "== a refresh after a commit (the web UI path)"
setup 2        0 0 1                      1 0 2
run
envs 2         1 1 2                      1 1 2
rm -f "$T/devlog" "$T/log"
SH=$(command -v sh)
# SLOT_STATE_PATH only adds the directory of this host's timeout (homebrew's
# is outside the system dirs); with no PATH given, the script still has to
# find sed, head and sleep by itself.
TD=$(dirname "$(command -v timeout || echo "$T/bin/timeout")")
env -i SLOT_STATE_PATH="$T/bin:$TD:/usr/bin:/bin" NV="$T/bin/nv" LOGGER="$T/bin/logger" \
    PROC_CMDLINE="$T/cmdline" PROC_MTD="$T/mtd" STATE="$T/state" MOTD="$T/motd" \
    DEV_LOG="$T/devlog" "$SH" "$S" > "$T/out" 2>&1
st "a run with no environment re-reads the committed state" "uncommitted=0"
st "and sw_commit of both copies" "primary_sw_commit=1"
quiet "and the notice is cleared"
# Back to a trial, no /dev/log and a long wait: the refresh must not wait.
envs 2         0 0 1                      1 0 2
rm -f "$T/log"
t0=$SECONDS
env PATH="$T/bin:$PATH" NV="$T/bin/nv" LOGGER="$T/bin/logger" LOG_WAIT_S=4 \
    PROC_CMDLINE="$T/cmdline" PROC_MTD="$T/mtd" STATE="$T/state" MOTD="$T/motd" \
    DEV_LOG="$T/devlog" "$SH" "$S" > "$T/out" 2>&1
if [ $((SECONDS - t0)) -lt 2 ]; then ok "a later run does not wait for syslogd"; else no "a later run does not wait for syslogd (took $((SECONDS - t0)) s)"; fi
logged "and still logs the notice" "TRIAL BOOT: running slot 1"
# The first run of a boot (no state file yet) keeps its bounded wait.
rm -f "$T/state" "$T/log"
t0=$SECONDS
env PATH="$T/bin:$PATH" NV="$T/bin/nv" LOGGER="$T/bin/logger" LOG_WAIT_S=2 \
    PROC_CMDLINE="$T/cmdline" PROC_MTD="$T/mtd" STATE="$T/state" MOTD="$T/motd" \
    DEV_LOG="$T/devlog" "$SH" "$S" > "$T/out" 2>&1
if [ $((SECONDS - t0)) -ge 2 ]; then ok "the first run of a boot still waits for syslogd"; else no "the first run of a boot still waits for syslogd"; fi
logged "and logs after the wait" "TRIAL BOOT: running slot 1"

echo "== the other slot: a partial check, after the state file is first written"
setup 2        1 1 2                      1 1 2
run
st "other_slot is the slot not running" "other_slot=0"
if [ "$(cat "$T/slotcheck.asked" 2>/dev/null)" = 0 ]; then ok "nv slotcheck is asked about slot 0"; else no "nv slotcheck is asked about slot 0"; fi
st "a pass is recorded" "other_slot_check=ok"
st "with what nv said, partial check and all" "other_slot_detail=slot 0: passes the partial check (uImage 1172619 bytes, header and data CRC match; squashfs superblock, 1542606 bytes); this is not proof that it boots"
quiet "a pass on a committed slot adds nothing to the banner"
if [ "$(sed -n 9p "$T/state")" = "uncommitted=0" ] && [ "$(sed -n 10p "$T/state")" = "other_slot=0" ]; then
	ok "the new keys come after uncommitted (metricsd reads the first 512 bytes)"
else no "the new keys come after uncommitted"; fi
if grep -qx "uncommitted=0" "$T/state.during" 2>/dev/null && grep -qx "other_slot_check=pending" "$T/state.during"; then
	ok "the state file is complete, check pending, while nv reads the flash (trial-guard waits for it)"
else no "the state file is complete, check pending, while nv reads the flash"; fi

setup 2        1 1 2                      1 1 2
printf '1\nnv: slot SLOT: FAILS the partial check: kernel: uImage data CRC does not match (incomplete or changed)\n' > "$T/slotcheck"
run
st "a failure is recorded" "other_slot_check=fail"
st "with the reason alone" "other_slot_detail=kernel: uImage data CRC does not match (incomplete or changed)"
motd "committed: the banner says there is no way back" "OTHER SLOT BROKEN: slot 0 fails a partial check (kernel: uImage data CRC does not match (incomplete or changed)), so it would not boot as it is, and there is no working slot to go back to. Flash it again (fwu.sh) to have one."
motd "and how to check again" "Check again with: nv slotcheck 0 && slot-state.sh"
logged "and it goes to syslog" "OTHER SLOT BROKEN: slot 0"
if grep -q "TRIAL BOOT" "$T/motd"; then no "no trial notice on a committed slot"; else ok "no trial notice on a committed slot"; fi

setup 2        0 0 1                      1 0 2
printf '1\nnv: slot SLOT: FAILS the partial check: rootfs: no squashfs magic (erased or not a squashfs)\n' > "$T/slotcheck"
run
motd "a trial still gets its own notice" "TRIAL BOOT: running slot 1"
motd "and the broken slot is where the next reboot goes" "OTHER SLOT BROKEN: slot 0 fails a partial check (rootfs: no squashfs magic (erased or not a squashfs)), so it would not boot as it is, and the next reboot boots it: until it is flashed again or slot 1 is committed, a reboot leaves the stick on a slot that does not boot."
logged "both lines go to syslog" "TRIAL BOOT: running slot 1"
logged "the second too" "OTHER SLOT BROKEN: slot 0"
if grep -qx "uncommitted=1" "$T/state.during" 2>/dev/null; then ok "the trial is in the state file before the check"; else no "the trial is in the state file before the check"; fi

# A refresh (the state file is there) starts from the last result for the
# same slot: confd may cut it short at 12 s, and that must not wipe the
# warning. Here the failure from just above is still in the file.
printf '0\nnv: slot SLOT: passes the partial check (x); this is not proof that it boots\n' > "$T/slotcheck"
envs 2         0 0 1                      1 0 2
run
if grep -qx "other_slot_check=fail" "$T/state.during" 2>/dev/null && grep -q "OTHER SLOT BROKEN" "$T/motd.during" 2>/dev/null; then
	ok "a refresh keeps the last failure until the new check has answered"
else no "a refresh keeps the last failure until the new check has answered"; fi
st "and then takes the new result" "other_slot_check=ok"
if grep -q "OTHER SLOT" "$T/motd"; then no "a pass clears the warning"; else ok "a pass clears the warning"; fi
# Another slot in the file (the stick booted the other way): pending.
sed -i.bak 's/^other_slot=0$/other_slot=1/; s/^other_slot_check=ok$/other_slot_check=fail/' "$T/state" && rm -f "$T/state.bak"
run
if grep -qx "other_slot_check=pending" "$T/state.during" 2>/dev/null; then ok "a result for another slot is not carried over"; else no "a result for another slot is not carried over"; fi

setup 2        1 1 2                      1 1 2
printf '2\nnv: slot SLOT: not checked: kernel: could not read the partition\n' > "$T/slotcheck"
run
st "a read failure is unknown, not a failure" "other_slot_check=unknown"
st "with the reason" "other_slot_detail=kernel: could not read the partition"
motd "and the banner says it was not checked" "OTHER SLOT UNCHECKED: slot 0 could not be checked (kernel: could not read the partition)"
if [ -s "$T/log" ]; then no "an unchecked slot is not logged as a warning"; else ok "an unchecked slot is not logged as a warning"; fi

setup 2        1 1 2                      1 1 2
printf '1\nnv: unknown verb\n' > "$T/slotcheck"
run
st "an exit 1 without the FAILS line (an older nv) is unknown" "other_slot_check=unknown"
st "and says nv gave no answer" "other_slot_detail=nv slotcheck gave no answer (exit 1)"
setup 2        1 1 2                      1 1 2
printf '0\n' > "$T/slotcheck"
run
st "an exit 0 with no pass line is not a pass" "other_slot_check=unknown"

echo "== the other slot is not checked when the running one is unknown"
setup 2        0 0 1                      1 0 2
echo "console=ttyS0 rdinit=/init" > "$T/cmdline"
run
st "no other slot" "other_slot="
st "and no check" "other_slot_check="
if [ -f "$T/slotcheck.asked" ]; then no "nv slotcheck is not run"; else ok "nv slotcheck is not run"; fi

echo "== development aids in the banner, on a committed slot too"
rm -f "$T/confirm-arp" "$T/breadcrumbs.on"
setup 2        1 1 2                      1 1 2
printf '  192.168.7.9 \r\n' > "$T/confirm-arp"
run
motd "confirm-arp with its address" "DEV AID confirm-arp: $T/confirm-arp is present, so every boot waits for an ARP reply from 192.168.7.9"
motd "and the reset it risks" "resets every 120 s"
if grep -q breadcrumbs "$T/motd"; then no "no breadcrumbs line without breadcrumbs.on"; else ok "no breadcrumbs line without breadcrumbs.on"; fi
: > "$T/confirm-arp"
run
motd "an empty confirm-arp: no address, no effect" "present with no address: has no effect"
printf '192.168.7.999\n' > "$T/confirm-arp"
run
motd "an invalid address is no address" "present with no address: has no effect"
rm -f "$T/confirm-arp"
: > "$T/breadcrumbs.on"
run
motd "breadcrumbs.on named" "DEV AID breadcrumbs.on: $T/breadcrumbs.on is present"
if grep -q confirm-arp "$T/motd"; then no "no confirm-arp line without the file"; else ok "no confirm-arp line without the file"; fi
rm -f "$T/breadcrumbs.on"
run
quiet "neither file, committed: still silent"

echo "== a safe-mode boot says when it reboots, on a committed slot too"
printf 'cause=watchdog\nlogin=stored\nexit_at=1800\nexit=timed\n' > "$T/safe-mode"
run
motd "the safe mode, its cause and login" "SAFE MODE (cause=watchdog, login=stored): the PON is off"
motd "and the timed exit" "reboots by itself at 1800 s of uptime unless someone acknowledges it"
motd "and how to keep it up" "Keep it up with: /etc/scripts/safe-mode.sh ack"
if [ -s "$T/log" ]; then no "no syslog line for it"; else ok "no syslog line for it"; fi
printf 'cause=watchdog\nlogin=stored\nexit_at=1800\nexit=held\n' > "$T/safe-mode"
run
motd "acknowledged: it says the boot stays up" "Acknowledged: this boot stays up until a reboot"
if grep -q 'reboots by itself' "$T/motd"; then no "  and no reboot is announced"; else ok "  and no reboot is announced"; fi
printf 'cause=watchdog\nlogin=stored\nexit_at=1800\nexit=exiting\n' > "$T/safe-mode"
run
motd "any other exit state points at status" "See: /etc/scripts/safe-mode.sh status"
rm -f "$T/safe-mode"
run
quiet "no flag: silent again"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
