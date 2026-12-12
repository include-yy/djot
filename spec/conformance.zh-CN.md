# Djot 章节、实现与测试对应表

按[上游语法参考](djot/doc/syntax.md)的原文顺序列出全部二级及以下章节。
[版本清单](versions.json)记录本次检出对应的实现版本和上游提交。
每行给出一个优先阅读的代码入口、一项本地测试和相关的上游样例。
“指南编号”链接到 [syntax.html](djot/doc/syntax.html) 中该节的第一组示例，按文档顺序从 1 编号。
横线表示已发布 HTML 在这一节没有独立示例。Markdown 与 HTML 的内容并非完全同步。
[TypeScript 测试移植清单](typescript-tests.zh-CN.md)单独记录实现层测试。
同一函数可能承担多条规则，每个测试只验证部分行为。没有标记已知差异的行仍需审查。

在当前检出中，点击符号可以跳到定义行。用 Emacs 的 `M-x imenu` 也可按名称定位。
指定单项 ERT 时，在仓库根目录运行下列命令。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/djot-tests.el --eval "(ert-run-tests-batch-and-exit 'djot-test-spec-symbols)"
```

## 行内语法

| 规范原文 | 代码入口 | 本地 ERT | 功能样本 | 指南编号 | 核对重点 |
|---|---|---|---|---|---|
| [Inline syntax](djot/doc/syntax.md#inline-syntax) | [`djot--push-inlines`](../djot.el#L3043) | [`djot-test-alternating-inline-markers`](../test/djot-tests.el#L110) | [regression](djot.js/test/regression.test) | — | 检查子区间退出时的栈恢复 |
| [Precedence](djot/doc/syntax.md#precedence) | [`djot--find-simple-delim-close`](../djot.el#L2483) | [`djot-test-crossing-explicit-markers`](../test/djot-tests.el#L552) | [emphasis](djot.js/test/emphasis.test) | [1–8](djot/doc/syntax.html#L301) | 已知差异，复杂交叉配对仍需逐类核对 |
| [Ordinary text](djot/doc/syntax.md#ordinary-text) | [`djot--flush-text`](../djot.el#L2702) | [`djot-test-plain-inline-boundaries`](../test/djot-tests.el#L573) | [escapes](djot.js/test/escapes.test) | — | 比较 ASCII 转义和普通文字片段 |
| [Link](djot/doc/syntax.md#link) | [`djot--label-suffix`](../djot.el#L2934) | [`djot-test-label-scope`](../test/djot-tests.el#L561) | [links_and_images](djot.js/test/links_and_images.test) | [9–13](djot/doc/syntax.html#L417) | 检查直接链接、隐式引用和未完成后缀 |
| [Image](djot/doc/syntax.md#image) | [`djot--insert-image`](../djot.el#L3659) | [`djot-test-image-string-content`](../test/djot-tests.el#L870) | [links_and_images](djot.js/test/links_and_images.test) | [14](djot/doc/syntax.html#L484) | 已知差异，jotdown 与 djot.js 对描述中的配对引号处理不同 |
| [Autolink](djot/doc/syntax.md#autolink) | [`djot--match-autolink`](../djot.el#L2256) | [`djot-test-local-autolinks`](../test/djot-tests.el#L767) | [links_and_images](djot.js/test/links_and_images.test) | [15](djot/doc/syntax.html#L507) | 起止符必须在同一行内区间 |
| [Verbatim](djot/doc/syntax.md#verbatim) | [`djot--read-verbatim`](../djot.el#L2898) | [`djot-test-plain-inline-boundaries`](../test/djot-tests.el#L573) | [verbatim](djot.js/test/verbatim.test) | [16–18](djot/doc/syntax.html#L525) | 核对等宽反引号及未闭合情况 |
| [Emphasis/strong](djot/doc/syntax.md#emphasisstrong) | [`djot--open-run`](../djot.el#L2984) | [`djot-test-delimiter-runs`](../test/djot-tests.el#L676) | [emphasis](djot.js/test/emphasis.test) | [19–22](djot/doc/syntax.html#L565) | 检查连续开头及错开闭合 |
| [Highlighted](djot/doc/syntax.md#highlighted) | [`djot--delimiter-events`](../djot.el#L2270) | [`djot-test-braced-delimiter-attributes`](../test/djot-tests.el#L520) | [insert_delete_mark](djot.js/test/insert_delete_mark.test) | [23](djot/doc/syntax.html#L619) | 检查 mark 和相邻属性 |
| [Super/subscript](djot/doc/syntax.md#supersubscript) | [`djot--find-simple-delim-close`](../djot.el#L2483) | [`djot-test-nested-braced-delimiters`](../test/djot-tests.el#L75) | [super_subscript](djot.js/test/super_subscript.test) | [24–25](djot/doc/syntax.html#L632) | 检查普通与显式上下标 |
| [Insert/delete](djot/doc/syntax.md#insertdelete) | [`djot--find-braced-delim-close`](../djot.el#L2303) | [`djot-test-nested-braced-delimiters`](../test/djot-tests.el#L75) | [insert_delete_mark](djot.js/test/insert_delete_mark.test) | [26](djot/doc/syntax.html#L656) | 检查同类显式标记嵌套 |
| [Smart punctuation](djot/doc/syntax.md#smart-punctuation) | [`djot--push-quote`](../djot.el#L2839) | [`djot-test-crossing-quote-boundaries`](../test/djot-tests.el#L531) | [smart](djot.js/test/smart.test) | [27–31](djot/doc/syntax.html#L671) | 检查引号提前闭合及未配对撇号 |
| [Math](djot/doc/syntax.md#math) | [`djot--read-math`](../djot.el#L3009) | [`djot-test-math-backtick-boundaries`](../test/djot-tests.el#L507) | [math](djot.js/test/math.test) | [32](djot/doc/syntax.html#L733) | 区分行内和展示数学 |
| [Footnote reference](djot/doc/syntax.md#footnote-reference) | [`djot--record-footnote-ref`](../djot.el#L3470) | [`djot-test-image-note-numbering`](../test/djot-tests.el#L845) | [footnotes](djot.js/test/footnotes.test) | [33](djot/doc/syntax.html#L750) | 已知差异，引用处的附加属性仍需核对 |
| [Line break](djot/doc/syntax.md#line-break) | [`djot--hardbreak-end`](../djot.el#L3000) | [`djot-test-spec-line-breaks`](../test/djot-tests.el#L1424) | [escapes](djot.js/test/escapes.test) | [34](djot/doc/syntax.html#L778) | 检查软换行、硬换行及不换行空格 |
| [Comment](djot/doc/syntax.md#comment) | [`djot--parse-attrs-at`](../djot.el#L299) | [`djot-test-spec-comments`](../test/djot-tests.el#L1433) | [attributes](djot.js/test/attributes.test) | [35–36](djot/doc/syntax.html#L796) | 检查跨行注释两边的空格 |
| [Symbols](djot/doc/syntax.md#symbols) | [`djot--symbol-close`](../djot.el#L3036) | [`djot-test-spec-symbols`](../test/djot-tests.el#L1413) | [symb](djot.js/test/symb.test) | [37](djot/doc/syntax.html#L823) | 上游仅有 AST 样例，本地 ERT 另验事件与 HTML |
| [Raw inline](djot/doc/syntax.md#raw-inline) | [`djot--raw-format-end`](../djot.el#L2889) | [`djot-test-inlines-and-math`](../test/djot-tests.el#L492) | [raw](djot.js/test/raw.test) | [38](djot/doc/syntax.html#L837) | 检查格式名和原始 HTML |
| [Span](djot/doc/syntax.md#span) | [`djot--label-start`](../djot.el#L2957) | [`djot-test-balanced-inline-pairs`](../test/djot-tests.el#L714) | [spans](djot.js/test/spans.test) | [39](djot/doc/syntax.html#L853) | 已知差异，后接显式定界符时见下文 |
| [Inline attributes](djot/doc/syntax.md#inline-attributes) | [`djot--attach-trailing-attrs`](../djot.el#L2660) | [`djot-test-attribute-text-fragments`](../test/djot-tests.el#L242) | [attributes](djot.js/test/attributes.test) | [40–42](djot/doc/syntax.html#L883) | 核对转义、注释和最后一个单词的属性归属 |

## 块级语法

| 规范原文 | 代码入口 | 本地 ERT | 功能样本 | 指南编号 | 核对重点 |
|---|---|---|---|---|---|
| [Block syntax](djot/doc/syntax.md#block-syntax) | [`djot--parse-block-batch`](../djot.el#L1440) | [`djot-test-block-batches`](../test/djot-tests.el#L989) | [regression](djot.js/test/regression.test) | — | 检查完整块的读取和批次边界 |
| [Paragraph](djot/doc/syntax.md#paragraph) | [`djot--push-paragraph`](../djot.el#L1346) | [`djot-test-paragraph-separators`](../test/djot-tests.el#L976) | [para](djot.js/test/para.test) | — | 检查空白分隔及连续行 |
| [Heading](djot/doc/syntax.md#heading) | [`djot--read-heading`](../djot.el#L1074) | [`djot-test-heading-footnote-labels`](../test/djot-tests.el#L35) | [headings](djot.js/test/headings.test) | [43–45](djot/doc/syntax.html#L946) | 检查多行标题、脚注与 ID |
| [Block quote](djot/doc/syntax.md#block-quote) | [`djot--quote-continuation-line`](../djot.el#L1422) | [`djot-test-quote-prefixes`](../test/djot-tests.el#L377) | [block_quote](djot.js/test/block_quote.test) | [46–47](djot/doc/syntax.html#L1004) | 检查显式前缀和惰性续行 |
| [List item](djot/doc/syntax.md#list-item) | [`djot--parse-list`](../djot.el#L1885) | [`djot-test-list-second-paragraph`](../test/djot-tests.el#L67) | [lists](djot.js/test/lists.test) | [48–49](djot/doc/syntax.html#L1048) | 检查第二段续行及离开列表的条件 |
| [Task list item](djot/doc/syntax.md#task-list-item) | [`djot--list-marker-match`](../djot.el#L705) | [`djot-test-lists`](../test/djot-tests.el#L307) | [task_lists](djot.js/test/task_lists.test) | — | 检查选中与未选中两种状态 |
| [Definition list item](djot/doc/syntax.md#definition-list-item) | [`djot--push-definition-item`](../djot.el#L1818) | [`djot-test-lists`](../test/djot-tests.el#L307) | [definition_lists](djot.js/test/definition_lists.test) | [50](djot/doc/syntax.html#L1195) | 检查词条和释义边界 |
| [List](djot/doc/syntax.md#list) | [`djot--push-list`](../djot.el#L1868) | [`djot-test-indented-list-prefixes`](../test/djot-tests.el#L348) | [lists](djot.js/test/lists.test) | [51–55](djot/doc/syntax.html#L1219) | 检查松紧列表及多层共享缩进 |
| [Code block](djot/doc/syntax.md#code-block) | [`djot--push-code-block`](../djot.el#L1356) | [`djot-test-code-block-bodies`](../test/djot-tests.el#L480) | [code_blocks](djot.js/test/code_blocks.test) | [56–57](djot/doc/syntax.html#L1356) | 检查缩进、空行及未闭合围栏 |
| [Thematic break](djot/doc/syntax.md#thematic-break) | [`djot--thematic-break-p`](../djot.el#L449) | [`djot-test-spec-thematic-break`](../test/djot-tests.el#L1446) | [thematic_breaks](djot.js/test/thematic_breaks.test) | [58](djot/doc/syntax.html#L1402) | 检查与列表起始标记的竞争 |
| [Raw block](djot/doc/syntax.md#raw-block) | [`djot--push-code-block`](../djot.el#L1356) | [`djot-test-spec-raw-content`](../test/djot-tests.el#L1438) | [raw](djot.js/test/raw.test) | [59](djot/doc/syntax.html#L1423) | 检查 HTML 格式直出及其他格式跳过 |
| [Div](djot/doc/syntax.md#div) | [`djot--scan-div`](../djot.el#L1306) | [`djot-test-div-bounds`](../test/djot-tests.el#L412) | [fenced_divs](djot.js/test/fenced_divs.test) | [60](djot/doc/syntax.html#L1450) | 检查嵌套围栏和父级结束行 |
| [Pipe table](djot/doc/syntax.md#pipe-table) | [`djot--parse-table`](../djot.el#L2009) | [`djot-test-tables`](../test/djot-tests.el#L455) | [tables](djot.js/test/tables.test) | [61–66](djot/doc/syntax.html#L1472) | 已知差异，孤立题注及对齐行空格见下文 |
| [Reference link definition](djot/doc/syntax.md#reference-link-definition) | [`djot--prescan-link`](../djot.el#L1102) | [`djot-test-line-endings-and-link-continuations`](../test/djot-tests.el#L215) | [links_and_images](djot.js/test/links_and_images.test) | [67–69](djot/doc/syntax.html#L1616) | 核对前向引用和续行网址 |
| [Footnote](djot/doc/syntax.md#footnote) | [`djot--next-footnote`](../djot.el#L3424) | [`djot-test-nested-footnote-order`](../test/djot-tests.el#L935) | [footnotes](djot.js/test/footnotes.test) | [70–71](djot/doc/syntax.html#L1666) | 已知差异，第 71 例的脚注惰性续行，另查嵌套引用顺序 |
| [Block attributes](djot/doc/syntax.md#block-attributes) | [`djot--try-block-attrs`](../djot.el#L1233) | [`djot-test-multiline-attribute-state`](../test/djot-tests.el#L274) | [attributes](djot.js/test/attributes.test) | [72](djot/doc/syntax.html#L1732) | 检查多行属性和目标块 |
| [Links to headings](djot/doc/syntax.md#links-to-headings) | [`djot--push-heading`](../djot.el#L1382) | [`djot-test-headings-and-forward-refs`](../test/djot-tests.el#L26) | [headings](djot.js/test/headings.test) | [73–74](djot/doc/syntax.html#L1761) | 检查隐式链接和重复 ID |

## 输出与资源边界

| 规范原文 | 代码入口 | 本地 ERT | 功能样本 | 指南编号 | 核对重点 |
|---|---|---|---|---|---|
| [Security](djot/doc/syntax.md#security) | [`djot--insert-html`](../djot.el#L3715) | [`djot-test-dense-html-escapes`](../test/djot-tests.el#L1051) | — | — | 输出边界，普通文本转义，原始 HTML 允许直出 |
| [Nesting limits](djot/doc/syntax.md#nesting-limits) | [`djot--push-container-chain`](../djot.el#L1704) | [`djot-test-deep-list-prefixes`](../test/djot-tests.el#L367) | — | — | 实现边界，测试覆盖指定深度，复杂容器仍可能递归 |

## 怎样解释结果

- `[a]{*b*}` 当前保留方括号并输出后面的强调。djot.js 0.3.2 会先识别 span，后续属性解析失败时可能撤销。相关情形要一起审查。
- [第 66 例](djot/doc/syntax.html#L1598) 的 `^ caption` 没有前置表格，本实现保留段落文本，上游 HTML 为空。
- [第 71 例](djot/doc/syntax.html#L1700) 中脚注两段的续行省略了缩进。本实现提前结束脚注，把后续文字放在正文。对照 `djot--prescan-footnote` 和[已知差异记录](../test/fixtures/guide-differences.json)。
- jotdown 的 `images.test` 第 3 例保留图片描述中的排版引号，`tables.test` 第 2 例允许对齐分隔符前有空格。两处都需要区分参考实现差异和规范要求。
- 上游 [AST 样例](djot.js/test/symb.test)、[源码位置样例](djot.js/test/sourcepos.test)和[过滤器样例](djot.js/test/filters.test)原样保留。这里的 HTML 测试不验证 JavaScript AST、位置或 Lua 过滤器。
- HTML 片段可能包含原始标签、属性和链接。展示不受信任的输入前，调用方需按目标环境清理输出。深层嵌套的测试用例也不构成对任意输入深度的保证。

变更实现后运行 `python3 spec/links.py`。若只有行号变动，用 `--refresh` 更新。
遇到章节增删或符号改名时，先审查映射再更新，详见[升级流程](README.md#升级流程)。
