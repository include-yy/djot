# SPDX-License-Identifier: MIT
"""Recreate the original ordered Djot corpus, including duplicate inputs."""

import hashlib
import json
import random
import sys
from pathlib import Path

SHA256 = "3a467dc1a5397cd9d52702a614812811d958cc65d09caf6f46b1f24534ed0298"


def documents():
    # The two groups share the same random stream. Reordering any of these
    # lists, even repeated entries used as weights, changes later case IDs.
    rng = random.Random(45672)
    terms = [
        "abc", "", "中文", "'x'", '"q"', "!!!", "a b", "x--y", "a...b",
        "[^n]", "a\nb", "\\*", "a's", "`x`", "{.a}", "---", "a  b",
    ]
    wrappers = [
        ("[", "](x)"), ("![", "](img)"), ("![", "][r]"), ("[", "][r]"),
        ("![", "][]"), ("[", "][]"), ("[", "]{.s}"), ("{*", "*}"),
        ("*", "*"), ("_", "_"), ("__", "_ x_"), ("^^", "^^"), ("**", "**"),
        ("{+", "+}"), ("~", "~"), ("[", "][none]"), ("![", "][none]"),
        ("!", ""), ("[", "]"), ("'", "'"), ('"', '"'),
    ]
    for _ in range(8500):
        text = rng.choice(terms)
        for _ in range(rng.randrange(1, 8)):
            left, right = rng.choice(wrappers)
            prefix = rng.choice(["", "x ", "a ", "'", ""])
            suffix = rng.choice(["", " y", "", " z", "'"])
            attrs = rng.choice(["", "", "", "{.foo}", "{#a}"])
            text = left + prefix + text + suffix + right + attrs
        yield ("pre " + text + " " + rng.choice(terms)
               + "\n\n[r]: /url\n[x]: /ok\n[^n]: note")

    tokens = list(" *_^~[]()!`'{}-x\\\"a ") + [
        "[a]", "{.x}", "![", "[a][]", "[^n]", "[a](u)", "{*", "*}",
    ]
    for _ in range(6000):
        yield "p " + "".join(rng.choices(tokens, k=rng.randrange(4, 32)))


def corpus_bytes():
    data = json.dumps(list(documents()), ensure_ascii=True).encode("ascii")
    digest = hashlib.sha256(data).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Corpus changed ({digest}), expected {SHA256}")
    return data


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python test/corpus/generate.py OUTPUT.json")
    Path(sys.argv[1]).write_bytes(corpus_bytes())
