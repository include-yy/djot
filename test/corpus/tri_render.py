# SPDX-License-Identifier: MIT
"""Build the S1 references from pinned Git objects in an isolated directory."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile

import check
from compat import JOTDOWN

DJOT_JS = "e495774859f6a6a2e21311ece3cdff03b044b379"
DEFAULT_REFS = check.ROOT / "scratch/ref"
# Bound the time and memory of every renderer process.
BATCH = 5000
JOBS = min(6, os.cpu_count() or 1)


def batches(docs):
    return [docs[i:i + BATCH] for i in range(0, len(docs), BATCH)]


def extract(repo, revision, dest):
    data = subprocess.check_output([
        "git", "-C", repo, "archive", "--format=zip", revision, "src",
    ])
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        archive.extractall(dest)


def build_js(repo, compiler, work):
    extract(repo, DJOT_JS, work)
    # Compile the library entry and its imports only. No CLI or @types/node.
    subprocess.run([
        "node", compiler.resolve(), "src/index.ts", "--outDir", "lib",
        "--target", "es2016", "--module", "commonjs", "--strict",
        "--esModuleInterop", "--lib", "es2019,dom", "--typeRoots", "empty-types",
    ], cwd=work, check=True)
    return work / "lib/index.js"


def build_rust(repo, work):
    extract(repo, JOTDOWN, work)
    lib = work / "libjotdown.rlib"
    exe = work / ("render.exe" if sys.platform == "win32" else "render")
    subprocess.run([
        "rustc", "--edition=2021", "--crate-name=jotdown", "--crate-type=lib",
        "--cfg", 'feature="html"', "--cfg", 'feature="deterministic"',
        "src/lib.rs", "-o", lib,
    ], cwd=work, check=True)
    subprocess.run([
        "rustc", "--edition=2021", check.HERE / "tri_render.rs",
        "--extern", f"jotdown={lib}", "-o", exe,
    ], cwd=work, check=True)
    return exe


def render_rust(exe, docs):
    request = io.BytesIO()
    for doc in docs:
        raw = doc.encode()
        request.write(f"{len(raw)}\n".encode())
        request.write(raw)
    output = subprocess.check_output([exe], input=request.getvalue(), timeout=180)
    stream = io.BytesIO(output)
    rows = []
    for _ in docs:
        status, size = stream.readline().decode("ascii").split()
        data = stream.read(int(size))
        if status not in ("OK", "ERR") or len(data) != int(size):
            raise ValueError("Invalid jotdown response")
        rows.append((status, data.decode()))
    if stream.read(1):
        raise ValueError("Extra jotdown response")
    return rows


def prepare(args, work):
    """Snapshot the workspace once so all reduction rounds use the same code."""
    tsc = Path("node_modules/typescript/bin/tsc")
    compiler = args.tsc or DEFAULT_REFS / tsc
    if not args.tsc and not compiler.is_file():
        compiler = args.djot_js / tsc
    if not compiler.is_file():
        raise ValueError(f"Missing {compiler}. See test/corpus/tri_diff.md")
    js = build_js(args.djot_js, compiler, work / "js")
    rust = build_rust(args.jotdown, work / "rust")
    emacs = check.find_emacs(args.emacs)
    if Path(emacs).is_file():
        emacs = str(Path(emacs).resolve())
    cmd = [emacs, "-Q", "--batch", "-L", work,
           "--eval", "(setq native-comp-jit-compilation nil)"]
    sources = [work / name for name in ("djot.el", "djot-html.el")]
    hashes = {}
    for path in sources:
        data = (check.ROOT / path.name).read_bytes()
        path.write_bytes(data)
        hashes[path.name] = hashlib.sha256(data).hexdigest()
    if args.compiled:
        subprocess.run([*cmd, "--eval", "(setq byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", *sources], cwd=work, check=True)
        sources = [path.with_suffix(".elc") for path in sources]

    def render_batch(index, docs):
        inputs, output = work / f"in-{index}.json", work / f"out-{index}.json"
        # One process per batch. communicate drains stdout during writes,
        # even when both the request and the response exceed pipe capacity.
        data = check.compact(docs)
        raw = subprocess.check_output(
            ["node", check.HERE / "reference.cjs", js, "--candidates"],
            input=data, timeout=180)
        javascript = [("OK", row) if isinstance(row, str) else ("ERR", row["error"])
                      for row in json.loads(raw)]
        jotdown = render_rust(rust, docs)
        inputs.write_bytes(data)
        output.unlink(missing_ok=True)
        subprocess.run([
            *cmd, "-l", sources[0], "-l", sources[1],
            "-l", check.HERE / "tri-render.el", "-f", "djot-tri-render", inputs, output,
        ], cwd=work, check=True, timeout=180)
        elisp = json.loads(output.read_bytes())
        return list(zip(map(tuple, elisp), javascript, jotdown, strict=True))

    def render(docs):
        parts = batches(docs)
        with ThreadPoolExecutor(JOBS) as pool:
            return [row for rows in pool.map(render_batch, range(len(parts)), parts)
                    for row in rows]

    return render, hashes
