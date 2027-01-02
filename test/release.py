# SPDX-License-Identifier: MIT
"""Build a local package.el tar and test it in an isolated Emacs home."""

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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "test/corpus"))
import check


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emacs", help="Emacs executable, as in test/ci.py")
    parser.add_argument("--output", type=Path, default=ROOT / "scratch/release",
                        help="output directory (existing tar files are never replaced)")
    args = parser.parse_args()
    emacs = check.find_emacs(args.emacs)
    subprocess.run([sys.executable, "-B", ROOT / "spec/snapshot.py"], check=True)
    version = json.loads((ROOT / "spec/versions.json").read_bytes())["djot.el"]
    name = f"djot-{version}"
    target = args.output / (name + ".tar")
    if target.exists():
        sys.exit(f"{target} exists. Choose a different --output directory.")

    with tempfile.TemporaryDirectory(prefix="djot-package-") as temp:
        work = Path(temp)
        env = dict(os.environ, HOME=temp, DJOT_PACKAGE=name)
        command = [emacs, "-Q", "--batch", "-l", ROOT / "test/djot-package.el"]
        # Derive the descriptor from the same bytes that will be installed.
        files = ("djot.el", "djot-html.el", "djot-incremental.el",
                 "djot-mode-base.el", "djot-mode-outline.el",
                 "djot-mode-nav.el", "djot-mode-edit.el",
                 "djot-mode-blocks.el", "djot-mode.el", "LICENSE")
        for file in files:
            (work / file).write_bytes((ROOT / file).read_bytes())
        # No package-generated autoloads exist in the bare source directory.
        subprocess.run([*command, "-L", work, "-f", "djot-package-check-source"],
                       cwd=work, env=env, check=True)
        subprocess.run([*command, "-f", "djot-package-describe"], cwd=work,
                       env=env, check=True)
        archive = work / target.name
        with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as tar:
            for file in ("djot-pkg.el", *files):
                data = (work / file).read_bytes()
                if file == "djot-pkg.el":
                    # Emacs 30 warns about its own generated header.
                    header = b";;; djot-pkg.el  -*- lexical-binding: t; no-byte-compile: t -*-\n"
                    data = header + data.split(b"\n", 1)[1]
                info = tarfile.TarInfo(f"{name}/{file}")
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))

        # No process has the checkout or the loose sources on load-path.
        home = work / "home"
        home.mkdir()
        subprocess.run([*command, "-f", "djot-package-install", archive],
                       cwd=home, env=env, check=True)
        for entry in ("djot-package-check", "djot-package-check-mode"):
            subprocess.run([*command, "-f", entry], cwd=home, env=env, check=True)
        data = archive.read_bytes()
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as output:
            output.write(data)
        print(f"{hashlib.sha256(data).hexdigest()}  {target}")


if __name__ == "__main__":
    main()
