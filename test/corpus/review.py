# SPDX-License-Identifier: MIT
"""Reproduce the stage-one comparison and audit remaining differences."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess
import sys

import block_stress
import check
import compat
import drafts
import generate
import inline_stress
import probes
import report
import triage

MANIFEST = check.HERE / "stage-one.json"


def groups():
    """Keep each suite's original order, duplicates and one-based numbering."""
    yield "fixed", json.loads(generate.corpus_bytes())
    yield "mixed", inline_stress.mixed()
    yield "runs", inline_stress.runs()
    yield "destinations", inline_stress.destinations()
    yield "blocks", block_stress.blocks()
    yield "drafts", drafts.drafts(drafts.seeds()) + drafts.endings()


def documents(js_repo, rust_repo):
    """Read repository documents and upstream Djot inputs without checking out files."""
    spec = check.ROOT / "spec"
    pins = json.loads((spec / "versions.json").read_bytes())
    docs = {}
    for name in ("djot", "djot.js"):
        for path, digest in sorted(pins[name]["sha256"].items()):
            if path.endswith(".md"):
                data = (spec / name / path).read_bytes()
                check.verify(data, digest, path)
                docs[f"{name}/{path}"] = data.decode()
    for name, repo, commit, paths in [
        ("djot.js", js_repo, pins["djot.js"]["commit"], ["bench/readme.dj"]),
        ("jotdown", rust_repo, compat.JOTDOWN, [
            "bench/input/block_footnotes.dj", "bench/input/inline_attrs.dj", "tests/afl/in/all.dj",
        ]),
    ]:
        for path in paths:
            docs[f"{name}/{path}"] = subprocess.check_output(
                ["git", "-C", repo, "show", f"{commit}:{path}"]).decode()
    return docs


def node(js, texts, mode="--html"):
    results = json.loads(subprocess.check_output(
        ["node", check.HERE / "reference.cjs", js, mode], input=check.compact(texts)))
    if len(results) != len(texts):
        raise ValueError("Missing reference output")
    return results


def edits(text, events):
    """Suggest local changes only. Accept them after comparing complete outputs."""
    for key, changes in probes.probes(text, events):
        if key in ("label-end", "span-brace", "attr-scope", "empty-attr", "end-break"):
            yield "bracket" if key == "label-end" else key, probes.apply_edits(text, changes)
    for i, ch in enumerate(text):
        if ch == "[":
            yield "bracket", text[:i] + "\\" + text[i:]
    # Two consecutive bare labels can compete for the same suffix.
    # Escaping only one may leave the other candidate active.
    for match in re.finditer(r"(\[\w+\][ \t]+)(\[\w+\])(?![({\[])", text):
        offsets = (match.start(1), match.start(2))
        yield "bracket", probes.apply_edits(text, [(i, i + 1, r"\[") for i in offsets])
    for match in re.finditer(r":x_y:", text):
        yield "symbol", text[:match.start()] + "XSYMBOLX" + text[match.end():]


def audit(rows, js, emacs, source):
    """Return diagnostics for each distinct input. Group labels are evidence, not verdicts."""
    samples = {}
    for row in rows:
        pair = row["reference"], row["actual"]
        if samples.setdefault(row["source"], pair) != pair:
            raise ValueError(f"Inconsistent outputs for {row['source']!r}")
    texts = sorted(samples)
    # Skip event-based edits if UTF-16 and code point offsets can differ.
    bmp = [s for s in texts if s.isascii() or max(map(ord, s), default=0) <= 65535]
    events = dict(zip(bmp, node(js, bmp, "--events")))
    plan = {s: list(edits(s, events.get(s, []))) for s in texts}
    batch = sorted({control for tests in plan.values() for _, control in tests})
    if not batch:
        return {s: {"signal": "unresolved", "controls": {}} for s in texts}
    reference = node(js, batch, "--candidates")
    actual = check.render(check.compact(batch), emacs, source)
    if len(actual) != len(batch):
        raise ValueError("Missing control output")
    rendered = dict(zip(batch, zip(reference, actual)))
    result = {}
    for text, tests in plan.items():
        hits = {}
        for key, control in tests:
            j, e = rendered[control]
            if key == "symbol" and isinstance(j, str):
                if "XSYMBOLX" in text or "XSYMBOLX" not in e or "XSYMBOLX" not in j:
                    continue
                j, e = (s.replace("XSYMBOLX", ":x_y:") for s in (j, e))
            outcome = triage.outcome(samples[text], j, e)
            if outcome in ("actual", "reference"):
                hits.setdefault(key, {})[outcome] = control
        if len(hits) == 1:
            label = next(iter(hits))
        else:
            label = "multiple" if hits else "unresolved"
        result[text] = {"signal": label, "controls": hits}
    return result


def sha(values):
    return report.digest(check.compact(values))


