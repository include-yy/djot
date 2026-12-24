# SPDX-License-Identifier: MIT
"""Keep the vectors for djot-fv-model.el in step with the Lean definitions.

Run this file with --write to regenerate them. Set LEAN to the executable
unless it is on PATH. The digest check in the unit test needs no Lean.
"""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import fv_mutations as fm

LEAN_DIR = fm.ROOT / "test/lean"
FIXTURE = fm.ROOT / "test/fixtures/lean-vectors.json"
MODELS = ("AttrCache", "IntervalIndex")


def digest(folder=LEAN_DIR):
    """Hash the model definitions and the generator, not proofs or comments."""
    parts = []
    for name in (*MODELS, "Vectors"):
        text = (folder / f"{name}.lean").read_text(encoding="utf-8")
        for decl in fm.parse_lean_declarations(text):
            if (decl.kind == "definition" and decl.name
                    and not text.startswith("#", decl.start_char)):
                code = fm._lean_code(text[decl.start_char:decl.end_char])
                parts.append(" ".join(code.split()))
    return hashlib.sha256("\n".join(parts).encode("utf-8")).hexdigest()


def generate(folder=LEAN_DIR):
    """Compile the models to a temporary directory and run the generator."""
    lean = fm.find_lean(None)
    if not lean:
        sys.exit("Lean not found. Set LEAN to the 4.22.0 executable.")
    with tempfile.TemporaryDirectory() as temp:
        env = dict(os.environ, LEAN_PATH=temp)
        for name in MODELS:
            subprocess.run([lean, "-o", Path(temp) / f"{name}.olean", f"{name}.lean"],
                           cwd=folder, env=env, stdout=subprocess.DEVNULL, check=True)
        out = subprocess.run([lean, "-DwarningAsError=true", "--run", "Vectors.lean"],
                             cwd=folder, env=env, capture_output=True, check=True)
    data = json.loads(out.stdout)
    rows = {key: ",\n".join(json.dumps(row, separators=(",", ":")) for row in data[key])
            for key in ("stacks", "index")}
    return (f'{{"digest":"{digest(folder)}",\n"stacks":[\n{rows["stacks"]}],\n'
            f'"index":[\n{rows["index"]}]}}\n')


class VectorTests(unittest.TestCase):
    def test_fixture_matches_definitions(self):
        self.assertEqual(
            json.loads(FIXTURE.read_bytes())["digest"], digest(),
            "Lean definitions changed. Compare them with the Elisp, then run "
            "python -B test/test_fv_vectors.py --write")

    @unittest.skipUnless(os.getenv("DJOT_FV8_TEST_LEAN") == "1",
                         "enable real Lean with DJOT_FV8_TEST_LEAN=1")
    def test_regenerated_fixture_is_identical(self):
        self.assertEqual(FIXTURE.read_bytes().decode("utf-8"), generate())


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        FIXTURE.write_bytes(generate().encode("utf-8"))
    else:
        unittest.main()
