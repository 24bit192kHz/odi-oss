#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later
"""Refuse a documentation reference that points at nothing.

    tools/check-doc-links.py [--root DIR] [--paths]

Run by `make lint`, from the repository root. Reads every tracked file
(git ls-files) once and checks, printing file:line and the bad reference:

  1. Markdown links in *.md: `[text](#anchor)`, `[text](file.md#anchor)`,
     `[text](path)` and `[text]: path`. The file must exist, and an anchor
     into a *.md file must be one of its heading slugs. Code fences and
     inline code are skipped.
  2. `file.md#anchor` anywhere else in a tracked text file, code comments
     and shell scripts included (the repo points at docs/SWITCH.md#... from
     the drivers). The file is looked up next to the referencing file, from
     the root, and by its basename when exactly one tracked file has it.
     An anchor cut by a line wrap (it ends in a hyphen) is reported.
     A number after an anchor (`file.md#a, #123`) is an issue, not an anchor.
  3. `FILE.md, "Section title"`: the title must occur in FILE.md, as a
     heading, a bold lead-in or plain text (whitespace and case ignored).
     The reference may wrap over lines and comment leaders. Outside *.md
     only comment lines (and Python docstrings) count, so a shell argument
     like `cp README.md "$T/"` is not a title.
  4. With --paths only, advisory and never fatal: a repo path named in
     markdown prose that is not tracked. Too many generated and relative
     names for a gate, so it is a way to look, not a rule.

Anchors follow the GitHub slug rules: lowercase, spaces to hyphens, every
character that is not a letter, digit, hyphen or underscore dropped,
inline code marks and link targets removed, and the second heading with
the same slug gets -1, the third -2. An `<a name=...>` or `id=...` in the
file is an anchor too.

CHANGELOG.md is read as a target but never as a referrer: it records what
was true when an entry was written. Files under a `fixtures` directory are
test inputs and are skipped (test/check_doc_links_test.sh points --root at
one); so are this tool and its test, whose examples are bad on purpose. --root DIR checks another tree, so a sibling repo can reuse this.
The exit status is 1 when anything was reported.
"""
import os
import re
import subprocess
import sys


# These name bad references on purpose (the examples, the expected reports).
SELF = ("tools/check-doc-links.py", "test/check_doc_links_test.sh")


def slug(text):
    text = text.replace("`", "")
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]*>", "", text)
    text = text.strip().lower()
    text = re.sub(r"[^\w\- ]", "", text)
    return text.replace(" ", "-")


def tracked(root):
    try:
        out = subprocess.run(
            ["git", "-C", root, "ls-files", "-z"],
            check=True, capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError):
        sys.exit("check-doc-links: %s is not a git checkout" % root)
    return [f for f in out.split("\0") if f]


def read_text(path):
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return None
    if b"\0" in data[:4096]:
        return None
    return data.decode("utf-8", "replace")


FENCE = re.compile(r"^\s{0,3}(```|~~~)")
HEADING = re.compile(r"^ {0,3}#{1,6}\s+(.*?)\s*#*\s*$")


def md_scan(text):
    """Yield (lineno, line, in_code) for a markdown file; collect slugs."""
    slugs = {}
    lines = []
    fence = None
    for n, line in enumerate(text.split("\n"), 1):
        m = FENCE.match(line)
        if m:
            if fence is None:
                fence = m.group(1)
            elif m.group(1) == fence:
                fence = None
            lines.append((n, line, True))
            continue
        lines.append((n, line, fence is not None))
        if fence is None:
            h = HEADING.match(line)
            if h:
                base = slug(h.group(1))
                seen = slugs.get(base, 0)
                slugs[base] = seen + 1
                if seen:
                    slugs["%s-%d" % (base, seen)] = 1
    for m in re.finditer(r'<a\s[^>]*?(?:name|id)="([^"]+)"', text):
        slugs[m.group(1)] = 1
    return slugs, lines


