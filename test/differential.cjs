// SPDX-License-Identifier: MIT
// DJOT_JS points to a local CommonJS build of djot.js.
const djot = require(require("node:path").resolve(process.env.DJOT_JS));
const inputs = new Set();
for (const outer of "*_=+-^~") {
  for (const inner of "*_=+-^~") {
    for (const text of ["b", "一 二", "`*}`", "[x]{.s}", "b\\*"]) {
      const child = "{" + inner + text + inner + "}{.i}";
      inputs.add("{" + outer + "a " + child + " c" + outer + "}{.o}");
    }
  }
}
for (const text of ['[b]{title="{*"}', '[b]{title="*}"}', '<http://x/{*>']) {
  inputs.add("{*a " + text + " c*}");
}
inputs.add('# "Test" and _more_');
inputs.add("{**}");
inputs.add("{*word* more");
inputs.add("{*a {**} c*}");
for (const marker of ["-", "+", "1."]) {
  for (const body of ["plain", "*strong*", "中文", "[x](url)"]) {
    for (const end of ["", "\n\nnew", "\n" + marker + " d"]) {
      inputs.add(marker + " a\n\n  " + body + "\nc" + end);
    }
  }
}
for (const prefix of ["", "!"]) {
  for (const url of ["a[b", "a[b]", "http://[::1]/", "a\\[b]",
                     "http://\\[::1\\]/", "`[`", "a[b](url)", "a(b)c"]) {
    inputs.add(prefix + "[x](" + url + ")");
  }
}
// Exercise each target in the same surrounding contexts for links and images.
const targets = [
  "[a][]", "![a][]", "[a][b]", "[x]{.c}", "[^n]", "[^n][^n]", "[^n][a][]^",
  "a([a][])b", "[a]", "a[b", "a[b]", "a[b](u)", "[a](v(b))", "[a]b][k]",
  "[a][b", "[a][b][c]", "a\\[b\\]", "[^a\\]b]", "[\\*][]", "[a]`[`",
  "*[*", '"["', "[a]{}", "[a]{bad}", "[a]{.c}[^n]", "[[a][]][]", "[a][]*x",
  "a[b] [^n]", "[a][b]([c][])", "[*x*][r]", "[a](u)[^n]", "[a][b](u)",
  '[a]{k="b)"}', "<x:[b]>", "a`)`b", "a`[b`", "a\\[b][x]", "[^n]a\\(b\\)",
  "a[b]c[d][]", "a[b][x][c]", "*a[b]*", "a(b[c][d])e"
];
const contexts = [
  "{}", "[o {} z](v)", "![o {} z](v)", "*a {} b*", "'a {} b'",
  "[{}][r]\n\n[r]: /r", "[{}]{.cl}", "p {}. [x](u)", "{}{.x}", "{}[^n]\n\n[^n]: hi"
];
for (const target of targets) {
  for (const prefix of ["", "!"]) {
    const item = prefix + "[x](" + target + ")";
    for (const context of contexts) inputs.add(context.replace("{}", item));
  }
}
for (const sep of ["/", "...", "'", ":", "!", "&", "，", " + ", "\u00a0"]) {
  inputs.add("# A" + sep + "B\n\n# A/B");
}
for (const text of ["*'x'*", "!'x'", "['x'](u)", '"a [b {*\'c\'*} d]{.s} e"',
                    "^^[ ^_ ^^^e", "*a ** b*", "_[bar_](url)",
                    "'*'![a *x*](img) y*", "'a *''x ![a *b*][r] y' y*",
                    '*[a *b](u)*', '*[a *b* c*](u)*']) {
  inputs.add("p " + text + "\n\n[r]: /r");
}
for (const marker of ["*", "_", "**", "__", "^", "~"]) {
  for (const [open, close] of [["[", "](u)"], ["[", "]{.s}"],
                                ["![", "](img)"], ["[", "][r]"]]) {
    for (const n of [2, 3, 8]) {
      inputs.add((marker + open + "a ").repeat(n) + "x" +
        (close + marker).repeat(n) + "\n\n[r]: /r");
    }
  }
}
for (const n of [2, 4, 12]) {
  inputs.add("*[a _[a ".repeat(n) + "x" + "]{.s}_]{.s}*".repeat(n));
  inputs.add("**[a ".repeat(n) + "x" + "](u)*{.i} z*".repeat(n));
  inputs.add("![".repeat(n) + "x" + "][]".repeat(n) + "\n\n[x]: /doc");
}
for (const marker of ["*", "_", "~", "^"]) {
  for (const suffix of ["]", "](x", "]{x", "][x"]) {
    inputs.add("p [x" + marker + "y" + suffix + "z" + marker);
  }
}
for (const s of ["*a]b* *c*} *d *", "*[a](x*", "*[a](x\\[y*", "*[a](x[y*z",
                 "p x*^{*", "p ax*{*^", "*a[b][](x*", "*a](x*"]) {
  inputs.add(s);
}
// A blank line resets lazy paragraph continuation. Check the same
// tails after open paragraphs, nested text, and non-paragraph blocks.
const noteHeads = [
  "one", "*first*", "[link](url)", "[^other]", "", "---",
  "~~~\n  x\n  ~~~", "|a|", "> q", "- item", "# head", "one\n\n  two",
  "one\n\n  ---", "one\n\n  ~~~\n  y\n  ~~~"
];
const noteTails = [
  "end", " a\nend", "  a\nend", "  a\n\nend", "  *outer*\nend",
  "\nend", "\n x\ny", "\n  two\nend", "# next", "---", "> quote",
  "- next", "~~~\ncode\n~~~", "|x|", "[r]: /url", "[^b]: next",
  "[other](u)", "[^b]", "{.x}\nend"
];
for (const head of noteHeads) {
  for (const tail of noteTails) inputs.add("t[^a]\n\n[^a]: " + head + "\n" + tail);
}
for (const source of [
  "![x[^b]](u) [^a] [^a] [^m]\n\n[^a]: A[^b]\nmore\n\n[^b]: B[^a]",
  "x[^a]\n\n[^a]: ![foo[^b]](u) [^c]\n\n[^b]: hidden\n[^c]: shown",
  "t[^a][^b]\n\n[^a]: x\n\n  [^b]: child\nmore",
  "t[^a]\n\n[^a]: first\n\n[^a]: second",
  "t[^a] [^b]\n\n[^a]: first\n[^b]: second",
  "x[^a[b]c]", "x[^a\\[b]\n\n[^a\\[b]: note", "x[^a[b"
]) inputs.add(source);
// Crossing delimiters, delayed label suffixes and open verbatim spans.
for (const { source } of require("./fixtures/inline-boundaries.json")) inputs.add(source);
process.stdout.write(JSON.stringify(Array.from(inputs, source =>
  [source, djot.renderHTML(djot.parse(source))])));
