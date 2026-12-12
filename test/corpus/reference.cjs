// SPDX-License-Identifier: MIT
// Snapshot builds read one array. The reducer sends one array per line.
const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const djot = require(resolve(process.argv[2]));
if (djot.version !== "0.3.2") {
  throw new Error("Expected djot.js 0.3.2, got " + djot.version);
}
const mode = process.argv[3];
function render(data) {
  const docs = JSON.parse(data);
  return JSON.stringify(docs.map(s => {
    if (mode === "--events") {
      // This corpus uses only BMP characters. Our consumers index code points.
      if (s.length !== Array.from(s).length) throw new Error("Non-BMP source");
      return Array.from(djot.parseEvents(s),
        e => [e.annot, e.startpos, e.endpos + 1]);
    }
    try {
      return djot.renderHTML(djot.parse(s));
    } catch (error) {
      // A rejected deletion is not evidence of an HTML difference.
      // Never tolerate errors when creating or checking the reference.
      if (mode !== "--stream" && mode !== "--candidates") throw error;
      return {error: String(error.message)};
    }
  }));
}

if (mode === "--stream") {
  const lines = require("node:readline").createInterface({input: process.stdin});
  lines.on("line", line => process.stdout.write(render(line) + "\n"));
} else {
  process.stdout.write(render(readFileSync(0, "utf8")));
}
