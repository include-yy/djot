# SPDX-License-Identifier: MIT
"""Check FV8 Elisp edits without loading the mutated file.

Only the source reader syntax used by the catalogue is supported. Keep
symbols intact (including a trailing '?'), skip comments and retain source
positions. Emacs still checks the resulting program when the tests run.
"""

from __future__ import annotations

import re

_HEADS = {"defun", "defsubst", "defmacro", "cl-defun", "cl-defsubst"}
_CLOSE = {"(": ")", "[": "]"}
_PREFIX = {"'", "#'", "`", ",", ",@"}
_TOKEN = re.compile(
    r'(?P<skip>[\x00-\x20]+|;[^\n]*)'
    r'|"(?:\\.|[^"\\])*"'
    r'|\?(?:\\[ACHMSs]-|\\\^)*(?:\\N\{[^}]*\}|\\x[\da-fA-F]+'
    r'|\\u[\da-fA-F]{4}|\\U[\da-fA-F]{8}|\\[0-7]{1,3}|\\.|[^\\])'
    r'|#\'|#[xXoObB][+-]?[0-9A-Fa-f]+'
    r'|,@|[()\[\]\'`,]'
    r'|(?:\\.|[^\x00-\x20;#"\\()\[\]\'`,])+',
    re.DOTALL,
)


def _tokens(text: str) -> list[re.Match[str]]:
    tokens = []
    pos = 0
    while pos < len(text):
        match = _TOKEN.match(text, pos)
        if not match:
            raise ValueError(f"unsupported Elisp syntax at offset {pos}")
        if not match.lastgroup:
            tokens.append(match)
        pos = match.end()
    return tokens


def _end(tokens: list[re.Match[str]], i: int) -> int:
    """Return the index just past one possibly quoted form."""
    while tokens[i][0] in _PREFIX:
        i += 1
    head = tokens[i][0]
    if head in (")", "]"):
        raise ValueError("unexpected Elisp closing delimiter")
    i += 1
    if head in _CLOSE:
        while tokens[i][0] != _CLOSE[head]:
            i = _end(tokens, i)
        i += 1
    return i


def _name(token: re.Match[str]) -> str:
    # A backslash quotes the next character in an Elisp symbol.
    return re.sub(r"\\(.)", r"\1", token[0], flags=re.DOTALL)


def _body(text: str, symbol: str) -> tuple[int, int, list[re.Match[str]]]:
    """Locate one top-level definition. Include its final ')' for anchors."""
    tokens = _tokens(text)
    found = None
    i = 0
    while i < len(tokens):
        start = i
        i = _end(tokens, start)
        if (i - start < 5 or tokens[start][0] != "("
                or _name(tokens[start + 1]) not in _HEADS
                or _name(tokens[start + 2]) != symbol):
            continue
        if found is not None:
            raise ValueError(f"duplicate Elisp definition of {symbol!r}")
        first = _end(tokens, start + 3)
        if first < i - 2 and tokens[first][0].startswith('"'):
            first += 1  # A lone string is the return value, not a docstring.
        found = tokens[start].start(), tokens[i - 1].end(), tokens[first:i]
    if found is None:
        raise ValueError(f"missing top-level Elisp definition of {symbol!r}")
    return found


def _anchors(text: str, body: list[re.Match[str]], before: str) -> list[int]:
    """Match whole tokens. Treat quoted data as a unit, like strings."""
    starts, ends = [], set()
    i = 0
    while i < len(body):
        tok = body[i]
        starts.append(tok.start())
        if (tok[0] in ("'", "`", "[")
                or (tok[0] == "#'" and body[i + 1][0] != "(")
                or (tok[0] == "(" and body[i + 1][0] == "quote")):
            i = _end(body, i)
        else:
            i += 1
        ends.add(body[i - 1].end())
    left = len(before) - len(before.lstrip())
    right = len(before.rstrip())
    return [p - left for p in starts if p >= left
            and p - left + right in ends and text.startswith(before, p - left)]


def apply_elisp_patch(
    text: str, before: str, after: str, symbol: str
) -> tuple[str | None, str]:
    """Replace a unique executable anchor and recheck the definition boundary."""
    if not before.strip() or before == after:
        return None, "empty or unchanged Elisp mutation"
    try:
        start, end, body = _body(text, symbol)
        hits = _anchors(text, body, before)
        if len(hits) != 1:
            return None, f"expected one code anchor in {symbol!r}, found {len(hits)}"
        pos = hits[0]
        if pos + len(before) > end:
            return None, f"anchor extends past {symbol!r}"
        patched = text[start:pos] + after + text[pos + len(before):end]
        lo, hi, new_body = _body(patched, symbol)
        if lo or hi != len(patched):
            return None, f"replacement escapes {symbol!r}"
        if [t[0] for t in body] == [t[0] for t in new_body]:
            return None, f"unchanged Elisp body in {symbol!r}"
        return text[:start] + patched + text[end:], ""
    except (ValueError, IndexError, RecursionError) as exc:
        return None, f"cannot verify Elisp scope for {symbol!r}: {exc}"
