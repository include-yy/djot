# SPDX-License-Identifier: MIT
"""Reduce Djot mismatches while preserving their observable differences."""

import argparse
from contextlib import ExitStack, contextmanager
import gzip
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zlib

import check
import generate
import report

ARCHIVE = check.HERE / "reduced-1fab2fd.json.gz"
ARCHIVE_SHA256 = "f12692844a44ff04d773e639c1d6eb8cc6c9ec8482a1b9b2ad65bc47b04535d5"


# The renderer escapes text and attribute values. Compare complete tags
# before looking at text, so a changed attribute is not just a changed space.
TOKEN = re.compile(r"<[/a-zA-Z][^>]*>|.", re.S)
ATTR = re.compile(r'([^\s=]+)="([^"]*)"')


def kind(token):
    if not token:
        return "eof"
    if len(token) > 1:
        return token.split()[0].rstrip(">/") + ">"
    if token.isalnum():
        return "text"
    return repr(token)


def signature(reference, actual):
    """Describe the first unequal token in reference -> actual order."""
    if reference == actual:
        return None
    left, right = TOKEN.finditer(reference), TOKEN.finditer(actual)
    while True:
        a, b = next(left, None), next(right, None)
        x, y = a[0] if a else "", b[0] if b else ""
        if x != y:
            break
    if len(x) > 1 and len(y) > 1 and kind(x) == kind(y):
        old, new = dict(ATTR.findall(x)), dict(ATTR.findall(y))
        for key in dict.fromkeys([*old, *new]):
            if old.get(key) != new.get(key):
                change = "extra" if key not in old else "missing" if key not in new else "value"
                return f"{kind(x)} @{key} {change}"
        return f"{kind(x)} format"
    if kind(x) == kind(y) == "text":
        return f"{x!r} -> {y!r}"
    return f"{kind(x)} -> {kind(y)}"


def deletions(text, size):
    """Try removing aligned chunks; size 1 covers every code point."""
    return list(dict.fromkeys(text[:i] + text[i + size:]
                              for i in range(0, len(text), size)))


