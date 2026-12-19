# SPDX-License-Identifier: MIT
"""Reproduce the S1 supplement. Keep the seed order and RNG calls stable."""

import random

TRICKY_LINES = [
    "", "  ", "---", "- - -", "* * *", "::: box", ":::", "::::",
    "```", "``` =html", "~~~", "^ cap", "^ ", "| a | b |", "|---|---:|",
    "| a\\|b | c\\\\ |", "[r]: /url", "[x]: /ok", "[^n]: note", "[^m]: [^n]",
    "{.foo}", "{#a .b}", "{#a\n .b}", "{% comm %}", "{% multi\nline %}",
    "> quote", "- item", "1. num", ": term", "# Heading", "## :sym: *a*",
]

TRICKY_TOKENS = [
    "{_k=v}", "{-k=v}", "_}", "-}", "`", "``", "$`x`", "$$`x`", "{=html}",
    "{=foo-}", "\\", "\\|", "\\\\", "\\ ", "[^n]", "[a]", "![", "](u)",
    "][r]", "][]", "{.c}", "{% c %}", ":sym:", "'", '"', "--", "---",
    "...", "中文", "\r\n", "\n", "\t",
]


def wrap_lines(text, first_prefix, cont_prefix, lazy=False):
    lines = text.splitlines()
    if not lines:
        return first_prefix
    out = [first_prefix + lines[0]]
    for i, ln in enumerate(lines[1:], 1):
        if lazy and i == len(lines) - 1:
            out.append(ln)
        elif ln == "":
            out.append("")
        else:
            out.append(cont_prefix + ln)
    res = "\n".join(out)
    return res + ("\n" if text.endswith("\n") else "")


def mutate_once(doc, seeds, rng):
    op = rng.randrange(9)
    if op == 0:
        other = rng.choice(seeds)
        sep = rng.choice(["\n", "\n\n", " "])
        return doc + sep + other
    if op == 1:
        mode = rng.randrange(6)
        if mode == 0:
            return wrap_lines(doc, "> ", "> ", lazy=rng.random() < 0.3)
        if mode == 1:
            return wrap_lines(doc, "- ", "  ", lazy=rng.random() < 0.3)
        if mode == 2:
            return wrap_lines(doc, ": ", "  ", lazy=rng.random() < 0.2)
        if mode == 3:
            return wrap_lines(doc, "[^n]: ", "  ") + "\n[^n]\n"
        if mode == 4:
            fence = rng.choice([":::", "::: box", "::::"])
            close = rng.choice([":::", "  :::", ""])
            return f"{fence}\n{doc}\n{close}\n"
        return rng.choice(["{#a .b}\n", "{.c\n .d}\n", "{% c %}\n"]) + doc
    if op == 2:
        lines = doc.splitlines(True)
        if not lines:
            return rng.choice(TRICKY_LINES) + "\n"
        idx = rng.randrange(len(lines) + 1)
        lines.insert(idx, rng.choice(TRICKY_LINES) + "\n")
        return "".join(lines)
    if op == 3:
        lines = doc.splitlines(True)
        if len(lines) > 1:
            del lines[rng.randrange(len(lines))]
        return "".join(lines)
    if op == 4:
        pos = rng.randrange(len(doc) + 1)
        return doc[:pos] + rng.choice(TRICKY_TOKENS) + doc[pos:]
    if op == 5:
        if len(doc) > 2:
            pos = rng.randrange(len(doc))
            return doc[:pos] + doc[pos + 1:]
        return doc
    if op == 6:
        if len(doc) > 4:
            a = rng.randrange(len(doc) - 1)
            b = min(len(doc), a + rng.randrange(1, 8))
            return doc[:a] + rng.choice(TRICKY_TOKENS) + doc[b:]
        return doc
    if op == 7:
        return doc.rstrip("\n") if doc.endswith("\n") else doc + "\n"
    return doc.replace("\n", "\r\n") if "\r" not in doc else doc


def gen_seed_mutations(seeds, count=750, seed=20261219):
    rng = random.Random(seed)
    docs = []
    for _ in range(count):
        doc = rng.choice(seeds)
        for _ in range(rng.randrange(1, 4)):
            doc = mutate_once(doc, seeds, rng)
        docs.append(doc)
    return docs


def gen_grammar_docs(count=750, seed=20261220):
    rng = random.Random(seed)
    prefixes = [
        "", " ", "  ", "   ", "\t",
        "> ", "> > ", "- ", "* ", "+ ", "1. ", "a) ", "- [x] ", ": ",
        "[^n]: ", "[^m]: ", "# ", "## ", "::: ", "::: warn", "::::",
        "```", "``` lang", "``` =html", "~~~", "| ", "^ ", "[r]: ", "[x]: ",
        "{#a .b}", "{.c\n .d}", "{% c %}", "{% multi\nline %}",
        "---", "- - -", "* * *",
    ]
    inlines = [
        "a", "a b", "中文", "*a*", "_b_", "^c^", "~d~",
        "{_e_}", "{*f*}", "{+g+}", "{-h-}", "{=i=}",
        "`code`", "`` `x` ``", "`x`{=html}", "`x`{_k=v}_}",
        "$`x`{_k=v}_}", "$`x`{=foo-}", "$$`y`", "$$`x`{=foo-}",
        "*a*{_k=v} b _}", "[a]{_k=v} b _}", "{-a=\"x{.c}\"-}",
        "[a](u)", "[a](u){.c}", "[a][r]", "[a][]", "![img](u)",
        "![[^n]](u)", "![^n](u)", "[^n]", "[^m]", "'q'", '"dq"',
        "{'q'}", '{"dq"}', "don't", "a--b", "a---b", "a...b",
        ":sym:", "<https://a.b>", "\\*", "\\\\", "\\ ", "\\\n",
        "|a\\|b|", "|a\\\\|b|", "|a\\`b | c\\`d|", "|a\\ |",
        "|---|---:|", "a{% c %}b", "_{% a\n%}_", "[{% a\n%}]{.f}",
        "{.x}", "{#h}", "", "  ",
    ]
    docs = []
    for _ in range(count):
        nlines = rng.randrange(1, 11)
        lines = []
        for _ in range(nlines):
            if rng.random() < 0.18:
                lines.append(rng.choice(["", " ", "  "]))
            else:
                p = rng.choice(prefixes)
                body = rng.choice([" ", "", "|"]).join(
                    rng.choices(inlines, k=rng.randrange(1, 4))
                )
                lines.append(p + body)
        doc = "\n".join(lines)
        if rng.random() < 0.6:
            doc += "\n"
        docs.append(doc)
    return docs