# `file.md#a`, then any ", #b and #c" that follows it. A following #123 is an
# issue number, not an anchor (a heading slug that is only digits is not
# followed this way, a slug such as 2-install is).
REF = re.compile(
    r"(?<![\w/.-])((?:[\w.+-]+/)*[\w.+-]+\.md)#([A-Za-z0-9_-]+)"
    r"((?:,? (?:and |or )?#(?!\d+(?![A-Za-z0-9_-]))[A-Za-z0-9_-]+)*)")
TITLE = re.compile(
    r"((?:[\w.+-]+/)*[A-Z][\w+-]*\.md)`?,? (?:section |under |in )?\(?"
    r"[“\"]([^\"”]{3,80})[”\"]")
# A comment line: a shell, Python or config `#`, a C `//`, `/*`, `*` (a
# continuation, but not a case pattern `*)`) or `*/`, a `;` or `--` line, and
# a `@#` comment inside a make recipe. Text inside a Python triple-quoted
# string is prose too.
COMMENT = re.compile(r"^\s*(?:@#+|#+|//+|/\*+|\*(?=\s|$)|\*/|;+|--)\s?")
LINK = re.compile(r"\]\(\s*<?([^)\s>]*)>?(?:\s+[^)]*)?\)")
LINKDEF = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*<?(\S+?)>?(?:\s|$)")
PROSE_PATH = re.compile(
    r"(?<![\w/.-])((?:docs|src|rootfs|kernel|image|tools|test|packages|"
    r"toolchain|\.github)/[\w./+@-]+)")


def norm_space(s):
    return re.sub(r"\s+", " ", s).strip().lower()


