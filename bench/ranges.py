# SPDX-License-Identifier: MIT
"""Benchmark optional source ranges on a private copy of the 4.1 parser."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check

BASE = "111a029f3563194b1b245aa571a356a1b2115e3e"


def instrument(source):
    """Keep the original reader and compile a second one with three probes."""
    start = source.index("(defun djot--push-inlines ")
    end = source.index(";;;; Pull Parser API", start)
    reader = source[start:end].replace("(defun djot--push-inlines ",
                                       "(defun djot-ranges--probe ", 1)
    # The fixture has no compressed delimiter runs or deferred references.
    # Record only confirmed openers, before jumping into the child slice.
    for anchor, bounds in (
        ("(cond\n                      (plain", "i resume next close"),
        ("(unless opener", "i resume start close"),
        ("(setq child (vector (+ i 2) braced-close",
         "i (or (cdr attr-res) next) (+ i 2) braced-close"),
    ):
        if reader.count(anchor) != 1:
            raise ValueError(f"Unexpected reader at {anchor!r}")
        reader = reader.replace(anchor, "(when djot-ranges--record\n"
                                f"  (funcall djot-ranges--record {bounds}"
                                " (car events)))\n" + anchor)
    return (source[:end] + "(defvar djot-ranges--record nil)\n" +
            reader + source[end:])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable as in test/corpus/check.py")
    parser.add_argument("--output", type=Path, required=True, help="new CSV file")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("choose a new output path")
    emacs = check.find_emacs(args.emacs)
    _, core = check.git_source(BASE)
    with tempfile.TemporaryDirectory(prefix="djot-ranges-") as temp:
        work = Path(temp)
        (work / "djot.el").write_bytes(instrument(core.decode()).encode())
        for path in ("djot-incremental.el", "bench/bench-scaling.el"):
            (work / Path(path).name).write_bytes(subprocess.check_output(
                ["git", "show", f"{BASE}:{path}"], cwd=ROOT))
        driver = Path(__file__).with_name("bench-ranges.el")
        (work / driver.name).write_bytes(driver.read_bytes())
        files = ["djot", "djot-incremental", "bench-scaling", "bench-ranges"]
        cmd = [emacs, "-Q", "--batch", "-L", work, "--eval",
               "(setq native-comp-jit-compilation nil)"]
        subprocess.run([*cmd, "--eval",
                        "(setq byte-compile-warnings t byte-compile-error-on-warn t)",
                        "-f", "batch-byte-compile", *(f"{f}.el" for f in files)],
                       cwd=work, check=True)
        loads = [arg for f in files for arg in ("-l", work / f"{f}.elc")]
        result = subprocess.run([*cmd, *loads, "-f", "djot-ranges-run"],
                                cwd=ROOT, check=True, stdout=subprocess.PIPE)
        args.output.parent.mkdir(exist_ok=True, parents=True)
        with args.output.open("xb") as output:
            output.write(result.stdout.replace(b"\r\n", b"\n"))


if __name__ == "__main__":
    main()
