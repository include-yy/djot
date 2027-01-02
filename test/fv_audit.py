# SPDX-License-Identifier: MIT
"""Collect structural signals and independent ERT evidence for FV triage."""

import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

from ci import PACKAGE_MODULES, ROOT, SUITES, check

CORE = tuple(s + ".el" for s in PACKAGE_MODULES)
SOURCES = tuple(s + ".el" for s in SUITES)
FUNCTIONS = {"defun", "defsubst"}
LOOPS = set("while dolist pcase-dolist dotimes cl-loop mapc mapcar mapconcat maphash "
            "seq-do seq-map cl-every cl-some cl-find cl-find-if cl-count".split())
GUARDS = set("if when unless if-let* when-let* and-let* while".split())
MUTATE = set("aset setcar setcdr set-char-table-range puthash remhash clrhash "
             "nconc nreverse delete delq sort fillarray store-substring".split())
EXTERNAL = {
    "buffer-read": set("point point-min point-max char-after char-before "
                       "current-buffer buffer-string buffer-substring "
                       "buffer-substring-no-properties line-beginning-position "
                       "line-end-position get-text-property buffer-chars-modified-tick "
                       "buffer-modified-p buffer-live-p buffer-base-buffer buffer-narrowed-p "
                       "overlays-in overlays-at overlay-start overlay-end overlay-get "
                       "invisible-p marker-position marker-buffer".split()),
    "buffer-change": set("insert delete-region erase-buffer insert-buffer-substring "
                         "replace-region-contents delete-char put-text-property "
                         "add-text-properties remove-text-properties "
                         "add-face-text-property atomic-change-group narrow-to-region "
                         "goto-char forward-line widen set-buffer set-marker".split()),
    "files": set("file-exists-p file-regular-p file-readable-p read-file-name "
                 "insert-file-contents write-region make-temp-file delete-file "
                 "rename-file find-file expand-file-name file-truename".split()),
    "editor": set("display-buffer pop-to-buffer select-window make-overlay "
                  "move-overlay delete-overlay overlay-put run-at-time "
                  "run-with-idle-timer add-hook remove-hook font-lock-ensure "
                  "font-lock-flush read-string completing-read message user-error "
                  "call-interactively current-kill display-graphic-p create-image".split()),
}
ASSERTS = {"should", "should-not", "should-error", "ert-fail", "cl-assert"}
BINDS = {"let", "let*", "pcase-let", "pcase-let*", "cl-letf", "cl-letf*"}
FIELDS = {"cl-defstruct", "oclosure-define"}


def head(expr):
    return expr[0] if isinstance(expr, list) and expr and isinstance(expr[0], str) else ""


def symbol(expr):
    return expr if isinstance(expr, str) else head(expr)


