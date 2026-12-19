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
| [Inline syntax](djot/doc/syntax.md#inline-syntax) | [`djot--push-inlines`](../djot.el#L4533) | [`djot-test-alternating-inline-markers`](../test/djot-tests.el#L130) | [regression](djot.js/test/regression.test) | — | 检查子区间退出时的栈恢复 |
| [Precedence](djot/doc/syntax.md#precedence) | [`djot--inline-pairs`](../djot.el#L4066) | [`djot-test-inline-pair-invalidation`](../test/djot-tests.el#L1023) | [emphasis](djot.js/test/emphasis.test) | [1–8](djot/doc/syntax.html#L301) | 按闭合次序淘汰内部未完成的开头，残缺属性仍需复核 |
| [Ordinary text](djot/doc/syntax.md#ordinary-text) | [`djot--flush-text`](../djot.el#L3489) | [`djot-test-plain-inline-boundaries`](../test/djot-tests.el#L899) | [escapes](djot.js/test/escapes.test) | — | 比较 ASCII 转义和普通文字片段 |
| [Link](djot/doc/syntax.md#link) | [`djot--label-suffix`](../djot.el#L3680) | [`djot-test-destination-labels`](../test/djot-tests.el#L224) | [links_and_images](djot.js/test/links_and_images.test) | [9–13](djot/doc/syntax.html#L417) | 检查目标内的标签、嵌套括号与脚注事件 |
| [Image](djot/doc/syntax.md#image) | [`djot--push-image`](../djot-html.el#L167) | [`djot-test-nested-label-ownership`](../test/djot-tests.el#L270) | [links_and_images](djot.js/test/links_and_images.test) | [14](djot/doc/syntax.html#L484) | 已知差异，jotdown 与 djot.js 对描述中的配对引号处理不同 |
| [Autolink](djot/doc/syntax.md#autolink) | [`djot--match-autolink`](../djot.el#L3353) | [`djot-test-local-autolinks`](../test/djot-tests.el#L1128) | [links_and_images](djot.js/test/links_and_images.test) | [15](djot/doc/syntax.html#L507) | 起止符必须在同一行内区间 |
| [Verbatim](djot/doc/syntax.md#verbatim) | [`djot--read-verbatim`](../djot.el#L3274) | [`djot-test-plain-inline-boundaries`](../test/djot-tests.el#L899) | [verbatim](djot.js/test/verbatim.test) | [16–18](djot/doc/syntax.html#L525) | 核对等宽反引号及未闭合情况 |
| [Emphasis/strong](djot/doc/syntax.md#emphasisstrong) | [`djot--open-run`](../djot.el#L3769) | [`djot-test-delimiter-runs`](../test/djot-tests.el#L1002) | [emphasis](djot.js/test/emphasis.test) | [19–22](djot/doc/syntax.html#L565) | 检查连续开头及错开闭合 |
| [Highlighted](djot/doc/syntax.md#highlighted) | [`djot--delimiter-events`](../djot.el#L3739) | [`djot-test-braced-delimiter-attributes`](../test/djot-tests.el#L841) | [insert_delete_mark](djot.js/test/insert_delete_mark.test) | [23](djot/doc/syntax.html#L619) | 检查 mark 和相邻属性 |
| [Super/subscript](djot/doc/syntax.md#supersubscript) | [`djot--inline-pairs`](../djot.el#L4066) | [`djot-test-nested-braced-delimiters`](../test/djot-tests.el#L95) | [super_subscript](djot.js/test/super_subscript.test) | [24–25](djot/doc/syntax.html#L632) | 检查普通与显式上下标 |
| [Insert/delete](djot/doc/syntax.md#insertdelete) | [`djot--inline-pairs`](../djot.el#L4066) | [`djot-test-nested-braced-delimiters`](../test/djot-tests.el#L95) | [insert_delete_mark](djot.js/test/insert_delete_mark.test) | [26](djot/doc/syntax.html#L656) | 检查同类显式标记嵌套 |
| [Smart punctuation](djot/doc/syntax.md#smart-punctuation) | [`djot--quote-event`](../djot.el#L4139) | [`djot-test-crossing-quote-boundaries`](../test/djot-tests.el#L857) | [smart](djot.js/test/smart.test) | [27–31](djot/doc/syntax.html#L671) | 检查引号提前闭合及未配对撇号 |
| [Math](djot/doc/syntax.md#math) | [`djot--read-math`](../djot.el#L3319) | [`djot-test-math-backtick-boundaries`](../test/djot-tests.el#L828) | [math](djot.js/test/math.test) | [32](djot/doc/syntax.html#L733) | 区分行内和展示数学 |
| [Footnote reference](djot/doc/syntax.md#footnote-reference) | [`djot--push-note-reference`](../djot-html.el#L134) | [`djot-test-note-reference-attrs`](../test/djot-tests.el#L369) | [footnotes](djot.js/test/footnotes.test) | [33](djot/doc/syntax.html#L750) | 检查每次引用的属性、生成的回链 ID 和用户 ID |
| [Line break](djot/doc/syntax.md#line-break) | [`djot--hardbreak-end`](../djot.el#L3373) | [`djot-test-escaped-final-space`](../test/djot-tests.el#L1444) | [escapes](djot.js/test/escapes.test) | [34](djot/doc/syntax.html#L778) | 检查物理换行、文件结尾与转义空格 |
| [Comment](djot/doc/syntax.md#comment) | [`djot--parse-attrs-at`](../djot.el#L429) | [`djot-test-inline-attribute-recovery`](../test/djot-tests.el#L354) | [attributes](djot.js/test/attributes.test) | [35–36](djot/doc/syntax.html#L796) | 检查注释结束位置及失败候选中的符号与标签 |
| [Symbols](djot/doc/syntax.md#symbols) | [`djot--symbol-close`](../djot.el#L3407) | [`djot-test-spec-symbols`](../test/djot-tests.el#L2206) | [symb](djot.js/test/symb.test) | [37](djot/doc/syntax.html#L823) | 上游仅有 AST 样例，本地 ERT 另验事件与 HTML |
| [Raw inline](djot/doc/syntax.md#raw-inline) | [`djot--raw-format-end`](../djot.el#L3265) | [`djot-test-inlines-and-math`](../test/djot-tests.el#L813) | [raw](djot.js/test/raw.test) | [38](djot/doc/syntax.html#L837) | 检查格式名和原始 HTML |
| [Span](djot/doc/syntax.md#span) | [`djot--label-start`](../djot.el#L3704) | [`djot-test-inline-attribute-ownership`](../test/djot-tests.el#L338) | [spans](djot.js/test/spans.test) | [39](djot/doc/syntax.html#L853) | 只有有效属性确认 span，显式标记另行配对 |
| [Inline attributes](djot/doc/syntax.md#inline-attributes) | [`djot--attach-trailing-attrs`](../djot.el#L3453) | [`djot-test-attribute-text-fragments`](../test/djot-tests.el#L324) | [attributes](djot.js/test/attributes.test) | [40–42](djot/doc/syntax.html#L883) | 核对转义、注释和最后一个单词的属性归属 |

## 块级语法

| 规范原文 | 代码入口 | 本地 ERT | 功能样本 | 指南编号 | 核对重点 |
|---|---|---|---|---|---|
| [Block syntax](djot/doc/syntax.md#block-syntax) | [`djot--block-parse`](../djot.el#L2734) | [`djot-test-block-batches`](../test/djot-tests.el#L1516) | [regression](djot.js/test/regression.test) | — | 检查完整块的读取和批次边界 |
| [Paragraph](djot/doc/syntax.md#paragraph) | [`djot--push-paragraph-slices`](../djot.el#L2877) | [`djot-test-paragraph-definition-boundaries`](../test/djot-tests.el#L720) | [para](djot.js/test/para.test) | — | 检查段落中的定义形文字和前向引用 |
| [Heading](djot/doc/syntax.md#heading) | [`djot--heading-bounds`](../djot.el#L650) | [`djot-test-heading-footnote-labels`](../test/djot-tests.el#L55) | [headings](djot.js/test/headings.test) | [43–45](djot/doc/syntax.html#L946) | 检查多行标题、脚注与 ID |
| [Block quote](djot/doc/syntax.md#block-quote) | [`djot--quote-content-start`](../djot.el#L728) | [`djot-test-quote-prefixes`](../test/djot-tests.el#L609) | [block_quote](djot.js/test/block_quote.test) | [46–47](djot/doc/syntax.html#L1004) | 检查显式前缀和惰性续行 |
| [List item](djot/doc/syntax.md#list-item) | [`djot--pass1-open-list-item`](../djot.el#L2052) | [`djot-test-list-second-paragraph`](../test/djot-tests.el#L87) | [lists](djot.js/test/lists.test) | [48–49](djot/doc/syntax.html#L1048) | 检查第二段续行及离开列表的条件 |
| [Task list item](djot/doc/syntax.md#task-list-item) | [`djot--list-marker-match`](../djot.el#L864) | [`djot-test-lists`](../test/djot-tests.el#L530) | [task_lists](djot.js/test/task_lists.test) | — | 检查选中与未选中两种状态 |
| [Definition list item](djot/doc/syntax.md#definition-list-item) | [`djot--pass1-start-def-body`](../djot.el#L1711) | [`djot-test-lists`](../test/djot-tests.el#L530) | [definition_lists](djot.js/test/definition_lists.test) | [50](djot/doc/syntax.html#L1195) | 检查词条和释义边界 |
| [List](djot/doc/syntax.md#list) | [`djot--pass1-list-compatible-p`](../djot.el#L2080) | [`djot-test-indented-list-prefixes`](../test/djot-tests.el#L576) | [lists](djot.js/test/lists.test) | [51–55](djot/doc/syntax.html#L1219) | 检查松紧列表及多层共享缩进 |
| [Code block](djot/doc/syntax.md#code-block) | [`djot--emit-code-ir`](../djot.el#L2895) | [`djot-test-code-block-bodies`](../test/djot-tests.el#L792) | [code_blocks](djot.js/test/code_blocks.test) | [56–57](djot/doc/syntax.html#L1356) | 检查缩进、空行及未闭合围栏 |
| [Thematic break](djot/doc/syntax.md#thematic-break) | [`djot--thematic-break-p`](../djot.el#L642) | [`djot-test-spec-thematic-break`](../test/djot-tests.el#L2239) | [thematic_breaks](djot.js/test/thematic_breaks.test) | [58](djot/doc/syntax.html#L1402) | 检查与列表起始标记的竞争 |
| [Raw block](djot/doc/syntax.md#raw-block) | [`djot--emit-code-ir`](../djot.el#L2895) | [`djot-test-spec-raw-content`](../test/djot-tests.el#L2231) | [raw](djot.js/test/raw.test) | [59](djot/doc/syntax.html#L1423) | 检查 HTML 格式直出及其他格式跳过 |
| [Div](djot/doc/syntax.md#div) | [`djot--cstack-matching-div`](../djot.el#L1349) | [`djot-test-div-bounds`](../test/djot-tests.el#L646) | [fenced_divs](djot.js/test/fenced_divs.test) | [60](djot/doc/syntax.html#L1450) | 检查嵌套围栏和父级结束行 |
| [Pipe table](djot/doc/syntax.md#pipe-table) | [`djot--emit-table-ir`](../djot.el#L2973) | [`djot-test-caption-ownership`](../test/djot-tests.el#L703) | [tables](djot.js/test/tables.test) | [61–66](djot/doc/syntax.html#L1472) | 题注归属、多个标题行和列对齐 |
| [Reference link definition](djot/doc/syntax.md#reference-link-definition) | [`djot--link-def-match`](../djot.el#L1126) | [`djot-test-redefined-links`](../test/djot-tests.el#L495) | [links_and_images](djot.js/test/links_and_images.test) | [67–69](djot/doc/syntax.html#L1616) | 核对前向引用、续行网址及同名显式定义的覆盖顺序 |
| [Footnote](djot/doc/syntax.md#footnote) | [`djot--footnote-def-match`](../djot.el#L1151) | [`djot-test-footnote-lazy-continuations`](../test/djot-tests.el#L1206) | [footnotes](djot.js/test/footnotes.test) | [70–71](djot/doc/syntax.html#L1666) | 检查惰性续行、空行后的缩进及块边界 |
| [Block attributes](djot/doc/syntax.md#block-attributes) | [`djot--try-block-attrs-src`](../djot.el#L1461) | [`djot-test-multiline-attribute-state`](../test/djot-tests.el#L435) | [attributes](djot.js/test/attributes.test) | [72](djot/doc/syntax.html#L1732) | 检查多行属性和目标块 |
| [Links to headings](djot/doc/syntax.md#links-to-headings) | [`djot--emit-heading-ir`](../djot.el#L2923) | [`djot-test-headings-and-forward-refs`](../test/djot-tests.el#L46) | [headings](djot.js/test/headings.test) | [73–74](djot/doc/syntax.html#L1761) | 检查隐式链接和重复 ID |

## 输出与资源边界

| 规范原文 | 代码入口 | 本地 ERT | 功能样本 | 指南编号 | 核对重点 |
|---|---|---|---|---|---|
| [Security](djot/doc/syntax.md#security) | [`djot--insert-html`](../djot-html.el#L632) | [`djot-test-dense-html-escapes`](../test/djot-tests.el#L1574) | — | — | 输出边界，普通文本转义，原始 HTML 允许直出 |
| [Nesting limits](djot/doc/syntax.md#nesting-limits) | [`djot--pass1-process-line`](../djot.el#L2572) | [`djot-test-deep-block-containers`](../test/djot-tests.el#L2292) | — | — | 单遍开放容器栈与扁平 IR，测试覆盖指定深度 |

## 怎样解释结果

- [自维护补漏规范（Djot Clarified Profile）](clarifications.zh-CN.md)按主题编号收口上游规范模糊区、多实现分歧与刻意保留项，由 [clarifications/](clarifications/) 下的可执行 `.test` 套件与 `spec/links.py` 机检锁死。
- [整篇文档复核](../docs/history/origins/stage-one.zh-CN.md#整篇文档)另行比较七份快照原文和四份 Djot 输入，区分标题属性归属、多行属性值和非 ASCII ID。
- [文件结束与实际换行](../docs/compatibility.zh-CN.md#文件结束与实际换行)说明末尾反斜杠、空格和制表符的处理。
- [目标中的转义与标签](../docs/compatibility.zh-CN.md#目标中的转义与标签)说明哪些方括号可以留在链接与图片目标中，以及哪些内容参与隐式引用查找。
- [属性恢复与脚注锚点](../docs/compatibility.zh-CN.md#属性恢复与脚注锚点)说明失败属性中的符号、脚注属性及 ID 冲突的取舍。
- `[a]{*b*}` 当前保留方括号并输出后面的强调。djot.js 0.3.2 会先识别 span，后续属性解析失败时可能撤销。相关情形要一起审查。
- [第 66 例](djot/doc/syntax.html#L1598) 的 `^ caption` 没有前置表格，与上游一致，事件和 HTML 均为空。编辑器保留题注的源码范围。
- [第 71 例](djot/doc/syntax.html#L1700) 中脚注两段的续行省略了缩进。两段现均在脚注内。另见[脚注边界与引用顺序](../docs/architecture.zh-CN.md#脚注边界与引用顺序)。
- jotdown 的 `images.test` 第 3 例保留图片描述中的排版引号，`tables.test` 第 2 例允许对齐分隔符前有空格。两处均按 djot.js 处理，详见[块结构复核](../docs/compatibility.zh-CN.md#块结构复核)。
- 上游 [AST 样例](djot.js/test/symb.test)、[源码位置样例](djot.js/test/sourcepos.test)和[过滤器样例](djot.js/test/filters.test)原样保留。这里的 HTML 测试不验证 JavaScript AST、位置或 Lua 过滤器。
- HTML 片段可能包含原始标签、属性和链接。展示不受信任的输入前，调用方需按目标环境清理输出。深层嵌套的测试用例也不构成对任意输入深度的保证。

变更实现后运行 `python3 spec/links.py`。若只有行号变动，用 `--refresh` 更新。
遇到章节增删或符号改名时，先审查映射再更新，详见[升级流程](README.md#升级流程)。
