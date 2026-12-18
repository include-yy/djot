# SPDX-License-Identifier: MIT
"""Compare two Djot renderings with the same ordered reference corpus."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import zlib

import check
import generate


def digest(data):
    return hashlib.sha256(data).hexdigest()


def version(label, source_hash, outputs):
    return {"label": label, "source_sha256": source_hash,
            "html_sha256": digest(check.compact(outputs))}


def replay(expected):
    """Restore both pre-commit runs. Omitted positions matched on both sides."""
    raw = gzip.decompress((check.HERE / "transition.json.gz").read_bytes())
    check.verify(raw, "5b71a35c6dcd1a36fc83b1b83897b2ec2daefee5ff32ae100d98f27ef933bb28",
                 "Historical transition")
    before, actual = expected.copy(), expected.copy()
    for number, old, new in json.loads(raw):
        before[number - 1], actual[number - 1] = old, new
    # Neither of these two intermediate source states was a Git commit.
    previous = version("历史修改前",
                       "59ab2e28547a55da02f393cd9bb36157392719d423ecdb09487611b6db3560d6",
                       before)
    current = version("历史修改后",
                      "36615d49311b76a7d41372d800b8f3a0301177edb08b088a2ab1ce5648b043ea",
                      actual)
    return (previous, before), (current, actual)


def load_previous(directory, docs, expected):
    """Reject stale or reordered reports, including swapped duplicate IDs."""
    summary = json.loads((directory / "summary.json").read_bytes())
    if (summary["schema"] != 1 or summary["corpus_sha256"] != generate.SHA256
            or summary["reference_sha256"] != check.JS_HTML):
        raise ValueError("Incompatible report schema, corpus or reference")
    before = []
    with (directory / "cases.jsonl").open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            row = json.loads(line)
            if (number > len(docs) or row["case"] != number
                    or row["source"] != docs[number - 1]
                    or row["reference"] != expected[number - 1]
                    or not isinstance(row["actual"], str)):
                raise ValueError(f"Previous report misaligned at case {number}")
            before.append(row["actual"])
    if len(before) != len(docs):
        raise ValueError("Previous report is incomplete")
    meta = summary["actual"]
    if not all(isinstance(meta[key], str)
               for key in ("label", "source_sha256", "html_sha256")):
        raise ValueError("Invalid previous version metadata")
    check.verify(check.compact(before), meta["html_sha256"], "Previous HTML")
    return meta, before


def compare(docs, expected, before, actual):
    """Classify by position, preserving duplicates and exact whitespace."""
    if not len(docs) == len(expected) == len(before) == len(actual):
        raise ValueError("Case counts differ")
    rows = []
    for i, (source, ref, old, new) in enumerate(zip(docs, expected, before, actual), 1):
        if new == ref:
            status = "matched" if old == ref else "corrected"
        else:
            status = "regressions" if old == ref else "remaining"
        rows.append({"case": i, "source": source, "reference": ref,
                     "before": old, "actual": new, "status": status,
                     "changed": old != new})
    return rows


def write_page(dest, rows, summary):
    """Render either comparison or reduction rows without executing sample HTML."""
    template = (check.HERE / "report.html").read_text(encoding="utf-8")
    payload = check.compact({"summary": summary, "cases": rows}).replace(b"<", b"\\u003c")
    (dest / "index.html").write_bytes(template.encode().replace(b"<!--CORPUS_DATA-->", payload))


def write_report(dest, rows, previous, current):
    counts = {key: 0 for key in ("matched", "corrected", "regressions", "remaining")}
    for row in rows:
        counts[row["status"]] += 1
    summary = {
        "schema": 1, "corpus_sha256": generate.SHA256,
        "reference_sha256": check.JS_HTML, "before": previous, "actual": current,
        "total": len(rows), "counts": counts,
        "matches_before": counts["matched"] + counts["regressions"],
        "matches_after": counts["matched"] + counts["corrected"],
        "remaining_changed": sum(r["status"] == "remaining" and r["changed"]
                                 for r in rows),
    }
    dest.mkdir(parents=True, exist_ok=False)
    for group in ("cases", "corrected", "regressions", "remaining"):
        with (dest / f"{group}.jsonl").open("wb") as output:
            for row in rows:
                if group == "cases" or row["status"] == group:
                    output.write(check.compact(row) + b"\n")
    (dest / "summary.json").write_bytes(
        (json.dumps(summary, ensure_ascii=False, indent=2) + "\n").encode())
    write_page(dest, rows, summary)
    return summary


def versions(args, data, docs, expected):
    if args.replay:
        return replay(expected)
    if args.previous_report:
        previous = load_previous(args.previous_report, docs, expected)
    else:
        commit, old = check.git_source(args.previous or check.BASELINE)
        old_html = check.git_html_source(commit)
    emacs = check.find_emacs(args.emacs)
    source = (check.ROOT / "djot.el").read_bytes()
    html_path = check.ROOT / "djot-html.el"
    cur_html = html_path.read_bytes() if html_path.is_file() else None
    actual = check.render(data, emacs, source, cur_html)
    current = version("工作区", digest(source + (cur_html or b"")), actual)
    if not args.previous_report:
        same = (old == source and old_html == cur_html)
        before = actual if same else check.render(data, emacs, old, old_html)
        if commit == check.BASELINE:
            check.verify(check.compact(before), check.EL_HTML, "1fab2fd HTML")
        previous = version(commit, digest(old + (old_html or b"")), before), before
    return previous, (current, actual)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="new report directory")
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--fail-on-regression", action="store_true",
                        help="exit 2 after saving a report containing regressions")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--previous", metavar="REV", help="trusted Git revision (default 1fab2fd)")
    mode.add_argument("--previous-report", type=Path, help="use an earlier report's actual HTML")
    mode.add_argument("--replay", action="store_true", help="replay the historical 11 regressions")
    args = parser.parse_args()
    if args.output.exists():
        raise ValueError(f"Choose a new output directory: {args.output}")
    data = generate.corpus_bytes()
    docs = json.loads(data)
    expected = check.reference(data, None)
    (previous, before), (current, actual) = versions(args, data, docs, expected)
    rows = compare(docs, expected, before, actual)
    summary = write_report(args.output, rows, previous, current)
    print(f"Matches: {summary['matches_before']} -> {summary['matches_after']} / {len(rows)}")
    print("  ".join(f"{k}: {v}" for k, v in summary["counts"].items()))
    print(f"Changed but still different: {summary['remaining_changed']}")
    print(args.output / "index.html")
    if args.fail_on_regression and summary["counts"]["regressions"]:
        ids = [str(row["case"]) for row in rows if row["status"] == "regressions"]
        print("Regression IDs (first 20): " + ", ".join(ids[:20]), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, EOFError, ValueError, KeyError, TypeError, zlib.error,
            subprocess.CalledProcessError) as error:
        sys.exit(f"Report failed: {error}")