def scan_body(body, fields, globals_):
    """Collect syntactic sites. Never evaluate a form or infer a callback target."""
    ops, checks = Counter(), Counter()
    reads, writes, refs, probes, templates, sizes = (set() for _ in range(6))
    cues = set()
    arms = 0

    def place(target, also_read=False):
        key = symbol(target)
        if key in fields or key in globals_:
            writes.add(key)
            if also_read:
                reads.add(key)
        if isinstance(target, list):
            if key in {"aref", "gethash", "car", "cdr", "nth", "elt"}:
                ops["setf-" + key] += 1
            if key == "symbol-function":
                walk(target)
            else:
                for arg in target[1:]:
                    walk(arg)

    def walk(x, template=False):
        nonlocal arms
        if not isinstance(x, list) or not x:
            if isinstance(x, str) and not template:
                if x in {"expect", "expected", "reference", "oracle", "naive"}:
                    cues.add("expected")
                if x in {"visits", "distance", "moves", "calls", "steps", "hits"}:
                    cues.add("counter")
            if isinstance(x, str) and x in globals_ and not template:
                reads.add(x)
            return
        op, args = head(x), x[1:]
        if op in {"quote", "declare"}:
            return
        if op == "function":
            if args and isinstance(args[0], str):
                refs.add(args[0])
            elif args:
                walk(args[0], template)
            return
        if op == "`" or template:
            if op not in {",", ",@"}:
                templates.add(op)
            for arg in x:
                if isinstance(arg, list):
                    walk(arg, op not in {",", ",@"})
            return
        if not op:
            for arg in x:
                walk(arg)
            return
        ops[op] += 1
        if op.endswith(("-slow", "-model", "-cold", "-fresh")):
            cues.add("alternate")
        if op in fields:
            reads.add(op)
        if op in ASSERTS:
            checks[op] += 1
            if args:
                checks["predicate:" + (head(args[0]) or "atom")] += 1
        if op == "symbol-function" and args and head(args[0]) == "quote":
            probes.add(args[0][1])
        if op in {"apply", "funcall"} and args and head(args[0]) == "quote":
            if isinstance(args[0][1], str):
                refs.add(args[0][1])
        if op in {"setf", "setq", "setq-local", "cl-psetf"}:
            for lhs, rhs in zip(args[::2], args[1::2]):
                place(lhs)
                walk(rhs)
            return
        if op in {"cl-incf", "cl-decf", "pop", "push", "cl-pushnew"} and args:
            n = 1 if op in {"push", "cl-pushnew"} else 0
            for i, arg in enumerate(args):
                if i == n:
                    place(arg, True)
                else:
                    walk(arg)
            return
        if op in {"pcase", "pcase-exhaustive", "cond", "cl-case"}:
            if op != "cond":
                walk(args[0])
                args = args[1:]
            arms += len(args)
            for clause in args:
                if isinstance(clause, list):
                    for form in clause[0 if op == "cond" else 1:]:
                        walk(form)
            return
        if op in BINDS and args and isinstance(args[0], list):
            for binding in args[0]:
                if isinstance(binding, list):
                    if op.startswith("cl-letf"):
                        walk(binding[0])
                    for value in binding[1:]:
                        walk(value)
            args = args[1:]
        if op in {"dolist", "dotimes", "pcase-dolist"} and args and isinstance(args[0], list):
            binding = args[0]
            if len(binding) > 1:
                bound = binding[1]
                if op == "dotimes" and type(bound) is int:
                    sizes.add(bound)
                if op == "dolist" and head(bound) == "quote" and isinstance(bound[1], list):
                    sizes.update(v for v in bound[1] if type(v) is int)
            args = binding[1:] + args[1:]
        if op in {"cl-labels", "cl-flet"} and args and isinstance(args[0], list):
            for binding in args[0]:
                if isinstance(binding, list):
                    for value in binding[2:]:
                        walk(value)
            args = args[1:]
        if op == "lambda":
            args = args[1:]
        elif op == "oclosure-lambda":
            args = args[2:]
        elif op == "djot--inline-call-reader" and len(args) >= 4:
            # The macro emits (FN state ...), with FN supplied as a bare symbol.
            templates.add(symbol(args[3]))
        for arg in args:
            walk(arg)

    for form in body:
        walk(form)
    names = set(ops)
    effects = {k: sorted(v & names) for k, v in EXTERNAL.items() if v & names}
    return dict(cues=sorted(cues), ops=ops, checks=dict(checks), sizes=sorted(sizes),
                refs=refs,
                probes=probes, templates=templates, reads=sorted(reads),
                writes=sorted(writes), branches=arms + sum(ops[k] for k in GUARDS),
                loops=sum(ops[k] for k in LOOPS), effects=effects,
                mutation=sorted((names & MUTATE) | {s for s in names if s.startswith("setf-")}),
                dispatch=sum(ops[k] for k in ("funcall", "apply", "run-hooks")))


def definitions(files):
    fields, globals_, entries, slots = set(), set(), {}, {}
    for doc in files:
        for line, end, form in doc["forms"]:
            kind, name = form[:2]
            if kind in FIELDS:
                sep = "--" if kind == "oclosure-define" else "-"
                attrs = {symbol(f) for f in form[2:] if symbol(f)}
                if isinstance(name, list):
                    for option in name[1:]:
                        if head(option) == ":include":
                            attrs.update(slots[option[1]])
                slots[symbol(name)] = attrs
                fields.update(symbol(name) + sep + f for f in attrs)
                continue
            if kind in {"defvar", "defvar-local"}:
                globals_.add(name)
                continue
            # ERT and ordinary functions have separate namespaces.
            key = "ert:" + name if kind == "ert-deftest" else name
            if key in entries:
                raise ValueError(f"ambiguous definition {name} in {doc['file']}:{line}")
            start = 2 if kind == "define-minor-mode" else 3
            entries[key] = dict(name=name, file=doc["file"], line=line, end=end,
                                kind=kind, body=form[start:])
    for entry in entries.values():
        facts = scan_body(entry.pop("body"), fields, globals_)
        ops = facts.pop("ops")
        for k in ("refs", "probes", "templates"):
            facts[k] = sorted(facts[k] & entries.keys())
        facts["calls"] = sorted(ops.keys() & entries.keys())
        entry.update(facts)
    return entries