def shrink(rows, classify):
    """Batch one deletion round across cases, retaining original case IDs."""
    active = {}
    for row in rows:
        source = row["source"]
        target = (signature(row["reference"], row["actual"]), row["status"])
        active[row["case"]] = (source, max(1, len(source) // 2), target)
    done = {}
    while active:
        candidates = {i: deletions(text, size)
                      for i, (text, size, _) in active.items()}
        answers = classify(list(dict.fromkeys(s for group in candidates.values()
                                              for s in group)))
        for i, choices in candidates.items():
            text, size, target = active[i]
            match = next((s for s in choices if answers[s] == target), None)
            if match is not None:
                active[i] = (match, min(size, max(1, len(match) // 2)), target)
            elif size > 1:
                active[i] = (text, size // 2, target)
            else:
                done[i] = text
                del active[i]
    return [done[r["case"]] for r in rows]


@contextmanager
def worker(command, stop=b""):
    """Keep an engine warm across rounds. Only send JSON data to stdin."""
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        def batch(docs):
            proc.stdin.write(json.dumps(docs).encode("ascii") + b"\n")
            proc.stdin.flush()
            line = proc.stdout.readline()
            if not line:
                raise ValueError(f"Renderer stopped: {command[0]}")
            result = json.loads(line)
            if not isinstance(result, list) or len(result) != len(docs):
                raise ValueError(f"Bad renderer response: {command[0]}")
            return result

        try:
            yield batch
            proc.stdin.write(stop)
            proc.stdin.close()
            if proc.wait(timeout=10):
                raise ValueError(f"Renderer failed: {command[0]}")
        finally:
            if proc.poll() is None:
                proc.kill()


def rejected(source, ref, errors):
    if isinstance(ref, str):
        return False
    if not isinstance(ref, dict) or not isinstance(ref.get("error"), str):
        raise ValueError("Invalid djot.js candidate result")
    errors[source] = ref["error"]
    return True


def candidates(rows, emacs, js, old, current, errors):
    with tempfile.TemporaryDirectory(prefix="djot-reduce-") as tmp, ExitStack() as stack:
        def elisp(name, source, html=None):
            path = Path(tmp) / name / "djot.el"
            path.parent.mkdir()
            path.write_bytes(source)
            to_compile = [path]
            loads = ["-L", path.parent, "-l", path.with_suffix(".elc")]
            if html is None and b'(autoload \'djot-render-html "djot-html"' in source:
                html_path = check.ROOT / "djot-html.el"
                if html_path.is_file():
                    html = html_path.read_bytes()
            if html is not None:
                hpath = path.with_name("djot-html.el")
                hpath.write_bytes(html)
                to_compile.append(hpath)
                loads.extend(["-l", hpath.with_suffix(".elc")])
            subprocess.run([emacs, "-Q", "--batch", "-L", path.parent,
                            "-f", "batch-byte-compile", *to_compile],
                           check=True)
            return stack.enter_context(worker([
                emacs, "-Q", "--batch", *loads,
                "-l", check.HERE / "render.el", "-f", "djot-corpus-stream",
            ], stop=b"\n"))

        after = elisp("current", current)
        before = after if old == current else elisp("previous", old)
        oracle = stack.enter_context(worker([
            "node", check.HERE / "reference.cjs", js, "--stream",
        ]))
        cache = {}

        def classify(strings):
            missing = [s for s in strings if s not in cache]
            for start in range(0, len(missing), 512):
                part = missing[start:start + 512]
                refs, rendered = oracle(part), after(part)
                different = []
                for source, ref, html in zip(part, refs, rendered):
                    cache[source] = None
                    if not rejected(source, ref, errors) and html != ref:
                        different.append((source, ref, signature(ref, html)))
                if different:
                    prior = (before([d[0] for d in different]) if before is not after
                             else [None] * len(different))
                    for (source, ref, sig), previous in zip(different, prior):
                        status = "regressions" if previous == ref else "remaining"
                        cache[source] = (sig, status)
            return cache

        result = shrink(rows, classify)
        print(f"Evaluated {len(cache)} distinct deletions", flush=True)
        return result


def evaluate(docs, emacs, js, old, current, *, errors=None):
    """Use fresh, uncompiled engines, including the event-list HTML path."""
    data = check.compact(docs)
    cmd = ["node", check.HERE / "reference.cjs", js]
    if errors is not None:
        cmd.append("--candidates")
    raw = subprocess.check_output(cmd, input=data)
    if errors is None:
        check.verify(raw, check.JS_HTML, "Live djot.js corpus output")
    refs = json.loads(raw)
    if len(refs) != len(docs):
        raise ValueError("Wrong number of djot.js results")
    if errors is not None:
        valid = [(s, ref) for s, ref in zip(docs, refs) if not rejected(s, ref, errors)]
        docs = [s for s, ref in valid]
        refs = [ref for s, ref in valid]
        data = check.compact(docs)
    actual = check.render(data, emacs, current)
    prior = actual if old == current else check.render(data, emacs, old)
    return report.compare(docs, refs, prior, actual)


def verify(rows, minimal, emacs, js, old, current, errors):
    """Independently verify every result and every single deletion."""
    if len(minimal) != len(rows):
        raise ValueError("Missing reductions")
    trials = list(dict.fromkeys(minimal + [s for text in minimal for s in deletions(text, 1)]))
    values = evaluate(trials, emacs, js, old, current, errors=errors)
    by_source = {row["source"]: row for row in values}
    for row, text in zip(rows, minimal):
        sig = signature(row["reference"], row["actual"])

        def preserves(s):
            if s not in by_source:
                return False
            item = by_source[s]
            return (item["status"] == row["status"]
                    and signature(item["reference"], item["actual"]) == sig)

        if not preserves(text) or any(preserves(s) for s in deletions(text, 1)):
            raise ValueError(f"Failed reproduction or minimality check on case {row['case']}")
        item = by_source[text]
        row["signature"] = sig
        row["minimal"] = {key: item[key] for key in
                          ("source", "reference", "before", "actual", "changed")}


def archive(rows, previous, current, errors):
    """Keep only data not already available in the frozen corpus."""
    records = [{k: r[k] for k in ("case", "before", "actual", "minimal")} for r in rows]
    return check.compact({"before": previous, "actual": current,
                          "rows": records, "errors": errors})


def replay(docs):
    raw = gzip.decompress(ARCHIVE.read_bytes())
    check.verify(raw, ARCHIVE_SHA256, "Saved reductions")
    saved = json.loads(raw)
    expected = check.reference(None, None)
    rows = []
    for item in saved["rows"]:
        number = item["case"]
        ref = expected[number - 1]
        old, new = item["before"], item["actual"]
        rows.append({"case": number, "source": docs[number - 1], "reference": ref,
                     "before": old, "actual": new,
                     "status": "regressions" if old == ref else "remaining",
                     "changed": old != new, "signature": signature(ref, new),
                     "minimal": item["minimal"]})
    return rows, saved["before"], saved["actual"], saved["errors"]


def save(dest, rows, previous, current, errors):
    summary = {
        "schema": 1, "kind": "reduction",
        "corpus_sha256": generate.SHA256, "reference_sha256": check.JS_HTML,
        "before": previous, "actual": current, "total": len(rows),
        "counts": {key: sum(r["status"] == key for r in rows)
                   for key in ("regressions", "remaining")},
        "original_chars": sum(len(r["source"]) for r in rows),
        "minimal_chars": sum(len(r["minimal"]["source"]) for r in rows),
        "shortened": sum(r["source"] != r["minimal"]["source"] for r in rows),
        "distinct_minimal": len({r["minimal"]["source"] for r in rows}),
        "reference_errors": len(errors),
    }
    counts = summary["counts"]
    dest.mkdir(parents=True, exist_ok=False)
    report.write_page(dest, rows, summary)
    raw = archive(rows, previous, current, errors)
    (dest / "archive.json.gz").write_bytes(gzip.compress(raw, compresslevel=9, mtime=0))
    with (dest / "reference-errors.jsonl").open("wb") as output:
        for source, message in errors.items():
            output.write(check.compact({"source": source, "error": message}) + b"\n")
    for group in ("reduced", "regressions", "remaining"):
        with (dest / f"{group}.jsonl").open("wb") as out:
            for row in rows:
                if group == "reduced" or row["status"] == group:
                    out.write(check.compact(row) + b"\n")
    (dest / "summary.json").write_bytes((json.dumps(summary, indent=2) + "\n").encode())
    print(f"{len(rows)} cases: {counts['regressions']} regressions, "
          f"{counts['remaining']} persistent differences")
    print(f"Characters: {summary['original_chars']} -> {summary['minimal_chars']}")
    print(f"Rejected djot.js inputs: {len(errors)}")
    print(dest / "index.html")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="new output directory")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--previous", help="trusted Git revision (default 1fab2fd)")
    mode.add_argument("--replay", action="store_true",
                      help="restore the frozen 1fab2fd results without running renderers")
    parser.add_argument("--emacs")
    parser.add_argument("--djot-js", default=os.getenv("DJOT_JS"), help="local CommonJS build")
    select = parser.add_mutually_exclusive_group()
    select.add_argument("--case", type=int, action="append", help="one-based ID; repeatable")
    select.add_argument("--regressions-only", action="store_true")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new output directory")
    docs = json.loads(generate.corpus_bytes())
    if args.replay:
        if args.case or args.regressions_only:
            parser.error("Replay restores the full report. Use its filters to select cases.")
        save(args.output, *replay(docs))
        return
    if not args.djot_js:
        parser.error("Set DJOT_JS or pass --djot-js for candidate rendering")
    emacs = check.find_emacs(args.emacs)
    commit, old = check.git_source(args.previous or check.BASELINE)
    current = (check.ROOT / "djot.el").read_bytes()
    original = evaluate(docs, emacs, args.djot_js, old, current)
    rows = [r for r in original if r["status"] in ("regressions", "remaining")]
    if args.case:
        ids = set(args.case)
        rows = [r for r in rows if r["case"] in ids]
        missing = ids - {r["case"] for r in rows}
        if missing:
            parser.error(f"Not a current mismatch: {sorted(missing)}")
    if args.regressions_only:
        rows = [r for r in rows if r["status"] == "regressions"]
    print(f"Reducing {len(rows)} cases against {commit[:7]}...", flush=True)
    errors = {}
    if rows:
        minimal = candidates(rows, emacs, args.djot_js, old, current, errors)
        verify(rows, minimal, emacs, args.djot_js, old, current, errors)
    previous = report.version(commit, report.digest(old), [r["before"] for r in original])
    now = report.version("工作区", report.digest(current), [r["actual"] for r in original])
    save(args.output, rows, previous, now, errors)


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError, zlib.error, subprocess.SubprocessError) as error:
        sys.exit(f"Reduction failed: {error}")
