# SPDX-License-Identifier: MIT
"""Check vendored Djot sources offline or prepare a separate candidate."""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

SPEC = Path(__file__).resolve().parent
DOCS = ("LICENSE", "README.md", "Makefile", "changelog.md", "doc/syntax.md",
        "doc/syntax.html", "doc/syntax.css", "doc/code-examples.lua",
        "doc/quickstart-for-markdown-users.md", "doc/cheatsheet.md")
JS = ("djot-schema.json", "LICENSE", "README.md", "CHANGELOG.md")
EXAMPLE = re.compile(r"^(`{3,})([^`\n]*)\n(.*?)^\1$", re.M | re.S)


def implementation_version():
    source = (SPEC.parent / "djot.el").read_text(encoding="utf-8")
    header = re.search(r"^;; Version: (\S+)", source, re.M)
    if not header:
        raise ValueError("Missing Version header in djot.el")
    return header[1]


def guide_count(directory):
    """Count example containers, independently of the ERT pair extractor."""
    page = (directory / "doc/syntax.html").read_text(encoding="utf-8")
    count = page.count('<div class="example">')
    if not count:
        raise ValueError("No syntax guide examples found")
    return count


def example_counts(directory):
    counts = Counter()
    for path in sorted(directory.glob("*.test")):
        for example in EXAMPLE.finditer(path.read_text(encoding="utf-8")):
            flag = example[2].strip()
            if flag:
                kind = {"a": "ast", "ap": "source_positions"}.get(flag)
                if not kind:
                    raise ValueError(f"Review new flag {flag!r} in {path}")
            elif path.name == "filters.test":
                kind = "filters"
            else:
                kind = "html"
            counts[kind] += 1
    if not counts["html"]:
        raise ValueError(f"No HTML examples in {directory}")
    return dict(sorted(counts.items()))


def hashes(directory):
    files = {}
    for path in directory.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Unexpected symbolic link: {path}")
        if path.is_file():
            name = path.relative_to(directory).as_posix()
            files[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    # Sort POSIX names, independent of the host filesystem case rules.
    return dict(sorted(files.items()))


def check(root):
    pinned = json.loads((root / "versions.json").read_text(encoding="utf-8"))
    if pinned["djot.el"] != implementation_version():
        raise ValueError("djot.el version differs from spec/versions.json")
    for name, required in (("djot", DOCS), ("djot.js", JS)):
        meta = pinned[name]
        if meta["repository"] != f"https://github.com/jgm/{name}":
            raise ValueError(f"Unexpected repository for {name}")
        if not re.fullmatch("[0-9a-f]{40}", meta["commit"]):
            raise ValueError(f"{name}: expected a full Git commit ID")
        expected = meta["sha256"]
        actual = hashes(root / name)
        for path in sorted(set(expected) | set(actual) | set(required)):
            if path not in actual:
                raise ValueError(f"Missing {name}/{path}")
            if path not in expected:
                raise ValueError(f"Unlisted {name}/{path}")
            if actual[path] != expected[path]:
                raise ValueError(f"SHA-256 mismatch for {name}/{path}")
        print(f"{name} {meta['commit'][:7]}: verified {len(actual)} files")
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:[-+].+)?", pinned["djot.js"]["version"]):
        raise ValueError("Expected the djot.js package version")
    json.loads((root / "djot.js" / "djot-schema.json").read_bytes())
    guide = guide_count(root / "djot")
    specs = len(list((root / "djot.js" / "src").glob("*.spec.ts")))
    if guide != pinned["djot"]["guide_examples"]:
        raise ValueError(f"Guide example count differs: {guide}")
    if not specs or specs != pinned["djot.js"]["spec_files"]:
        raise ValueError(f"TypeScript test file count differs: {specs}")
    print(f"Guide: {guide} examples. TypeScript: {specs} test files.")
    counts = example_counts(root / "djot.js" / "test")
    if counts != pinned["djot.js"]["examples"]:
        raise ValueError(f"Example counts differ: {counts}")
    print(f"djot.el {pinned['djot.el']} / djot.js {pinned['djot.js']['version']}: {counts}")


def export_tree(repo, name, dest):
    """Read immutable blobs from HEAD, ignoring checkout line endings."""
    def git(*args):
        return subprocess.check_output(["git", "-C", repo, *args])

    commit = git("rev-parse", "--verify", "HEAD^{commit}").decode().strip()
    meta = {"repository": f"https://github.com/jgm/{name}", "commit": commit}

    def blob(path):
        return git("cat-file", "blob", f"{commit}:{path}")

    paths = list(DOCS if name == "djot" else JS)
    if name == "djot.js":
        package = json.loads(blob("package.json"))
        if package["name"] != "@djot/djot":
            raise ValueError(f"Unexpected package in {repo}")
        meta["version"] = package["version"]
        # Reject unfamiliar paths instead of silently missing nested specs.
        files = git("ls-tree", "-rz", "--name-only", commit).decode().split("\0")
        for path in files:
            if path.endswith((".test", ".spec.ts")):
                if not re.fullmatch(r"(test/[\w.-]+\.test|src/[\w.-]+\.spec\.ts)", path):
                    raise ValueError(f"Review unexpected test path: {path}")
                paths.append(path)
    for relative in paths:
        path = dest / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(blob(relative))
    if name == "djot":
        meta["guide_examples"] = guide_count(dest)
    else:
        meta["examples"] = example_counts(dest / "test")
        meta["spec_files"] = len(list((dest / "src").glob("*.spec.ts")))
    meta["sha256"] = hashes(dest)
    return meta


def prepare(djot, js, dest):
    # Never overwrite the working snapshot or an earlier candidate.
    dest.mkdir()
    data = {
        "djot.el": implementation_version(),
        "djot": export_tree(djot, "djot", dest / "djot"),
        "djot.js": export_tree(js, "djot.js", dest / "djot.js"),
    }
    (dest / "versions.json").write_bytes((json.dumps(data, indent=2) + "\n").encode())
    check(dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", nargs=3, type=Path,
                        metavar=("DJOT", "DJOT_JS", "NEW_DIR"),
                        help="export HEAD of two local upstream Git repositories")
    args = parser.parse_args()
    try:
        if args.prepare:
            prepare(*args.prepare)
        else:
            check(SPEC)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Snapshot check failed: {exc}")
