#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later
# tools/config-backup.sh against a stub curl: a whole backup is stored, a
# repeat of it is "unchanged", and a body cut at any point (inside the cs
# store, between the stores, inside the hs store) is refused and leaves no
# copy behind. confd sends the file with no Content-Length, so curl itself
# cannot tell. No network.
set -u
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { # name expected actual
	if [ "$2" = "$3" ]; then echo "ok    $1"; pass=$((pass + 1))
	else echo "FAIL  $1: expected '$2', got '$3'"; fail=$((fail + 1)); fi
}

mkdir -p "$T/bin"
# The stub writes $STUB_BODY to the -o file and prints the status code.
cat > "$T/bin/curl" <<'STUB'
#!/bin/sh
out=
while [ $# -gt 0 ]; do
	case $1 in -o) out=$2; shift ;; esac
	shift
done
cat > /dev/null
cp "$STUB_BODY" "$out"
printf '%s' "${STUB_CODE:-200}"
STUB
chmod +x "$T/bin/curl"

whole="$T/whole.xml"
cat > "$whole" <<'XML'
<!-- ODI DFP-34X-2C2 configuration backup.
     confd build test -->
<Config Name="ROOT">
 <Dir Name="MIB_TABLE">
  <Value Name="LAN_IP_ADDR" Value="192.168.1.1"/>
 </Dir>
</Config>
<Config Name="ROOT">
 <Dir Name="HW_MIB_TABLE">
  <Value Name="GPON_SN" Value="ODIX00000001"/>
 </Dir>
</Config>
XML

run() { # body: runs the script, prints its exit status
	STUB_BODY=$1 PATH="$T/bin:$PATH" ODI_HOST=stick ODI_USER=u ODI_PASSWORD=p \
		ODI_BACKUP_DIR="$T/out" sh "$ROOT/tools/config-backup.sh" > "$T/log" 2>&1
	echo $?
}
copies() { n=0; for f in "$T"/out/odi-config-*.xml; do [ -f "$f" ] && n=$((n + 1)); done; echo $n; }

ok "a whole backup is taken" "0" "$(run "$whole")"
ok "  and stored" "1" "$(copies)"
ok "  a repeat is unchanged" "0" "$(run "$whole")"
ok "  and adds no copy" "1" "$(copies)"

rm -rf "$T/out"
# Cut points: inside cs, right after cs, inside hs (before its closing tag),
# and a last line cut in the middle of a tag.
head -n 6 "$whole" > "$T/cut1.xml"
head -n 8 "$whole" > "$T/cut2.xml"
head -n 11 "$whole" > "$T/cut3.xml"
{ head -n 12 "$whole"; printf '</Conf'; } > "$T/cut4.xml"
for i in 1 2 3 4; do
	rm -rf "$T/out"
	ok "cut $i is refused" "1" "$(run "$T/cut$i.xml")"
	ok "  and no copy of it is kept" "0" "$(copies)"
	ok "  and the refusal says why" "yes" "$(grep -q 'cut off backup' "$T/log" && echo yes || echo no)"
done

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