def main(argv):
    root = "."
    want_paths = False
    args = argv[1:]
    while args:
        a = args.pop(0)
        if a == "--root" and args:
            root = args.pop(0)
        elif a == "--paths":
            want_paths = True
        else:
            sys.exit(__doc__)
    alltracked = tracked(root)
    files = [f for f in alltracked
             if "fixtures" not in f.split("/") and f not in SELF]
    # What a reference may point at is every tracked path, the fixtures and
    # this tool included; only the files read as referrers are cut down.
    fileset = set(alltracked)
    dirs = set()
    for f in alltracked:
        d = os.path.dirname(f)
        while d:
            dirs.add(d)
            d = os.path.dirname(d)
    set_files = set(files)
    by_base = {}
    for f in files:
        if f.endswith(".md"):
            by_base.setdefault(os.path.basename(f), []).append(f)

    # Anchors are read from every tracked markdown file, so a reference
    # into a fixture resolves; only the referrers (files) are scanned.
    texts, slugs, mdlines = {}, {}, {}
    for f in alltracked:
        if f not in set_files and not f.endswith(".md"):
            continue
        t = read_text(os.path.join(root, f))
        if t is None:
            continue
        texts[f] = t
        if f.endswith(".md"):
            slugs[f], mdlines[f] = md_scan(t)

    bad = []

    def report(f, n, msg):
        bad.append("%s:%d: %s" % (f, n, msg))

    def exists(p):
        p = os.path.normpath(p)
        return p in fileset or p in dirs or p == "."

    def resolve_md(src, name):
        for cand in (os.path.join(os.path.dirname(src), name), name):
            c = os.path.normpath(cand)
            if c in slugs:
                return c
        if "/" not in name and len(by_base.get(name, [])) == 1:
            return by_base[name][0]
        return None

    flat_cache = {}

    def flat(f):
        if f not in flat_cache:
            flat_cache[f] = norm_space(re.sub(r"[`*]", "", texts[f]))
        return flat_cache[f]

    for f in files:
        if f not in texts or os.path.basename(f) == "CHANGELOG.md":
            continue
        # 1. markdown links
        if f in mdlines:
            for n, line, code in mdlines[f]:
                if code:
                    continue
                stripped = re.sub(r"`[^`]*`", "", line)
                targets = LINK.findall(stripped)
                d = LINKDEF.match(stripped)
                if d:
                    targets.append(d.group(1))
                for t in targets:
                    if not t or re.match(r"[A-Za-z][A-Za-z0-9+.-]*:", t):
                        continue
                    p, _, a = t.partition("#")
                    if p:
                        tf = os.path.normpath(
                            os.path.join(os.path.dirname(f), p.lstrip("/")
                                         if not p.startswith("/") else p[1:]))
                        if not exists(tf):
                            report(f, n, "link to a missing path: " + t)
                            continue
                    else:
                        tf = f
                    if a and tf.endswith(".md") and tf in slugs:
                        if a not in slugs[tf]:
                            report(f, n, "link to a missing anchor: " + t)
        # 2. file.md#anchor and 3. FILE.md, "Title", anywhere
        body = texts[f]
        if f in mdlines:
            # a fence is an example, and a link target was judged by check 1
            cand = [(n, LINK.sub("](", ln)) for n, ln, code in mdlines[f]
                    if not code]
        else:
            cand = enumerate(body.split("\n"), 1)
        for n, line in cand:
            if "#" not in line:
                continue
            for m in REF.finditer(line):
                name = m.group(1)
                if name.startswith(("http", "www")) or "://" in line[:m.start()][-12:]:
                    continue
                anchors = [m.group(2)] + re.findall(
                    r"#([A-Za-z0-9_-]+)", m.group(3))
                tf = resolve_md(f, name)
                if tf is None:
                    # a bare name we do not track is not ours to judge, but
                    # docs/NOPE.md#x names a place in this repo
                    if re.match(r"(docs|src|rootfs|kernel|image|tools|test|"
                                r"packages|toolchain)/", name):
                        report(f, n, "%s#%s: no such file" % (name, m.group(2)))
                    continue
                for a in anchors:
                    if a.endswith("-"):
                        report(f, n, "%s#%s: anchor cut by a line wrap" % (name, a))
                    elif a not in slugs[tf]:
                        report(f, n, "%s#%s: no such heading anchor in %s"
                               % (name, a, tf))
        # titles may wrap: join the text of the lines, and keep where each
        # line starts so a report names the line of the file name. A *.md
        # file is prose, all of it; anywhere else only a comment line is, so
        # a shell argument like cp README.md "$T/" is not a title.
        segs = []
        triple = False
        for n, line in enumerate(body.split("\n"), 1):
            if f.endswith(".md"):
                segs.append((n, line.strip()))
                continue
            if f.endswith(".py"):
                opens = len(re.findall(r'\"\"\"|\'\'\'', line)) % 2
                if triple or opens:
                    segs.append((n, line.strip()))
                    triple ^= bool(opens)
                    continue
            c = COMMENT.match(line)
            if c:
                segs.append((n, line[c.end():].strip()))
        joined, starts, last = "", [], None
        for n, text in segs:
            # a gap between comment blocks must not join a name to a title
            joined += (" " if last in (None, n - 1) else " \0 ")
            starts.append((len(joined), n))
            joined += text
            last = n
        has_md = re.search(r"\.md`?,?(?:\s|$)", joined)
        for m in (TITLE.finditer(joined) if has_md else ()):
            name, title = m.group(1), m.group(2)
            tf = resolve_md(f, name)
            if tf is None:
                continue
            want = norm_space(re.sub(r"[`*]", "", title)).rstrip(".,")
            if want not in flat(tf):
                n = 1
                for off, ln in starts:
                    if off <= m.start(1):
                        n = ln
                report(f, n, '%s "%s": the title is not in that file'
                       % (name, title))
        # 4. advisory prose paths
        if want_paths and f.endswith(".md"):
            for n, line, code in mdlines[f]:
                if code:
                    continue
                for m in PROSE_PATH.finditer(line):
                    p = m.group(1).rstrip(".,;:)").split("#")[0]
                    if any(c in p for c in "*<$") or p.startswith("out/"):
                        continue
                    if exists(p) or exists(os.path.join(os.path.dirname(f), p)):
                        continue
                    print("%s:%d: advisory, not tracked: %s" % (f, n, p))

    for line in sorted(set(bad)):
        print(line)
    if bad:
        print("check-doc-links: %d bad reference(s)" % len(set(bad)),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
