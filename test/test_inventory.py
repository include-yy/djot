# SPDX-License-Identifier: MIT
"""Keep the three test and benchmark catalogs in sync with the checkout."""

from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
ROW = re.compile(r"^\| ([^|]+) \| (?:完整可复现|部分可复现|仅保留研究结论) \|", re.M)


class Inventory(unittest.TestCase):
    def test_each_file_has_one_owner(self):
        names = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
             "--", "test", "bench"], cwd=ROOT
        ).decode("utf-8").split("\0")
        expected = [name for name in names
                    if name and "__pycache__" not in Path(name).parts]
        listed = []
        for folder in ("test", "test/corpus", "bench"):
            text = (ROOT / folder / "README.md").read_text(encoding="utf-8")
            for column in ROW.findall(text):
                # The evidence table also links to reports outside the catalog.
                for path in re.findall(r"\[([^\]]+)\]\(\1\)", column):
                    listed.append(f"{folder}/{path}")
        self.assertCountEqual(listed, expected)
