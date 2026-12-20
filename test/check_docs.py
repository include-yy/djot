# SPDX-License-Identifier: MIT
"""Check local links in maintained Markdown. Run python -B test/check_docs.py.

Scan the Markdown constructs used by this project without rendering pages.
Read vendored files only as link targets. Never fetch external URLs.
"""

from functools import lru_cache
import html
from html.parser import HTMLParser
import os
from pathlib import Path
import re
import sys
import unicodedata
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
VENDORED = {"spec/djot", "spec/djot.js"}
QUOTE = re.compile(r"^(?: {0,3}>[ \t]?)+")
FENCE = re.compile(r"^[ \t]*(?:(?:[-+*]|\d+[.)])[ \t]+)?(`{3,}|~{3,})(.*)$")
ATX = re.compile(r"^ {0,3}#{1,6}(?:[ \t]+(.*)|$)")
SETEXT = re.compile(r"^ {0,3}(?:=+|-+)[ \t]*$")
# A code span closes only on a run of exactly the opening length.
INLINE = re.compile(
    r"\\[\\`]|<!--.*?-->|<[a-zA-Z][-+.\w]*://[^<>\s]+>|"
    r"(?<!`)(`+)(?!`)(.*?)(?<!`)\1(?!`)", re.S)
REFERENCE = re.compile(r"\[((?:\\.|[^\\\[\]])*)\]")
TITLE = re.compile(r'''\s+(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^)\\])*\))''')
DEFINITION = re.compile(
    r"^ {0,3}\[(?!\^)((?:\\.|[^\\\[\]\n])+)\]:[ \t]*(?:\n[ \t]*)?"
    r"(<[^>\n]*>|[^ \t\n]+)(?:" + TITLE.pattern + r")?[ \t]*$", re.M)
TAG = re.compile(r"<[/a-zA-Z][^<>]*>")
LINE = re.compile(r"L(\d+)(?:-L(\d+))?")
ESCAPE = re.compile(r"\\([!-/:-@\[-`{-~])")


def documents(root):
    for folder, dirs, names in os.walk(root):
        base = Path(folder)
        dirs[:] = [name for name in dirs if name not in {".git", "scratch"}
                   and (base / name).relative_to(root).as_posix() not in VENDORED]
        for name in names:
            if name.lower().endswith(".md"):
                yield base / name


def unfenced(text):
    """Keep line numbers, including inside quoted or indented fences."""
    fence, depth = None, 0
    comment = False
    for line in text.split("\n"):
        quote = QUOTE.match(line)
        current = quote[0].count(">") if quote else 0
        if current < depth:
            fence = None
        if quote:
            line = line[quote.end():]
        if fence:
            end = line.strip()
            if current == depth and end.startswith(fence) and not end.strip(fence[0]):
                fence = None
            yield ""
        elif comment or line.lstrip().startswith("<!--"):
            _, close, tail = line.partition("-->")
            comment = not close
            yield tail
        elif (marker := FENCE.match(line)) and (marker[1][0] == "~" or "`" not in marker[2]):
            fence, depth = marker[1], current
            yield ""
        else:
            yield line


class HtmlLinks(HTMLParser):
    """Read explicit anchors separately from generated heading IDs."""

    def __init__(self, text):
        super().__init__()
        self.names = set()
        self.links = []
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attrs):
        for name, value in attrs:
            if value and (name == "id" or (tag == "a" and name == "name")):
                self.names.add(value)
            if value and (tag, name) in {("a", "href"), ("img", "src")}:
                self.links.append((self.getpos()[0], value, False))


def slug(title, spans):
    """Use visible heading text, retaining code contents and internal spaces."""
    title = TAG.sub("", title)
    title = re.sub(r"(?<!\w)(_+)(\S.*?)(?<!\s)\1(?!\w)", r"\2", title)
    title = html.unescape(ESCAPE.sub(r"\1", title))
    title = re.sub(r"\x00(\d+)\x00", lambda m: spans[int(m[1])], title)
    return "".join(c for c in title.lower()
                   if c in "-_ " or unicodedata.category(c)[0] in "LMN").replace(" ", "-")


def headings(text, spans):
    """Generate unique GitHub heading IDs independently of explicit anchors."""
    used, counts = set(), {}
    previous = ""
    for line in text.split("\n"):
        match = ATX.match(line)
        if match:
            title = re.sub(r"(?:^|\s)#+\s*$", "", match[1] or "").strip()
        elif previous and SETEXT.match(line):
            title = previous
        else:
            previous = line.strip()
            continue
        previous = ""
        base = name = slug(title, spans)
        while name in used:
            counts[base] = counts.get(base, 0) + 1
            name = f"{base}-{counts[base]}"
        used.add(name)
    return used


def destination(text, start):
    """Read a parenthesized destination, including balanced () and a title."""
    i = start + 1
    while i < len(text) and text[i].isspace():
        i += 1
    if text.startswith("<", i):
        end = text.find(">", i + 1)
        if end < 0:
            return None
        url, i = text[i + 1:end], end + 1
    else:
        begin, depth = i, 0
        while i < len(text):
            ch = text[i]
            if ch.isspace() or (ch == ")" and not depth):
                break
            if ch == "\\":
                i += 1
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            i += 1
        if depth:
            return None
        url = text[begin:i]
    title = TITLE.match(text, i)
    if title:
        i = title.end()
    while i < len(text) and text[i].isspace():
        i += 1
    if text.startswith(")", i):
        return url, i + 1
    return None


