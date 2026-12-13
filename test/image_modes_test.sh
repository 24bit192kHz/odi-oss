#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 The odi-oss contributors
# SPDX-License-Identifier: GPL-2.0-or-later

# image/normalize-modes.sh: the modes of the staged rootfs do not depend on
# the umask the tree was checked out and staged under. A tree made under
# three umasks, with what a staged rootfs holds (directories, scripts,
# plain files, a symlink that points nowhere on the host), comes out with
# the same modes each time: 755, 755 and 644. No docker, no build.
#
# The reason it matters beyond reproducibility is in the script: dropbear
# takes no public key when / or /etc is writable by group or others.
set -u
cd "$(dirname "$0")/.." || exit 1
N=image/normalize-modes.sh
T=$(mktemp -d) || exit 1
trap 'chmod -R u+rwx "$T" 2>/dev/null; rm -rf "$T"' EXIT

pass=0; fail=0
t() {
	if [ "$2" = "$3" ]; then echo "ok    $1"; pass=$((pass + 1))
	else echo "FAIL  $1"; echo "        want [$2]"; echo "        got  [$3]"; fail=$((fail + 1)); fi
}
mode() { stat -f%Lp "$1" 2>/dev/null || stat -c%a "$1"; }

# The tree as a checkout under umask $1 leaves it: git sets the owner
# execute bit and nothing else.
stage() {
	rm -rf "$T/stage"
	(
		umask "$1"
		mkdir -p "$T/stage/etc/scripts" "$T/stage/etc/init.d" "$T/stage/bin" "$T/stage/root"
		echo 'root:!:0:0:root:/root:/bin/sh' > "$T/stage/etc/passwd"
		echo '::sysinit:/etc/init.d/rcS' > "$T/stage/etc/inittab"
		printf '#!/bin/sh\n' > "$T/stage/etc/init.d/rcS"
		printf '#!/bin/sh\n' > "$T/stage/etc/scripts/flash"
		chmod u+x "$T/stage/etc/init.d/rcS" "$T/stage/etc/scripts/flash"
		ln -s /var/config "$T/stage/etc/config"
		ln -s busybox "$T/stage/bin/sh"
	)
}

listing() {
	(cd "$T/stage" && find . ! -type l | LC_ALL=C sort | while read -r f; do
		echo "$(mode "$f") $f"
	done)
}

WANT="755 .
755 ./bin
755 ./etc
755 ./etc/init.d
755 ./etc/init.d/rcS
644 ./etc/inittab
644 ./etc/passwd
755 ./etc/scripts
755 ./etc/scripts/flash
755 ./root"

for u in 022 002 077 000; do
	stage "$u"
	bash "$N" "$T/stage"
	t "umask $u: exit 0" 0 "$?"
	t "umask $u: 755 and 644, nothing else" "$WANT" "$(listing)"
	t "umask $u: the dangling symlink is still there" "/var/config" "$(readlink "$T/stage/etc/config")"
done

# What the fault was: under umask 002 the tree has / and /etc writable by
# group before the script runs.
stage 002
t "umask 002 makes /etc 775 without the script" "775" "$(mode "$T/stage/etc")"
t "and the root of the tree 775" "775" "$(mode "$T/stage")"

# Set-id and sticky bits do not survive: a checkout inside a set-group-ID
# directory hands the bit to every directory it makes.
stage 022
chmod g+s "$T/stage/etc" 2>/dev/null
chmod +t "$T/stage/root" 2>/dev/null
chmod u+s "$T/stage/etc/scripts/flash" 2>/dev/null
bash "$N" "$T/stage"
t "set-id and sticky bits are dropped" "$WANT" "$(listing)"

# Run twice: the same tree.
bash "$N" "$T/stage"
t "idempotent" "$WANT" "$(listing)"

# Not a directory: refused, loudly.
bash "$N" "$T/stage/etc/passwd" 2>/dev/null
t "a file for a tree is refused" 1 "$?"
if bash "$N" 2>/dev/null; then r=0; else r=1; fi
t "no argument is refused" 1 "$r"

# image/build.sh calls it on the staged tree, after everything that stages
# and before the squash.
# shellcheck disable=SC2016
CALL='normalize-modes.sh" "\$STAGE"'
n=$(grep -n "$CALL" image/build.sh | cut -d: -f1)
m=$(grep -n 'mksquashfs build/rootfs' image/build.sh | cut -d: -f1)
last=$(grep -n 'STAGE/' image/build.sh | tail -n 1 | cut -d: -f1)
t "build.sh calls it once" 1 "$(grep -c "$CALL" image/build.sh)"
t "right before the squash" yes "$([ -n "$n" ] && [ -n "$m" ] && [ "$n" -lt "$m" ] && [ $((m - n)) -le 2 ] && echo yes || echo no)"
t "after the last thing staged" yes "$([ -n "$n" ] && [ -n "$last" ] && [ "$last" -lt "$n" ] && echo yes || echo no)"

echo "-- $pass ok, $fail failed --"
[ "$fail" -eq 0 ]
