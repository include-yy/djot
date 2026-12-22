# SPDX-License-Identifier: MIT
"""Reproduce the 1fab2fd comparison or measure the current parser and renderer."""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import zlib

from generate import corpus_bytes

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BASELINE = "1fab2fd8ba8a6856aaa8e14f1667385dd3ab3634"
REFERENCE = HERE / "reference.json.gz"
# SHA-256 of the uncompressed UTF-8 JSON arrays, in corpus order.
JS_HTML = "9d3872656544a3fe2fb0724efaae8a72953339ac66fa6d686b3bdb8677260dfd"
EL_HTML = "1c38fa13ad46119a87db385efb3ee3fc1a2b2d7c2fd5c9276f55e9bdf7ad6e76"
DIFF_IDS = "1ef1670fc1edacee17a10793109d8345b4f06ac52fb173985eb1a48611e316ed"


def verify(data, expected, name):
    digest = hashlib.sha256(data).hexdigest()
    if digest != expected:
        raise ValueError(f"{name} SHA-256 is {digest}, expected {expected}")


def compact(values):
    return json.dumps(values, ensure_ascii=False, separators=(",", ":")).encode()


def reference(data, rebuild):
    if rebuild:
        raw = subprocess.check_output(
            ["node", HERE / "reference.cjs", rebuild], input=data
        )
    else:
        raw = gzip.decompress(REFERENCE.read_bytes())
    verify(raw, JS_HTML, "djot.js output")
    if rebuild:
        REFERENCE.write_bytes(gzip.compress(raw, compresslevel=9, mtime=0))
    return json.loads(raw)


def find_emacs(explicit):
    """Respect the command line and environment before local defaults."""
    command = explicit or os.environ.get("EMACS") or shutil.which("emacs")
    if command:
        return command
    if (ROOT / ".git").exists() and shutil.which("git"):
        result = subprocess.run(
            ["git", "config", "--local", "--get", "djot.emacs"],
            cwd=ROOT, capture_output=True, encoding="utf-8",
        )
        if result.returncode == 0:
            path = Path(result.stdout.rstrip("\r\n"))
            if not path.is_absolute() or not path.is_file():
                raise ValueError(f"Invalid local djot.emacs path: {path}")
            return str(path)
    raise ValueError("Emacs not found. Use --emacs, EMACS, PATH or local djot.emacs.")


def git_source(revision):
    """Resolve a revision once, without changing the index or checkout."""
    commit = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options",
         revision + "^{commit}"], cwd=ROOT
    ).decode("ascii").strip()
    return commit, subprocess.check_output(
        ["git", "show", f"{commit}:djot.el"], cwd=ROOT
    )


def git_html_source(commit):
    """Return djot-html.el bytes at COMMIT, or None for pre-split commits."""
    res = subprocess.run(
        ["git", "show", f"{commit}:djot-html.el"],
        cwd=ROOT, capture_output=True,
    )
    return res.stdout if res.returncode == 0 else None


def current_sources():
    """Read the matching parser and renderer from the working tree."""
    return (ROOT / "djot.el").read_bytes(), (ROOT / "djot-html.el").read_bytes()


def git_sources(revision):
    """Pair a parser with its own renderer, including single-file revisions."""
    commit, parser = git_source(revision)
    return commit, (parser, git_html_source(commit))


def render(data, emacs, source_bytes, html_bytes=None):
    """Load the supplied sources only. Pre-split parsers already include HTML."""
    with tempfile.TemporaryDirectory(prefix="djot-corpus-") as directory:
        work = Path(directory)
        source = work / "djot.el"
        source.write_bytes(source_bytes)
        cmd = [emacs, "-Q", "--batch", "-L", work, "-l", source]
        if html_bytes is not None:
            html_source = work / "djot-html.el"
            html_source.write_bytes(html_bytes)
            cmd.extend(["-l", html_source])
        inputs, output = work / "docs.json", work / "html.json"
        inputs.write_bytes(data)
        # Explicit .el paths prevent stale bytecode from changing the result.
        subprocess.run([
            *cmd, "-l", HERE / "render.el",
            "-f", "djot-corpus-render", inputs, output,
        ], check=True)
        return json.loads(output.read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable (overrides EMACS, "
                        "PATH and local Git setting djot.emacs)")
    parser.add_argument("--baseline", action="store_true",
                        help="read 1fab2fd from Git and verify exact outputs")
    parser.add_argument("--rebuild-reference", metavar="DJOT_JS",
                        help="regenerate the snapshot from a local CommonJS build")
    args = parser.parse_args()
    emacs = find_emacs(args.emacs)
    data = corpus_bytes()
    docs = json.loads(data)
    expected = reference(data, args.rebuild_reference)
    sources = git_sources(BASELINE)[1] if args.baseline else current_sources()
    actual = render(data, emacs, *sources)
    if len(actual) != len(docs) or len(expected) != len(docs):
        raise ValueError("Renderer output count differs from input count")
    different = [i for i, (a, b) in enumerate(zip(actual, expected), 1) if a != b]
    print(f"Inputs: {len(docs)} ({len(set(docs))} distinct)")
    print(f"Matches: {len(docs) - len(different)}")
    distinct = len({docs[i - 1] for i in different})
    print(f"Differences: {len(different)} ({distinct} distinct)")
    if args.baseline:
        verify(compact(actual), EL_HTML, "1fab2fd HTML")
        verify(compact(different), DIFF_IDS, "1fab2fd difference IDs")
        print("Verified 1fab2fd HTML and difference IDs.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, EOFError, ValueError, zlib.error, subprocess.CalledProcessError) as error:
        sys.exit(f"Corpus check failed: {error}")
