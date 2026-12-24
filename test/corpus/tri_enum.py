# SPDX-License-Identifier: MIT
"""Enumerate every short input over small Djot alphabets.

Each inline family wraps all token words up to a length bound in a fixed
prefix and suffix. The block family joins whole lines. Order is fixed:
families in table order, shorter words first, then alphabet order.
"""

from itertools import product

# family: (prefix, tokens, suffix, longest word)
INLINE = {
    # Delimiter runs, braced delimiters and flanking spaces.
    "emph": ("", "a *_{}", "", 6),
    # Brackets, nesting, images and destinations next to plain text.
    "link": ("", "a[]()!", "", 6),
    # Escapes, tabs and line breaks inside one destination.
    "dest": ("[a](", ("a", " ", "\t", "\n", "\\", "`", "(", ")"), ")", 5),
    # Attributes attached to a word, including broken and multiline ones.
    "attr": ("a", ("{", "}", ".x", "#y", "%", "k=v", '"', " ", "a", "\n"), "", 5),
    # Smart quotes, verbatim, math, escapes, autolinks and symbols.
    "misc": ("", "a'\"`\\$<>:\n", "", 5),
    # Characters around smart quotes and dashes, with braces and tabs.
    "quote": ("", "a'\"-{} \t", "", 5),
    # Raw format names, among them one letter, digits and punctuation.
    "raw": ("`a`", ("{", "}", "=", "h", "0", "-", " ", "\t"), "", 5),
}

# The first COMMON lines are combined four at a time, all lines three at a time.
LINES = ("a", "", "  a", "- a", "-", "1. a", ": a", ":", "> a", ">", "# a",
         "```", ":::", "{.x}",
         "|a|", "|-|", "^ a", "[r]: u", "[^n]: a", "[^n]", "***",
         "\ta", "``` =a", "``` =h0", "- [ ] a", "0. a",
         # Letters that are also Roman numerals, and a second table alignment.
         "c. a", "d. a", "e. a", "|:-|",
         # References on either side of a formatted heading.
         "# *a*", "[a][]")
COMMON = 14


def words(tokens, longest):
    for size in range(1, longest + 1):
        for word in product(tokens, repeat=size):
            yield word


def generate():
    """Yield (family, input). An input can recur in another family."""
    for family, (prefix, tokens, suffix, longest) in INLINE.items():
        for word in words(tokens, longest):
            yield family, prefix + "".join(word) + suffix
    for word in words(LINES, 3):
        yield "block", "\n".join(word) + "\n"
    for word in product(LINES[:COMMON], repeat=4):
        yield "block", "\n".join(word) + "\n"
