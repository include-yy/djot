# SPDX-License-Identifier: MIT
"""Compare trusted Git revisions with one byte-compiled guide benchmark."""

import argparse
from contextlib import ExitStack
import csv
import hashlib
import json
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check
from reduce import worker


REVISIONS = ("1fab2fd", "0aa2630", "158c831", "8365859",
             "bebc000", "9114caf", "86b0e07", "3dc0b1f")
GUIDES = ("quickstart-for-markdown-users", "cheatsheet", "syntax")
OPERATIONS = ("djot-parse", "djot-render-html")


def orders(size):
    """Balance positions and neighbors. Reverse a second cycle for odd sizes."""
    base = [0]
    for i in range(1, size):
        base.append((i + 1) // 2 if i % 2 else -(i // 2))
    for shift in range(size):
        yield [(i + shift) % size for i in base]


def prepare(emacs, work, revisions, phases=False):
    """Compile each parser separately, never loading checkout bytecode."""
    parsers = {}
    for revision in revisions:
        commit, source = check.git_source(revision)
        if commit in parsers:
            raise ValueError(f"Repeated commit: {revision}")
        path = work / commit / "djot.el"
        path.parent.mkdir()
        path.write_bytes(source)
        subprocess.run([emacs, "-Q", "--batch", "-f", "batch-byte-compile",
                        path], check=True, cwd=ROOT)
        parsers[commit] = path.with_suffix(".elc")
    drivers = [work / "bench-scaling.el"]
    if phases:
        drivers.append(work / "bench-phases.el")
    for driver in drivers:
        driver.write_bytes((ROOT / "bench" / driver.name).read_bytes())
    # Use the last participant's library for the driver's (require 'djot).
    library = parsers[next(reversed(parsers))].parent
    subprocess.run([emacs, "-Q", "--batch", "-L", library,
                    "-f", "batch-byte-compile", *drivers], check=True, cwd=ROOT)
    return parsers


def sample(emacs, work, parser, docs, phases=False):
    """Measure in a new process, then verify both HTML paths in that process."""
    output = work / "html.json"
    driver = (["-l", work / "bench-phases.elc", "-f", "djot-bench-phases"]
              if phases else ["-f", "djot-bench-documents"])
    result = subprocess.run([
        emacs, "-Q", "--batch", "-l", parser, "-l", work / "bench-scaling.elc",
        *driver, "-l", ROOT / "test/corpus/render.el",
        "-f", "djot-corpus-render", work / "docs.json", output,
    ], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        sys.stderr.buffer.write(result.stderr)
        result.check_returncode()
    html = json.loads(output.read_bytes())
    lines = result.stdout.splitlines()
    version = lines[0].split()[1].decode("ascii")
    hashes = {name: hashlib.sha256(text.encode()).hexdigest()
              for name, text in zip(GUIDES, html, strict=True)}
    if phases:
        return phase_rows(lines[2:], docs, version, hashes)
    rows = {}
    for line in lines[2:]:
        name, op, size, ms, cons, chars, cells = line.decode("ascii").split()
        if int(size) != len(docs[name]) or float(ms) <= 0:
            raise ValueError(f"Invalid sample: {line!r}")
        key = (name, op)
        metadata = (version, size, cons, chars, cells, hashes[name])
        rows[key] = metadata, float(ms)
    expected = [(g, op) for g in GUIDES for op in OPERATIONS]
    if len(lines) != len(expected) + 2 or list(rows) != expected:
        raise ValueError("Unexpected guide benchmark rows")
    return rows


def interleaved(emacs, work, parsers, docs, cycles, include_create=False):
    """Keep revisions isolated, taking one timed sample at a time."""
    ops = ("djot-parser-create", *OPERATIONS) if include_create else OPERATIONS
    driver = (["--eval", "(djot-bench-document-stream t)"] if include_create
              else ["-f", "djot-bench-document-stream"])
    jobs = [(g, op) for g in GUIDES for op in ops]
    results = {}
    with ExitStack() as stack:
        runners = []
        for commit, parser in parsers.items():
            run = stack.enter_context(worker([
                emacs, "-Q", "--batch", "-l", parser, "-l", work / "bench-scaling.elc",
                *driver, work / "docs.json",
            ], stop=b"\n"))
            runners.append((commit, run))
            # Warm the whole sequence before recording counters.  The
            # first guide will follow the last guide in measured rounds.
            for index in range(len(jobs)):
                run([index])
        for cycle in range(cycles):
            for order in orders(len(runners)):
                if cycle % 2:
                    order.reverse()
                for index, (name, op) in enumerate(jobs):
                    for i in order:
                        commit, run = runners[i]
                        ms, *meta = run([index])[0]
                        expected, times = results.setdefault(
                            (commit, name, op), (meta, []))
                        if (meta != expected or meta[1] != len(docs[name])
                                or ms <= 0):
                            raise ValueError(
                                f"Unstable sample for {commit} {name} {op}")
                        times.append(ms)
            print(f"Cycle {cycle + 1}/{cycles}", file=sys.stderr, flush=True)
    return results


def read_guides(work):
    """Verify the pinned guide bytes and stage the worker input."""
    manifest = json.loads((ROOT / "test/corpus/stage-one.json").read_bytes())
    inputs = {entry["path"]: entry["input"] for entry in manifest["documents"]}
    docs = {}
    for name in GUIDES:
        path = f"djot/doc/{name}.md"
        docs[name] = (ROOT / "spec" / path).read_bytes()
        check.verify(docs[name], inputs[path], path)
    inputs_json = check.compact([s.decode() for s in docs.values()])
    (work / "docs.json").write_bytes(inputs_json)
    return docs


def measure(emacs, work, revisions, cycles, phases=False, interleave=False,
            include_create=False):
    """Return stable metadata and all timing samples in round order."""
    docs = read_guides(work)
    parsers = prepare(emacs, work, revisions, phases)
    if interleave:
        return interleaved(emacs, work, parsers, docs, cycles, include_create)
    commits = list(parsers)
    results = {}
    for cycle in range(cycles):
        for shift, order in enumerate(orders(len(commits))):
            if cycle % 2:
                order.reverse()
            for i in order:
                commit = commits[i]
                rows = sample(emacs, work, parsers[commit], docs, phases)
                for key, (meta, ms) in rows.items():
                    ident = (commit, *key)
                    expected, times = results.setdefault(ident, (meta, []))
                    if meta != expected:
                        raise ValueError(f"Output or counter drift for {ident}")
                    times.append(ms)
            print(f"Round {cycle * len(commits) + shift + 1}/{cycles * len(commits)}",
                  file=sys.stderr, flush=True)
    return results


PHASE_MS = ("html_ms", "create_ms", "parse_ms", "write_ms", "traced_ms",
            "scan_ms", "blocks_ms", "inline_ms", "emit_ms", "title_ms", "pairs_ms")


def phase_rows(lines, docs, version, hashes):
    """Keep per-process timings separate from deterministic counters."""
    rows = {}
    for line in lines:
        name, size, repeats, events, *values, fills, calls = line.decode().split()
        ms = tuple(map(float, values))
        if int(size) != len(docs[name]) or len(ms) != len(PHASE_MS) or min(ms) < 0:
            raise ValueError(f"Invalid phase sample: {line!r}")
        if abs(ms[4] - sum(ms[5:9])) > 0.000001 or ms[10] > ms[7]:
            raise ValueError(f"Inconsistent nested clocks: {line!r}")
        meta = (version, size, hashes[name], repeats, events, int(float(fills)), calls)
        rows[(name,)] = meta, ms
    if len(lines) != len(GUIDES) or list(rows) != [(g,) for g in GUIDES]:
        raise ValueError("Unexpected phase rows")
    return rows


def write_phases(directory, results):
    """Write all timings and one set of counts per revision and guide."""
    directory.mkdir(parents=True)
    with (directory / "timings.csv").open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["commit", "guide", "round", *PHASE_MS])
        for key, (_, samples) in results.items():
            for i, values in enumerate(samples, 1):
                writer.writerow([*key, i, *values])
    counts = {k: dict(pair.split("=") for pair in meta[-1].split(","))
              for k, (meta, _) in results.items()}
    names = sorted(set().union(*counts.values()))
    with (directory / "counts.csv").open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        writer.writerow(["commit", "guide", "emacs", "bytes", "html_sha256",
                         "repeats", "events", "refills", *names])
        for key, (meta, _) in results.items():
            writer.writerow([*key, *meta[:-1], *[counts[key].get(n, 0) for n in names]])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--cycles", type=int, default=2)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--interleave", action="store_true",
                      help="alternate warm processes for each individual operation")
    mode.add_argument("--phases", action="store_true",
                      help="split rendering time; --output names a new directory")
    parser.add_argument("--include-create", action="store_true",
                        help="time parser creation as well with --interleave")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("revisions", nargs="*", default=REVISIONS)
    args = parser.parse_args()
    if args.include_create and not args.interleave:
        parser.error("--include-create requires --interleave")
    if args.cycles < 1 or len(args.revisions) < 2:
        parser.error("Use a positive cycle count and at least two revisions")
    if len(args.revisions) % 2 and not (args.interleave and args.cycles % 2 == 0):
        parser.error("Odd revision counts require --interleave and even cycles")
    if args.output.exists():
        parser.error("Choose a new output path")
    with tempfile.TemporaryDirectory(prefix="djot-guides-") as directory:
        results = measure(check.find_emacs(args.emacs), Path(directory),
                          args.revisions, args.cycles, args.phases, args.interleave,
                          args.include_create)
    if args.phases:
        write_phases(args.output, results)
        return
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, lineterminator="\n")
        rounds = args.cycles * len(args.revisions)
        writer.writerow(["commit", "guide", "operation", "emacs", "bytes",
                         "conses", "string_chars", "vector_cells", "html_sha256",
                         "median_ms", *[f"ms_{i + 1}" for i in range(rounds)]])
        for key, (meta, times) in results.items():
            writer.writerow([*key, *meta, f"{statistics.median(times):.5f}",
                             *[f"{ms:.4f}" for ms in times]])


if __name__ == "__main__":
    main()
