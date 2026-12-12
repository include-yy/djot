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
// The same suffix may start a block or continue the open paragraph.
// Keep source endings intact, especially when a fence reaches EOF.
const blockHeads = [
  "plain", "*lead*", "[a](u)", "- item", "1. item", "-", "- |a|",
  "- ~~~\n  code\n  ~~~", "- item\n\n  ---", "- item\n\n  ~~~\n  foo\n  ~~~",
  "> text", ">", "> ---", "> |a|", "> ~~~\n> code\n> ~~~", "> ~~~\n> code",
  "~~~\ncode\n~~~", "|a|", "|a|\n^ cap", "^ orphan", "---", "[^a]: note"
];
const blockTails = [
  "next", "  continued", "\nnext", "# head", "---", "> quote", "- next",
  "~~~\ncode\n~~~", "|b|", "[r]: /u\n\n[r][]", "[^a]: body\n\n[^a]",
  "[other](u)", "{.x}\nend", "^ caption", "*plain*", "  [r]: /u\n\n[r][]"
];
for (const head of blockHeads) {
  for (const tail of blockTails) inputs.add(head + "\n" + tail);
}
for (const source of [
  "^", "^word", "^ ", "^\tcaption", "p\n^ caption", "^ ignored[^n]\n\n[^n]: note",
  "|x|\n^ cap\n\n^ replacement", "|x|\n^ a\n\n{.s}\n^ b", "|x|\n^ \n\nend",
  "|x|\n^ a\n\n{.c}\nx", "|x|\n^ a\n^ b", "| :-: |\n|a|",
  "|a|b|\n|:-|-:|\n|c|d|\n|-:|:-:|\n|e|f|", "|a|b|\n|:-|\n|x|y|",
  "> [r]: /u\n\n[r][]", "> text\n> [r]: /u\n\n[r][]", "> [^n]: hi\n\n[^n]",
  "::: box\ntext\n~~~\n:::\nafter", "::: box\ntext\n::: y\nmore\n:::\nafter",
  "::: box\n# H\n:::\n\n[H][]", "::: box\n^ cap\n:::\nnext",
  "p\n# H\n\n[H][]", "p\n{#hi}\n\n# hi", "p\n~~~\n\n[r]: /u\n\n[r][]",
  "- a\n\n\ttext", "  - a\n- b", "- ~~~\n  a\n\n  b\n  ~~~\nnext",
  "  ~~~\n\t\tx\n  ~~~", "~~~ =html\n<p>a</p>", "~~~ =html\n<p>a</p>\n",
  "~~~\nx", "~~~\nx\n", "- ~~~\n  x", "[^a]\n\n[^a]: ~~~\n  x",
  "# H\n^ cap", "# H\n|a|", "# H\n- item", "# H\n[r]: /u\n\n[r][]",
  "[r]:/url\n\n[r][]", "[r]: /u\n\tmore\n\n[r][]", "[r]: /u\n  - b\n\n[r][]"
]) inputs.add(source);
// Stage review: whole-document and block differences reduced to one rule.
for (const source of [
  "[x][]\n\n[x]: /one\n\n[x]: /two", "{.old}\n[x]: /one\n\n[x]: /two\n\n[x][]",
  "[x]: /one\n\n> [x]: /two\n\n[x][]", "[x]: /one\n\n- [x]: /two\n\n[x][]",
  '> {key="bar\n>    a\\$bim"}\n> ou', 'x{title="a\nb"}',
  '{\n attr="long\n value\n spanning\n multiple\n lines"\n }\n> a',
  "{.class}\n{#id}\n{attr=value}\n# heading", "{.blue}\n# H",
  "::: box\n{.blue #id}\n# H\n:::"
]) inputs.add(source);
for (const body of [
  "[^n]: note\n  ~~~", "- item\n  ~~~", "[^n]: note\n  ::: inner",
  "- item\n  ::: inner", "[^n]: ~~~\n  :::\n  ~~~", "- ~~~\n  :::\n  ~~~"
]) inputs.add("::: box\n" + body + "\n:::\nafter");
// Crossing delimiters, delayed label suffixes and open verbatim spans.
for (const { source } of require("./fixtures/inline-boundaries.json")) inputs.add(source);
process.stdout.write(JSON.stringify(Array.from(inputs, source =>
  [source, djot.renderHTML(djot.parse(source))])));
