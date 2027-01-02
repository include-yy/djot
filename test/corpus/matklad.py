# SPDX-License-Identifier: MIT
"""Check the pinned matklad blog without keeping article text in the project."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

import check

MANIFEST = check.HERE / "matklad.json"
CACHE = check.ROOT / "scratch" / "matklad.git"


def documents(repo, manifest):
    """Read committed bytes, ignoring the checkout, local edits and autocrlf."""
    archive = subprocess.check_output(
        ["git", "-C", repo, "archive", manifest["commit"], "content/*.dj"])
    with tarfile.open(fileobj=io.BytesIO(archive)) as files:
        docs = {entry.name: files.extractfile(entry).read().decode("utf-8")
                for entry in files if entry.isfile() and entry.name.endswith(".dj")}
    docs = dict(sorted(docs.items()))
    if docs.keys() != manifest["html_sha256"].keys():
        raise ValueError("Unexpected set of matklad documents")
    check.verify(check.compact(docs), manifest["source_sha256"], "matklad sources")
    return docs


def compare(names, html, manifest, reference=False):
    """Allow the exact known output or a fix. Reject drift in either group."""
    if len(html) != len(names):
        raise ValueError("Incomplete HTML results")
    known = {} if reference else manifest["known_elisp_sha256"]
    differences = []
    for name, output in zip(names, html):
        digest = hashlib.sha256(output.encode()).hexdigest()
        if digest == manifest["html_sha256"][name]:
            continue
        if digest != known.get(name):
            raise ValueError(f"Unexpected HTML for {name}: {digest}")
        differences.append(name)
    return differences


def run(emacs, docs, bench):
    """Compile and run the current sources outside the checkout."""
    files = ("djot", "djot-html", "djot-incremental",
             "djot-mode-base", "djot-mode-outline", "djot-mode-nav",
             "djot-mode-edit", "djot-mode-blocks", "djot-mode",
             "test/djot-tests", "test/djot-mode-tests",
             "test/djot-mode-font-lock-tests", "test/djot-mode-outline-tests",
             "test/djot-mode-nav-tests", "test/djot-mode-edit-tests",
             "test/djot-mode-blocks-tests",
             "bench/bench-scaling", "test/corpus/matklad")
    with tempfile.TemporaryDirectory(prefix="djot-blog-") as tmp:
        work = Path(tmp)
        sources = []
        for name in files:
            source = check.ROOT / (name + ".el")
            (work / source.name).write_bytes(source.read_bytes())
            sources.append(source.name)
        cmd = [emacs, "-Q", "--batch", "-L", ".", "--eval",
               "(setq native-comp-jit-compilation nil)"]
        # Only the child processes need an isolated Lisp search path.
        env = os.environ.copy()
        env.pop("EMACSLOADPATH", None)
        subprocess.run([*cmd, "--eval",
                        "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", *sources], cwd=work, env=env, check=True)
        (work / "input.json").write_bytes(check.compact(list(docs.items())))
        loads = [arg for name in sources for arg in ("-l", "./" + name + "c")]
        subprocess.run([*cmd, *loads, "-f", "djot-matklad-check",
                        "input.json", "html.json", *(["bench"] if bench else [])],
                       cwd=work, env=env, check=True)
        return json.loads((work / "html.json").read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--repo", type=Path, help="local Git repository with the commit")
    source.add_argument("--fetch", action="store_true", help="fetch the pinned commit")
    parser.add_argument("--emacs", help="Emacs executable, as in check.py")
    parser.add_argument("--js", help="also verify digests with local djot.js 0.3.2")
    parser.add_argument("--bench", action="store_true", help="measure editing costs")
    args = parser.parse_args()
    manifest = json.loads(MANIFEST.read_bytes())
    if args.fetch:
        if not CACHE.exists():
            subprocess.run(["git", "init", "--bare", CACHE], check=True)
        subprocess.run(["git", "--git-dir", CACHE, "fetch", "--no-tags", "--depth=1",
                        manifest["repository"], manifest["commit"] + ":refs/heads/blog"],
                       check=True)
    repo = args.repo or CACHE
    if not repo.is_dir():
        parser.error("first use --fetch or pass an existing repository with --repo")
    docs = documents(repo, manifest)
    print(f"matklad {manifest['commit']}: {len(docs)} documents", flush=True)
    if args.js:
        reference = subprocess.check_output(
            ["node", check.HERE / "reference.cjs", args.js],
            input=check.compact(list(docs.values())))
        compare(docs, json.loads(reference), manifest, reference=True)
        print(f"Verified djot.js {manifest['djot.js']} reference digests", flush=True)
    html = run(check.find_emacs(args.emacs), docs, args.bench)
    differences = compare(docs, html, manifest)
    print(f"Matched {len(docs) - len(differences)}/{len(docs)} HTML fragments")
    for name in differences:
        print(f"Known difference: {name}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"matklad check failed: {error}")
