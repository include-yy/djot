# djot.el

A pure Emacs Lisp, zero-dependency, pull-style [Djot](https://djot.net/) parser and HTML5 renderer, inspired by [hellux/jotdown](https://github.com/hellux/jotdown).

## Features

- **Pure Emacs Lisp** — no `cl-lib`, no external binaries, clean byte-compilation (`byte-compile-warnings t` with 0 warnings).
- **True lazy pull-style event stream** — blocks and footnotes are parsed on demand as you pull events via `djot-parser-create` / `djot-parser-next`, or collect all events with `djot-parse`.
- **Interactive Emacs commands** — `M-x djot-render-buffer`, `M-x djot-render-region`, and `M-x djot-render-file`.
- **Full Djot syntax** — headings with deduplicated section IDs & implicit forward references, generic attributes (`{#id .cls k=v}`), fenced divs (`:::`), code & raw blocks, bullet / ordered (decimal, alpha, Roman) / task / definition lists, pipe tables with alignment & captions, footnotes with nested references, math, smart punctuation, braced delimiters (`{*strong*}`, `{_em_}`, `{=mark=}`, `{+ins+}`, `{-del-}`), spans, symbols, and inline comments.
- **Spec-verified** — passes **311 / 311 (100%)** of the pure Djot-to-HTML test cases in the official [jgm/djot.js](https://github.com/jgm/djot.js) specification test suite.

## Usage

```elisp
(require 'djot)

;; Render Djot to HTML5
(djot-render-html "# Hello *Djot*\n\nA [span]{.note} and $`e^{i\\pi}+1=0`.\n")

;; Pull events one by one
(let ((parser (djot-parser-create "Hello _world_!"))
      ev)
  (while (setq ev (djot-parser-next parser))
    (message "%S" ev)))

;; Or collect all events and render later
(djot-events-to-html (djot-parse "Hello *world*!"))
```

## Running Tests

```bash
emacs --batch -L . -l djot-tests.el -f ert-run-tests-batch-and-exit
```

## License

MIT — see [LICENSE](LICENSE).
