# SPDX-License-Identifier: MIT
"""Compare pinned jotdown HTML with both sides of the frozen Djot differences."""

import argparse
from collections import Counter
import gzip
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile
import zlib

import check
import generate
import reduce
import report
import triage

JOTDOWN = "13f17f6db0b259c274781ce6b1b1c20d2a5000a3"
ARCHIVE = check.HERE / "jotdown-13f17f6.json.gz"
SHA256 = "f550a24c860d3187c27026e0b147cbddc3dd92b4c95a45e7f274dcb475bbc6a2"

# Neighbors that isolate a policy choice. Never count them as discrepancies.
BOUNDARIES = [
    "'['](u)'", "'[a](u)'", "*[*](u)", "*[a](u)*", "*a *b**", "___ x_",
    "_a{*b_c*}", "*a{+x*y+}", "'a{+b'c+}", "_a *x_ y*", "['a'](u)",
    "'''", "'''a'''", "''", '""', "'{}'", '"{}"', '"{%x%}"',
    "[a[b]c](u)", "[a]b](u)", "[[x]](u)", "[a[b](u)c](v)",
    "[x](a[b)", "![x](a[b])", "[x](http://[::1]/)", "[x](a[b](u))",
    r"[x](http://\[::1\]/)", "[x]([a][])", "[x]([a]{.s})", "[x](a[^n])",
    "[x]([a][b])", "[x](a`[b`)", "![`][]", "![`x`](u)",
    "[a]{*b*}", "[a]{.s}", "[a]{bad}", "[a]{}", "[a]{#}", "[a]{.}",
    "!{*{.x}", "x{*{.x}", "x{*a*}{.x}", "[^[^]", "[^[a]", "[^a[b]c]",
    "[^n]{.x}\n\n[^n]: note", "[^n]{#x}\n\n[^n]: note",
    "[^n]{.x}[^n]{.y}\n\n[^n]: note",
    "x\\ ", "x\\ \n", "x\\ \ny", "x\\ y", "x\\", "x\\\t",
    "x\n[r]: /u", "x\n\n[r]: /u",
]


def render(repo, texts):
    """Build from the exact Git objects, ignoring local changes and Cargo features."""
    if not texts or any("\0" in s for s in texts):
        raise ValueError("Expected a nonempty batch of NUL-free inputs")
    archive = subprocess.check_output(
        ["git", "-C", repo, "archive", "--format=zip", JOTDOWN, "src"])
    with tempfile.TemporaryDirectory(prefix="djot-compat-") as directory:
        work = Path(directory)
        with zipfile.ZipFile(io.BytesIO(archive)) as files:
            files.extractall(work)
        lib = work / "libjotdown.rlib"
        exe = work / ("render.exe" if sys.platform == "win32" else "render")
        subprocess.run(["rustc", "--edition=2021", "--crate-name=jotdown",
                        "--crate-type=lib", "--cfg", 'feature="html"',
                        "src/lib.rs", "-o", lib], cwd=work, check=True)
        subprocess.run(["rustc", "--edition=2021", check.HERE / "jotdown.rs",
                        "--extern", f"jotdown={lib}", "-o", exe], cwd=work, check=True)
        data = subprocess.check_output([exe], input="\0".join(texts).encode())
    outputs = data.decode().split("\0")
    if len(outputs) != len(texts) + 1 or outputs[-1]:
        raise ValueError("Incomplete jotdown output")
    return outputs[:-1]


def build(samples, repo, js, emacs):
    """Verify both historical renderers before adding the Rust comparison."""
    texts = sorted(samples) + BOUNDARIES
    data = check.compact(texts)
    actual = check.render(data, emacs, check.git_source(check.BASELINE)[1])
    reference = json.loads(subprocess.check_output(
        ["node", check.HERE / "reference.cjs", js], input=data))
    if len(actual) != len(texts) or len(reference) != len(texts):
        raise ValueError("Incomplete reference batch")
    for i, source in enumerate(sorted(samples)):
        if (reference[i], actual[i]) != samples[source]:
            raise ValueError(f"Changed historical output for {source!r}")
    return check.compact({
        "jotdown": JOTDOWN, "inputs": report.digest(data),
        "html": render(repo, texts),
        "actual": actual[len(samples):], "reference": reference[len(samples):],
    })


def compare(rows, samples, raw):
    """Attach exact HTML. A match alone never decides the expected behavior."""
    saved = json.loads(raw)
    texts = sorted(samples) + BOUNDARIES
    if (saved["jotdown"] != JOTDOWN
            or saved["inputs"] != report.digest(check.compact(texts))
            or len(saved["html"]) != len(texts)
            or any(len(saved[k]) != len(BOUNDARIES) for k in ("actual", "reference"))):
        raise ValueError("Wrong or incomplete comparison archive")
    outputs = dict(zip(sorted(samples), saved["html"]))
    counts = Counter()
    for row in rows:
        for item in (row, row["minimal"]):
            html = item["jotdown"] = outputs[item["source"]]
            item["match"] = ("reference" if html == item["reference"] else
                             "actual" if html == item["actual"] else "neither")
        counts[row["match"]] += 1
    boundaries = [
        {"source": source, "actual": saved["actual"][i],
         "reference": saved["reference"][i], "jotdown": saved["html"][len(samples) + i]}
        for i, source in enumerate(BOUNDARIES)
    ]
    return counts, boundaries


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="new report directory")
    parser.add_argument("--case", type=int, help="print one original and its reduction")
    parser.add_argument("--jotdown", type=Path, help="rebuild from local Git objects")
    parser.add_argument("--djot-js", help="pinned CommonJS build for rebuilding")
    parser.add_argument("--emacs", help="Emacs executable for rebuilding")
    args = parser.parse_args()
    if bool(args.jotdown) != bool(args.djot_js):
        parser.error("Rebuilding requires both --jotdown and --djot-js")
    if args.output and args.output.exists():
        parser.error("Choose a new output directory")
    rows = reduce.replay(json.loads(generate.corpus_bytes()))[0]
    samples = triage.inputs(rows)
    controls = gzip.decompress(triage.EVIDENCE.read_bytes())
    check.verify(controls, triage.EVIDENCE_SHA, "Frozen controls")
    triage.classify(rows, samples, controls)
    raw = (build(samples, args.jotdown, args.djot_js, check.find_emacs(args.emacs))
           if args.jotdown else gzip.decompress(ARCHIVE.read_bytes()))
    check.verify(raw, SHA256, "Three-way comparison")
    counts, boundaries = compare(rows, samples, raw)
    if args.case is not None:
        row = next((r for r in rows if r["case"] == args.case), None)
        if not row:
            parser.error("Choose a 1fab2fd discrepancy number")
        print(json.dumps(row, ensure_ascii=False, indent=2))
    if args.output:
        args.output.mkdir(parents=True)
        for name, records in (("cases", rows), ("boundaries", boundaries)):
            with (args.output / f"{name}.jsonl").open("xb") as out:
                for record in records:
                    out.write(check.compact(record) + b"\n")
    print(f"{len(rows)} originals, {len(samples) - len(rows)} distinct reductions, "
          f"{len(boundaries)} boundary tests. Original HTML matches: {dict(counts)}",
          file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError, KeyError, zlib.error, subprocess.SubprocessError) as exc:
        sys.exit(f"Comparison failed: {exc}")
