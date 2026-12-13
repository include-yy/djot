# Changelog

## Unreleased

This draft covers changes since the initial `0.1.0` implementation.
The package header still reads `0.1.0`.
Identify a checkout with `git rev-parse HEAD` and a locally built tar by
its SHA-256 digest.

### Release notes

djot.el parses Djot in pure Emacs Lisp and renders HTML5 fragments.
Use `M-x djot-render-buffer` to preview the accessible text, or
`M-x djot-render-region` to preview a selection. `M-x djot-render-file`
writes a UTF-8 fragment with LF line endings.

- Pull readers now fetch whole blocks on demand after a document-wide
  scan for definitions and IDs. You can switch to HTML partway through
  a parser. The renderer keeps pending closing tags and footnote numbers.
- Nested inline markup and block containers use explicit stacks. Parsing
  fixes cover competing delimiters, nested links and images, attribute
  ownership, list continuations, table captions and footnotes.
- The optional `djot-incremental` module provides read-only event snapshots
  and top-level block lookup. Eligible edits reparse a paragraph, table
  or fenced code body. Structural edits can rebuild the whole document.
- Ordinary edits in eligible definition list bodies now refresh paragraph
  events and item-local highlighting while retaining the outer list range.
- The new [Djot major mode](README.md#editing-djot-files) opens `.dj`
  and `.djot` files, enables the local cache and provides commands to
  select or narrow to the current block. [Font Lock](README.md#syntax-highlighting)
  uses the parser's source ranges to highlight nested markup and code.
- [Imenu](README.md#heading-navigation) lists sections by heading level,
  distinguishes repeated names and refreshes jump positions after edits.
- [Outline minor mode](README.md#folding-sections) can fold and navigate
  Djot sections. Heading examples in code fences stay part of the body.
- [Follow links](README.md#following-links) with `C-c C-o`. Jump to reference
  definitions, headings and footnotes, visit local files or open web links.
  Use `M-,` to retrace jumps.
- [Promote or demote a heading](README.md#changing-heading-levels) with
  `C-c <` or `C-c >`. Add `C-u` to shift the entire subtree by one level.
- [Check references](README.md#checking-references) with `M-x djot-lint`.
  Jump from a read-only report to unresolved references in the source.
- [`djot-source-path-at-point`](README.md#locating-nested-markup) reports
  nested block and inline ranges, including opening and closing markers.
  The editing cache builds a source index only for requested blocks.
- Failed or interrupted previews restore the previous text, point and
  restriction. File rendering rejects an output that names the input
  and stages a complete file before replacing an existing destination.

### Upgrading

- **Emacs 30.1 or newer is required**, up from 29.1. Native compilation
  is optional. See [installation](README.md#installation) for checkout
  and local package instructions.
- Treat events and nested metadata as read-only. A parser is consumed
  as you read it. Use a fresh parser or the complete event list when
  you need the entire HTML fragment again.
- Check published links to generated heading IDs. For example, `# A/B`
  now generates `A-B`. Put `{#stable-id}` above a heading to pin its ID.
- File rendering needs a writable destination directory. On Windows
  the old name can disappear briefly during replacement. If restoration
  fails, the error reports where to recover the original file.

### Compatibility and limitations

The [pinned inputs](spec/versions.json) are the Djot syntax reference
at `d77f8a0` and djot.js 0.3.2 at `f39060e`. The offline suite checks
311 upstream HTML examples, 74 guide examples and 194 local boundary
cases. The [fixed comparison](test/corpus/README.md#持续集成) still has
479 differences from djot.js among 14,500 stress inputs. These include
incomplete markup and do not measure compatibility on typical documents.

- The [public API](README.md#public-api) exposes events and HTML fragments.
  Raw HTML passes through. Sanitize untrusted output before embedding it.
- Handing off a partially read parser can produce unmatched closing tags.
  A footnote backlink can occupy a separate paragraph.
- Pull still reads the entire source during setup. Deep containers and
  nested references can require [quadratic work or space](docs/complexity.zh-CN.md).
- Live preview is still planned. Use `C-c C-p` in Djot mode to refresh
  the HTML preview on demand.

## 0.1.0 — initial implementation

[Initial commit](https://github.com/include-yy/djot/commit/f73ec0ee17233c5bbf27396648a6242bb5618a16)
introduced the parser, event list and Pull interfaces, and HTML5 fragment
rendering for Emacs 29.1 or later.