def markdown(text):
    """Return anchors and (line, destination, undefined reference) records."""
    spans, originals = [], []

    def hide(match):
        if match[1]:
            value = match[2].replace("\n", " ")
            if value.startswith(" ") and value.endswith(" ") and value.strip():
                value = value[1:-1]
            spans.append(value)
            originals.append(match[0])
            # A heading may include code even though links in it are inert.
            return f"\0{len(spans) - 1}\0" + "\n" * match[0].count("\n")
        if match[0].startswith("<"):
            return "\n" * match[0].count("\n")
        return match[0]

    def restore(s):
        return re.sub(r"\x00(\d+)\x00", lambda m: originals[int(m[1])], s)

    def label(s):
        return " ".join(restore(s).split()).casefold()

    text = "\n".join(unfenced(text))
    # A stray backtick in a list item must not swallow the next one.
    blocks = re.split(r"\n(?=[ \t]*(?:\n|(?:[-+*]|\d+[.)]|#{1,6})[ \t]))", text)
    text = "\n".join(INLINE.sub(hide, part) for part in blocks)
    definitions = {}
    for m in DEFINITION.finditer(text):
        definitions.setdefault(label(m[1]), m[2].strip("<>"))
    text = DEFINITION.sub(lambda m: "\n" * m[0].count("\n"), text)
    links, stack, visible = [], [], []
    keep = skip = 0
    for m in re.finditer(r"\\.|\n\n|\[|\]", text):
        if m.start() < skip:
            continue
        if m[0] == "\n\n":
            stack.clear()
        elif m[0] == "[":
            stack.append(m.start())
        elif m[0] == "]" and stack:
            start, end = stack.pop(), m.end()
            body = text[start + 1:m.start()]
            direct = destination(text, end) if text.startswith("(", end) else None
            ref = REFERENCE.match(text, end)
            if direct:
                url, skip = direct
            elif ref or label(body) in definitions:
                key = label((ref and ref[1]) or body)
                url, skip = definitions.get(key), ref.end() if ref else end
                if url is None:
                    links.append((start, key, True))
            else:
                continue
            if url is not None:
                links.append((start, restore(url), False))
            # Strip the destination, not the label, from heading text.
            visible.append(text[keep:end])
            visible.append("\n" * text[end:skip].count("\n"))
            keep = skip
    visible.append(text[keep:])
    plain = "".join(visible)
    anchors = headings(plain, spans)
    targets = [(text.count("\n", 0, pos) + 1, url, missing)
               for pos, url, missing in links]
    if "<" in plain:
        tags = HtmlLinks(plain)
        anchors.update(tags.names)
        targets.extend(tags.links)
    return anchors, targets


def check(root=ROOT):
    """Check local paths and fragments. Vendored files may still be targets."""
    root = root.resolve()
    pages, lengths, errors = {}, {}, []
    paths = sorted(documents(root))
    count = 0

    def read(path):
        if path not in pages:
            text = path.read_text(encoding="utf-8")
            if path.suffix.lower() == ".md":
                pages[path] = markdown(text)
            else:
                pages[path] = HtmlLinks(text).names, []
        return pages[path]

    @lru_cache(maxsize=None)
    def problem(base, name, anchor):
        requested = Path(os.path.abspath(base / name))
        target = requested.resolve()
        if not target.is_relative_to(root):
            return "path outside repository"
        if not target.exists():
            return "missing path"
        # Windows resolves case differences that would break on GitHub.
        if requested == target and str(requested) != str(target):
            return "path case mismatch"
        if not anchor:
            return None
        if target.is_dir():
            target = target / "README.md"
            if not target.is_file():
                return "missing README for directory anchor"
        if lines := LINE.fullmatch(anchor):
            first, last = int(lines[1]), int(lines[2] or lines[1])
            if target not in lengths:
                lengths[target] = len(target.read_bytes().splitlines())
            if not 1 <= first <= last <= lengths[target]:
                return f"invalid line range (file has {lengths[target]} lines)"
        elif target.suffix.lower() in {".md", ".html", ".htm"}:
            if anchor not in read(target)[0]:
                return "missing anchor"
        return None

    for path in paths:
        for line, raw, missing in read(path)[1]:
            if missing:
                issue = "undefined reference"
            else:
                try:
                    parsed = urlsplit(html.unescape(ESCAPE.sub(r"\1", raw)))
                    if parsed.scheme or parsed.netloc:
                        continue
                    name = unquote(parsed.path, errors="strict")
                    base = root if name.startswith("/") else path.parent
                    issue = problem(base, name.lstrip("/") if name else path.name,
                                    unquote(parsed.fragment, errors="strict"))
                except (ValueError, OSError) as exc:
                    issue = f"invalid link ({exc})"
            count += 1
            if issue:
                errors.append(f"{path.relative_to(root).as_posix()}:{line}: {issue}: {raw}")
    return len(paths), count, errors


def main():
    files, links, errors = check()
    for error in sorted(errors):
        print(error, file=sys.stderr)
    print(f"Checked {links} local links in {files} Markdown files, {len(errors)} errors")
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
