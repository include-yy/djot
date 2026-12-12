// SPDX-License-Identifier: MIT
// Called only when rebuilding the frozen reference, with the corpus on stdin.
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const djot = require(resolve(process.argv[2]));
if (djot.version !== "0.3.2") {
  throw new Error("Expected djot.js 0.3.2, got " + djot.version);
}
const docs = JSON.parse(readFileSync(0, "utf8"));
process.stdout.write(JSON.stringify(docs.map(s => djot.renderHTML(djot.parse(s)))));
