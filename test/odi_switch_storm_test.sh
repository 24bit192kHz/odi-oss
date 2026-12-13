#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later

# odi_switch_storm_test.sh -- compiles and runs odi_switch_storm_test.c: the
# driver commands 59 and 60 (ME 298, storm control) against the register
# mock: the registers written, the meter pool, the refusals that must change
# nothing, and the MIB reset that puts it all back. Part of `make test-host`.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=$(mktemp -t odi_switch_storm_test.XXXXXX)
trap 'rm -f "$BIN"' EXIT

cc ${ODI_SAN_CFLAGS-} -std=c99 -Wall -Wextra -Werror -I "$ROOT/test" -o "$BIN" "$ROOT/test/odi_switch_storm_test.c"
"$BIN"
