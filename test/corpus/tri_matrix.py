# SPDX-License-Identifier: MIT
"""Deterministic orthogonal combination matrix for Djot 3-way differential testing."""
from __future__ import annotations

from typing import Iterator


def gen_m1_containers() -> Iterator[tuple[str, str]]:
    """M1: Block container pairwise nesting, indentation, tabs, lazy cont, div close."""
    prefixes = [
        "> ", ">\t", "- ", "* ", "1. ", "a. ", "- [ ] ", ": ", "::: ", "[^n]: ",
    ]
    inners = [
        "p", "- a", "* a", "1. a", ": t", "> q", "# H", "```", "~~~",
        ":::", "|a|", "---", "{.c}", "[^m]: x", "[r]: /u", "^ cap",
    ]
    # 1a. Same-line pairwise + indented / unindented continuation
    for p in prefixes:
        for b in inners:
            yield ("M1-same-line", f"{p}{b}\n")
            yield ("M1-same-cont2", f"{p}{b}\n  x\n")
            yield ("M1-same-blank-cont2", f"{p}{b}\n\n  x\n")
            yield ("M1-same-sibling", f"{p}{b}\n  {b}\n")
    # 1b. Tab vs space indentation in nested lists & quotes
    for m1 in ["- ", "* ", "1. ", ":\t", "-\t", "1.\t", "- [ ]\t"]:
        for m2 in ["- ", "* ", "2. ", ": ", "```", "> "]:
            for ind in ["", " ", "  ", "   ", "    ", "\t"]:
                yield ("M1-indent", f"{m1}{m2}a\n{ind}{m2}b\n")
                yield ("M1-indent-blank", f"{m1}{m2}a\n\n{ind}b\n")
    # 1c. Div close interacting with nested containers & lazy continuations
    for outer in [":::\n", "::: warn\n", "::::\n:::\n"]:
        for body in [
            "- a\n:::\n",
            "- a\n\n:::\n",
            "> a\n:::\n",
            "> - a\n:::\n",
            "[^n]: a\n:::\n\n[^n]\n",
            ": t\n\n  d\n:::\n",
            "```\ncode\n:::\n",
            "para\n:::\n",
        ]:
            yield ("M1-div-close", outer + body)


def gen_m2_deflists() -> Iterator[tuple[str, str]]:
    """M2: Definition lists with inline/block bodies, attributes, blank lines."""
    starters = [
        "term", "", "- a", "1. a", "# H", "> q", "```\nk\n```", "~~~\nk\n~~~",
        ":::\nx\n:::", "|a|\n|-|", "---", "[r]: /u", "[^n]: b", "^ cap",
        "{.x}", "{.x}\n  - a", "{.x}\n  p",
    ]
    for s in starters:
        for marker in [": ", ":\t", " : "]:
            yield ("M2-def-direct", f"{marker}{s}\n")
            yield ("M2-def-body", f"{marker}{s}\n\n  body\n")
            yield ("M2-def-lazy", f"{marker}{s}\ncont\n\n  body\n")
    # Multiple terms & nested definitions
    combos = [
        ": t1\n: t2\n\n  d\n",
        ": t1\n\n: t2\n\n  d\n",
        ": t1\n\n  d1\n\n  d2\n",
        ": t1\n\n  : t2\n\n    d2\n",
        ": : a\n    b\n",
        ": : ```\n    k\n    ```\n",
        "{.dl}\n: t\n\n  d\n",
        ": t\n\n  {.p}\n  d\n",
        "- : t\n\n  d\n",
        "- : ```\n    k\n",
    ]
    for c in combos:
        yield ("M2-def-multi", c)


