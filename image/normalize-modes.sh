#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 The odi-oss contributors
# SPDX-License-Identifier: GPL-2.0-or-later

#
# The modes of the staged rootfs, made a function of the tree alone: every
# directory 755, every regular file 755 when its owner may execute it and
# 644 otherwise, no set-id and no sticky bit. Symlinks are left alone, and
# device nodes are not in the tree (rootfs/devices.pseudo makes them).
#
# Why: the skeleton is copied with its modes (cp -a), and those are what
# the umask of the checkout made them, not what the umask of build.sh says.
# git keeps one bit, the owner execute bit. A checkout under umask 002, the
# default of several distributions, gives 775 directories and 664 files, and
# they went into the squashfs as they were: / and /etc writable by group.
# dropbear refuses every public key when a directory on the path of the
# authorized_keys file is writable by group or others, and that path
# (/etc/config/dropbear.d/authorized_keys) goes through both. Such an image
# took a password and no key; the same commit built where the umask is 022
# took the key. It also was not the same image, byte for byte, which is
# what docs/BUILDING.md promises.
#
# Split out of build.sh so that it runs without the rest of the build
# (test/image_modes_test.sh).
#
# Usage: normalize-modes.sh <STAGE>
set -euo pipefail
STAGE=${1:?usage: normalize-modes.sh <STAGE>}
[ -d "$STAGE" ] || { echo "normalize-modes.sh: $STAGE is not a directory" >&2; exit 1; }

# 00755 and not 755: GNU chmod keeps the set-id bits of a directory under a
# numeric mode unless the mode has a fifth digit.
find "$STAGE" -type d -exec chmod 00755 {} +
find "$STAGE" -type f -perm -100 -exec chmod 00755 {} +
find "$STAGE" -type f ! -perm -100 -exec chmod 00644 {} +

# What is left that is neither: nothing is expected, and nothing may be
# writable by group or others whatever it is.
bad=$(find "$STAGE" ! -type l \( -perm -020 -o -perm -002 \) -print | head -n 3)
[ -z "$bad" ] || {
	echo "normalize-modes.sh: still writable by group or others:" >&2
	echo "$bad" >&2
	exit 1
}
