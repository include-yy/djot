# SPDX-License-Identifier: MIT
"""Compare Djot HTML from this checkout, djot.js and jotdown (see tri_diff.md)."""

import argparse
from collections import Counter, defaultdict
from difflib import SequenceMatcher
import hashlib
from itertools import groupby, islice, zip_longest
import json
from pathlib import Path
import re
import sys
import tempfile

import check
import tri_enum
import tri_fuzz
import tri_matrix
import tri_render

sys.path.insert(0, str(check.ROOT / "spec"))
import snapshot

BUCKETS = ("EQ", "B1_EL_ONLY", "B2A_EL_EQ_JS", "B2B_EL_EQ_JD", "B2C_ALL_DIFFER", "ERR")


def examples(legacy=False):
    """Extract unflagged HTML inputs. S1 also read two Lua filter programs."""
    rows = []
    for path in sorted((snapshot.SPEC / "djot.js/test").glob("*.test")):
        if path.name == "filters.test" and not legacy:
            continue
        for match in snapshot.EXAMPLE.finditer(path.read_text(encoding="utf-8")):
            if match[2].strip():
                continue
            parts = re.split(r"^\.\n", match[3], maxsplit=1, flags=re.M)
            if len(parts) != 2:
                raise ValueError(f"Missing separator in {path} at offset {match.start()}")
            rows.append((f"SPEC-{path.stem}", parts[0]))
    manifest = json.loads((snapshot.SPEC / "versions.json").read_bytes())
    counts = manifest["djot.js"]["examples"]
    if len(rows) != counts["html"] + (counts["filters"] if legacy else 0):
        raise ValueError("Spec input count differs from spec/versions.json")
    return rows


def supplement():
    # Even a two-element change to the original seed pool changes RNG choices.
    seeds = [doc for _, doc in examples(legacy=True)]
    return tri_fuzz.gen_seed_mutations(seeds) + tri_fuzz.gen_grammar_docs()


def cases(args):
    rows = tri_matrix.generate_all()
    if args.with_spec:
        rows.extend(examples(args.legacy_filters))
    if args.s1_fuzz:
        rows.extend(("FUZZ", doc) for doc in supplement())
    if args.with_fuzz:
        extra = json.loads(args.with_fuzz.read_bytes())
        if not isinstance(extra, list) or not all(isinstance(s, str) for s in extra):
            raise ValueError("--with-fuzz needs a JSON array of strings")
        rows.extend(("FUZZ", doc) for doc in extra)
    if args.enum:
        rows.extend(tri_enum.generate())
    first = {}
    for cat, doc in rows:
        first.setdefault(doc, cat)
    return [(cat, doc) for doc, cat in first.items()]


def classify(el, js, jd):
    if any(status != "OK" for status, _ in (el, js, jd)):
        return "ERR"
    if el == js == jd:
        return "EQ"
    if js == jd:
        return "B1_EL_ONLY"
    if el == js:
        return "B2A_EL_EQ_JS"
    if el == jd:
        return "B2B_EL_EQ_JD"
    return "B2C_ALL_DIFFER"