def gen_m3_lists() -> Iterator[tuple[str, str]]:
    """M3: List tightness, thematic breaks, roman/alpha disambiguation, task lists."""
    # Tight vs loose & thematic break collisions
    for m in ["-", "*", "+"]:
        for body in [
            f"{m} a\n{m} b\n",
            f"{m} a\n\n{m} b\n",
            f"{m} a\n\n  b\n{m} c\n",
            f"{m} a\n  {m} b\n\n  {m} c\n",
            f"{m} {m} {m}\n",
            f"{m} a\n{m} {m} {m}\n",
            f"{m} a\n  {m} {m} {m}\n",
            f"{m} {{.cls}}\n  a\n",
            f"{m} {{.cls}}\n  a\n{m} b\n",
            f"{m} {{.cls}}\n  a\n\n{m} b\n",
        ]:
            yield ("M3-list-tight", body)
    # Roman vs alpha single-letter disambiguation & start numbers
    ordered_pairs = [
        ("i.", "j."), ("i.", "ii."), ("i.", "a."), ("I.", "J."), ("I.", "II."),
        ("v.", "w."), ("v.", "vi."), ("x.", "y."), ("x.", "xi."),
        ("a.", "b."), ("a)", "b)"), ("(a)", "(b)"),
        ("1.", "2."), ("0.", "1."), ("3.", "4."), ("1)", "2)"), ("(1)", "(2)"),
        ("i.", "2."), ("a.", "1."),
    ]
    for a, b in ordered_pairs:
        yield ("M3-ordered", f"{a} one\n{b} two\n")
        yield ("M3-ordered-attr", f"{{.d}}\n{a} one\n{b} two\n")
        yield ("M3-ordered-start", f"{{start=5}}\n{a} one\n{b} two\n")
    # Task lists
    for bullet in ["- ", "* ", "+ ", "-\t"]:
        for box in ["[ ]", "[x]", "[X]", "[  ]", "[-]", "[x]a"]:
            for sep in [" ", "\t", "\n"]:
                yield ("M3-task", f"{bullet}{box}{sep}item\n")


def gen_m4_attrs() -> Iterator[tuple[str, str]]:
    """M4: Block/inline attributes, comments, Unicode idents, malformed fallbacks."""
    attr_forms = [
        "{}", "{.a}", "{#id}", "{k=v}", '{k="v"}', "{.a .b #id k=v}",
        "{#a #b}", "{k=1 k=2}", "{.a\n .b}", "{.a\n.b}", '{k="a\nb"}',
        '{k="a\n  b"}', "{% c %}", "{%\nc\n%}", "{%\n  c\n  %}",
        "{.a % c % .b}", "{_k=v}", "{-k=v}", "{#文}", "{.文}", "{文=1}",
        '{#文 e=""}', "{#a:b .c:d}", "{.a", "{#a\n", "{\n}", "{\n ]`",
    ]
    targets = [
        "A\n", "\nA\n", "# H\n", "- a\n", "> q\n", "```\nc\n```\n",
        "|a|\n|-|\n", "---\n", "::: x\na\n:::\n", "",
    ]
    for a in attr_forms:
        for t in targets:
            yield ("M4-block-attr", f"{a}\n{t}")
    # Inline attribute attachment
    inline_hosts = [
        "word", "*em*", "_em_", "`code`", "$`x`", "[span]", "[a](u)", "![i](u)",
        "[^n]\n\n[^n]: fn", "a",
    ]
    inline_attrs = [
        "{}", "{.c}", "{#i}", "{_k=v}", "{-k=v}", "{#文}", "{.a .b}",
        "{% c %}", "{.a\n.b}", "{.a",
    ]
    for h in inline_hosts:
        for a in inline_attrs:
            yield ("M4-inline-attr", f"{h}{a}\n")