def closure(graph, start):
    """Collect reachable nodes, including start only when a cycle leads back."""
    seen = set()
    todo = list(graph[start])
    while todo:
        node = todo.pop()
        if node not in seen:
            seen.add(node)
            todo.extend(graph.get(node, ()))
    return seen


def trace_index(core, tests, trace):
    """Never combine a partial run with unrelated source coordinates."""
    if trace is None:
        return {}
    ran = set(trace["tests"])
    wanted = set(tests) - {"djot-spec-differential"}
    if "djot-spec-differential" in ran:
        raise ValueError("unexpected opt-in differential test")
    if not ran or len(ran) != len(trace["tests"]) or not wanted <= ran:
        raise ValueError(f"incomplete or duplicate ERT names: {sorted(wanted - ran)}")
    index = {r["name"]: r for r in trace["functions"]}
    expected = {k for k, row in core.items() if row["kind"] in FUNCTIONS}
    if set(index) != expected or len(trace["functions"]) != len(index):
        raise ValueError("trace does not match all defun and defsubst entries")
    for k, r in index.items():
        if any(r[f] != core[k][f] for f in ("file", "line")):
            raise ValueError(f"location mismatch for {k}")
        if not set(r["tests"]) <= ran or len(r["tests"]) != len(set(r["tests"])):
            raise ValueError(f"invalid ERT evidence for {k}")
        if not 0 <= r["covered"] <= r["branches"] or (
                r["covered"] + len(r["missed"]) != r["branches"]):
            raise ValueError(f"inconsistent branches for {k}")
    return index


def signals(row, core):
    """Use separate, inspectable signals for review value and modeling cost."""
    branches = row["branches"]
    calls = row["calls"]
    callers = row["callers"]
    tested = row["direct"] or row["helpers"]
    observed = row["runtime"]
    features = {
        "reused": len(callers) >= 3,
        "cross-module": any(core[k]["file"] != row["file"] for k in callers),
        "iteration": bool(row["loops"] or row["recursive"]),
        "decisions": branches >= 3,
        "many-decisions": branches >= 10,
        "updates": bool(row["writes"] or row["mutation"]),
        "no-named-test": not tested,
        "missed-site": bool(observed and observed["missed"]),
    }
    costs = {
        "many-decisions": branches >= 10,
        "recursive": row["recursive"],
        "large": row["end"] - row["line"] + 1 >= 50,
        "many-callees": len(calls) >= 6,
        "updates": features["updates"],
        "many-fields": len(set(row["reads"] + row["writes"])) >= 5,
        "dispatch": bool(row["dispatch"] or row["refs"] or row["templates"]
                         or row["kind"] not in FUNCTIONS),
        "environment": bool(row["effects"]),
        "external-change": bool({"files", "buffer-change", "editor"} & row["effects"].keys()),
    }
    return {name: [k for k, v in tags.items() if v]
            for name, tags in (("review", features), ("cost", costs))}


