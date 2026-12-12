# SPDX-License-Identifier: MIT
"""Audit the original and reduced 1fab2fd discrepancies independently."""

import argparse
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import subprocess
import sys
import zlib

import check
import generate
import probes
import reduce
import report
from causes import CAUSES

EVIDENCE = check.HERE / "controls-1fab2fd.json.gz"
EVIDENCE_SHA = "46a6f922a5fc9dd8491d10a57e25fa601d02caa7875055981b27f005c25365f8"
UNKNOWN = "unresolved"


def inputs(rows):
    """Render repeated strings once. Never merge their original case IDs."""
    unique = {}
    for row in rows:
        for item in (row, row["minimal"]):
            pair = item["reference"], item["actual"]
            if pair[0] == pair[1] or unique.setdefault(item["source"], pair) != pair:
                raise ValueError(f"Inconsistent archived output at #{row['case']}")
    return unique


def outcome(pair, js, el):
    if isinstance(js, dict) and "error" in js:
        return "error"
    if not isinstance(js, str) or not isinstance(el, str):
        raise ValueError("Invalid control output")
    if js != el:
        return "different"
    if js == pair[0]:
        return "reference"
    if js == pair[1]:
        return "actual"
    return "both-changed"


def experiment(samples, js, emacs):
    """Re-run both engines on the originals, minima and all distinct controls."""
    def node(texts, mode):
        raw = subprocess.check_output(
            ["node", check.HERE / "reference.cjs", js, mode], input=check.compact(texts)
        )
        result = json.loads(raw)
        if len(result) != len(texts):
            raise ValueError("Missing djot.js results")
        return result

    source = check.git_source(check.BASELINE)[1]
    data = generate.corpus_bytes()
    check.verify(check.compact(node(json.loads(data), "--html")),
                 check.JS_HTML, "Reference corpus output")
    texts = sorted(samples)
    plan = {}
    for text, events in zip(texts, node(texts, "--events")):
        plan[text] = [(key, edits, probes.apply_edits(text, edits))
                      for key, edits in probes.probes(text, events)]
    batch = list(dict.fromkeys(texts + [s for tests in plan.values() for _, _, s in tests]))
    refs = node(batch, "--candidates")
    outputs = check.render(check.compact(batch), emacs, source)
    if len(outputs) != len(batch):
        raise ValueError("Missing Elisp results")
    rendered = dict(zip(batch, zip(refs, outputs)))
    records = []
    for text in texts:
        if samples[text] != rendered[text]:
            raise ValueError(f"Archived input did not reproduce: {text!r}")
        records.append([[key, edits, outcome(samples[text], *rendered[control])]
                        for key, edits, control in plan[text]])
    return check.compact({"reductions": reduce.ARCHIVE_SHA256,
                          "inputs": report.digest(check.compact(texts)),
                          "experiments": records})


def diagnose(source, tests):
    """Keep one witness per mechanism; ties at the best level stay open."""
    hits = {"reference": {}, "actual": {}}
    outcomes = Counter()
    for key, edits, result in tests:
        control = probes.apply_edits(source, edits)
        if (key not in CAUSES or not edits or control == source
                or result not in ("reference", "actual", "different", "both-changed", "error")):
            raise ValueError(f"Invalid control {key} on {source!r}")
        outcomes[result] += 1
        if result in hits:
            candidate = {"key": key, "control": control, "preserved": result,
                         "edits": edits}
            hits[result].setdefault(key, candidate)
    # Prefer preserving the reference. Only use an Elisp-preserving
    # control if none preserved the reference, e.g. removing note attrs.
    strongest = hits["reference"] or hits["actual"]
    if len(strongest) == 1:
        cause = next(iter(strongest))
        reason = strongest[cause]["preserved"]
    else:
        cause = UNKNOWN
        if strongest:
            reason = "ambiguous"
        elif outcomes["both-changed"]:
            reason = "both-changed"
        elif not tests:
            reason = "no-probe"
        else:
            reason = "no-match"
    return {"cause": cause, "reason": reason, "attempts": len(tests),
            "witnesses": [w for group in hits.values() for w in group.values()]}


def classify(rows, samples, raw):
    saved = json.loads(raw)
    texts = sorted(samples)
    if (saved["reductions"] != reduce.ARCHIVE_SHA256
            or saved["inputs"] != report.digest(check.compact(texts))
            or len(texts) != len(saved["experiments"])):
        raise ValueError("Wrong or incomplete control archive")
    decisions = {s: diagnose(s, tests) for s, tests in zip(texts, saved["experiments"])}
    for row in rows:
        short = row["minimal"]
        row["analysis"] = decisions[row["source"]]
        short["analysis"] = decisions[short["source"]]
        row["cluster"] = report.digest(short["source"].encode())[:16]
        a, b = row["analysis"]["cause"], short["analysis"]["cause"]
        row["agreement"] = ("unresolved" if a == UNKNOWN else
                            "original-only" if b == UNKNOWN else
                            "same" if a == b else "different")
    return Counter(result for tests in saved["experiments"] for _, _, result in tests)