def gen_m5_tables() -> Iterator[tuple[str, str]]:
    """M5: Pipe tables, separator whitespace/colons, escapes, tabs, captions."""
    seps = [
        "|-|", "|- |", "| -|", "| - |", "|: -|", "|- :|", "|:-:|", "|: -:|",
    ]
    rows = [
        "|a|", "| a |", "||", "| a\t| b \t|", r"|a\|b|", r"|a\\|b|",
        r"|a\\\|b|", r"|a\ |", r"|a\\ |", "|`a|b`|", r"|`a\|b`|",
        r"|a\`b | c\`d|", "| a | b |", "| a | b | c |",
    ]
    for r in rows:
        for s in seps:
            yield ("M5-table-sep", f"{r}\n{s}\n")
            yield ("M5-table-body", f"{r}\n{s}\n{r}\n")
    # Captions & multi-captions & attributes
    cap_cases = [
        "|a|\n|-|\n^ c1\n",
        "|a|\n|-|\n\n^ c1\n",
        "|a|\n|-|\n^ c1\n\n^ c2\n",
        "|a|\n|-|\n^ c1\ncont\n",
        "^ orphan\n",
        "^ orphan\n\n|a|\n|-|\n",
        "{.t}\n|a|\n|-|\n^ cap\n",
        "|a|\n|-|\n{.c}\n^ cap\n",
        "> |a|\n> |-|\n> ^ cap\n",
        "- |a|\n  |-|\n  ^ cap\n",
    ]
    for c in cap_cases:
        yield ("M5-table-cap", c)


def gen_m6_refs_ids() -> Iterator[tuple[str, str]]:
    """M6: Headings, ID deduplication, implicit refs, footnote scoping & order."""
    cases = [
        "# H{#H}\n",
        "# H {#H}\n",
        "{#H}\n# H\n",
        "# H\n\n# H\n",
        "{#Foo-bar}\nP\n\n# Foo bar\n",
        "[^n]\n\n[^n]: {#Foo-bar}\n  p\n\n## Foo bar\n",
        "[Introduction][]\n\n# Introduction\n",
        "[Introduction][]\n\n> # Introduction\n",
        "[Introduction][]\n\n- # Introduction\n",
        "[Introduction][]\n\n:::\n# Introduction\n:::\n",
        "[Introduction][]\n\n[^n]: # Introduction\n\n[^n]\n",
        "# *A* `b` :sym: $`x`\n\n[A b :sym: x][]\n",
        "[^a][^a]\n\n[^a]: one\n",
        "[^a]{#x}\n\n[^a]: one\n",
        "[^a]\n\n[^a]: see [^b]\n\n[^b]: see [^a]\n",
        "[^m]\n\n[^n]: [^n]\n",
        "[^a]\n\n[^a]: outer\n\n  [^b]: inner\n\n  ref [^b]\n",
        "[^a] [^b]\n\n[^a]: outer\n\n  [^b]: inner\n\n[^b]: top\n",
        "[^a]\n\n[^a]: [x][r]\n\n  [r]: /inner\n\n[x][r]\n",
        "[^a]\n\n[^a]: first\n\n[^a]: second\n",
        "[x][r]\n\n[r]: /first\n[r]: /second\n",
        "[x][r]\n\n{.a}\n[r]: /u\n",
        "[x][ ]\n\n[ ]: /u\n",
        "[^]\n\n[^]: empty\n",
        "[x]([^])\n",
        "[^a b]\n\n[^a\n  b]: ok\n",
        "[^a]\n\n[^a]:\n  ```\n  c\n  ```\n",
    ]
    for c in cases:
        yield ("M6-refs-ids", c)


def gen_m7_fences_divs() -> Iterator[tuple[str, str]]:
    """M7: Code fences, raw blocks, and fenced divs."""
    fence_infos = [
        "", " ", "py", " py", "py extra", "=html", " =html", "=html extra",
        "`", "a`b", "~", "a~b", "```", "~~~",
    ]
    for f in ["```", "````", "~~~", "~~~~"]:
        for info in fence_infos:
            yield ("M7-code-fence", f"{f}{info}\nbody\n{f}\n")
            yield ("M7-code-unclosed", f"{f}{info}\nbody\n")
    div_openers = [
        ":::", "::: ", ":::a", "::: a", "::: a b", ":::m:", "::: m:",
        ":::a-b", ":::: warn", ":::   cls   ", "::: {.a}",
    ]
    for op in div_openers:
        yield ("M7-div", f"{op}\nhi\n:::\n")
        yield ("M7-div-unclosed", f"{op}\nhi\n")
    # Nested div closing counts
    for c in [
        ":::\n:::x\n:::\n#\n",
        "::::\n:::\na\n::::\nb\n",
        ":::\n::::\na\n:::\nb\n",
    ]:
        yield ("M7-div-nest", c)