def deletions(doc):
    # S1 stops at one character. Deleting that last character can turn
    # unrelated B2 cases into the same empty-document newline difference.
    if len(doc) < 2:
        return
    lines = doc.splitlines(keepends=True)
    if len(lines) > 1:
        mid = len(lines) // 2
        yield "".join(lines[:mid])
        yield "".join(lines[mid:])
        for i in range(len(lines)):
            yield "".join(lines[:i] + lines[i + 1:])
    n = len(doc)
    for step in (max(1, n // 2), max(1, n // 4), 2, 1):
        for i in range(0, n, step):
            yield doc[:i] + doc[i + step:]


def candidates(doc):
    seen = set()
    for shorter in deletions(doc):
        if shorter not in seen:
            seen.add(shorter)
            yield shorter
            if len(seen) == 96:
                break


def sample(rows, limit):
    """Round-robin over (bucket, category), as in the original S1 run."""
    if len(rows) <= limit:
        return rows
    groups = defaultdict(list)
    for row in rows:
        groups[row["bucket"], row["cat"]].append(row)
    rounds = zip_longest(*(groups[key] for key in sorted(groups)))
    return list(islice((row for group in rounds for row in group if row), limit))


def compare(cases, render, errors):
    outputs = render([doc for _, doc in cases])
    for (cat, doc), result in zip(cases, outputs, strict=True):
        bucket = classify(*result)
        if bucket == "ERR":
            errors.setdefault(doc, dict(cat=cat, input=doc, results=result))
        yield dict(cat=cat, input=doc, bucket=bucket,
                   el=result[0][1], js=result[1][1], jd=result[2][1])


def shrink(rows, render, errors, rounds=12):
    """Preserve the bucket only. A smaller case can have another root cause."""
    active = list(rows)
    for _ in range(rounds):
        proposals = [list(candidates(row["input"])) for row in active]
        pool = dict.fromkeys(doc for group in proposals for doc in group)
        if not pool:
            break
        trial = {r["input"]: r for r in compare([("REDUCE", s) for s in pool],
                                                render, errors)}
        changed = False
        for i, (row, group) in enumerate(zip(active, proposals)):
            matches = [s for s in group if trial[s]["bucket"] == row["bucket"]]
            if matches:
                best = min(matches, key=lambda s: (len(s), s))
                active[i] = dict(trial[best], cat=row["cat"])
                changed = True
        if not changed:
            break
    unique = {}
    for row in active:
        unique.setdefault((row["bucket"], row["input"]), row)
    return sorted(unique.values(), key=lambda r: (
        r["bucket"], r["cat"], len(r["input"]), r["input"]))


HTML_TOKEN = re.compile(r"<[^>]*>|[^\W_]+|.", re.S)
ATTRIBUTE = re.compile(r'([\w-]+)="([^"]*)"')


def change(old, new):
    """Describe how two HTML strings differ, ignoring words and attribute values."""
    def tokens(html):
        for token in HTML_TOKEN.findall(html):
            if len(token) > 1 and token[0] == "<":
                yield re.sub('"[^"]*"', '""', token)
            else:
                yield "x" if token[0].isalnum() else token

    def brief(part):
        text = ""
        for markup, run in groupby(part, lambda t: t == "\n" or len(t) > 1):
            run = "".join(run)
            text += run if markup or len(run) == 1 else "..."
        return text

    a, b = list(tokens(old)), list(tokens(new))
    edits = {f"{brief(a[i:j])!r} -> {brief(b[k:n])!r}"
             for op, i, j, k, n in SequenceMatcher(None, a, b, False).get_opcodes()
             if op != "equal"}
    if edits:
        return ", ".join(sorted(edits))
    names = {x[0] for x, y in zip(ATTRIBUTE.findall(old), ATTRIBUTE.findall(new))
             if x != y}
    return "values of " + ", ".join(sorted(names)) if names else "words only"


def by_change(rows):
    """Group disagreements with djot.js, whatever jotdown does.

    B1 counts cases where djot.el is alone. In B2C jotdown differs from
    both, often by a quirk of its own on top of a B1 or B2B difference.
    """
    groups = defaultdict(list)
    for row in rows:
        if row["el"] != row["js"]:
            groups[change(row["el"], row["js"])].append(row)
    result = []
    for name, members in groups.items():
        example = min(members, key=lambda r: (len(r["input"]), r["input"]))
        result.append(dict(change=name, total=len(members),
                           counts=Counter(r["bucket"] for r in members),
                           example=example["input"]))
    return sorted(result, key=lambda g: (-g["counts"]["B1_EL_ONLY"], -g["total"],
                                         g["example"]))


def scan(inputs, render, limit, reduce):
    errors = {}
    counts = Counter()
    modules = defaultdict(Counter)
    diffs = []
    for row in compare(inputs, render, errors):
        bucket = row["bucket"]
        counts[bucket] += 1
        modules[row["cat"].split("-", 1)[0]][bucket] += 1
        if bucket.startswith("B"):
            diffs.append(row)
    reduced = []
    if reduce:
        b1 = [row for row in diffs if row["bucket"] == "B1_EL_ONLY"]
        b2 = [row for row in diffs if row["bucket"].startswith("B2")]
        for group in (b1, sample(b2, limit)):
            reduced.extend(shrink(group, render, errors))
    return dict(total_inputs=len(inputs), counts=counts, by_module=modules,
                errors=list(errors.values()), groups=by_change(diffs),
                differences=diffs, reduced=reduced)


def save(dest, report):
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "report.json").write_bytes(json.dumps(
        report, ensure_ascii=False, indent=2).encode() + b"\n")
    lines = ["# Three-way HTML comparison", "", f"Inputs: {report['total_inputs']}",
             "", "| Group | " + " | ".join(BUCKETS) + " |",
             "|---|" + "---:|" * len(BUCKETS)]
    for group, counts in [("Total", report["counts"]), *sorted(report["by_module"].items())]:
        values = " | ".join(str(counts.get(key, 0)) for key in BUCKETS)
        lines.append(f"| {group} | {values} |")
    lines.extend(["", f"Errors including reductions: {len(report['errors'])}",
                  "", "## Differences between djot.el and djot.js", "",
                  "Changes read djot.el -> djot.js. The input is the shortest one.", ""])
    for row in report["groups"]:
        counts = " ".join(f"{key.split('_')[0]}={row['counts'][key]}" for key in BUCKETS
                          if key in row["counts"])
        lines.append(f"    {counts}  {row['example']!r}  {row['change']}")
    lines.extend(["", "## Reduced examples", ""])
    for row in report["reduced"]:
        lines.extend([f"### {row['bucket']} / {row['cat']}", ""])
        for key in ("input", "el", "js", "jd"):
            lines.append(f"    {key}: {row[key]!r}")
        lines.append("")
    (dest / "summary.md").write_bytes(("\n".join(lines) + "\n").encode())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs")
    parser.add_argument("--compiled", action="store_true", help="build fresh temporary .elc")
    parser.add_argument("--djot-js", type=Path, default=tri_render.DEFAULT_REFS / "djot.js")
    parser.add_argument("--jotdown", type=Path, default=tri_render.DEFAULT_REFS / "jotdown")
    parser.add_argument("--tsc", type=Path, help="path to typescript/bin/tsc")
    parser.add_argument("--with-spec", action="store_true", help="include upstream HTML cases")
    parser.add_argument("--legacy-filters", action="store_true", help="include S1 Lua inputs")
    parser.add_argument("--s1-fuzz", action="store_true", help="add the 1,500 S1 mutations")
    parser.add_argument("--with-fuzz", type=Path, help="additional JSON array of strings")
    parser.add_argument("--enum", action="store_true",
                        help="add all short inputs from tri_enum.py, implies --no-shrink")
    parser.add_argument("--no-shrink", action="store_true")
    parser.add_argument("--max-shrink-b2", type=int, default=250)
    parser.add_argument("--out-dir", type=Path)
    args = parser.parse_args()
    if args.legacy_filters and not args.with_spec:
        parser.error("--legacy-filters requires --with-spec")
    if args.max_shrink_b2 < 0:
        parser.error("--max-shrink-b2 must be nonnegative")
    if args.out_dir and args.out_dir.exists():
        parser.error(f"Choose a new report directory: {args.out_dir}")
    # The shortest member of an exhaustive set needs no reduction.
    args.no_shrink |= args.enum
    inputs = cases(args)
    with tempfile.TemporaryDirectory(prefix="djot-tri-") as directory:
        render, hashes = tri_render.prepare(args, Path(directory))
        report = scan(inputs, render, args.max_shrink_b2, not args.no_shrink)
    report.update(source_sha256=hashes, djot_js_commit=tri_render.DJOT_JS,
                  jotdown_commit=tri_render.JOTDOWN, compiled=args.compiled,
                  input_sha256=hashlib.sha256(check.compact(inputs)).hexdigest(),
                  with_spec=args.with_spec, legacy_filters=args.legacy_filters,
                  s1_fuzz=args.s1_fuzz, enum=args.enum, shrink=not args.no_shrink,
                  max_shrink_b2=args.max_shrink_b2)
    dest = args.out_dir
    if dest is None:
        scratch = check.ROOT / "scratch"
        scratch.mkdir(exist_ok=True)
        dest = Path(tempfile.mkdtemp(dir=scratch, prefix="tri-diff-"))
    save(dest, report)
    print(f"{len(inputs)} inputs: {dict(report['counts'])}")
    print(f"{len(report['groups'])} kinds of difference from djot.js, "
          f"listed in {dest / 'summary.md'}")
    print(f"Report: {dest / 'report.json'}")
    return int(bool(report["errors"]))


if __name__ == "__main__":
    sys.exit(main())