def analyze(files, trace=None):
    rows = definitions(files)
    core = {k: row for k, row in rows.items() if row["file"] in CORE}
    tests = {r["name"]: r for r in rows.values() if r["kind"] == "ert-deftest"}
    helpers = {k: r for k, r in rows.items()
               if r["file"] not in CORE and r["kind"] != "ert-deftest"}
    runtime = trace_index(core, tests, trace)
    callers = defaultdict(set)
    graph = {k: set(row["calls"]) & core.keys() for k, row in core.items()}
    for name, edges in graph.items():
        for child in edges:
            if child != name:
                callers[child].add(name)
    # Only follow named test helpers. Never propagate a test through
    # djot-parse to every function that could possibly be called.
    testing = {k: v["calls"] for k, v in rows.items() if v["file"] not in CORE}
    links = defaultdict(lambda: defaultdict(set))
    for k, test in tests.items():
        if k == "djot-spec-differential":
            continue
        reach = closure(testing, "ert:" + k)
        for name in reach & core.keys():
            links[name]["direct" if name in test["calls"] else "helpers"].add(k)
        for helper in [test] + [helpers[h] for h in reach & helpers.keys()]:
            for name in helper["probes"]:
                links[name]["spies"].add(k)
            for name in helper["refs"]:
                links[name]["references"].add(k)
    for name, row in core.items():
        row["callers"] = sorted(callers[name])
        row["recursive"] = name in closure(graph, name)
        for field in ("direct", "helpers", "spies", "references"):
            row[field] = sorted(links[name][field])
        row["runtime"] = runtime.get(name)
        row["archive"] = []
        row.update(signals(row, core))
    return {"schema": 1, "functions": core, "tests": tests, "test_helpers": helpers,
            "executed": sorted(trace["tests"]) if trace is not None else None,
            "registered_only": sorted(set(trace["tests"]) - tests.keys()) if trace else None}


def archived_sites(core, read_forms):
    """Associate old mutations only when file, owner and unique source line agree."""
    base = "fbf6d31f788205119fc571dda323b21595d0b839"
    archive = ROOT / "docs/history/quality-audit-2"

    def rows(name):
        with (archive / name).open(encoding="utf-8", newline="") as f:
            return {r["id"]: r for r in csv.DictReader(f, delimiter="\t",
                                                       quoting=csv.QUOTE_NONE)}

    records, replay = rows("mutations.tsv"), rows("replay.tsv")
    if records.keys() != replay.keys():
        raise ValueError("mutation and replay identifiers differ")
    unmatched = []
    with tempfile.TemporaryDirectory(prefix="djot-sites-") as tmp:
        for file in sorted({r["file"] for r in records.values()}):
            if file not in CORE:
                raise ValueError(f"unexpected archive file {file}")
            old = subprocess.check_output(["git", "show", f"{base}:{file}"], cwd=ROOT)
            source = Path(tmp) / file
            source.write_bytes(old)
            definitions_at_base = read_forms([str(source)])[0]["forms"]
            original = old.decode().splitlines()
            current = (ROOT / file).read_text(encoding="utf-8").splitlines()
            for ident, entry in records.items():
                if entry["file"] != file:
                    continue
                line = int(entry["line"])
                if original[line - 1].strip() != entry["before"]:
                    raise ValueError(f"wrong historical source for {ident}")
                name = next((form[1] for a, b, form in definitions_at_base
                             if a <= line <= b and form[0] in FUNCTIONS), None)
                row = core.get(name)
                matches = [] if not row or row["file"] != file else [
                    i for i in range(row["line"], row["end"] + 1)
                    if current[i - 1].strip() == entry["before"]]
                if len(matches) != 1:
                    unmatched.append(ident)
                    continue
                row["archive"].append(dict(id=ident, line=matches[0],
                                           initial=entry["result"], final=replay[ident]["final"]))
    return dict(base=base, count=len(records), unmatched=sorted(unmatched))


def summarize(report):
    for file in CORE:
        module = [r for r in report["functions"].values() if r["file"] == file]
        tracked = [r["runtime"] for r in module if r["runtime"] is not None]
        print(f"{file}: {len(module)} definitions, "
              f"{sum(bool(r['direct']) for r in module)} called in test bodies",
              end="")
        if tracked:
            print(f", entries {sum(bool(t['tests']) for t in tracked)}/{len(tracked)}, "
                  f"clauses {sum(t['covered'] for t in tracked)}/"
                  f"{sum(t['branches'] for t in tracked)}", end="")
        print()
        for r in sorted(module, key=rank)[:5]:
            print(f"  {r['name']}  review={len(r['review'])} cost={len(r['cost'])}")
    if report.get("history"):
        hist = report["history"]
        print(f"Archived sites matched: {hist['count'] - len(hist['unmatched'])}/{hist['count']}")
    print("Outside the CI suites:", sum(map(len, report["outside_ci"].values())),
          "ERT forms (inventory only)")
    print(f"Static ERT forms: {len(report['tests'])}. "
          f"Executed: {len(report['executed']) if report['executed'] is not None else 'n/a'}.")


