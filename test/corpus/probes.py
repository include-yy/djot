# SPDX-License-Identifier: MIT
"""Propose syntax-specific controls for the pinned reduction corpus."""

import re
from collections import defaultdict

QUOTES = {"single_quoted", "double_quoted"}
EMPH = {"emph", "strong", "superscript", "subscript"}
PAIRS = QUOTES | EMPH | {"insert", "mark", "delete"}
LABELS = {"linktext", "imagetext", "span"}
EXPLICIT = re.compile(r"""\{[*_+=~^'"\-]""")
ESCAPE = re.compile(r"([\\{}*_^~+=\[\]-])")


def spans(events):
    """Pair named events. The first closer owns intervening literal openers."""
    starts = defaultdict(list)
    for key, start, end in events:
        kind = key[1:]
        if key.startswith("+"):
            starts[kind].append((start, end))
        elif key.startswith("-") and starts[kind]:
            left, body = starts[kind].pop()
            yield kind, left, body, start, end


def probes(s, events):
    """Return candidate edits, never a diagnosis based on syntax alone."""
    pairs = list(spans(events))
    raw = {i for k, a, b in events if k == "str" for i in range(a, min(b, len(s)))}
    changes = defaultdict(set)

    def edit(key, a, b, replacement):
        if s[a:b] != replacement:
            changes[key].add((a, b, replacement))

    def literal(key, pos, width=1):
        edit(key, pos, pos + width, ESCAPE.sub(r"\\\1", s[pos:pos + width]))

    def explicit(key, a, d):
        edit(key, a, d, "{" + s[a:d] + "}")

    for i in sorted(raw):
        if s[i] not in "[]*~^_{":
            continue
        # Only use the closest enclosing event. An outer quote or link
        # cannot cancel an opener which already belonged to an inner pair.
        owner = next((p for p in pairs if p[2] <= i < p[3]), None)
        if owner is None:
            continue
        tag, a, _, _, d = owner
        if tag in PAIRS:
            prefix = "quote" if tag in QUOTES else "marker"
            if s[i] == "[" and "]" in s[d:]:
                literal(prefix + "-label", i)
            if EXPLICIT.match(s, i):
                literal(prefix + "-brace", i, 2)
            if s[i] in "*_~^" and s[i - 1] != "{":
                if s[i] == s[a] and s[i - 1] == s[i]:
                    literal("marker-run", i)
                elif s[i] in s[d:]:
                    literal(prefix + "-simple", i)
        if tag in LABELS and s[i] == "]":
            literal("label-end", i)

    for tag, a, b, c, d in pairs:
        if tag in QUOTES and (s[a - 1:a] == s[a] or s[d:d + 1] == s[a]):
            explicit("adjacent-quotes", a, d)
        if tag == "span" and EXPLICIT.match(s, d):
            edit("span-brace", d, d, "{}")
        if tag == "destination":
            for i in range(b, c):
                if s[i] == "[":
                    literal("dest-bracket", i)
        if tag in EMPH and b - a == 1 and d - c == 1:
            for parent, left, body, tail, end in pairs:
                if parent == tag and body < a and tail >= d and body - left == 1:
                    explicit("same-marker", a, d)
                    explicit("same-marker", left, end)
        if tag == "attributes":
            if any(k == "footnote_reference" and j == a for k, _, j in events):
                edit("note-attrs", a, d, "")
            for kind, start, stop in events:
                if (kind == "str" and stop == a and EXPLICIT.match(s, start)
                        and not re.search(r"\s", s[start:stop])):
                    edit("attr-scope", start, a, "[" + s[start:a] + "]")
            if s[a:d] in ("{.}", "{#}"):
                edit("empty-attr", a, d, "{}")
            if a and s[a - 1] in "'\"" and s[a - 1] == s[d:d + 1]:
                explicit("empty-quote", a - 1, d + 1)
        if tag == "verbatim" and d >= len(s) and s[a:b] != s[c:d] and "]" in s[b:]:
            edit("unclosed-code", len(s), len(s), s[a:b])

    for key, a, b in events:
        if key == "str":
            for m in re.finditer(r"\[\^\[\]", s[a:b]):
                literal("note-bracket", a + m.start() + 2)
        if key == "footnote_reference":
            for i in range(a + 2, b - 1):
                if s[i] == "[":
                    literal("note-bracket", i)
        if key == "hard_break" and s.rstrip(" \t").endswith("\\"):
            edit("end-break", len(s.rstrip(" \t")), len(s), "")
        if key == "soft_break" and re.match(r"\[[^]]+\]:", s[b:]):
            edit("definition", b, b, "\n")
        if key in ("right_single_quote", "left_double_quote") and s[a:a + 1] in ("'", '"'):
            if s[a + 1:a + 2] == s[a] or s[a - 1:a] == s[a]:
                edit("adjacent-quotes", a, b, "’" if s[a] == "'" else "“")

    # Test individual sites before trying all disjoint sites of one rule.
    for key, group in changes.items():
        edits = sorted(group)
        for item in edits:
            yield key, [item]
        if len(edits) > 1 and all(x[1] <= y[0] for x, y in zip(edits, edits[1:])):
            yield key, edits


def apply_edits(source, edits):
    """Apply non-overlapping half-open ranges in original source coordinates."""
    boundary = len(source)
    for a, b, replacement in reversed(edits):
        if not 0 <= a <= b <= boundary:
            raise ValueError("Invalid or overlapping control edits")
        source = source[:a] + replacement + source[b:]
        boundary = a
    return source
