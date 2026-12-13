#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later
# tools/check-doc-links.py: the references in test/fixtures/doc-links that
# are good pass and each bad one is reported with its file and line, a
# fenced or inline-code example is not a link, and the tracked tree of this
# repository is clean. Needs bash, git and python3, like the tool.
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
pass=0; fail=0

# The fixture is checked from a throwaway repository, so the test does not
# depend on the fixture being tracked here (the tool reads git ls-files).
cp -R test/fixtures/doc-links/. "$T/"
git -C "$T" init -q && git -C "$T" add -A || exit 1
out=$(python3 -I tools/check-doc-links.py --root "$T" 2>&1); rc=$?

expect() {
	if printf '%s\n' "$out" | grep -qF -- "$1"; then
		echo "ok    reported: $2"; pass=$((pass + 1))
	else
		echo "FAIL  not reported: $2 (wanted: $1)"; fail=$((fail + 1))
	fi
}
refuse() {
	if printf '%s\n' "$out" | grep -qF -- "$1"; then
		echo "FAIL  wrongly reported: $2 ($1)"; fail=$((fail + 1))
	else
		echo "ok    accepted: $2"; pass=$((pass + 1))
	fi
}

if [ "$rc" = 1 ]; then echo "ok    exit status 1 on bad references"; pass=$((pass + 1))
else echo "FAIL  exit status $rc, wanted 1"; fail=$((fail + 1)); fi

expect "README.md:17: link to a missing anchor: docs/GUIDE.md#no-such-heading" "link, unknown anchor"
expect "README.md:17: link to a missing path: docs/NOPE.md" "link, missing file"
expect "README.md:18: link to a missing anchor: #no-such-here" "link, anchor in the same file"
expect "README.md:18: link to a missing anchor: docs/GUIDE.md#setup-2" "third duplicate heading"
expect "README.md:20: docs/GUIDE.md#missing-one" "prose reference, unknown anchor"
expect "README.md:20: docs/NOPE.md#x: no such file" "prose reference, missing file"
expect 'README.md:21: GUIDE.md "A section that was removed"' "title that is not in the file"
expect "driver.c:2: docs/GUIDE.md#gone" "comment reference, unknown anchor"
expect "driver.c:2: docs/GUIDE.md#setup-: anchor cut by a line wrap" "anchor cut by a wrap"
expect 'driver.c:3: docs/GUIDE.md "Not a title"' "comment reference, title"
expect 'script.sh:7: GUIDE.md "A comment title that is gone"' "title in a comment line of a script"
expect 'wrap.c:1: docs/GUIDE.md "A wrapped title that is gone"' "title after a name that ends its line"

refuse "README.md:4:" "good links (heading, duplicate -1, code in heading, same file)"
refuse "README.md:5:" "a directory and an external link"
refuse "README.md:7:" "good prose references"
refuse "README.md:11:" "an inline code span"
refuse "README.md:14:" "a fenced example"
refuse "driver.c:1:" "a good comment reference"
refuse "script.sh:4:" "a shell argument cp README.md \"\$T/\" is not a title"
refuse "script.sh:5:" "a quoted word after a name on a code line is not a title"
refuse "README.md:23:" "a link to the checker itself (not scanned, but tracked)"
refuse "README.md:24:" "a link into a fixtures directory (not scanned, but tracked)"
refuse "README.md:26:" "an anchor followed by issue numbers (#123, #4)"

n=$(printf '%s\n' "$out" | grep -c '^[^ ]*:[0-9]*: ')
if [ "$n" = 12 ]; then echo "ok    exactly the 12 bad references"; pass=$((pass + 1))
else echo "FAIL  $n reports, wanted 12"; printf '%s\n' "$out" | sed 's/^/        /'; fail=$((fail + 1)); fi

# The tree itself: the check make lint runs.
if tree=$(python3 -I tools/check-doc-links.py 2>&1); then
	echo "ok    this repository is clean"; pass=$((pass + 1))
else
	echo "FAIL  this repository has bad references"; printf '%s\n' "$tree" | sed 's/^/        /'; fail=$((fail + 1))
fi

echo "check_doc_links_test: $pass passed, $fail failed"
[ "$fail" = 0 ]
