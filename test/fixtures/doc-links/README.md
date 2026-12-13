# Fixture

Good: [setup](docs/GUIDE.md#setup), [again](docs/GUIDE.md#setup-1),
[code](docs/GUIDE.md#the-quoted-part-with-code), [here](#fixture),
[dir](docs/), [web](https://example.invalid/x.md#nothing).

Good in prose: docs/GUIDE.md#setup, GUIDE.md, "The lead-in" of
docs/GUIDE.md, "Setup" is a heading of GUIDE.md, "Setup" and the title
reference GUIDE.md, "The lead-in".

`[inline code](docs/NOPE.md)` and a fence are not links:

```
[fenced](docs/NOPE.md#nothing)
```

Bad: [anchor](docs/GUIDE.md#no-such-heading), [file](docs/NOPE.md),
[same file](#no-such-here), [third](docs/GUIDE.md#setup-2).

Bad in prose: docs/GUIDE.md#missing-one and docs/NOPE.md#x
and GUIDE.md, "A section that was removed".

Good, the skipped paths still exist: [tool](tools/check-doc-links.py),
[data](fixtures/data.txt).

Good: docs/GUIDE.md#setup, #123 and #4 are an anchor and two issue numbers.
