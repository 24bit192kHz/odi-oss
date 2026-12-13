#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later
# The release-tag half of tools/bump-deps.sh (bump_release_tag) against a stub
# gh and curl: it moves a pin to the latest FINAL release, never to a
# pre-release, never writes a suffix twice, and never moves a pin back. The
# functions are cut out of the script, so the rest of it (kernel.org, the
# package mirrors, docker) is not run. No network.
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { # name expected actual
	if [ "$2" = "$3" ]; then echo "ok    $1"; pass=$((pass + 1))
	else echo "FAIL  $1: expected '$2', got '$3'"; fail=$((fail + 1)); fi
}

mkdir -p "$T/bin"
# gh: `release list` answers from $RELEASES (tag and prerelease flag per
# line), honouring --exclude-pre-releases; `release download` writes the asset
# and a SHA256SUMS that matches it.
cat > "$T/bin/gh" <<'STUB'
#!/bin/sh
case "$1 $2" in
"release list")
	ex=0
	for a in "$@"; do [ "$a" = --exclude-pre-releases ] && ex=1; done
	while read -r tag pre; do
		[ "$ex" = 1 ] && [ "$pre" = pre ] && continue
		echo "$tag"; break
	done < "$RELEASES"
	;;
"release download")
	tag=$3; shift 3; dir=; pats=
	while [ $# -gt 0 ]; do
		case $1 in -D) dir=$2; shift ;; --pattern) pats="$pats $2"; shift ;; esac
		shift
	done
	: > "$dir/SHA256SUMS"
	for p in $pats; do
		[ "$p" = SHA256SUMS ] && continue
		echo "asset $tag $p" > "$dir/$p"
		printf '%s  %s\n' "$(sha256sum "$dir/$p" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "$dir/$p" | cut -d' ' -f1)" "$p" >> "$dir/SHA256SUMS"
	done
	;;
esac
STUB
cat > "$T/bin/curl" <<'STUB'
#!/bin/sh
out=
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; esac; shift; done
echo archive > "$out"
STUB
# GNU timeout is not on macOS: the stub drops its duration and runs the rest.
cat > "$T/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl" "$T/bin/timeout"
# sha256sum may be absent on macOS; the script falls back to shasum.
if ! command -v sha256sum >/dev/null 2>&1; then
	printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$T/bin/sha256sum"
	chmod +x "$T/bin/sha256sum"
fi

# The functions, out of the script: from `changed=0` to the kernel section,
# and from tag_archive_line to the first call of bump_release_tag.
{
	echo 'set -eu'
	sed -n '/^changed=0$/,/^# --- Linux kernel/p' tools/bump-deps.sh | sed '$d'
	sed -n '/^# tag_archive_line/,/^bump_release_tag METRICSD_TAG/p' tools/bump-deps.sh | sed '$d'
} > "$T/funcs.sh"

setup() { # pin: a fresh tree whose fetch-releases.sh pins CONFD_TAG to $1
	rm -rf "$T/w"; mkdir -p "$T/w/src" "$T/w/docs"
	printf 'METRICSD_TAG=${METRICSD_TAG:-v1.12.0}\nCONFD_TAG=${CONFD_TAG-%s}\n' "$1" > "$T/w/src/fetch-releases.sh"
	printf 'AndreZiviani/odi-sfp-exporter v1.12.0 metricsd 0\nAndreZiviani/odi-ui %s confd-assets.tar.gz 0\n' "$1" > "$T/w/src/release-sha256.txt"
	printf 'confd %s, metricsd v1.12.0\n' "$1" > "$T/w/docs/BUILDING.md"
}
bump() { # releases-file: runs the confd bump, prints its output
	(cd "$T/w" && RELEASES=$1 PATH="$T/bin:$PATH" bash -c '. "$1"; bump_release_tag CONFD_TAG AndreZiviani/odi-ui "confd confd-assets.tar.gz"' _ "$T/funcs.sh") 2>&1
}
pin() { sed -n 's/^CONFD_TAG=.*-\(v[^}]*\)}.*/\1/p' "$T/w/src/fetch-releases.sh"; }

# newest first, the way gh lists them
printf '%s\n' 'v1.21.0-beta.1 pre' 'v1.20.0 final' 'v1.19.0 final' > "$T/r-beta"
printf '%s\n' 'v1.21.0 final' 'v1.21.0-beta.1 pre' 'v1.20.0 final' > "$T/r-final"
printf '%s\n' 'v1.20.1 final' 'v1.21.0-beta.1 pre' 'v1.20.0 final' > "$T/r-patch"

setup v1.20.0; out=$(bump "$T/r-beta")
ok "a pre-release at the top of the list is not a bump" "v1.20.0" "$(pin)"
ok "  and nothing is reported" "" "$(echo "$out" | grep -c '^bumped' | sed 's/^0$//')"

setup v1.21.0-beta.1; out=$(bump "$T/r-beta")
ok "a pin on a pre-release is not moved back to an older final" "v1.21.0-beta.1" "$(pin)"
ok "  and its suffix is not written twice" "0" "$(grep -c 'beta.1-beta' "$T/w/src/fetch-releases.sh")"

setup v1.21.0-beta.1; out=$(bump "$T/r-final")
ok "a pin on a pre-release moves to its final" "v1.21.0" "$(pin)"
ok "  in the sums file" "yes" "$(grep -q ' v1.21.0 confd-assets.tar.gz ' "$T/w/src/release-sha256.txt" && echo yes)"
ok "  in the docs" "confd v1.21.0, metricsd v1.12.0" "$(cat "$T/w/docs/BUILDING.md")"

setup v1.20.0; out=$(bump "$T/r-final")
ok "a final newer than the pin is taken" "v1.21.0" "$(pin)"

setup v1.20.0; out=$(bump "$T/r-patch")
ok "the newest final is taken, not the newest tag" "v1.20.1" "$(pin)"

setup v1.21.0; out=$(bump "$T/r-final")
ok "a pin that is current is left alone" "v1.21.0" "$(pin)"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
