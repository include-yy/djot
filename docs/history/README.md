# Development history

The [full evolution chronicle and replay guide (中文)](chronicle.zh-CN.md) covers all 153 mainline commits from `f73ec0e` through `ee35472` (including commits 98–153 across `djot-mode`, incremental editing E1–E12, structural queries Q1–Q6, Emacs 32 MPS / Windows allocator studies, and Roadmap 2 Phase A & B architecture refactoring), with structural evolution metrics and topic maps for writing technical posts.

## Directory layout

- Top-level files: overview indices (`README.md`, `chronicle.zh-CN.md`, `provenance.zh-CN.md`, `commit-history.zh-CN.md`) and the early 60-commit throughput chart (`throughput.png`, `throughput.csv`).
- `origins/`: original parser breakdown, design decisions, Pull replay, evidence review, context-free handoff and stage-one review.
- `parser/`: block depth, block frames, scan/pathological benchmarks, guide recovery phases, inline pairs, native-comp and parser cost studies.
- `editing/`: source ranges, integer offsets, incremental editing studies (E0–E12), definition-list/table/container local updates and cache reviews.
- `query/`: structural path query prototypes and benchmarks (Q0–Q6).
- `emacs-gc/`: Emacs 32 MPS vs classic GC studies (M1–M7), Windows hybrid buffer allocator (`w32heap-hybrid`), C allocation profile (`w0a-profile`) and long soak tests (`w6-soak`).

The [commit index (中文)](provenance.zh-CN.md) covers the first 97 mainline commits through `7cae97c`. It links to historical tests, implementation details and measurements, with a worked example of lazy Pull parsing.

The [first implementation](origins/initial.zh-CN.md) and [design decisions](origins/decisions.zh-CN.md) trace the original parser, the test cases shared with jotdown and djot.js, and the trade-offs behind later changes.

The [lazy Pull replay](origins/pull-replay.zh-CN.md) compares a separate implementation of the parser change in `009f1c0` with its parent and the historical patch. It includes a [replay script](../../test/replay/pull.py) and [raw measurements](origins/pull-replay.csv).

The [evidence review](origins/evidence.zh-CN.md) records the maintainer's decision to keep the mainline implementation, identifies gaps in the historical record and compares the first measurements with a [second run](origins/pull-audit.csv).

The [handoff review](origins/handoff.zh-CN.md) records what a new agent could reproduce offline from a mainline clone. Run `python3 -B test/replay/handoff.py` from the repository root to repeat the three checks.

The [source range study (中文)](editing/ranges.zh-CN.md) compares an event side table, a block-local tree and a flat vector with parent indices. It measures construction, position queries, local edits and the cost of disabled recording on Emacs 30.1 and 32.0.50.

The [editing allocation study (中文)](editing/source-allocation.zh-CN.md) measures a large definition list in a real blog post. Tracking the right edge of each source slice cut cons allocation by 82% for that edit.

The [incremental editing study (中文)](editing/incremental-architecture.zh-CN.md) isolates event updates, source ranges and JIT Lock invalidation in definition lists from 10 KiB to 10 MiB. The prototype runs only in benchmark buffers.

The [definition list measurements (中文)](editing/definition-edits.zh-CN.md) cover the editor implementation, with first, middle and last item edits and full-parse fallback tests.

The [string copying study (中文)](editing/string-copies.zh-CN.md) separates buffer extraction, line splitting, prefix trimming, table cells and multiline joins. It also checks whether retaining a small result keeps the original document alive.

[逐提交改进记录（中文）](commit-history.zh-CN.md) covers every mainline commit through `f93bc6c`, its parent-relative throughput and the workloads affected by its changes.

On Djot’s 25,518-byte syntax guide, full parsing went from **2.38 to
19.97 MiB/s** between the first commit and `5ba42dd`. Rendering the same
source to an HTML fragment went from **2.18 to 15.02 MiB/s**. Every revision
produced the same HTML bytes for this document.

![Full parse and text-to-HTML throughput across 60 commits, with the largest gains during the early scanner work.](throughput.png)

