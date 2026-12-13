#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# odi_switch_mgmt_test.sh -- compiles and runs
# odi_switch_mgmt_test.c: the fixed ACL rules of the management
# VLAN (what each matches and does, the order of the writes, what is
# refused, and the frame test of the RX hooks). No kernel, no
# target toolchain. Part of `make test-host`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=$(mktemp -t odi_switch_mgmt_test.XXXXXX)
trap 'rm -f "$BIN"' EXIT
cc ${ODI_SAN_CFLAGS-} -std=c99 -Wall -Wextra -Werror -I "$ROOT/test" -o "$BIN" \
	"$ROOT/test/odi_switch_mgmt_test.c"
"$BIN"