def summarize(rows):
    counts = Counter(r["status"] for r in rows)
    return {
        "total": len(rows),
        "inputs": sha([r["source"] for r in rows]),
        "reference": sha([r["reference"] for r in rows]),
        "before": sha([r["before"] for r in rows]),
        "actual": sha([r["actual"] for r in rows]),
        "matches_before": counts["matched"] + counts["regressions"],
        "matches_after": counts["matched"] + counts["corrected"],
        "corrected": counts["corrected"],
        "regressions": [r["case"] for r in rows if r["status"] == "regressions"],
        "remaining_changed": sum(r["status"] == "remaining" and r["changed"] for r in rows),
        "signals": dict(Counter(r["signal"] for r in rows if "signal" in r)),
    }


def write_rows(path, rows):
    with path.open("xb") as out:
        for row in rows:
            out.write(check.compact(row) + b"\n")


def write_suite(root, name, rows, summary, meta):
    directory = root / name
    directory.mkdir()
    write_rows(directory / "cases.jsonl", rows)
    # Keep pages directly usable offline, with suite-local navigation.
    view = {
        "before": {"label": "1fab2fd", "source_sha256": meta["before"]},
        "actual": {"label": name, "source_sha256": meta["actual"]},
        "total": summary["total"], "matches_before": summary["matches_before"],
        "matches_after": summary["matches_after"],
        "remaining_changed": summary["remaining_changed"],
        "counts": {key: sum(r["status"] == key for r in rows)
                   for key in ("matched", "corrected", "remaining", "regressions")},
    }
    report.write_page(directory, rows, view)


def compare_suite(inputs, js, emacs, before, current, current_html=None):
    data = check.compact(inputs)
    reference = node(js, inputs)
    old = check.render(data, emacs, before)
    new = check.render(data, emacs, current, current_html)
    return report.compare(inputs, reference, old, new)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--djot-js", required=True, help="pinned CommonJS build")
    parser.add_argument("--js-repo", required=True, type=Path, help="djot.js Git checkout")
    parser.add_argument("--jotdown", required=True, type=Path, help="jotdown Git checkout")
    parser.add_argument("--output", type=Path, required=True, help="new report directory")
    parser.add_argument("--verify", action="store_true", help="require exact stage-one results")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new report directory")
    emacs = check.find_emacs(args.emacs)
    revision, before = check.git_source(check.BASELINE)
    current = (check.ROOT / "djot.el").read_bytes()
    html_path = check.ROOT / "djot-html.el"
    current_html = html_path.read_bytes() if html_path.is_file() else None
    docs = documents(args.js_repo, args.jotdown)
    meta = {"baseline": revision, "before": report.digest(before),
            "actual": report.digest(current + (current_html or b"")), "groups": {}}
    suites = {}
    for key, inputs in groups():
        rows = compare_suite(inputs, args.djot_js, emacs, before, current, current_html)
        if key == "fixed":
            check.verify(check.compact([r["reference"] for r in rows]), check.JS_HTML,
                         "Fixed reference")
            check.verify(check.compact([r["before"] for r in rows]), check.EL_HTML,
                         "Fixed baseline")
        if key == "drafts":
            split = len(inputs) - len(drafts.endings())
            suites["drafts"], suites["endings"] = rows[:split], rows[split:]
        else:
            suites[key] = rows
    differences = [r for name, rows in suites.items() if name != "blocks"
                   for r in rows if r["actual"] != r["reference"]]
    evidence = audit(differences, args.djot_js, emacs, current)
    for row in differences:
        row.update(evidence[row["source"]])

    inputs = list(docs.values())
    files = compare_suite(inputs, args.djot_js, emacs, before, current, current_html)
    for row, path, html in zip(files, docs, compat.render(args.jotdown, inputs)):
        row.update(path=path, jotdown=html)
    suites["documents"] = files
    meta["documents"] = [
        {"path": r["path"], "bytes": len(r["source"].encode()),
         "input": report.digest(r["source"].encode()),
         "reference": report.digest(r["reference"].encode()),
         "actual": report.digest(r["actual"].encode())} for r in files
    ]
    meta["jotdown"] = sha([r["jotdown"] for r in files])

    args.output.mkdir(parents=True)
    regressions = []
    for name, rows in suites.items():
        summary = meta["groups"][name] = summarize(rows)
        print(f"{name}: {summary['matches_before']} -> {summary['matches_after']} "
              f"/ {len(rows)}, regressions {summary['regressions']}")
        regressions.extend(dict(r, family=name) for r in rows if r["status"] == "regressions")
        write_suite(args.output, name, rows, summary, meta)
    meta["regression_sha256"] = report.digest(
        json.dumps(regressions, ensure_ascii=False, sort_keys=True).encode())
    write_rows(args.output / "regressions.jsonl", regressions)
    (args.output / "summary.json").write_bytes(
        (json.dumps(meta, ensure_ascii=False, indent=2) + "\n").encode())
    if args.verify and meta != json.loads(MANIFEST.read_bytes()):
        raise ValueError(f"Results differ from {MANIFEST.name}. Review {args.output}")
    print(args.output)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f"Stage review failed: {exc}")