The solid line measures `djot-parse`, including construction of the complete
event list. The dashed line measures `djot-render-html`, from source string
to HTML string. Each point corresponds to one commit. [Per-commit measurements](throughput.csv) · [Public API](../../README.md#public-api)

## What changed

| Commits in the chart | Changes and their effect |
|---|---|
| 1–4 · Pull API | The first version exposed an event stream and an HTML renderer. Block-by-block pull then let callers stop partway through a document. Buffer, region and file commands arrived in the same phase. [First version](https://github.com/include-yy/djot/commit/f73ec0e) · [Lazy pull and commands](https://github.com/include-yy/djot/commit/009f1c0) |
| 5–14 · Scanning | Inline scans began jumping between markup characters. Shared event literals, cached block metadata and buffered HTML output reduced work on ordinary documents. By commit 14, parsing reached 17.14 MiB/s on this input. [Changes](https://github.com/include-yy/djot/compare/009f1c0...caa53f4) |
| 15–34 · Worst-case scaling | Mixed quotes, repeated delimiters, multiline attributes and nested containers could make the parser revisit the same text. Quote stacks, cached closing positions and line bounds addressed those cases. A dedicated scaling benchmark tracks them. [Changes](https://github.com/include-yy/djot/compare/caa53f4...48331e3) · [Scaling workloads](../../bench/bench-scaling.el) |
| 35–41 · HTML output | Preview and file commands began writing directly to their output buffers. The renderer reads whole blocks in batches and escapes nearby HTML characters together. Common inline pairs also gained a single-scan path. [Changes](https://github.com/include-yy/djot/compare/48331e3...1d6aacb) |
| 42–50 · Editing and compatibility | An optional buffer cache made unchanged blocks reusable across edits. Reference images, implicit names and trailing attributes gained more precise rules. For example, an unresolved `![alt][missing]` still produces an image event and renders as `<img>`. [Changes](https://github.com/include-yy/djot/compare/1d6aacb...75fc18b) |
| 51–60 · Readability | Quote pairing, list collection, reference prescanning and fenced-code edit boundaries became easier to trace. The last two commits simplified parser control flow and brought all four tracked Lisp files within 80 display columns. [Changes](https://github.com/include-yy/djot/compare/75fc18b...5ba42dd) |

## Changes that need a different workload

**Mixed quotes.** A paragraph containing 4,000 repetitions of `"a b's`
repeatedly exercises unmatched quote openers. Full parse time fell from
152.99 ms at `094413d` to 2.68 ms at `36db552`. Each opener saves the
previous stack positions so closing a quote can restore them directly.
These are medians of seven runs per revision, alternating order, with a
64 MiB GC threshold and zero collections during timing. [Quote-pairing change and regression case](https://github.com/include-yy/djot/commit/36db552)

**Editing.** On 41 copies of the syntax guide (1,046,320 bytes), building the
initial index took 70.69 ms at `5ba42dd`. A plain full parse from the buffer
took 51.81 ms. After a one-character edit inside an eligible paragraph, the
complete event snapshot took **1.17 ms** with the cache and **48.99 ms** with
full reparsing. These medians cover 11 initial queries and 25 edits per mode.
The edit timing includes insertion or deletion and returning the event list.
HTML preview also renders the resulting list. [Incremental parsing API](../../README.md#repeated-parsing-in-an-editing-buffer)

**Event-vector experiment.** A local branch at `c030d8d` grew out of
`36db552`. It kept block events in a reusable vector and reconstructed
list events for the public API. On the chart’s workload, full parsing took
1.53 ms with the prototype and 1.32 ms with its parent. Text-to-HTML took
1.82 ms and 1.74 ms respectively. The project kept list events on the main
branch. The CSV includes the prototype as a separate row. [Parent commit](https://github.com/include-yy/djot/commit/36db552)

## How the chart was measured

- The range covers all 60 mainline commits from `f73ec0e` through
  `5ba42dd`. They contain 55 distinct versions of `djot.el`. Commits with
  the same source blob share a measurement. The event-vector branch was
  timed separately.
- Each distinct source was byte-compiled separately using Emacs 32.0.50 on
  Windows with an AMD Ryzen 5 7640HS. The input was pinned to one revision of
  the [upstream syntax guide](https://github.com/jgm/djot/blob/d77f8a0cbea6785c42b3e2b03463195b5ca6f7c7/doc/syntax.md).
- Eight passes shuffled revision order. Each revision ran in a fresh
  `emacs -Q --batch` process per pass. Parse and HTML alternated which ran
  first. Each operation warmed up, collected garbage and then ran five times
  with a 64 MiB GC threshold. All timed samples had zero collections.
  Compilation, startup and file I/O were outside the timer.
- Rates use input bytes divided by the median per-document time, with
  1 MiB = 1,048,576 bytes. Shading shows the 25th to 75th percentiles of the
  eight per-pass rates. Small changes between nearby commits can fall within
  that spread. [Download the timings and source blob IDs](throughput.csv)
