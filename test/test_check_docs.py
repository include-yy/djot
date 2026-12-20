# SPDX-License-Identifier: MIT
"""Focused offline fixtures for test/check_docs.py."""

from pathlib import Path
import tempfile
import unittest

import check_docs


class Docs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def write(self, name, content):
        file = self.root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(content.encode("utf-8"))

    def verify(self, files, links, errors=()):
        found, checked, problems = check_docs.check(self.root)
        self.assertEqual(problems, list(errors))
        self.assertEqual((found, checked), (files, links))

    def test_fences_and_spans(self):
        self.write("example.md", """\
````md
```
[missing](hidden)
~~~~
`````
> ~~~language
> ```
> ![ignored](missing.png)
> ~~
> [also ignored][bad]
> ~~~
`` Words [link](url) with `code` or [ref][]. `` [live](#ok)
`[skip](bad)` and ``[multi](hidden)
[still code](ignored)``
# OK
""")
        self.verify(1, 1)

    def test_inline_images_and_titles(self):
        self.write("d/Index.md", r"""
[![icon](../pic%20%281%29.png "hover")](<../a b.md#%E7%AB%A0> 'go')
[code `[`](../a%20b.md?view=1#章 "file (title)")
![alt](../pic%20(1).png (alt text))
[escape](../pic%20\(1\).png)
[absolute](/a%20b.md#章)
[web](https://example.org) [email](mailto:test@example.org) [cdn](//cdn.example.org)
\[literal](nope)
""")
        self.write("pic (1).png", "picture")
        self.write("a b.md", "# 章")
        self.verify(2, 6)

    def test_fence_containers(self):
        self.write("nested.md", """\
- ~~~~markdown
  [skip](ghost.md)
  ~~~~

> ```md
> [skip](another.md)

[live](real.md)
""")
        self.verify(1, 1, ["nested.md:8: missing path: real.md"])

    def test_references(self):
        self.write("refs.md", """\
[a][Doc NAME] ![pic][icon] [Icon][] [icon]
[missing][undefined]
[bad][stale]

[doc   name]: <some file.md#text> "Optional title"
[icon]: img.png
[stale]: some%20file.md#old 'unused title'
""")
        self.write("some file.md", "Text\n====")
        self.write("img.png", "picture")
        self.verify(2, 6, [
            "refs.md:2: undefined reference: undefined",
            "refs.md:3: missing anchor: some%20file.md#old",
        ])

    def test_slugs(self):
        self.write("doc.md", """\
# 中文，**Hi**! `djot--a_b` ###
## [See here](#dup) &amp; _more_
## Dup
## dup-1
## DUP
## Dup
<a class="x" id='Exact'></a> <a name="Old"></a>
[first](#中文hi-djot--a_b) [second](#see-here--more)
[x](#dup-1) [y](#dup-2) [z](#dup-3) [alias](#Exact) [old](#Old)
[z](#dup-4)
""")
        self.verify(1, 9, ["doc.md:10: missing anchor: #dup-4"])

    def test_reference_labels_and_notes(self):
        self.write("note.md", """\
[`a`][] [ref] See note[^n].

[`a`]: note.md "sample [not a link](ghost)"
[ref]:
  note.md
  'sample [not a link](ghost)'
[^n]: Free text with a [real link](missing.md).
""")
        self.verify(1, 3, ["note.md:7: missing path: missing.md"])

    def test_missing_files_and_lines(self):
        self.write("source.el", "one\ntwo\nthree")
        self.write("index.md", """\
[ok](source.el#L1) [range](source.el#L2-L3)
[too far](source.el#L4)
[reverse](source.el#L3-L2)
[zero](source.el#L0)
![missing](missing.png "img")
[missing](#hidden)
~~~md
# Hidden
~~~
""")
        self.verify(1, 7, [
            "index.md:2: invalid line range (file has 3 lines): source.el#L4",
            "index.md:3: invalid line range (file has 3 lines): source.el#L3-L2",
            "index.md:4: invalid line range (file has 3 lines): source.el#L0",
            "index.md:5: missing path: missing.png",
            "index.md:6: missing anchor: #hidden",
        ])

    def test_scope(self):
        for folder in (".git", "scratch", "spec/djot", "spec/djot.js"):
            self.write(folder + "/README.md", "# Upstream\n[external tree](missing)")
        self.write("spec/local.md", """\
[guide](djot/README.md#upstream) [dir](djot.js/) [bad](djot.js/README.md#bad)
[escape](../../outside)
""")
        self.verify(1, 4, [
            "spec/local.md:1: missing anchor: djot.js/README.md#bad",
            "spec/local.md:2: path outside repository: ../../outside",
        ])

    def test_html_and_comments(self):
        self.write("doc.md", """\
<!--
# Heading
[dead](ghost)
-->
<https://example.org/[x](ghost)>
<a title="example id=fake" name=real></a>
[a](#real) [b](page.html#part) [c](page.html#top)
[x](#heading) [y](#fake) [z](page.html#missing)
""")
        self.write("page.html", "<a name='top'></a><p id=part>Section</p>")
        self.verify(1, 6, [
            "doc.md:8: missing anchor: #heading",
            "doc.md:8: missing anchor: #fake",
            "doc.md:8: missing anchor: page.html#missing",
        ])

    def test_html_paths(self):
        self.write("doc.md", """\
<a href="doc.md#ok"><img src='asset%20v1.png'></a>
<a id="ok"></a>
<img src="lost.png" alt="missing">
`<a href="ignore"></a>`
""")
        self.write("asset v1.png", "picture")
        self.verify(1, 3, ["doc.md:3: missing path: lost.png"])

    def test_filename_case(self):
        self.write("ReadMe.md", "[ok](ReadMe.md) [wrong case](readme.md)")
        files, links, errors = check_docs.check(self.root)
        self.assertEqual((files, links, len(errors)), (1, 2, 1))
        self.assertTrue(errors[0].endswith(": readme.md"))


if __name__ == "__main__":
    unittest.main()
