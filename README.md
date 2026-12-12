# djot.el

A pure Emacs Lisp, zero-dependency, pull-style [Djot](https://djot.net/) parser and HTML5 renderer, inspired by [hellux/jotdown](https://github.com/hellux/jotdown).

[Public API](#public-api) · [维护者架构指南（中文）](docs/architecture.zh-CN.md) · [Development history and performance chart](docs/history/README.md) · [逐提交改进记录（中文）](docs/history/commit-history.zh-CN.md)

## Features

- **Pure Emacs Lisp** — no `cl-lib`, no external binaries, clean byte-compilation (`byte-compile-warnings t` with 0 warnings).
- **True lazy pull-style event stream** — blocks and footnotes are parsed on demand as you pull events via `djot-parser-create` / `djot-parser-next`, or collect all events with `djot-parse`.
- **Interactive Emacs commands** — `M-x djot-render-buffer`, `M-x djot-render-region`, and `M-x djot-render-file`.
- **Full Djot syntax** — headings with deduplicated section IDs & implicit forward references, generic attributes (`{#id .cls k=v}`), fenced divs (`:::`), code & raw blocks, bullet / ordered (decimal, alpha, Roman) / task / definition lists, pipe tables with alignment & captions, footnotes with nested references, math, smart punctuation, braced delimiters (`{*strong*}`, `{_em_}`, `{=mark=}`, `{+ins+}`, `{-del-}`), spans, symbols, and inline comments.
- **Spec-verified** — passes **311 / 311 (100%)** of the pure Djot-to-HTML test cases in the official [jgm/djot.js](https://github.com/jgm/djot.js) specification test suite.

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
the main document in first-reference order. Treat events as read-only.

A complete image reference with a missing definition still produces an
image. For example, `![alt][missing]` carries `:src nil` and
`:reference "missing"` on its opening event and renders as `<img>`.
Explicit attributes on the image are preserved. An empty inline destination
in `![alt]()` is a string and renders as `<img alt="alt" src="">`.
Image descriptions and implicit reference names use the label's text content.
For example, `![a *word*...](url)` has the alt text `a word...`.
Inside these labels, paired quote events may carry a second element,
`paired`, so consumers can distinguish quotation delimiters from apostrophes.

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
indentation once. More complex block containers can still use recursion.

### Generated IDs and links

Generated section IDs now use the djot.js punctuation separators. For
example, `# A/B` creates `A-B`, and `# That's all!` creates `That's-all`.
Existing links to generated IDs may need updating. An explicit `{#id}`
on the line above a heading keeps a published anchor stable.

An unescaped `[` can start another label in a link or image destination.
Escape literal brackets in URLs, for example `[local](http://\[::1\]/)`.

### Repeated parsing in an editing buffer

Load the optional buffer cache and enable it in the Djot source buffer.

```elisp
(require 'djot-incremental)
(djot-incremental-mode 1)
(djot-buffer-events)  ; Build the first snapshot.
;; Edit the buffer, then request the updated events or preview.
(djot-buffer-events)
(djot-render-buffer)
```

The first query uses the normal block parser to index the buffer. Edits are
collected until the next query. Changes inside eligible top-level paragraphs
and closed fenced code bodies reparse just those ranges. Unchanged blocks
share events with the previous snapshot. Returning the full list after an
edit still takes time proportional to the number of events. Repeated queries
between edits return the cached list directly.

Paragraphs qualify when blank lines or document edges isolate them and their
lines can be recognized as ordinary prose. Changing block boundaries,
definitions, headings, or the order of footnote references rebuilds the index.
Lists, tables and ambiguous line starts also use the full parser on edit.
Queries in a narrowed buffer parse its accessible text as a standalone
document. `M-x djot-render-buffer` uses the cache when enabled and renders
the complete HTML preview on request.

### Locating a block

`djot-block-at-point` reports the outermost block, so a point inside a list
item returns the whole list. Its range includes attached attribute lines
and the final newline when present. Separators and `point-max` return
`nil`. Positions are absolute even in a narrowed buffer.

```elisp
(with-temp-buffer
  (insert "# A\n\nBody\n")
  (goto-char 6)
  (djot-block-at-point))  ; => (:type paragraph :beg 6 :end 11)
```

Enable `djot-incremental-mode` for repeated queries. The first whole-buffer
block lookup builds a source index. Later lookups use binary search after
refreshing any edits. Without the mode, or while narrowed, each lookup
parses the accessible text independently.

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

Load the core entry points with `(require 'djot)`. All HTML entry points
produce a fragment suitable for insertion inside a page's body.

| Call | Result |
|---|---|
| `(djot-render-html str)` | Returns the HTML fragment as a string. |
| `(djot-parse str)` | Returns the complete, read-only event list in document order. |
| `(djot-parser-create str)` | Returns a fresh pull parser. It scans for document-wide definitions and heading IDs up front, then reads blocks on demand. |
| `(djot-parser-next parser)` | Consumes one event. Returns `nil` at end of input. |
| `(djot-events-to-html events)` | Returns an HTML string. Accepts an event list or a parser. With a parser, consumes the remaining events from its current position. |
| `(djot-render-region beg end)` | Displays the HTML for the region in `*djot-html*` and returns that preview buffer. |
| `(djot-render-buffer)` | Displays the HTML for the accessible part of the current buffer and returns the preview buffer. |
| `(djot-render-file input-file &optional output-file)` | Writes UTF-8 HTML and returns the output path. By default, replaces the input filename's extension with `.html`. |

Load the editing entry points with `(require 'djot-incremental)`.

| Call | Effect or result |
|---|---|
| `(djot-incremental-mode &optional arg)` | Enables the cache in the current buffer with `1`, disables it with `-1`. The first query builds the index. |
| `(djot-buffer-events)` | Returns a read-only event snapshot of the accessible text. A whole buffer with the mode enabled can reuse unchanged blocks. |
| `(djot-block-at-point)` | Returns `(:type TYPE :beg BEG :end END)` for the top-level block at point, or `nil`. END is exclusive. |

## Running Tests

```bash
emacs -Q --batch -L . -l test/djot-tests.el -f ert-run-tests-batch-and-exit
```

CI also runs the 311 unflagged HTML examples from
[djot.js at f39060e](https://github.com/jgm/djot.js/tree/f39060e169cb51c8c7e457504e9299583cdb543f/test).
Lua filters and AST or source-position expectations are outside that suite.
The saved [inline boundary cases](test/fixtures/inline-boundaries.json) exercise
full parsing, one-event pull and HTML output in CI without Node.js.
To reproduce it locally, point `DJOT_TEST_DIR` at that checkout's `test`
directory. Set `DJOT_JS` to a local CommonJS build of djot.js to also run
the generated comparisons with Node.js. These suites compare direct HTML
output and HTML produced from the event list.

```bash
DJOT_TEST_DIR=../djot.js/test DJOT_JS=../djot.js/dist/djot.js \
  emacs -Q --batch -L . -l test/djot-spec.el -f ert-run-tests-batch-and-exit
```

Run `python3 test/corpus/check.py --baseline` to verify the historical
14,500-case comparison offline. Omit `--baseline` to measure the current
`djot.el` against the same djot.js snapshot. See the
[corpus guide (中文)](test/corpus/README.md) for prerequisites and regeneration.

To check scaling, run `emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-scaling`.
The benchmark includes nested spans, explicit delimiters and incomplete
destinations. The `mixed-spans` case alternates strong and emphasis inside
spans. Each step doubles the number of pairs. Compare elapsed time and
allocations across steps to detect repeated scans.

## Remaining work

The [development checklist (中文)](docs/roadmap.zh-CN.md) tracks the work in order and lists verification steps for each item.

- Decide how to render a standalone `^ caption` without a preceding table.
  The parser currently preserves that text as a paragraph.
- Explore diagnostics for unresolved references after checking the whole
  document for definitions.

## License

MIT — see [LICENSE](LICENSE).
