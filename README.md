# djot.el

A pure Emacs Lisp, zero-dependency, pull-style [Djot](https://djot.net/) parser and HTML5 renderer, inspired by [hellux/jotdown](https://github.com/hellux/jotdown).

Requires **Emacs 30.1 or later**. Native compilation is optional.

[Installation](#installation) · [Release notes](CHANGELOG.md) · [Public API](#public-api) · [Pinned specification](spec/README.md) · [章节与测试对应表](spec/conformance.zh-CN.md) · [维护者架构指南（中文）](docs/architecture.zh-CN.md) · [Development history and performance chart](docs/history/README.md) · [逐提交改进记录（中文）](docs/history/commit-history.zh-CN.md)

## Features

- **Pure Emacs Lisp** — zero external dependencies (uses only built-in `cl-lib`, `subr-x`, and Emacs 29+ `oclosure`), clean byte-compilation (`byte-compile-warnings t` with 0 warnings).
- **Pull-style event stream** — after a document-wide scan, read events one block at a time with `djot-parser-create` and `djot-parser-next`, or collect all events with `djot-parse`.
- **Interactive Emacs commands** — `M-x djot-render-buffer`, `M-x djot-render-region`, `M-x djot-render-file`, `M-x djot-export`, and `M-x djot-export-file`.
- **Optional [Djot major mode](#editing-djot-files)** — jump to sections with Imenu, fold them with Outline, highlight markup with Font Lock, select or narrow to a top-level block and preview the accessible text.
- **Djot syntax support** — headings with deduplicated section IDs & implicit forward references, generic attributes (`{#id .cls k=v}`), fenced divs (`:::`), code & raw blocks, bullet / ordered (decimal, alpha, Roman) / task / definition lists, pipe tables with alignment & captions, footnotes with nested references, math, smart punctuation, braced delimiters (`{*strong*}`, `{_em_}`, `{=mark=}`, `{+ins+}`, `{-del-}`), spans, symbols, and inline comments.
- **Pinned syntax and tests** — The [syntax reference](spec/djot/doc/syntax.md), [djot.js fixtures](spec/djot.js/test/) and their licenses ship with the repository. [versions.json](spec/versions.json) ties the package version to the two upstream commits. Passing the HTML examples covers a subset of the language. See the [compatibility notes](spec/conformance.zh-CN.md#怎样解释结果).

The [complexity guide (中文)](docs/complexity.zh-CN.md) explains the cost
of each entry point. Pull reads whole blocks after a document-wide scan.
Deep containers and nested references can require quadratic work or space.

## Installation

Use Emacs 30.1 or later. The core parser lives in `djot.el`, and the HTML5
renderer and interactive preview/file commands live in `djot-html.el`
(autoloaded automatically when `djot.el` is on `load-path`). Install
`djot-incremental.el` from the same revision for buffer snapshots,
block lookup and source paths. The optional `djot-mode.el` uses these
libraries. The current development tree still reports `0.1.0`, so
use the Git commit to distinguish builds of that version.

### From a checkout

Clone the repository and put its root on `load-path`. For example, if
you keep the checkout in `~/.emacs.d/site-lisp/djot/`, add this to your
init file, adjusting the directory as needed.

```elisp
(add-to-list 'load-path (expand-file-name "~/.emacs.d/site-lisp/djot/"))
(require 'djot)
;; Optional major mode, including the buffer cache
(require 'djot-mode)
```

To try the parser without changing your init file, run this from the
repository root. It prints `<p>Hello <strong>world</strong>!</p>`.

```sh
emacs -Q --batch -L . -l ./djot.el --eval '(princ (djot-render-html "Hello *world*!"))'
```

### With package.el

Use `M-x package-install-file` and select the built `djot-0.1.0.tar`.
It contains all four modules, package metadata and the MIT license. After
package activation, try `M-x djot-render-buffer` in a buffer containing
Djot text. If you installed a previous build with the same version,
remove that copy first and restart Emacs to avoid mixing loaded code.

To build and test the tar locally, run this from a clean checkout with
Python 3 and Emacs available.

```sh
python3 -B test/release.py
```

The [build script](test/release.py) checks the [snapshot](spec/versions.json),
installs the tar in a temporary package directory and starts two fresh
Emacs processes to [check the installed package](test/djot-package.el).
One exercises the parser and buffer APIs. The other opens a Djot file
before calling any parser function. The script prints a
SHA-256 digest and writes `scratch/release/djot-0.1.0.tar` only after those
checks pass. Use `--emacs` to select an executable or `--output` to select
a different directory. Existing archives are left intact.

## Usage

```elisp
(require 'djot)

;; Render an HTML fragment
(djot-render-html "# Hello *Djot*\n\nA [span]{.note} and $`e^{i\\pi}+1=0`.\n")

;; Pull events one by one
(let ((parser (djot-parser-create "Hello _world_!"))
      ev)
  (while (setq ev (djot-parser-next parser))
    (message "%S" ev)))

;; Or collect all events and render later
(djot-events-to-html (djot-parse "Hello *world*!"))
```

### Reading events

`djot-parse` returns events in document order. For example,
`(djot-parse "One *word*.")` returns

```elisp
((start paragraph nil) (str "One ") (start strong nil) (str "word")
 (end strong) (str ".") (end paragraph))
```

Container events use `(start KIND META)` and `(end KIND)`. Metadata depends
on the element. For example, a link stores its destination under `:href`,
and its HTML attributes under `:attrs`. Leaf events include `(str TEXT)`,
`(softbreak)` and `(footnote-ref LABEL)`. Referenced footnote bodies follow
the main document in first-reference order. Input with no visible events,
including a document containing only definitions, yields `nil`.

Treat the list, its events and all nested data as read-only. Events may be
shared between parses and buffer snapshots. You can render the same list
repeatedly. If you need a different order, copy the list before rearranging it.

### Switching from Pull to HTML

Each parser is an independent, one-way cursor. It can read the original
source string on demand. Keep the string unchanged until the parser is
exhausted, or pass `(copy-sequence source)` if you plan to modify it.
Pass the parser to `djot-events-to-html` to consume the rest.
This example skips the first paragraph of a two-paragraph document.

```elisp
(let ((parser (djot-parser-create "One\n\nTwo")))
  (dotimes (_ 3) (djot-parser-next parser))  ; Start, text, end.
  (list (djot-events-to-html parser)
        (djot-parser-next parser)
        (djot-events-to-html parser)))
;; => ("<p>Two</p>\n" nil "")
```

The renderer does not repeat consumed events. A handoff inside a container
can therefore produce unmatched closing tags. For example, after the
opening event for a paragraph, its closing `</p>` is still pending.
An image is emitted at its opening event. Switching inside its description
skips the remaining alt text. References already pulled still determine
footnote numbering and which notes appear at the end. If a footnote's
last paragraph has already closed, the renderer puts the backlink in
its own paragraph. The result need not be a byte-for-byte suffix of
the full document's HTML.

For a complete fragment, render a fresh parser or the full event list.
A detached tail of a list lacks the parser's context.

Passing a partially consumed parser to `djot-export-html` preserves the same
context. Automatic page titles consider only headings whose opening event
is still unread. Use `:title` to supply the page title explicitly.

### Footnotes and image labels

A footnote reference with attributes has an optional third element.
For example, `[^n]{.small}` emits `(footnote-ref "n" (("class" . "small")))`.
Attributes belong to that occurrence. The HTML renderer reserves `href` and
`role` and keeps the first anchor's generated backlink ID. A distinct user
ID appears on the first reference's `<sup>` or on a subsequent reference's
anchor. A supplied ID matching that note's `fnN` or `fnrefN` is omitted
from the HTML. The original attributes remain in the event.

A complete image reference with a missing definition still produces an
image. For example, `![alt][missing]` carries `:src nil` and
`:reference "missing"` on its opening event and renders as `<img>`.
Explicit attributes on the image are preserved. An empty inline destination
in `![alt]()` is a string and renders as `<img alt="alt" src="">`.
Image descriptions and implicit reference names use the label's text content.
For example, `![a *word*...](url)` has the alt text `a word...`.
Inside these labels, paired quote events may carry a second element,
`paired`, so consumers can distinguish quotation delimiters from apostrophes.

Footnote paragraphs allow lazy continuation. After a blank line, start
a new paragraph inside the note by indenting beyond the definition marker.
Further lines of that paragraph may omit the indentation. A blank line
followed by unindented text returns to the main document.

At the end of a paragraph, a backslash followed by spaces or tabs and
a physical newline produces a hard break. A backslash escaping a space
at the end of the file produces a nonbreaking space. A bare final
backslash keeps the hard-break behavior of djot.js.

### Nested inline markup

The inline reader uses an explicit stack for emphasis, spans, links and
images. For example, in `*[a *b*](u)*` the inner pair belongs to the link
label. In `_[bar_](url)` the underscore closes the earlier emphasis, leaving
the brackets and parentheses as text. Both cases are covered by tests.

For an implicit reference such as `[a *word*][]`, the reader finishes the
label before resolving the target. An enclosing reference can reuse the
inner label's text. Nested inline markup does not require raising
`max-lisp-eval-depth`. A stray `]` can be part of formatted text, as in
`*a]b*`. An unfinished suffix such as `[x_y](x_` still separates the
label's delimiters from the destination.

The block reader can also process a chain of nested list markers on one
line with indented continuation paragraphs. It removes their shared
indentation once. Definition scanning and block emission each use an
explicit stack for nested lists, quotes and footnote bodies. Deep inputs
can still take substantial time and memory to strip and scan.

### Generated IDs and links

The last explicit definition of a reference replaces earlier definitions,
including their attributes. An explicit heading ID moves its whole attribute
group to the enclosing section. With an automatic ID, other attributes stay
on the heading. Unescaped line breaks in quoted attribute values and their
surrounding indentation fold to a single space.

Generated section IDs now use the djot.js punctuation separators. For
example, `# A/B` creates `A-B`, and `# That's all!` creates `That's-all`.
Soft and hard breaks both count as spaces in generated IDs and plain-text
heading names. A hard break between `a` and `b` now gives `a-b` instead of
`ab`. The heading still renders with `<br>`. A later `[a b][]` can use the
plain-text name. Forward references still use the original heading markup.

Existing links to generated IDs may need updating. An explicit `{#id}`
on the line above a heading keeps a published anchor stable.

HTML attribute names on a single tag are compared without regard to ASCII
case. Class values are joined in event order. Other collisions favor an
exact lowercase name, then the first spelling. For example, `[x](u){HREF=v}`
keeps the generated `href="u"`. This leaves the event list and Djot's
case-sensitive handling of explicit IDs unchanged.

An unescaped `[` can start another label in a link or image destination.
In `[x](a[^n])` the destination is `a[^n]`. It creates no footnote.
In `[x](a[b](u))` the inner link wins and the rest stays literal.
Escape literal brackets in URLs, for example `[local](http://\[::1\]/)`.

### Editing Djot files

After package activation or loading `djot-mode.el`, open a `.dj` or
`.djot` file, or run `M-x djot-mode` in an existing buffer. The mode
derives from `text-mode` and inherits its `RET` and `TAB` bindings.
It enables `djot-incremental-mode` locally. Imenu, highlighting and block queries
share the cache. Switching modes or killing the buffer releases it.

| Key | Command | Action |
|---|---|---|
| `C-c C-SPC` or `C-c C-@` | `djot-mark-block` | Select the outermost block at point, including attached attributes and any final newline. |
| `C-c C-n` | `djot-narrow-to-block` | Restrict the buffer to that block. Use `C-x n w` to widen. |
| `C-c C-o` | `djot-follow-link` | Follow the innermost link, image or footnote at point. Use `M-,` to return from a jump. |
| `C-c <` | `djot-promote-heading` | Raise the heading one level. With `C-u`, include its subsections. |
| `C-c >` | `djot-demote-heading` | Lower the heading one level. With `C-u`, include its subsections. |
| `C-c C-p` | `djot-render-buffer` | Preview the accessible text as an HTML fragment. |
| `C-c C-e` | `djot-export` | Export the accessible text (including unsaved edits) as a standalone UTF-8 HTML5 page. |

For example, inside a list item, marking selects the whole list.
On a separator, both block commands signal a user error. At the end of
a file without a final newline, they use the last character. A narrowed
preview treats the visible text as a separate document, so definitions
outside the restriction are unavailable.

### Following links

Put point on a label or its destination and press `C-c C-o`. For example,
in `[read *this*][guide]`, pressing it on `this` jumps to the effective
`[guide]:` definition. Implicit references such as `[guide][]` and
footnotes such as `[^note]` work in either direction in the document.

- Heading references and inline fragments such as `[intro](#Introduction)`
  jump to the heading marker. A jump can reveal folded text or widen the
  buffer if the target is outside the restriction.
- HTTP, HTTPS and mail links use Emacs's `browse-url`. Local paths visit
  existing files. A path such as `notes.dj#Introduction` can also select
  a heading in another Djot file.
- Press `M-,` (`xref-go-back`) repeatedly to retrace jumps in Emacs.
  Returning restores the position. It does not restore earlier folds
  or narrowing. Browser launches do not add an Emacs jump.

Navigation reads the whole document on demand. Missing definitions,
unknown heading IDs and literal examples inside fences leave point in place.

### Checking references

Run `M-x djot-lint` in a Djot buffer to check the entire document,
including unsaved changes and text outside a narrowing. The read-only
`*Djot Lint*` report lists missing link, image and footnote definitions
and unresolved local anchors such as `[jump](#missing)` in source order.
Line and character numbers start at one.

| Key | Action |
|---|---|
| `TAB` / `S-TAB` | Move between findings. |
| `RET` | Visit the reference in the source buffer. Use `M-,` to return. |
| `g` | Recheck the source and replace the report. |
| `q` | Quit the report window. |

After editing the source, refresh with `g` before visiting a finding.
Each source buffer has its own report. The check runs only on request.
It accepts empty inline destinations, skips literal code and checks
references inside unused footnotes. It checks IDs supplied by Djot,
including generated heading IDs. It does not inspect raw HTML, visit
files or contact external sites.

### Heading navigation

Use `M-x imenu` to jump to a section. A heading with subsections opens a
submenu. Choose `..` there to jump to the parent heading itself. A jump
lands on the first `#`, even when attributes precede the heading. Editing
the buffer clears the menu so the next lookup uses current positions.

Imenu follows Djot sections. A level-three heading directly under a
level-one heading appears one submenu deeper. Headings inside quotes,
lists, divs and footnotes do not open sections. Fenced examples are
ignored. Multiline titles appear on one line with inline markup intact.
Repeated names in the same menu get suffixes such as `(2)` and `(3)`.

### Changing heading levels

Place point on any line of a section title. For example, `C-c <` changes
`### Methods` to `## Methods`. Use `C-u C-c <` to raise the entire subtree
by one level, preserving gaps between levels. The change stops before
the next heading of the original level or higher. A single undo restores
the whole edit.

Both commands update repeated prefixes in multiline titles and leave
plain continuation lines and attached attributes intact. If adjacent
headings would merge into a multiline title, the command inserts a blank
line between them. The commands reject edits outside the accessible
text, promotion above level one, and attempts to edit a body line,
fenced example or heading inside a container.

### Folding sections

Run `M-x outline-minor-mode` in a Djot buffer. To enable folding commands
automatically, add this to your init file.

```elisp
(add-hook 'djot-mode-hook #'outline-minor-mode)
```

| Default key | Action |
|---|---|
| `C-c @ C-d` / `C-c @ C-s` | Hide / show the current section and its subsections. |
| `C-c @ C-t` / `C-c @ C-a` | Hide all bodies / show the entire buffer. |
| `C-c @ C-n` / `C-c @ C-p` | Move to the next / previous visible heading. |

Outline uses the same section headings as Imenu. The first line with
the heading's `#` marker stays visible when you fold a section. Title
continuations fold with the body. Attribute lines before the next heading
can fold with the preceding section. Within a narrowed buffer, navigation
stays inside the restriction and uses the surrounding document to
recognize code fences and nested containers.

### Syntax highlighting

With Font Lock enabled, `djot-mode` highlights headings, inline formatting,
links, image descriptions, footnotes, math and code. The markup stays
visible. Nested styles combine, so a strong word in a link label keeps
the link style. A `#` or `*` inside a code fence stays literal. Code
bodies use a single face regardless of the language tag.

Use `M-x customize-group RET djot RET` to adjust the faces. They inherit
from your theme. The first request builds the top-level index, then
reads nested ranges for the blocks being displayed. After an edit,
highlighting can extend beyond the current line, for example when
removing a closing fence turns later headings into code.

### Repeated parsing in an editing buffer

To use the buffer cache independently of the major mode, load it and
enable it in the Djot source buffer.

```elisp
(require 'djot-incremental)
(djot-incremental-mode 1)
(djot-buffer-events)  ; Build the first snapshot.
;; Edit the buffer, then request the updated events or preview.
(djot-buffer-events)
(djot-render-buffer)
```

The first whole-buffer query builds the editable ranges and top-level block
index together, even when the query is an HTML preview. Nested source ranges
are computed only for blocks requested by a path lookup or highlighting.
Edits are collected until the next query. Eligible edits reparse only the
affected paragraphs, pipe table or closed fenced code body.
Unchanged blocks share events with the previous snapshot. Returning the
full list after an edit still takes time proportional to the number of
events. Repeated queries between edits return the cached list directly.

Both indexes store integer character positions. Local edits defer shifts
of later entries until lookup, without attaching markers to the buffer.
See the [index rebuild measurements (中文)](docs/history/editing/integer-offsets.zh-CN.md).

Paragraphs qualify when blank lines or document edges isolate them and their
lines can be recognized as ordinary prose. Adding blank lines at the end of
such a paragraph can update its bounds locally. Typing the first word of
a new paragraph can then reuse the surrounding events. A replacement can
span several consecutive ordinary paragraphs. When the paragraph count
stays the same, only the affected index entries and deferred offsets need
updating. A change in count still resizes both position indexes.
Top-level paragraphs and closed fences can have attached attributes.
Editing the body retains those attributes and any fence language tag.
Editing a header or data cell
can reparse the entire table locally when row count, indentation and cell
counts stay stable. Changes to alignment rows, captions, fence boundaries,
definitions, headings or the order of first footnote references in the
edited range rebuild the index. Repeating an existing footnote reference
can reuse the queued notes when that order stays the same.
In a simple top-level list or explicitly marked blockquote, editing text
within a line can refresh just the paragraph's events and highlighting.
This includes bullet, ordered, task and definition lists. Block commands
and the outermost source range still refer to the entire container.
Changing indentation, markers or blank lines can require a full rebuild.
Edits to terms, indentation, line breaks or nested blocks, and edits in
other list types, use the full parser. Ambiguous cases also fall back
to a full parse.
Queries in a narrowed buffer parse its accessible text as a standalone
document. `M-x djot-render-buffer` uses the cache when enabled and renders
the complete HTML preview on request.

### Locating a block

`djot-block-at-point` reports the outermost block, so a point inside a list
item returns the whole list. Its range includes attached attribute lines
and the final newline when present. Separators and `point-max` return
`nil`. The range `[BEG, END)` uses absolute Emacs character positions,
even when the buffer is narrowed.

The possible block types are `paragraph`, `heading`, `list`, `blockquote`,
`div`, `code-block`, `raw-block`, `table`, `thematic-break`, `link-definition`,
`footnote-definition` and `caption`.

A block starting with `^ ` or a caret followed by a tab is a table
caption. When attached, it belongs to the table's range. Without a
preceding table, it produces no events or HTML, but `djot-block-at-point`
still reports its source range as `caption`. Use `\^ caption` to display
a literal caret at the start of a paragraph.

```elisp
(with-temp-buffer
  (insert "# A\n\nBody\n")
  (goto-char 6)
  (djot-block-at-point))  ; => (:type paragraph :beg 6 :end 11)
```

Enable `djot-incremental-mode` for repeated queries. Block lookups use
binary search after refreshing any edits. A lookup after a preview reuses
the same index. Without the mode, or while narrowed, each lookup
parses the accessible text independently.

### Locating nested markup

In a Djot buffer, try `M-: (djot-source-path-at-point)` inside a link.
The path starts with the outermost block. It follows nested containers
and markup down to the innermost element containing point.

```elisp
(with-temp-buffer
  (insert "> - [a *b*](url)\n")
  (goto-char 9)  ; The letter b.
  (let ((path (djot-source-path-at-point)))
    (list (mapcar (lambda (item) (plist-get item :type)) path)
          (car (last path)))))
;; => ((blockquote list list-item paragraph link strong)
;;     (:type strong :beg 8 :end 11 :open (8 . 9) :close (10 . 11)))
```

All positions are absolute character positions with exclusive ends.
Optional `:open` and `:close` pairs bound the opening marker and closing
suffix. For this link, `:close` covers `](url)`. An unclosed code span
has no `:close`. Block markers describe the first line and any closing
fence. A multiline range includes intervening line breaks, indentation
and continuation prefixes in the original buffer.

The path describes source markup. Plain text and line breaks belong to
their enclosing elements. Generated sections and resolved link targets
are available through the event API. The first path query in a block
rereads that block. With the cache enabled, later queries can reuse
the block's relative positions even after preceding text moves.

## Public API

```mermaid
flowchart LR
    S["Djot string"] -->|djot-parse| E["Event list"]
    B["Editing buffer"] -->|djot-buffer-events| E
    S -->|djot-parser-create| P["Pull parser"]
    P -->|djot-parser-next| N["One event or nil"]
    E -->|djot-events-to-html| H["HTML fragment string"]
    P -->|djot-events-to-html| H
    S -->|djot-render-html| H
```

Load the core entry points with `(require 'djot)`. Rendering a document
produces an HTML fragment without a page wrapper. Raw HTML passes through.
Sanitize untrusted output before embedding it in a page.

| Call | Result |
|---|---|
| `(djot-render-html str)` | Returns the HTML fragment as a string. |
| `(djot-parse str)` | Returns the complete, read-only event list in document order. |
| `(djot-parser-create str)` | Returns a fresh callable `djot-parser` (`oclosure`). It runs Pass 1 to build block IR, definitions and heading IDs up front, then expands blocks on demand. |
| `(djot-parser-p obj)` | Returns non-nil when `obj` is a `djot-parser` cursor created by `djot-parser-create`. |
| `(djot-parser-next parser)` / `(funcall parser)` | Consumes one read-only event. Repeated calls at EOF return `nil`. |
| `(djot-events-to-html events)` | Renders a reusable event list or [consumes a parser from its current position](#switching-from-pull-to-html). Returns `""` for `nil` or an exhausted parser. |
| `(djot-render-region beg end)` | Parses `[beg, end)` as a separate document. Displays the fragment in `*djot-html*` and returns that buffer. |
| `(djot-render-buffer)` | Displays the accessible part of the current buffer in `*djot-html*` and returns that preview buffer. Narrowing excludes definitions outside the restriction. |
| `(djot-render-file input-file &optional output-file)` | Reads UTF-8, writes a UTF-8 fragment with LF endings and returns the output file name. Relative names stay relative. By default, replaces the last extension with `.html` or appends it if absent. |
| `(djot-export-html source &optional options)` | Wraps a Djot string, event list or Pull parser in a standalone UTF-8 HTML5 page. Supports `:title` (escaped plain text), `:default-title` (fallback when `:title` and document headings are absent), `:lang` (escaped attribute) and verbatim raw HTML `:head`, `:preamble` and `:postamble`. |
| `(djot-export &optional output-file options)` | Exports the accessible text of the current buffer (including unsaved edits; narrowed text as a standalone document) as a UTF-8 HTML5 page using atomic replacement. |
| `(djot-export-file input-file &optional output-file options)` | Reads UTF-8 `input-file` and writes a standalone UTF-8 HTML5 page with the same default naming and overwrite protection as `djot-render-file`. |

Default export options can be configured via `defcustom` in the `djot`
customization group: `djot-export-language`, `djot-export-head`,
`djot-export-preamble`, and `djot-export-postamble`. Explicit plist entries in
`options` override the corresponding customization variables (pass `nil` to
clear a configured default for a single export).

The preview commands accept read-only source buffers and respect narrowing.
They reuse `*djot-html*` and refuse to replace it if it is read-only,
visits a file, is indirect, or shares its text with the source. An error
or quit during rendering or display restores the previous preview text,
point and restriction. Side effects of mode hooks and window changes can
persist.

`djot-render-file` signals `user-error` if the output names the input.
For instance, pass a distinct output name when rendering `page.html`.
A different, existing output is still replaced. The command needs write
access to the destination directory to stage the complete HTML before
renaming it into place. It follows destination symlinks. Other hard links
to the previous output keep their old contents.

On Windows, replacement temporarily moves the old file aside. If installation
fails, the command tries to restore it. If that also fails, the error gives
the path to the preserved original. The destination can be briefly absent
during replacement.

Load the editing entry points with `(require 'djot-incremental)`.

| Call | Effect or result |
|---|---|
| `(djot-incremental-mode &optional arg)` | Enables the buffer-local cache with `1`, disables it with `-1`. The first whole-buffer query builds the cache. Disabling the mode preserves snapshots already returned. |
| `(djot-buffer-events)` | Returns a read-only event snapshot of the accessible text. A whole buffer with the mode enabled can reuse unchanged blocks. |
| `(djot-block-at-point)` | Returns `(:type TYPE :beg BEG :end END)` for the top-level block at point, or `nil`. END is exclusive. |
| `(djot-source-path-at-point)` | Returns a fresh [source path](#locating-nested-markup), outermost first. Returns `nil` on top-level separators and at `point-max`. |

Block and path results describe the text at the time of the call.
After an edit, query again for current positions. For a section list,
use [Imenu](#heading-navigation) in `djot-mode`. Load the mode with
`(require 'djot-mode)` to use its [block commands](#editing-djot-files).

For personal configuration, prefer these documented entry points.
Names starting with `djot--` are private and can change between revisions.
The structural query experiments in `test/corpus/` stay in the checkout.
The package provides no query language or Tree-sitter compatibility layer.

## Running Tests

Run a single [CI job](.github/workflows/ci.yml) offline with Python 3.10+,
Emacs and a Git checkout containing `1fab2fd` and `86b0e07`. The matrix
runs the same [driver](test/ci.py) on Emacs 30.1 and 30.2. Use `--emacs`
to select an executable and `--expect-version 30.1` to check its version.

```sh
python3 -B test/ci.py
```

The driver prints a new directory under `scratch/`. It records commands
and output in `ci.log` and writes the [per-case comparison](test/corpus/README.md#持续集成)
to `report/`. Each GitHub job uploads these files for 14 days, including
on test failure. The offline job ignores `DJOT_JS` and `DJOT_TEST_DIR`,
uses strict guide comparisons, and runs ERT on both source and bytecode.
It also tests a temporary package installation. To keep a tar, use the
[standalone build command](#with-packageel).

For a quick source-only check of the core and editing tests, run

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-tests.el -l ./test/djot-mode-tests.el \
  -f ert-run-tests-batch-and-exit
```

Run the pinned upstream HTML examples, local clarifications and boundary cases
from the repository root. The two Python checks use the standard library.

```sh
python3 spec/snapshot.py
python3 spec/links.py
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit '(member djot-spec-upstream djot-spec-clarifications djot-spec-boundaries djot-spec-documents))"
```

The current snapshot has 311 unflagged HTML examples. CI also runs the
[saved boundary cases](test/fixtures/inline-boundaries.json) without Node.js.
AST, source-position and Lua filter examples are preserved separately from
the HTML count. The [upgrade guide](spec/README.md#升级流程) explains how
to test a candidate with `DJOT_TEST_DIR`. To also run live differential
tests, set `DJOT_JS` to a local CommonJS build of djot.js.

```sh
DJOT_JS=../djot.js/dist/djot.js \
  emacs -Q --batch -L . -l ./djot.el -l ./test/djot-spec.el -f ert-run-tests-batch-and-exit
```

The [stage-one review](docs/history/origins/stage-one.zh-CN.md) covers seven
independently numbered stress sets and 11 complete inputs. The offline
`djot-spec-documents` test compares seven repository documents with pinned
djot.js output digests and checks the pull and full event streams.

The [rendered guide suite](spec/README.md#语法指南示例) adds 74 individually
selectable examples. All 74 match the published HTML, including the
standalone caption in example 66. Set `DJOT_GUIDE_STRICT=1` to compare
directly against the guide. The [13 TypeScript suites](spec/typescript-tests.zh-CN.md)
are included for review and porting. They do not run in the Elisp test job.

```sh
emacs -Q --batch -L . -l ./djot.el -l ./test/djot-guide.el -f ert-run-tests-batch-and-exit
```

Run `python3 test/corpus/check.py --baseline` to verify the historical
14,500-case comparison offline. Omit `--baseline` to measure the current
`djot.el` against the same djot.js snapshot. See the
[corpus guide (中文)](test/corpus/README.md) for prerequisites and regeneration.

The [three-way comparison and coverage guide (中文)](test/corpus/tri_diff.md)
explains how to compare the working tree with pinned builds of djot.js and
jotdown. To inspect parser and cache branches using Emacs alone, run
`emacs -Q --batch -L . -l ./test/coverage.el -f djot-cov-run`.

To compare your working tree with a trusted revision, run
`python3 test/corpus/report.py --previous HEAD --output scratch/reports/review`
and open `index.html` in the new directory. The [per-case report](test/corpus/README.md#逐例差分报告)
keeps the source and all three HTML strings, with separate JSONL files for
regressions, new matches and persistent differences.

For an optional [real-document check](test/corpus/README.md#matklad-真实文档),
run `python3 -B test/corpus/matklad.py --fetch` once to fetch a pinned
blog revision. Omit `--fetch` for offline runs. The check covers 207 posts
and four other pages, including HTML, source ranges, partial highlighting
and edits. Add `--bench` to measure allocations and time for two edits.
Only the revision and digests are stored in this repository.

Run `python3 test/corpus/reduce.py --replay --output scratch/reports/minima`
to inspect the [saved reductions](test/corpus/README.md#自动缩减失败样本)
offline. Toggle between the original input and the shorter reproducer in
`index.html`. A live reduction also requires Node.js and the pinned djot.js build.

The [triage analysis (中文)](docs/triage.zh-CN.md) groups discrepancies
by the behavior of controlled input edits. Run
`python3 test/corpus/triage.py --output scratch/reports/triage` to inspect
the evidence, unresolved cases and shared reproductions offline.

See the [compatibility decisions (中文)](docs/compatibility.zh-CN.md) for
the rules behind each group. Run `python3 test/corpus/compat.py --case 92`
to compare the original and reduced HTML from djot.el, djot.js and jotdown
[offline](test/corpus/README.md#三方兼容性对照).

The [block comparison](test/corpus/README.md#块结构差分) checks 3,500 mixed
documents and can also verify the pinned jotdown HTML examples.

The [draft comparison](test/corpus/README.md#残缺输入与编辑回放) checks
truncated input, single-character deletions and line endings. It replays
edits against full parsing and verifies that old snapshots stay unchanged.

Run `emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-documents`
from the repository root to measure parsing and full rendering on the
three guide sources. See the [comparison procedure](test/corpus/README.md#第一阶段复核).

To check scaling, run `emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-scaling`.
The benchmark includes nested spans, explicit delimiters and incomplete
destinations. The `mixed-spans` case alternates strong and emphasis inside
spans. Each step doubles the number of pairs. Compare elapsed time and
allocations across steps to detect repeated scans.

The [block scan benchmarks (中文)](docs/history/parser/block-scans.zh-CN.md)
measure parser creation and Pull separately, including equal-size inputs
with and without definitions or code fences. The same guide covers scaled
versions of all 20 upstream pathological inputs.

Run `djot-bench-events` from the same benchmark file to compare full
parsing, Pull and direct HTML with the caller's GC settings and a local
64 MiB threshold. See [event allocation and GC measurements (中文)](docs/history/parser/event-gc.zh-CN.md).

For native builds, see the [bytecode comparison (中文)](docs/history/parser/native-comp.zh-CN.md)
and [compiler settings study (中文)](docs/history/parser/native-study.zh-CN.md).
The parser leaves native compilation settings at the caller's defaults.

## Remaining work

The [development checklist (中文)](docs/roadmap.zh-CN.md) tracks the work in order and lists verification steps for each item.

- Explore diagnostics for unresolved references after checking the whole
  document for definitions.

## License

djot.el and the optional editing modules are distributed under the
[MIT license](LICENSE). The repository also includes the original license
notices for the [Djot specification](spec/djot/LICENSE) and
[djot.js](spec/djot.js/LICENSE).