def representative(group):
    """Pick a frequent short example supported on both sides of reduction."""
    verified = [r for r in group if r["agreement"] == "same"]
    if not verified:
        return None
    frequency = Counter(r["cluster"] for r in verified)
    return min(verified, key=lambda r: (-frequency[r["cluster"]],
               len(r["minimal"]["source"]), r["case"]))["case"]


def summarize(rows):
    groups, clusters = defaultdict(list), {}
    for row in rows:
        cause = row["analysis"]["cause"]
        groups[cause].append(row)
        cluster = clusters.setdefault(row["cluster"], {
            "cluster": row["cluster"], "minimal": row["minimal"],
            "cases": [], "original_causes": Counter(),
        })
        if cluster["minimal"] != row["minimal"]:
            raise ValueError("Conflicting minimal reproductions in one cluster")
        cluster["cases"].append(row["case"])
        cluster["original_causes"][cause] += 1
    families = []
    for key, cases in groups.items():
        if key == UNKNOWN:
            continue
        title, entry, explanation = CAUSES[key]
        families.append({
            "key": key, "title": title, "entry": entry, "explanation": explanation,
            "count": len(cases), "distinct_minimal": len({r["cluster"] for r in cases}),
            "agreement": Counter(r["agreement"] for r in cases),
            "representative": representative(cases),
            "regressions": [r["case"] for r in cases if r["status"] == "regressions"],
            "cases": [r["case"] for r in cases],
        })
    families.sort(key=lambda g: (-g["count"], g["key"]))
    return families, list(clusters.values())


def save(dest, rows, base, current, counts, raw):
    families, clusters = summarize(rows)
    pending = [r for r in rows if r["analysis"]["cause"] == UNKNOWN]
    summary = {
        "schema": 1, "kind": "triage", "before": base,
        "actual": {**current, "label": check.BASELINE},
        "corpus_sha256": generate.SHA256, "reference_sha256": check.JS_HTML,
        "reductions_sha256": reduce.ARCHIVE_SHA256, "controls_sha256": report.digest(raw),
        "total": len(rows), "distinct_minimal": len(clusters),
        "counts": Counter(r["status"] for r in rows),
        "assigned": len(rows) - len(pending), "unresolved": len(pending),
        "unresolved_reasons": Counter(r["analysis"]["reason"] for r in pending),
        "agreement": Counter(r["agreement"] for r in rows),
        "evidence": Counter(r["analysis"]["reason"] for r in rows),
        "mixed_clusters": sum(len(set(c["original_causes"]) - {UNKNOWN}) > 1
                              for c in clusters),
        "experiments": counts, "family_count": len(families),
        "catalogue": CAUSES,
        "families": [{k: v for k, v in g.items() if k not in ("cases", "regressions")}
                     for g in families],
    }
    dest.mkdir(parents=True, exist_ok=False)
    (dest / "controls.json.gz").write_bytes(gzip.compress(raw, compresslevel=9, mtime=0))
    for name, records in (("cases", rows), ("clusters", clusters), ("unresolved", pending),
                          ("regressions", [r for r in rows if r["status"] == "regressions"])):
        with (dest / f"{name}.jsonl").open("wb") as out:
            for record in records:
                out.write(check.compact(record) + b"\n")
    for name, value in (("families", families), ("summary", summary)):
        (dest / f"{name}.json").write_bytes(
            (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode())
    report.write_page(dest, rows, summary)
    print(f"{len(rows)} cases, {len(clusters)} distinct reproductions, "
          f"{len(families)} families, {len(pending)} unresolved")
    print(f"Control archive SHA-256: {summary['controls_sha256']}")
    print(dest / "index.html")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="new report directory")
    parser.add_argument("--live", metavar="DJOT_JS", help="rebuild using pinned CommonJS build")
    parser.add_argument("--emacs", help="Emacs executable for --live")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new output directory")
    rows, base, current, _ = reduce.replay(json.loads(generate.corpus_bytes()))
    samples = inputs(rows)
    if args.live:
        raw = experiment(samples, args.live, check.find_emacs(args.emacs))
    else:
        raw = gzip.decompress(EVIDENCE.read_bytes())
        check.verify(raw, EVIDENCE_SHA, "Frozen controls")
    counts = classify(rows, samples, raw)
    save(args.output, rows, base, current, counts, raw)


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError, KeyError, zlib.error, subprocess.SubprocessError) as exc:
        sys.exit(f"Triage failed: {exc}")