def gen_m8_inlines() -> Iterator[tuple[str, str]]:
    """M8: Inline delimiters, quotes, math, links/images, autolinks, EOF."""
    cases = [
        # Delimiters & braced delimiters
        "*a _b* c_", "_a *b_ c*", "{*a*}", "{_a_}", "{+a+}", "{-a-}", "{=a=}",
        "*a*{_k=v}_}", "`a`{_k=v}_}", "$`a`{_k=v}_}", "$$`a`{_k=v}",
        "a*b*c", "a_b_c", "a{*b*}c", "a{_b_}c", "a^b^c", "a~b~c",
        "**a**", "__a__", "*a **b** c*", "_a __b__ c_",
        # Quotes
        "'a'", '"a"', "don't", "it's", "'a's'", '"{a}"', "{'a'}", '{"a"}',
        "a'b", 'a"b', "\\'a'", '\\"a"', "中文'引号'测试", '中文"引号"测试',
        "('a')", '["a"]', "{a='b'}", "a' 'b",
        # Links, images, destinations, escapes
        "[a](u)", "[a](u(v))", "[a](u(v)", "[a](u[b])", "[a](u[b](c))",
        "[a](u\nv)", "[a](u\\)v)", "[a](u\\nv)", "[a](<u v>)",
        "![alt *em*](u)", "![[^n]](u)\n\n[^n]: fn", "[a][b]", "[a][]",
        "d![]()", "|![]()|", ">![]()", "\\![]()", "[]({_)", "[]({')",
        "[]{", "[]{}", "[a]{}", "[a]{_x=y}", "[a]{-x=y}",
        # Autolinks & symbols & dashes
        "<https://a.b>", "<a@b.c>", "<a\rb>", "<https://a.b\r>",
        ":+1:", ":foo_bar:", ":a-b:", ":a:b:", ": :", "::",
        "--", "---", "----", "-----", "...", "....",
        # Escapes, verbatim, math, EOF
        "\\ ", "\\\t", "\\\n", "a\\ ", "a\\\\ ", "a\\\t", "a\\\n",
        "a\\  \n", "a\\\r\n", "a\r", "a\rb",
        "`a`", "`` `a` ``", "` a `", "` `", "`a`{=html}", "`a`{=html .c}",
        "$`a`", "$$`a`", "\\$`a`", "\\$$`a`", "$`` `a` ``",
        # Verbatim vs links
        "[`a`](u)", "[a](`u`)", "[a `b](u)`", "``[a](u)``",
    ]
    for c in cases:
        yield ("M8-inline", c)
        if c.endswith("\n"):
            yield ("M8-inline-nolf", c[:-1])


def generate_all() -> list[tuple[str, str]]:
    """Return deduplicated list of (category, input_text)."""
    seen: set[str] = set()
    out: list[tuple[str, str]] = []
    for gen in (
        gen_m1_containers,
        gen_m2_deflists,
        gen_m3_lists,
        gen_m4_attrs,
        gen_m5_tables,
        gen_m6_refs_ids,
        gen_m7_fences_divs,
        gen_m8_inlines,
    ):
        for cat, doc in gen():
            if doc not in seen:
                seen.add(doc)
                out.append((cat, doc))
    return out


if __name__ == "__main__":
    items = generate_all()
    counts: dict[str, int] = {}
    for cat, _ in items:
        top = cat.split("-", 1)[0]
        counts[top] = counts.get(top, 0) + 1
    print(f"Total unique orthogonal matrix cases: {len(items)}")
    for k in sorted(counts):
        print(f"  {k}: {counts[k]}")