def rank(r):
    return -len(r["review"]), len(r["cost"]), r["name"]


def export(report, dest):
    """Write complete evidence and a sortable per-definition table."""
    dest.mkdir(parents=True, exist_ok=False)
    (dest / "audit.json").write_text(
        json.dumps(report, sort_keys=True, ensure_ascii=False, indent=1) + "\n",
        encoding="utf-8", newline="\n")
    with (dest / "candidates.tsv").open("w", encoding="utf-8", newline="") as stream:
        w = csv.writer(stream, delimiter="\t", lineterminator="\n")
        w.writerow("symbol file line kind review cost callers branches loops writes "
                   "direct helper observed covered sites review_signals cost_signals "
                   "archive direct_tests via_helpers".split())
        for r in sorted(report["functions"].values(), key=rank):
            hit = r["runtime"]
            values = [len(hit["tests"]), hit["covered"], hit["branches"]] if hit else [""] * 3
            w.writerow([r["name"], r["file"], r["line"], r["kind"], len(r["review"]),
                        len(r["cost"]), len(r["callers"]), r["branches"], r["loops"],
                        len(r["writes"]), len(r["direct"]), len(r["helpers"]), *values,
                        ",".join(r["review"]), ",".join(r["cost"]),
                        ",".join(m["id"] for m in r["archive"]),
                        ",".join(r["direct"]), ",".join(r["helpers"])])


def collect(emacs, run_tests, history=False):
    cmd = [emacs, "-Q", "--batch", "-L", ".",
           "--eval", "(setq native-comp-jit-compilation nil)"]
    env = dict(os.environ, PYTHONUTF8="1", DJOT_GUIDE_STRICT="1")

    # Inventory auxiliary replay suites separately; some target historical code.
    other = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "test").rglob("*.el")
                   if p.relative_to(ROOT).as_posix() not in SOURCES)

    def digest():
        return {p: hashlib.sha256((ROOT / p).read_bytes()).hexdigest()
                for p in (*SOURCES, *other)}

    before = digest()
    with tempfile.TemporaryDirectory(prefix="djot-audit-") as tmp:
        path = Path(tmp) / "data.json"

        def invoke(files, *args):
            subprocess.run([*cmd, *args, str(path), *files], cwd=ROOT, env=env,
                           check=True, timeout=900)
            data = json.loads(path.read_bytes())
            path.unlink()
            return data

        def read_forms(files):
            return invoke(files, "-l", "./test/fv-scan.el", "-f", "djot-fv-scan-run")

        forms = read_forms(SOURCES)
        trace = invoke(SOURCES, "-l", "./test/coverage.el", "-l", "./test/fv-trace.el",
                       "-f", "djot-fv-trace-run") if run_tests else None
        result = analyze(forms, trace)
        result["outside_ci"] = {
            doc["file"]: {form[1]: line for line, _, form in doc["forms"]
                          if form[0] == "ert-deftest"}
            for doc in (read_forms(other) if other else [])}
        if history:
            result["history"] = archived_sites(result["functions"], read_forms)
    if before != digest():
        raise RuntimeError("sources changed during audit, rerun")
    result["inputs"] = before
    result["trace_emacs"] = trace["emacs"] if trace else None
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable")
    parser.add_argument("--trace", action="store_true", help="run the offline ERT suite")
    parser.add_argument("--history", action="store_true", help="map archived mutations via Git")
    parser.add_argument("--output", type=Path, help="new directory for JSON and TSV")
    parser.add_argument("--symbol", help="print evidence for one definition")
    args = parser.parse_args()
    if args.output and args.output.exists():
        parser.error("--output must name a new directory")
    report = collect(check.find_emacs(args.emacs), args.trace, args.history)
    if args.symbol and args.symbol not in report["functions"]:
        parser.error(f"unknown definition: {args.symbol}")
    if args.output:
        export(report, args.output)
    if args.symbol:
        print(json.dumps(report["functions"][args.symbol], indent=2, ensure_ascii=False))
    else:
        summarize(report)


if __name__ == "__main__":
    main()
