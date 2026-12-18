# djot.el 维护者架构指南

按语法章节定位实现和测试时，先看[章节对应表](../spec/conformance.zh-CN.md)。
当前实现的规范版本和上游升级方法见[规范快照](../spec/README.md)。
选择读取接口或评估优化时，参阅[时间与空间复杂度](complexity.zh-CN.md)。

从一个症状定位代码时，先看事件，再看 HTML。用同一份输入分别调用
`djot-parse` 和 `djot-render-html`。如果事件已经错位，先检查块边界和行内配对。
如果只有 HTML 不符合预期，先看渲染器怎样消费这些事件。

| 要排查的现象 | 从这里读起 | 相关测试 |
|---|---|---|
| 标题 ID 或前向链接错误 | `djot--block-parse`、`djot--emit-heading-ir` | `djot-test-heading-punctuation` |
| 列表续行掉到外面 | `djot--pass1-open-list-item`、`djot--pass1-try-open-list` | `djot-test-indented-list-prefixes` |
| 引号、强调穿过标签边界 | `djot--inline-pairs`、`djot--pop-through` | `djot-test-crossing-quote-boundaries`、`djot-test-label-scope` |
| 图片描述或隐式引用丢字 | `djot--label-piece`、`djot--finish-reference`、`djot--push-image` | `djot-test-nested-implicit-labels` |
| 脚注顺序不一致 | `djot--record-footnote-ref`、`djot--next-footnote` | `djot-test-nested-footnote-order`、`djot-test-image-note-numbering` |
| 只在编辑之后出错 | `djot--edit-before`、`djot--edit-after`、`djot--edit-refresh` | `djot-test-incremental-local-edits`、`djot-test-block-index-edits` |
| 选区或模式切换异常 | `djot--current-block`、`djot--mode-cleanup` | `djot-mode-test-mark-and-narrow`、`djot-mode-test-switch`、`djot-mode-test-kill` |

核心解析器见 [djot.el](../djot.el)，HTML 渲染与交互命令见 [djot-html.el](../djot-html.el)，
编辑缓存见 [djot-incremental.el](../djot-incremental.el)，主模式见 [djot-mode.el](../djot-mode.el)。
在 Emacs 中用 `M-x imenu` 跳转到符号。公开调用约定见 [README](../README.md#public-api)。

## 一份输入的三条读取路径

```mermaid
flowchart TD
    S["源码字符串"] --> P["切行与预扫描"]
    P --> B["块读取器"]
    B --> I["行内读取器"]
    I --> E["逆序累积事件"]
    B --> E
    E --> A["全量解析 · 正文整体反转"]
    E --> Q["Pull · 每次补一个完整块"]
    E --> H["HTML · 按批补充完整块"]
    A --> L["文档顺序的事件列表"]
    Q --> N["逐个返回事件"]
    H --> R["HTML 渲染器"]
    L --> R
```

`djot-parser-create` 先切行并扫描整篇文档，收集定义、预留 ID、记录围栏和标题的位置。
因此即使调用者只要第一条事件，仍有一次全局扫描。按需执行的是后面的块读取。

- `djot-parse` 一次收集正文，然后按引用顺序追加脚注。
- `djot-parser-next` 在队列为空时补充一个块。跳过空行和定义后才可能取得首条事件。
- `djot-render-html` 直接消费解析器。`djot--html-batch-lines` 的目标是 32 行。
  批次会读完已开始的块，所以一个长列表可以超过 32 行。

`djot--make-parser` 的私有向量保存队列、行索引、上下文、章节栈、阶段和脚注状态。
阶段依次是 `blocks → footnotes → done`。正文结束时先关闭章节。
读脚注正文也可能发现新引用，必须等候选队列耗尽才能结束。

**事件所有权。** 构造批次时用 `push` 逆序累积，交给消费者前再恢复文档顺序。
共享的事件常量和已返回的快照都应视为只读。当前批次要补写元数据时，替换私有
链表节点的 `car`。直接改一个共享的 `(start strong nil)` 会影响其他位置。

### 从 Pull 交给 HTML

`djot-parser-next` 交付的是只读事件，解析器自身是可推进的游标。`djot-events-to-html`
接收完整列表时不会修改它，接收解析器时会从当前位置读到 EOF。比如读掉 `# Title` 的
`start section` 和 `start heading` 后，剩余 HTML 为 `Title</h1>\n</section>\n`。
重新开始渲染需要新解析器或完整事件列表。

渲染器需要知道已打开的标题级别、列表标签、表头单元格、脚注编号和紧凑列表项深度。
第 8 号槽只保存部分已读批次的表头，队列仍由第 1 号槽指向。最后一条事件交付时清空第 8 号槽。
只有中途切换才由 `djot--html-resume` 回看当前批次的已读前缀。图片在开始事件处输出，
切换时若已进入图片描述，就跳过余下描述及其中嵌套的图片。跨批次的 section 和脚注区有
固定的结束标签，不需要保留更早的批次。

`djot--insert-html` 接管解析器的队列后，用局部游标逐条消费事件。`close-stack` 只存结束时
还需要的数据。标题和脚注项分别压入级别和编号，列表和单元格压入标签名。
常规渲染与中途交接共用 `djot--html-list-tag` 和 `djot--html-cell-tag`。
若新增需要回看开始事件的结束标签，应同时检查正常分派和 `djot--html-resume` 的压栈与出栈。

脚注编号可跨批次。第 7 号槽内的标签表记录首次引用分配的编号，Pull 和渲染器共用。
已交付的段落结尾无法回写，若此时遇到脚注项结尾，回链会单独占一段。
`djot-test-render-partial-notes` 和 `djot-test-handoff-at-every-event` 覆盖这些边界。

## 块边界与缩进

`djot--parse-block-batch` 的 `stop` 控制何时可以结束批次，容器的结束行则限制
子读取器能看到的内容。围栏 div 保存外层结束行，离开内层时恢复。修改表格、列表
或段落的续行规则时，要用紧贴容器结束行的例子验证它不会吞掉下一块。

`djot--read-blocks` 中，`source-pre` 仅在行号仍对应原文时可用。进入 div 后行号不变，
但结束围栏缩短了可读范围，通用的 `pre-vec` 必须暂时置空。`djot--block-heading`
会单独检查标题的结束行，整个标题都在范围内才能沿用预留的 ID。
列表项和引用的子正文有自己的行向量，即使行号相同，也不能借用原文记录。

连续列表标记、引用前缀和共享缩进有专门的处理路径。`djot--chain-continuations`
先区分普通惰性续行和共享正缩进。`djot--peel-container-chain` 按每层前导空格数加一
累计消耗缩进，不能超过各非空续行的最小缩进。剥离公共部分后，最后一个标记仍由普通读取器处理。
只要某一层包含全部续行，缩进内的定义和围栏就不会中断这一层。遇到潜在的兄弟列表项、
混合缩进或可能影响松紧的围栏内空行时，交还普通读取器。

定义预扫描确认子正文包含潜在定义后，只对共享正缩进的列表使用这条路径。
没有输出栈时只取内层正文。事件读取时还要保留每层开始和结束事件，并向新的行向量传递末行状态。
[对照数据](history/parser/parser-costs.zh-CN.md#共享列表前缀)区分了同行标记和每层各占一段的情况。

### 两个阶段的容器栈

`djot--prescan` 在完整块边界暂停 `djot--scan-definitions`，保存父容器的上下文、
下一行、div 围栏宽度栈、待处理的标题、脚注队列和末行状态。列表和引用中出现可能的定义时，
`djot--container-definitions` 返回子扫描帧。子容器共享链接表，扫描结束后先解析本层的
标题，再由 `djot--finish-scan` 把脚注合并到父层。这样父层后面的显式定义仍可覆盖前面的定义。

事件读取时，`djot--parse-block-batch` 直接进入 `djot--read-blocks`。如果这一批全由当前
读取器处理，就把逆序事件写回解析器。首次遇到需要另行读取的列表或引用正文时才建立工作栈，
交给 `djot--run-blocks` 迭代执行。栈的 car 是逆序事件，cdr 按执行顺序保存帧和待输出的结束事件。
脚注正文也可从一个 `body` 帧直接启动。栈的生命周期限于本次调用。

| 帧 | 保存的状态 |
|---|---|
| `blocks`，根 | 只有子任务结束后还要回来读下一块或关闭 div 时才保存。前六槽为标记、解析器、批次目标行、当前边界、外层边界栈和 div 结束位置表 |
| `blocks`，子正文 | 解析器和目标行两槽为空，末尾再存行向量、当前行号和上下文。无需另建解析器，子标题也不会改动根的章节栈 |
| `list` | 剩余兄弟项、定义列表标志、松紧、上下文和只输出一次的开头事件 |
| `body` | 尚未展开的子正文及其上下文 |

以列表项中的引用为例，先执行引用正文，再发出引用结束事件，随后关闭列表项并读取下一项。
末项恰好到达 div 边界时，仍须恢复父帧关闭 div。只有根读取器接受批次行数限制，
子帧读完自己的全部内容。每次返回给 Pull 或编辑缓存的仍是完整块。

### 段落、容器与题注

先区分段落内部和容器外部。`djot--text-end` 在预扫描时越过整个段落，段落内看起来像定义、
标题或围栏的行不会登记成独立块。`djot--scan-div` 仍然尊重足够宽的结束围栏。
`djot--block-line-kind` 分类行首，`djot--container-state` 跟踪段落、题注和代码围栏。
列表、引用和脚注共用 `djot--lazy-line-p`。例如，`- a` 之后缩进的 `[r]: /u` 仍在当前段落内，
不缩进的同一行可结束列表并登记定义。容器中的真实定义也可供正文引用。

预扫描依次识别各类块，先排除分隔线再判断列表，剩余行直接进入段落。
`djot--table-row-p` 在已知开头是竖线时检查末尾竖线是否可见，保留转义与代码跨度的规则。
只有读取内容时，`djot--table-row` 才构建对齐信息或单元格。

预扫描在现有的逐行记录中标记 `paragraph`，在首字符位置向量里填入续行的缩进。
直接跟随的空字符串由预扫描一并越过，Pull 仍可停在空行之前。段落内的属性仍须预留 ID。
`djot--list-plausible-p` 检查数字或罗马数字的下一字符，避免把普通单词交给列表匹配器。
单行列表项的末尾转义空格有独立规则，选择行内读取路径时保留原先较宽的判定。

`djot--item-ends-here-p` 识别下一行就是同级或外层标记、空行之后未继续缩进等情况。
这只确定结束位置，首行内的定义照常登记。`djot--prescan-item` 把已确认的单行项记为 `single-item`，复用第 5 号槽内原有的逐行记录。
首行可能是代码围栏或处于 div 限制内时不记。`djot--parse-list` 只对同一份顶层行向量和
完整行数使用该提示，仍消费尾随空行来判断列表松紧。子容器的同一行号可能指向完全不同的文本。

`djot--table-caption` 只为有效题注消费前置属性和空行。以空行隔开的多份题注采用最后一份，
只解析最终内容的行内事件。没有所属表格时，预扫描记录跳过位置，块读取器不产生事件，
编辑器仍用 `caption` 标出这段源文。段落内部的 `^ caption` 仍是普通续行。

解析上下文第 6 号槽记录实际拥有无换行末行的源对象。通常是行向量，单行列表项也可能是字符串。
`djot--partial-end-p` 同时检查对象和结束位置。若有嵌套脚注，末行属于最内层实际持有它的正文。
`djot--child-context` 只在子容器确实到达末尾时传递该信息。解析围栏时以此区分
“父容器先结束”和“源文件最后一行没有换行”，避免误删或补写行尾。
`djot-test-caption-block-edits` 和 `djot-test-definition-block-edits` 检查编辑后归属变化及快照稳定性。

### 脚注边界与引用顺序

`djot--indented-end` 返回定义末尾的下一行，预扫描和容器内跳过定义时共用它。
`djot--block-line-kind` 判断当前是否有可以继续的文字。脚注首段可以从冒号后开始。
段落内的普通续行可省略缩进，空行后另起一段必须缩进到脚注标记右侧。
无缩进的新块或同级定义会结束脚注。代码围栏内的空行保留，围栏关闭后的正文不会被当成续行。
[指南第 71 例](../spec/djot/doc/syntax.html#L1700)同时覆盖了前两段的惰性续行。

脚注正文中的 `[^b]: text` 若仍在前一个段落内，按行内引用和文字处理。
若要在段落后开启子定义，先留空行再缩进。`djot--register-note-body` 逐层处理完整的子定义链，
其余候选正文由 `djot--finish-scan` 按源码顺序处理。脚注正文的扫描帧使用独立链接表，
同一正文中的直接定义登记完毕后才处理更深层的脚注。合并到外层时只补缺失的脚注键。
这是定义的查找顺序。输出编号由 `djot--record-footnote-ref` 按首次可见引用分配。
图片描述中的引用不入队，重复引用复用编号。`djot--next-footnote` 逐项读取正文，
新发现的引用排在已入队项之后。缺失定义保留空段落，HTML 渲染器在其中插入回链。

`djot-test-footnote-queue-and-backlinks` 对照全量、逐事件读取和渲染结果。
`djot-test-lazy-note-edits` 在插入空行和修改缩进后核对块范围及旧快照。
`lazy-notes`、`nested-note-tail` 和 `indented-notes` 分别测量跨段续行、带续行的单行定义链和缩进子定义。
后者在每层之间保留空行，确保样本实际形成子定义。

## 行内主循环

`djot--push-inlines` 在同一个字符串上移动游标。`beg` 和 `len` 表示当前半开区间
`[beg, len)`，其中 `len` 是绝对结束位置。`i` 指向下一个待处理的字符。
正则表达式 `djot--inline-special-re` 跳过普通文字。每轮必须前进、进入更小的子区间
或退出当前层。解析失败时尤其要检查游标是否仍在原处。

| 状态 | 作用范围 | 维护时要注意 |
|---|---|---|
| `run-start`、`chunks` | 尚未输出的文本 | 转义和注释可能断开源字符串。进入子层前用 `djot--flush-text` 合并片段 |
| `pairs` | 同一行内字符串 | 按需建立的配对索引。进入子层时继续使用，不重复猜测外层边界 |
| `child`、`frames` | 当前嵌套路径 | 子层指定开始、结束、关闭事件和父层恢复位置。退出时恢复父层的局部状态 |
| `run-gaps`、`active-gaps`、`in-gap` | 一串连续定界符 | 前两者分别属于即将进入的子层和当前层。`in-gap` 标明正在读两个关闭标记之间的文字 |
| `deferred`、`ref-depth`、`labels` | 隐式引用 | `deferred` 随子层入栈。只对待补写的开头计数，计数归零时释放文字缓存 |
| `pending` | 正在检查的链接或图片目标 | 配对阶段暂存标签开头、结束位置和进入目标前的方括号栈 |
| `replay` | 当前行内输入的属性恢复区间 | 用一对位置跳过区间内的属性候选，仍允许其他行内规则处理文字 |

### 跟踪一次嵌套

遇到 `*plain*` 这样的简单叶节点，`djot--plain-delimiter-close` 检查两端后，主循环可以直接输出。
第一次需要处理竞争的开头时，`djot--pair-at` 调用 `djot--inline-pairs`，从左向右确定配对。
此后主循环和所有子层只读这份索引。纯文字、转义符或简单强调可以完全跳过建表。

在尚未建表且整份行内输入没有 `{` 时，词内撇号和完整的简单链接、图片也能跳过建表。
`djot--unbraced-p` 缓存检查结果。`djot--plain-label-suffix` 只接收完整的简单目标或引用键。
只找到 `]` 仍需建表，后面的 `]` 可能另接后缀。左花括号限制同样适用于撇号，
因为建表与否会影响后续属性和显式定界符的竞争，见[反例](history/parser/guide-recovery.zh-CN.md#行内捷径的边界)。

输入 `*[a *b*](u)*` 时，先确定内层 `*b*`，再确定链接和外层强调。
发出事件时仍按源码顺序，先输出外层开头。

```elisp
((start paragraph nil)
 (start strong nil)
 (start link (:href "u" :attrs nil))
 (str "a ")
 (start strong nil) (str "b") (end strong)
 (end link)
 (end strong)
 (end paragraph))
```

另一个方向也要测。`_[bar_](url)` 中的 `_` 可以关闭先前的强调。
此时 `[` 失去开启链接的资格。已完成的配对仍保存在索引中。

同字符连续开头共用一个栈帧，`djot--pair-run` 从最近的位置依次向外配对。
对 `___a_b_c_`，`djot--open-run` 一次压入各层开始事件。先读 `a`，关闭最内层，
再依次读 `b`、`c`。每个间隔上的属性属于它前面的那一对标记。
该路径能处理很长的连续标记，不需要为每个标记调用一次 Lisp 函数。

### 引号、方括号与隐式引用

- `"a *b" c*` 的双引号先闭合，后一个星号无法越过它与前面的星号配对。
  `djot--head-slots` 把标记映射到私有 `heads` 向量。前两槽留给圆括号和方括号，
  每种引号或定界符各用相邻两槽分别保存普通和显式开头，共 20 槽。
  `stack` 按打开顺序链接所有未完成的开头。
  `djot--pop-through` 从栈顶退到配对位置，依次恢复各类开头。相邻引号不得越过栈顶凑出空配对。
  配对的引号两端各自输出事件，标签中标记为 `paired`，不修改已有事件。
- `brackets` 单独跟踪方括号的字面平衡。`[a[b]c](u)` 中内层括号保留为文字，
  `[a]b](x)` 则允许后面的 `]` 接上后缀。`[x_y](x_` 虽然没有完整目标，`](` 仍会截断标签内部的配对。
  `][` 会暂存标签末尾，引用名中若有定界符先闭合到外层，暂存的标签也会失效。
- `[a *word*][]` 必须拿到子事件才能确定引用名 `a word`。`djot--finish-reference`
  将结果写回预留节点。`deferred` 的结构是 `(CELL . ATTRS)`，`CELL` 指向逆序事件链表中
  为开头预留的那个节点。补写时只替换这个节点的 `car`，不改变其他事件。
  嵌套标签先复用原始文字，再对完整引用名做空白归一化。
  `djot--label-content` 读取缓存后立即删除命中的条目。父引用会为更外层提供自己的文字，
  当前边界之外的兄弟条目仍须保留。图片描述中的脚注不参与正文编号。

### 哪些结果可以复用

`pairs` 用源码位置查找结果。普通开头映射到闭合位置，引号结尾映射到 `t`。
后缀的 `(`、`[`、`{` 分别映射到解码后的目标、引用键的末尾和已解析的属性组。
这样未闭合的反引号可一直延伸到行内输入末尾，标签及目标不会事先截短它。
配对索引只在本次行内输入中有效。短区间中未闭合的反引号，在更长区间里可能找到配对。
`djot-test-destination-slice-bounds` 检查同一输入在不同边界下得到的结果。

### 链接与图片目标

`djot--plain-destination` 可以直接读完简单目标。遇到嵌套括号、转义、反引号或方括号时，
`djot--inline-pairs` 保留原始 `[` 的栈帧，暂存候选目标。此时 `heads` 的左圆括号槽保存
未闭合的圆括号位置。`djot--pop-through` 会清除已经落在完整行内容器内部的圆括号。

- `[x](a[^n])` 中，`[^n]` 闭合后，最近的有效标签开头又是原来的 `[`。
  最后的 `)` 确认目标。`djot--scan-destination` 解码目标，整个片段只作为 `href` 或 `src` 输出。
  索引中的 `note-end` 保证脚注形片段内部的反斜杠保留。普通引用键中的转义仍会解码。
- `[x](a[b])` 中，`[b]` 没有后缀，内层 `[` 仍可能接后续标记，外层目标无法确认。
  `[x](a[b](u))` 中，第二个 `](` 改为读取内层目标。`[x](][b)` 中，同一个标签开头被改作引用，
  原来的 `)` 不再能确认链接。所有情形都复用同一轮配对，不沿目标递归。
- 复杂目标只在确认后解码。未闭合的目标仍可输出内部已完成的行内事件。
  参阅 `djot-test-destination-labels`、`djot-test-destination-precedence` 和
  `djot-test-nested-label-ownership`。`target-parens` 与 `target-labels` 分别测量目标内的圆括号和标签增长。

### 属性归属与失败恢复

- `djot--parse-attrs-at` 同时识别注释的两种结束方式，即下一个 `%` 或属性组的 `}`。
  `djot--parse-consecutive-attrs` 合并连续的有效组，后续组出错时保留已经完整的部分。
  `{_k=v}` 可以作为属性，`{_k=v_}` 则优先解释为显式强调。块属性独立处理。
- 已有配对索引时，`djot--inline-attrs` 读取其中的属性和结束位置。没有竞争开头的简单文字可以直接读属性。
  `djot--index-inline-attrs` 用 `replay` 保存候选起点和已经检查过的注释或带引号的值的结束位置。
  如果解析失败，这段原文仍可形成符号、链接或脚注，里面的左花括号不再开启另一个属性组。
  位于失败范围内的后缀不能向前抓取范围外的标签。
- 纯文字上的属性修饰最后一段可见文字中的末词。转义和注释能把几个源片段合并成同一条 `str` 事件，
  需要用最后一个片段的长度限制 `djot--wrap-last-word` 的搜索。空组或注释前的空格不紧邻其后的硬换行。
- `(footnote-ref LABEL)` 有属性时追加第三项属性表。收集和增量更新继续按第二项识别脚注，
  `djot--insert-note-reference` 在渲染各次引用时才决定 ID 归属。图片描述中跳过引用及其属性。
  具体冲突策略见[兼容策略](compatibility.zh-CN.md#属性恢复与脚注锚点)。

### 段落末尾的转义

`djot--split-lines` 先拆掉 LF 或 CRLF。段落读取器在跳过空白分隔行之前判断段落末行是否有物理换行，
再把结果交给 `djot--paragraph-last-line` 和 `djot--push-inlines`。普通尾随空格会被去掉。
若文件直接结束，最后一串反斜杠的奇偶数决定紧随其后的空格是否被转义。
行内读取器仍需要看到制表符，以区分字面空白和硬换行前的空白。

`djot--hardbreak-end` 只在最外层使用段落的终止信息。闭合标签或强调的子区间不能借用段尾的换行。
未闭合的反引号延伸到段尾，其中反斜杠是字面字符。局部重读 `djot--edit-paragraph` 时，
末尾的 LF 可能刚被添加或删除，须检查当前缓冲区切片，不复用旧上下文中的标记。

`djot-test-incremental-drafts` 检查逐字输入、删除和恢复。完整的[编辑回放](../test/corpus/README.md#残缺输入与编辑回放)
还核对 3331、13552 的原文与短例，具体取舍见[残缺标签](compatibility.zh-CN.md#残缺标签与失效后缀)。

## 预览和文件输出的失败处理

`djot--display-preview` 在写入前检查预览缓冲区与源缓冲区是否共用正文。
只读源可以正常预览。目标只读、正在访问文件或是间接缓冲区时拒绝替换。
预览内容、光标和缩窄范围要一起恢复，因此 `save-excursion` 和 `save-restriction`
包住整个 `atomic-change-group`。先撤销更改，再恢复原有位置。
`djot--replace-preview` 合并 HTML 插入产生的撤销记录。切换 HTML 模式和调用
`display-buffer` 也在更改组内，显示动作仍在源缓冲区中调用。
模式钩子的其他副作用和窗口布局不受文本撤销保护。

`djot-render-file` 先读源文件。`djot--write-output` 解析目标的符号链接，
用 `file-equal-p` 拒绝覆盖输入，检查写权限，然后在目标目录下创建临时子目录。
使用原文件名写出，保留按文件名选择处理程序的行为。已有目标沿用普通权限位。
替换会改变文件身份，其他硬链接仍指向旧文件。

`djot--install-output` 在 Windows 上先移开旧文件，避免覆盖式重命名失败时丢失原件。
安装失败时尝试移回，若恢复也失败，错误信息会指向保留下来的原件。
`djot--cleanup-output` 只删除临时文件和空目录。Windows 上两次移动之间目标名可能暂时不存在，
这套处理不保证断电恢复或并发写入隔离。`djot-test-render-file-interrupted-write`
通过文件名处理程序模拟读取错误、部分写入、重命名和恢复失败。

## 编辑缓存

开启 `djot-incremental-mode` 后，变更钩子仅记录范围。下次查询由
`djot--edit-refresh` 决定局部替换或完整重建。多个脏区间必须全部通过检查后
才能一起替换。段落边界、引用上下文、脚注顺序或围栏发生变化时需要重新验证。

`djot-buffer-events` 可以共享未修改的事件，但编辑后首次返回完整列表仍需遍历事件。
无编辑的重复查询直接返回缓存。首次全文查询时，`djot--edit-rebuild` 同时建立可编辑范围和顶层块索引。
两个索引都用整数记录字符位置，不为边界创建 Emacs marker。
缩窄缓冲区时把可见文本当成独立文档，返回的缓冲区位置仍然是绝对位置。

预览、块查询、路径查询和高亮都通过 `djot--edit-refresh` 刷新缓存。每批事件按文档顺序排列后，
`djot--edit-index-batch` 结合预扫描结果登记这一批的顶层块，包括没有公开事件的定义和独立题注。
可分项读取的列表在切分私有事件组时一并保存项边界。空文档也有两个空向量。首次预览会多保存这些边界，
随后首次定位不再重建全文，块内区间和高亮失效跟踪仍各自按需建立。
参阅[首次查询成本对照](history/editing/first-query.zh-CN.md)。

### 结构查询的边界

**保留三个运行时模块，按使用场景读取索引。** 主模式加载编辑缓存，编辑缓存加载核心。
核心预览只在当前缓冲区已启用缓存且未缩窄时调用 `djot-buffer-events`。
仅使用 Pull 或 HTML 不会加载编辑模块。安装后的文件关联由自动加载声明提供。

| 任务 | 入口及归属 | 结果的有效期 |
|---|---|---|
| 顺序处理文档内容和渲染语义 | 核心的 Pull 和事件接口，缓存的 `djot-buffer-events` | Pull 单向消费，已返回的只读事件快照可以保留 |
| 读取光标所在块或嵌套标记 | 缓存的 `djot-block-at-point`、`djot-source-path-at-point` | 返回独立的绝对半开坐标，编辑后重新查询 |
| 建文档目录 | 缓存内部的 `djot--headings`，主模式的 `djot--imenu-tree` | 每次生成新记录，编辑后丢弃旧目录 |
| 章节折叠与导航 | 主模式的 `djot--outline-search` 按 `djot--headings` 生成的前缀查找 | 正文修改后，下次搜索重建前缀向量 |
| 链接与脚注导航 | 编辑模块的 `djot--link-at-point` 解析目标，主模式的 `djot-follow-link` 执行跳转 | 定义坐标只在本次命令中使用，返回位置交给 xref |
| 按需检查引用 | 主模式的 `djot-lint` 在一次独立解析中收集引用和锚点 | 报告保存原文版本和整数坐标，正文修改后须重新检查 |
| 按窗口着色 | 缓存内部的 `djot--map-source-blocks`，主模式的 `djot--font-lock-block` | 回调期间只读借用定位单元，不能保存私有向量 |

[公开约定](../README.md#public-api)涵盖事件、块和路径。配置可以试用 `djot--` 函数，但需要自行适配版本变化。
节点身份、父序号、向量布局和内部回调签名均不承诺兼容。仓库中的[节点](history/query/query-nodes.zh-CN.md)、
[路径语法](history/query/query-semantics.zh-CN.md)和[捕获执行器](history/query/query-execution.zh-CN.md)
仅供离线对照。安装包不提供 `djot-query` 模块或 Tree-sitter 查询兼容承诺。

[Imenu 对照](../test/corpus/README.md#q4-imenu-对照)表明，列出章节只需筛选顶层标题。
沿用着色遍历会连普通段落、列表和代码块也重读一遍。[高亮实验](history/query/query-font-lock.zh-CN.md)
表明，着色需要标记边界和跨窗口祖先，单靠捕获的起止位置不足。现有样式按类型即可决定。
如果以后需要按祖先改变样式，可以在现有窗口遍历中试验父链匹配，复跑逐字符对照和局部重画基准。
撤回实验时直接使用主模式的匹配函数。个人配置里的私有调用失效时，单点操作可退回公开路径，
章节跳转可交给 Imenu。公开路径不提供全文枚举或跨编辑跟踪。

[章节读取](../djot-incremental.el#L1860)由 `djot--headings` 返回按源码顺序排列的
`(级别 绝对位置 标题源码)`。这与 `djot--push-heading` 只为顶层标题开启章节的规则一致。
引用、列表、div、脚注内部的标题可以通过源码路径访问，不参与文档章节分组。
刷新一次后扫描顶层块，只对标题还原延迟偏移。对命中的块用 `djot--try-block-attrs` 跳过属性，
从标题行首加缩进得到第一个 `#` 的位置。用 `djot--block-heading` 处理重复前缀和普通续行，
合并换行，保留行内标记。此过程不打开块内索引，也不依赖上一次完整解析时的行号。
缩窄或关闭缓存时，在临时缓冲区按可访问文本计算，再加回起点偏移。

### 从缓冲区读取行

`djot--edit-lines` 先用字符位置确定每行的起止边界，再从缓冲区直接取出无属性的行文本。
换行、CRLF、裸 CR 与空输入的规则和 `djot--split-lines` 一致。局部重读段落时，
续行的缩进可以在取文本前跳过。首行保留原样，以便检查缩进变化是否需要完整重建。
为源码查询取行时，保留缩进并向 `djot--source-tag` 传入该行相对于块首的偏移。

定义列表中的普通文字可以延后裁剪前缀。潜在子块需要相对缩进时，
`djot--parse-list` 恢复逐行去掉父级缩进。独立的单行段落可以直接向行内读取器传入起点。
边界只在读取期间有效。公开事件没有新增指向整篇旧文档的切片对象。
参阅[复制量和存活性实验](history/editing/string-copies.zh-CN.md)。

### 块内源码路径

`djot-source-path-at-point` 先按 `djot-block-at-point` 的规则定位顶层块，再查该块内的
[扁平区间向量](history/editing/ranges.zh-CN.md)。每个条目为
`[beg end type open-end close-beg parent-slot]`。父序号只在本向量内有效。
行内元素的开头为 `[beg, open-end)`，结尾为 `[close-beg, end)`，无对应标记时省略。
链接的结尾含目标和附属属性。顶层块的完整范围由原有索引提供，保留附属属性行和末尾换行，
其标记边界单独保存。返回时才加上当前块起点，并为调用者新建列表和标记区间。

1. 首次查询某块时，`djot--source-tag` 在私有副本中记录每行去掉尾部空格和制表符后的右边界。
   表格可能拆分单元格或还原转义竖线，因此竖线与反斜杠各自成段。普通词间空格不切段。
   去掉列表缩进、引用前缀后，字符到片段右边界的距离保持不变。`djot--source-pos` 用
   原始右边界减去这个距离恢复坐标。`djot--source-end` 另跳过标记后的空白。
   新增从右侧截去非空白字符的路径时，要核对是否需要分段。见[分配量对照](history/editing/source-allocation.zh-CN.md)。
2. `djot--source-index` 用这个副本创建独立解析器。预扫描完成后才绑定两个记录函数，
   避免为标题 ID 重复记录行内元素。普通解析不绑定它们。记录点沿用现有读取器确认的范围，
   不从渲染后的字符串反查原文。脚注按定义正文读取，即使当前块没有引用它。
3. 表格题注可以先于各行产生事件，列表项也可能先于正文收集。按起点升序、末尾降序排序，
   同范围用容器优先级消歧。例如只有一项的列表中，列表与列表项可以占同一段源码。
   顺序填入父序号后，二分查找起点不晚于光标的最后一行，再沿父链跳过已经结束的元素。
4. `djot--edit-paths` 以顶层块或列表项条目的对象身份为键，只保存查过的范围。局部编辑即使长度不变，
   也要移除受改块的记录。部分段落可以在事件重读时更新这份记录。后面未改块的内部坐标不变。
   完整重建、关闭增量模式时清空整张表。
   缩窄或关闭缓存时只在本次查询中使用结果。

路径表示原文中的连续区间。跨行元素的起止点之间可以有续行的引用前缀和缩进。
普通文字和换行没有单独的路径节点。解析时合成的章节、链接解析结果与脚注编号请查完整事件。
见[调用示例](../README.md#locating-nested-markup)和[批量验证](../test/corpus/README.md#持续集成)。

### 段落事件和区间共用一次读取

已定位的普通段落、列表或引用正文发生修改后，`djot--edit-invalidate-path` 从哈希表取走旧索引。
第一个脏范围的末槽可以暂存 `[key data block-slot delta]`，其他脏范围只记 `t`。
同段后续编辑累加长度变化。没有查过位置的块没有旧索引，也不为这条路径分配向量。

- `djot--edit-refresh` 只在单个脏段落、先请求着色或段内路径时尝试复用。
  顶层普通段落先剔除末尾的 LF。多段修改、段内有 CR 或处理后范围仍以 LF 结尾时按需独立定位。先查事件、预览或只查顶层块时
  不收集行内区间。原有段落边界、链接和脚注检查仍决定事件能否局部替换。
- `djot--edit-with-path` 绑定行内记录函数。第一次收到标记时，`djot--source-line-map`
  从段末向前对齐行内读取器实际处理的后缀和缓冲区物理行，补回被跳过的缩进、列表标记或引用前缀。
  这样即使前几行纯文字已直接产生事件，也能定位后续跨行标记。若收到多个不同来源的字符串，
  保留事件，放弃这次位置记录。公开文本始终不带定位属性。
- 无属性顶层段落直接生成新索引。列表项和引用用 `djot--source-splice` 替换对应段落的子区间，
  调整祖先末尾和后续行的位置、父序号。行数相同时复用区间向量。仅操作已移出缓存的私有数据，
  开始前把脏槽改回 `t`，即使被中断也不会再次使用部分更新的旧索引。
  `djot--map-source-blocks` 的回调只可在当次调用内借用区间。公开路径保留的是查询当时的位置，
  编辑后要重新定位，见[路径缓存测试](../test/djot-tests.el#L3185)。

超长单项仍可能需要平移许多后续区间。[段落重画](history/editing/paragraph-repaint.zh-CN.md)将这部分开销和着色分开测量。

### 整数位置和延迟偏移

两个有序向量使用相同的前三个字段 `[beg end shift]`。编辑范围还保存事件组所在的
链表节点、重读规则和脏标志，块位置索引还保存块类型，部分列表另有项索引。两个向量的条目数和序号通常不同。
建索引时 `beg`、`end` 是绝对字符位置，`shift` 为零。编辑后必须通过
`djot--edit-locate` 还原位置，不能直接把前两个字段当成缓冲区位置。

二分查找的每个中点代表一个子区间。`shift` 只用于这个中点的右子区间。
例如按顺序排列 A、B、C，根是 B。若 A 增长 2 个字符，A 的结束位置加 2，
B 的起止位置和 `shift` 都加 2，C 保持原值。查 C 时向右经过 B，才把 2 加到 C 的起止位置。
查 B 时不能再加 B 自己的 `shift`。向左查找更早的候选项时，需保留当前候选项自己的偏移。

- `djot--edit-before` 分别定位编辑范围和对应的块条目。编辑允许在范围末端插入，
  块查询使用半开区间，查找第一个结束位置严格大于光标位置的块，再检查起点。
- `djot--edit-after` 检查修改位置、原长度和缓冲区长度变化。通过后，`djot--edit-shift`
  沿同一条二分路径调整中点，跳过整片后续条目。每套索引的更新和查找都是 O(log n)。
  偏移直接累积在节点中，无需保留编辑历史。通知不匹配时使缓存失效。
  段尾空行和跨段替换的处理见下文。
- 脏队列只保存编辑范围序号。多处编辑后，`djot--edit-refresh` 按序号重新计算当前位置。
  通常只更新原有条目。拆段和合段需要重新排列索引，其他块数变化走完整重建。

局部替换更新事件组，保留最近一次完整重建的上下文及其行向量。因此某行修改后，
仍可能从 `djot--edit-context` 找到建索引时的原文。读取当前文本应使用缓冲区位置。
结构重建时，新条目与旧索引会短暂共存。`djot--edit-clear` 只清空缓存变量。
外部调用者自行保存的快照仍然有效。

### 选区与修改通知

`djot--edit-before` 检查当前缓冲区和字符修改计数，只有索引仍有效才记录修改前的位置和长度。
若选区位于同一可编辑范围内，`djot--edit-after` 允许实际变化只占选区的一部分。
例如 `upcase-region` 先声明 `word.`，之后只报告 `word`。缓存仍会重读整个可编辑范围。

- 修改前声明的范围为 `[start, start + size)`。修改后收到 `beg, end, old-length`，
  比较的是修改前的 `[beg, beg + old-length)` 是否落在声明范围内。字符数变化
  `end - beg - old-length` 必须等于缓冲区大小的实际变化。字符修改计数必须已改变。
  列表和引用仍按原选区和调整长度后的整个选区检查行边界。合段和借用段尾 LF 仍要求精确配对。
- 两次通知精确配对、长度不变且 `buffer-chars-modified-tick` 不变时，只恢复原有重画记录的计数。
  保留已有快照和脏队列。这样撤销粘贴时，先恢复文本属性不会阻止随后删除新段。
- 缺少通知、缓存过期或范围无法核实，仍由下一次查询完整重建。前后报告互相矛盾时也放弃局部重画。
  逐段操作可以分别进入脏队列，见[回放与测量](history/editing/change-notifications.zh-CN.md)。
  单次跨段替换需要单独验证整段范围，见[拆段与合段](#拆段与合段)。

### 段尾空行

普通段落的编辑范围止于正文末尾，块范围还包含末行 LF，后续空行不属于任何块。
例如在 `text\n\nnext` 的 `text` 后按两次回车，第二次修改已经落在原有正文之外。

1. `djot--edit-before` 找不到包含修改的范围时，若索引干净且缓冲区未缩窄，
   `djot--edit-paragraph-tail` 查找前一可编辑段落。正文末尾到修改旧终点必须全是 LF，
   旧终点之后必须还有两个 LF，或者已经到达文末或最后一个 LF。这样后续块仍有空行隔开。
   查找位置用二分，检查分隔符用时与检查过的 LF 数量成正比。
2. 此时 `djot--edit-pending` 的第六项记录跨过的 LF 数量。通知匹配后，
   `djot--edit-after` 把这些 LF 临时纳入当前段落的读取范围。块本来就包含首个 LF，
   因此在文末没有后续 LF 时少加一个字符。只把实际编辑长度差传给后缀偏移。
3. 刷新时，`djot--edit-trim-tail` 把范围末尾连续的 LF 排除在正文之外，块只保留第一个。
   这一步只修正两个终点。脏标志仍在，中断后可以直接重试。重新解析时仍读入末行 LF，
   因为行尾反斜杠等语法取决于这行是否结束。光标所在空行的块和路径查询依旧返回空值。
4. 输入首字后，分隔符位于读取范围内部，走下方的拆段检查。
   仅末尾 LF 数量变化时，索引条目数保持不变。见[段尾逐键回放](history/editing/paragraph-tails.zh-CN.md)。

### 拆段与合段

只处理连续的、可独立读取的顶层普通段落。可编辑范围不含末行 LF，顶层块包含它。
一次替换的旧段数和新段数可以不同。入口取决于修改前能否确定单个可编辑范围。

- **段内修改**　`djot--edit-refresh-ranges` 先按原范围重读，全部成功才替换事件组。
  若单个脏段落重读失败，`djot--edit-try-repartition` 尝试重新分段。这条路径的后缀偏移已由钩子更新。
- **跨范围修改**　索引有效、没有其他脏范围且通知精确匹配时，`djot--edit-span` 保存
  `[tick beg old-end delta]`。后续修改须完全落在新范围 `[beg, old-end + delta]` 内，
  可在两端插入。这样先删后插、撤销和粘贴时附带的属性修改可以合并。越界或漏报就完整重建。
  `djot--edit-try-span` 用旧坐标找到两端的段落。修改从分隔空行开始时也要检查前一段。
  后缀长度差仅在提交替换时计入一次。

两条路径共用 `djot--edit-prepare-prose`。旧范围全部消失时，`djot--edit-remove-prose`
尝试把相邻普通段落纳入检查，保留一个可连接的私有组节点。没有安全的邻段时重建。

1. `djot--edit-prose-block` 核实首尾边界与块数。`djot--edit-prose-compatible-p` 逐项核对
   中间块也是普通段落、读取规则及链接表计数一致且私有组链反向相邻。
   新旧坐标间的长度差必须和末尾块边界吻合。只有触及文末时才允许消耗最后的 LF。
2. `djot--edit-read-prose` 只在候选范围内按空行找段落，逐段调用同一个段落读取器，
   保留语法和链接别名校验，整批核对[脚注首次引用顺序](#全局引用依赖)。新事件组按逆序连接到旧前缀，
   直到提交才更新与后缀相连的节点。
3. 设索引长度为 n，涉及 k 个段落。段数不变时，`djot--edit-localize` 按原二分路径换算新条目的相对位置，
   开销为 O(k log n)。提交时 `djot--edit-overwrite` 只把净长度变化施加到末项及其后缀，
   沿用各个中点的延迟偏移，逐项替换并移除失效的定位缓存。
4. 段数变化时，`djot--edit-resize` 展开旧偏移，在两套新向量中插入新条目并移动后缀，
   用位置缓存的副本转移键。即使重读文本很少，重排时间和临时空间也随索引长度线性增长。
5. `djot--edit-commit-prose` 禁止中断，发布准备好的事件和位置，合并重画范围。
   准备阶段被打断仍可重试。旧快照保持原值。详见[多段替换和分阶段计时](history/editing/prose-spans.zh-CN.md)。

### 带属性的代码围栏

`djot--edit-range` 按预扫描记录跳过开头的属性组和空行，只有闭合的顶层围栏才登记正文范围。
范围从开围栏的下一行起，到闭围栏行首为止。属性和围栏仍属于公开块。
`djot--edit-code` 使用原开头事件中的属性和围栏规则里的语言、缩进及定界符。
原始格式块按核心读取器的规则不附加属性。若正文产生更早的闭围栏、原闭围栏不再单独成行，
或修改触及属性、围栏本身，仍走全文重建。嵌套在列表、引用或 div 中的围栏没有独立的顶层范围。

### 编辑后需要重新着色的范围

`djot--edit-take-damage` 是给着色代码用的内部接口。在变更钩子之外调用，取出按当前缓冲区
字符位置表示的半开区间 `(BEG . END)`。首次调用建立索引并返回整个可访问区间，此后没有编辑时
返回 `nil`。关闭增量模式或缩窄时始终返回可访问区间，缩窄查询不消耗全文待处理的修改。
该接口由单个调用方消费，快照、预览、块和路径查询都可以先刷新解析结果。

第一次读取后，`djot--edit-damage` 用 `[tick beg end shift]` 单独保存待处理范围。
变更前核对字符修改计数，变更后记录新计数。缺失通知或无法核实旧索引时，下一次读取覆盖全文。
在普通解析和编辑缓存中，未请求过失效范围就不会维护这份状态。

- 能定位到可局部重读的块时，先应用延迟偏移。普通块从顶层块索引取范围，列表和引用正文从编辑索引取整段。
  两者都用 `djot--edit-locate` 按序号还原坐标。删除跨行粗体的闭合星号也会影响上一行的文字。
- 多次修改合并为一个区间。左端取较小的起点，右端取本次终点与原终点加长度差两者中的较大值。
  两处相隔较远的编辑会连带覆盖中间文字。允许多画，不能漏掉受影响的字符。
- 完整重建时，`djot--edit-expand-offsets` 按原二分结构还原旧块的偏移。
  `shift` 只累计尚未写入旧索引的长度差，用于比较修改区间右边的块。
  `djot--edit-rebuilt-damage` 从两端逐块核对类型及平移后的起止位置，仅排除编辑区间以外
  且仍然一致的连续前缀和后缀。删除或补回代码围栏时，受影响范围可能延伸到文末。

这项保证针对按原文结构着色的元素。依赖全局定义的诊断需要另查引用关系。
见[编辑回放](../test/corpus/README.md#源码路径编辑回放)。

### 普通列表、块引用和段落属性

`djot--edit-container` 在顶层块事件生成后核对物理行和事件。以下入口均保留原有公开块边界。

- 无附属属性的无序、有序和任务列表要求标记顶格。首行正文从核心读取器返回的标记末尾开始，
  续行必须缩进。空行分开的多段正文仍属于同一项。每项都须有可核对的直接段落事件和项结束事件。
  `item` 规则保存链接表计数、项序号、首行标记宽度和单行标志。单行列表项在文末保留转义空格的特殊处理。
- 无属性块引用要求每个非空正文行显式使用 `> `，单独的 `>` 可以分段。按照 `quote` 规则重读时，
  首行从正文起点开始，后续行跳过两个前缀字符和缩进。路径仍以整块引用为单位，首次定位要读取整块。
- 两类容器只处理可直接配对的普通正文。遇到惰性续行、嵌套块、可能的定义 `]:`、不确定的段首或事件不符，
  整个容器放弃分段。所有检查完成后才由 `djot--edit-partition` 切分未发布的私有事件链。
  `djot--edit-body-safe-p` 在修改前后检查行内范围和首词。改动标记、缩进、首字符、换行或容器开闭时仍重建。
- 带属性的独立顶层段落用 `attributed` 规则。按预扫描记录跳过属性行，用新段落正文配回原开始事件。
  空属性组也占源码位置，不能单凭开始事件上的属性值判断。定位时重新读取含属性的完整块。

按项建立定位索引会增加首次全文着色的开销。见[按段、按项与整块读取的对照](history/editing/container-edits.zh-CN.md)。

### 定义列表的局部更新

事件重读和重画使用段落边界，源码区间按列表项缓存，公开块查询返回整张列表。
`djot-block-at-point` 仍返回完整列表。即使其他项只需整体平移，外层列表的末尾也可能变化。

1. `djot--edit-rebuild` 在读取器上绑定 `djot--definition-item-function`。
   `djot--parse-list` 用定义列表项空闲的任务状态槽传递原始起始行。
   `djot--push-definition-item` 分离术语后可由正文长度推回正文起始行，并留下定义开始事件
   所在的链表节点。批次反转后，从该节点可以直接访问本项正文事件，同名术语不会混淆。
2. `djot--edit-definitions` 限于无缩进且没有附属属性的顶层定义列表。
   如果列表源码中出现 `]:`，整张列表保守回退，避免分项读取时让同名脚注覆盖掉的正文重新出现。
   `djot--edit-definition-ranges` 要求该项各段都对应直接的无属性段落事件，且非空行均有缩进。
   遇到惰性续行或复杂子块时，放弃该项的事件局部更新。其他项仍可登记。
3. 在事件首次发布前，利用段落前后节点切开本批次私有链表。每个可编辑段落单独占一个事件组，
   重读规则保存列表入口处的链接数量和项序号。后续刷新只替换私有组节点的内容，已有快照不变。
   脚注顺序或链接上下文不安全时，沿用整批重建。
4. 有可编辑段落的列表在块条目第五槽保存项向量。坐标相对列表起点，采用同样的延迟偏移。
   改动前文只移动整张列表。改动列表内部时，更新段落、顶层块和项索引，并只移除受改项的路径缓存。
   路径查询将项内的子节点拼在公开列表范围之后。项间空行只返回列表本身。
5. `djot--edit-body-safe-p` 在修改前后检查同一物理行。不能跨换行、改动缩进或触及首字符。
   若修改涉及首词，要求其前后均为字母数字串。通过检查的单段修改可以把 JIT Lock 通知限制到该段。
   行内标记不会跨越分段空行。列表、列表项和定义的末尾可能移动，但这些容器的正文没有独立样式，
   前面的列表标记也没有改变。若将来按容器范围着色，需重新检查这一条件。
   其他情况保留保守通知，避免先查看远处文字时漏掉围栏改变。

参见[实测与回退边界](history/editing/definition-edits.zh-CN.md)。

### 表格的局部更新

顶层表格以整张表为更新单位。对齐分隔行可以改变上一行的表头身份，也影响后续单元格的对齐方式。
`djot--edit-range` 跳过表格前的属性，把第一行至题注末尾纳入同一范围。没有题注时范围止于
末行。与段落一样，末行 LF 留在范围外。如果本批先跳过了定义，无法直接定位首行，就不登记。

`(table FIRST LIMIT LINK-COUNT)` 中的行号指向上次重建的原始行向量，当前边界由整数索引给出。
`djot--edit-table-lines-p` 比较两份文本，要求行数相同。发生变化的行必须仍为数据行或表头行，
缩进宽度和单元格数不变。使用 `djot--table-row` 识别转义和代码中的竖线。
遇到题注或题注前的空行、属性后，后面的内容必须保持原样，哪怕续行看起来像表格。

`djot--edit-table` 沿用开头事件中的属性，用当前文本的末行状态调用 `djot--parse-table`，
并核对消费的行数。段落和表格共用 `djot--edit-links-safe-p`。如果后文标题新增了链接别名，
且重读的文本含有 `][`，需按文档顺序重建。脚注首次引用顺序也须与原事件组一致。
一处检查失败就丢弃整批待替换结果。参见[表格编辑测量](history/editing/table-edit.zh-CN.md)。

### 全局引用依赖

脚注的待输出队列只受每个标签第一次出现的位置影响。`djot--edit-note-order` 从实际事件中收集标签，
按源码顺序保留每个标签的第一次出现。只修改新分配的标签列表，完整事件仍保留所有重复引用和各自的属性。
对于任意相同的前文，队列中已有的标签都会被跳过。若新旧局部序列相同，跳过的结果也相同，
所以后续脚注正文的读取顺序、编号和嵌套引用仍可复用。

- 普通事件组各自检查。拆合段落时，`djot--edit-span-notes` 从私有组链的右端向左遍历，
  到共享的前缀节点为止。把各组标签放到已收集结果的前面，再跨组去重。这样不会把倒序存储当作输出顺序。
- 这是一条充分条件。若新增的引用在更早的段落中已经出现，本段的首次引用序列仍可能改变。
  此时保留完整重建。修改脚注定义也重建，即使当前没有引用。
- 链接和标题仍按全局上下文处理。显式定义可以改变前文，同名标签会覆盖，后面的显式 ID 会影响
  前面自动生成的 ID。格式化标题的纯文本别名在输出该标题时才登记。仅凭最终链接表无法恢复早先的查找结果。
  运行时不维护反向索引，见[依赖实验](history/editing/dependencies.zh-CN.md)。

## 主模式

[djot-mode.el](../djot-mode.el) 从 `text-mode` 派生。加载主模式会加载编辑缓存和核心，
单独加载核心或缓存不会注册文件关联。安装包通过自动加载声明关联 `.dj` 和 `.djot`。
进入模式时启用 `djot-incremental-mode` 并设置 Imenu、Outline 和 Font Lock，首次查询或着色才建立索引。

`djot-mark-block` 和 `djot-narrow-to-block` 调用 `djot-block-at-point`，共用顶层块的半开区间。
光标在无末尾换行的文末时，命令向前取一个字符查询，底层接口在 `point-max` 仍返回 `nil`。
缩窄后预览只解析可访问的正文。快捷键见 [README](../README.md#editing-djot-files)。

切换主模式和关闭缓冲区共用 `djot--mode-cleanup`，移除本地钩子并关闭增量缓存。
[主模式测试](../test/djot-mode-tests.el) 用普通缓冲区验证关闭时的状态，
因为 `with-temp-buffer` 会抑制关闭钩子。

### 链接与脚注导航

[跟随链接](../README.md#following-links)需要知道引用选中了哪条定义。两个定义可以指向同一个地址，
链接事件只保留目标及属性，块内源码路径又缺少全文的定义上下文。因此仅在用户执行命令时，
[定位函数](../djot-incremental.el#L2001)临时放宽限制，对当前文本做一次带位置标记的独立 Pull 解析。
它不改动已返回的事件、编辑缓存或高亮范围。每次调用承担全文解析和标记副本的成本。

1. 预扫描写入定义时，`djot--record-definition` 通知[位置记录函数](../djot-incremental.el#L1876)。
   每张链接表和脚注表各有自己的位置表，按规范化键记录左方括号。合并脚注时只传递实际写入的键，
   因而前向引用、重复定义和嵌套脚注都沿用解析器的选择。普通解析不建立这些位置表。
2. 行内回调使用去掉容器前缀的逻辑文本，按原文的半开范围判断光标是否命中。外层先报告，
   内层链接、图片或脚注可以覆盖外层候选。只对命中处重读后缀，隐式标签复用文本提取规则。
   显式定义优先跳到定义行。标题引用按当时链接表里的目标查找，避免后登记的别名改变先前的解析结果。
3. 生成标题时记录实际 ID 和首个 `#` 的位置。对重复的显式 ID 取首次输出，自动编号沿用解析器。
   正文之后按引用顺序读取脚注。未引用的脚注里也可以跟随链接，其中的标题不向页面提供锚点。
4. [命令](../djot-mode.el#L884)确认目标后才将出发点交给 xref。普通编辑不为每个链接创建 marker。
   访问其他 Djot 文件时在目标缓冲区查找标题。浏览器调用与 Emacs 内部跳转分开处理。
   主模式同时注册缓冲区局部的[标准 `xref` 后端](../djot-mode.el#L902)（`djot--xref-backend`），
   复用 `djot-source-path-at-point`、`djot--link-at-point` 与 `djot--xref-definitions-table`，
   使 `M-.` / `M-,` 支持引用定义、脚注、文内/跨文件标题锚点跳转与补全，退出或关闭缓冲区时移除。
   见[定义、返回历史和跨文件测试](../test/djot-mode-tests.el#L752)。

### 按需检查引用

[交互命令](../djot-mode.el#L1273)临时放宽限制，读取当前缓冲区的未保存内容。
它复用导航的源码标记、定义表和未引用脚注读取逻辑。没有为每个引用重新调用全文导航，
也不消费编辑缓存的失效范围。

1. [收集引用](../djot-mode.el#L1184)时在预扫描后绑定[观察函数](../djot.el#L107)。
   它把逻辑文本中的半开范围换成原文的绝对位置，同时临时保存事件所在的列表单元。
   对 `[a *word*][]` 这样的隐式引用，开始事件等到标签闭合才填入，因此不能在看到左括号时判定缺失。
   普通解析不创建检查记录，公开事件格式不变。
2. 按 Pull 顺序读取正文和脚注，收集标题、显式属性及脚注产生的 ID。图片描述只贡献替代文字。
   未引用的脚注也检查其正文，但其中的标题不提供页面锚点。原始 HTML 内的 ID 不在检查范围内。
3. [判定问题](../djot-mode.el#L1164)时沿用事件中的目标。链接和图片的 `nil` 表示未解析，空字符串表示
   合法空目标。脚注查定义表，不能凭渲染器生成的空脚注项认定已有定义。文内片段在全部锚点收集后
   再核对，考虑 `href` 属性覆盖和百分号编码。按原文位置排序，保留同一问题的多处引用。
4. 每份源码有独立的只读报告。按钮保存引用起止位置。跳转前核对源缓冲区及正文修改计数，
   失效时提示用 `g` 刷新。命中时沿用 4.4a 的跳转和返回历史。见[交互测试](../test/djot-mode-tests.el#L1178)。

### Imenu 章节目录

[目录构造](../djot-mode.el#L79)从后向前处理新建的标题记录。遇到级别数值更小的标题时，
将栈顶所有更深的目录项按源码顺序收为子项。跳级不补空目录。父标题保留 `..` 跳转项，
空标题显示为 `(untitled)`。按同级显示名消歧，给编号预留 `imenu-max-item-length` 内的空间。

位置用整数。仅当本模式提供目录时，变更钩子丢弃缓冲区的 `imenu--index-alist`，
下一次访问才重建，关闭自动重扫也不会沿用旧位置。直接持有旧目录的调用者需重新取值。
标准 Imenu 调用会先放宽限制，直接调用索引函数则服从当前缩窄范围。
运行时只用专用遍历。[离线对照](../test/corpus/README.md#q4-imenu-对照)另用查询和事件检查。

### Outline 章节折叠

`djot-mode` 设置缓冲区局部的 `outline-search-function` 和 `outline-level`。
按需启用 [Outline minor mode](../README.md#folding-sections)，由 Emacs 管理折叠范围、可见性和键位。
进入主模式仅加载内置 `outline` 以继承 `outline-1`～`outline-6` 标题配色，不自动启用 `outline-minor-mode`，也不主动改变 `TAB`。折叠保留标题的第一个物理行，续行随正文折叠。
属性行不作为标题起点，相邻章节之间的属性行可能随前一节隐藏。

[首次搜索](../djot-mode.el#L796)临时放宽限制，沿用 Imenu 的顶层标题读取器，
防止从围栏或容器内部开始缩窄时误认标题。只保留按源码排序的整数区间
`(行首 . 最后一个 # 之后的位置)`。同一正文版本内重复搜索复用向量，着色和折叠不会使它失效。
关闭增量模式时，构造向量所需的解析索引是临时的，Outline 仍按正文修改计数复用前缀。

[双向搜索](../djot-mode.el#L815)按起点或终点二分，要求整个前缀位于可访问范围及搜索边界内。
命中从行首算起，级别只数缩进后的 `#`。光标处匹配只设置匹配数据，不移动光标。
见[命令和边界测试](../test/djot-mode-tests.el#L623)及[批量对照](../test/corpus/README.md#q4-imenu-对照)。

### 调整标题级别

[升降级命令](../README.md#changing-heading-levels)沿用 Imenu 和 Outline 的章节判定。
`(djot--headings t)` 在每条记录末尾附上块的排他终点。规划时临时放宽限制，
从第一个 `#` 所在行到块尾都可以发起修改，属性行除外。指定前缀参数时按修改前的级别划定子树，
保留内部的级别差。任何待改标题不完整可见时拒绝整次操作。

[编辑计划](../djot-mode.el#L1079)只对确认为标题前缀的行增删一个 `#`。
在 `# A` 和紧邻的 `## B` 之间没有空行时，提升 B 会让两行变成同一标题。
因此检查改动范围的两端，仅在相邻标题将同级且没有分隔时，按原行尾补一个空行。
[按位置倒序应用](../djot-mode.el#L1113)使后续修改不影响尚未使用的坐标。
用 `atomic-change-group` 保证中途失败可回滚。完成后展开原来遮住当前标题正文的折叠，
避免把新的同级章节继续藏在其中。其他章节的折叠保持原样。见[回归测试](../test/djot-mode-tests.el#L970)。

### Font Lock 分区着色

主模式用 `font-lock-defaults` 注册一个匹配函数，保留 Emacs 的区域清理和用户追加的关键词。
`djot--font-lock-match` 一次处理请求区间内的所有标记，自行添加 `face` 属性后返回 `nil`。
着色复用[源码路径](#块内源码路径)的块内向量。关闭增量缓存时，临时缓冲区只为本次着色建立索引。
Font Lock 默认先放宽限制，因此缩窄到围栏内部时仍然能识别代码。缩窄预览和显式路径查询
仍按独立文档处理。

1. `djot--map-source-blocks` 用整数索引跳过请求区域以前的顶层块和块间空行。
   `djot--font-lock-block` 在块内二分找到首个起点落入区域的元素，再沿前一项的父链恢复
   跨越区域起点的标记。先处理外层，再按原文顺序处理后续元素，只写请求范围内的字符。
2. `djot--font-lock-row` 按块类型细化视觉层级：六级标题使用继承 `outline-1`～`outline-6` 与
   `djot-heading` 的 `djot-heading-1`～`djot-heading-6`（含多行标题续行 `#` 标记）；引用正文、
   列表标记、定义术语与表格分隔/表头/表注分别使用独立 face；带语言标签的围栏代码块在开启
   `djot-fontify-code-blocks` 且不超 `djot-fontify-code-block-max-size` 时，通过
   `delay-mode-hooks` 复用隐藏 mode 缓冲区按需着色，并按当前修改计数缓存各块结果（关闭或超限时
   回退 `djot-code`）。内层 face 优先并保留外层未覆盖属性。
3. `djot--edit-after` 在 JIT Lock 的变更钩子之前更新待处理区间。`djot--font-lock-after-change`
   放宽限制后向 `djot--edit-provisional-damage` 查询局部范围。普通段落只信任首行首词之后的修改，
   定义正文须通过修改前后的行首和换行检查。该查询不解析、不消费待重画范围。
   它返回 `nil` 表示范围不确定，此时主模式通知 JIT Lock 检查全文，避免漏掉远处已经过期的高亮。
4. 真正着色前，`djot--font-lock-extend` 取出[失效范围](#编辑后需要重新着色的范围)。
   首次请求只建立跟踪状态，按需着色。发生修改后，将请求扩展到同时包含编辑影响范围的连续区间。
   Font Lock 清除这个区间里的旧 face，再应用新的样式。

见[着色回放](../test/corpus/README.md#font-lock-着色回放)和[主题配置](../README.md#syntax-highlighting)。

## 验证修改

从仓库根目录运行。先确认源码和字节码分别通过，避免旧的 `.elc` 掩盖改动。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-tests.el -l ./test/djot-mode-tests.el \
  -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . \
  --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile djot.el djot-html.el djot-incremental.el djot-mode.el \
  test/djot-tests.el test/djot-mode-tests.el test/djot-package.el \
  bench/bench-scaling.el bench/bench-depth.el bench/bench-memory.el \
  bench/bench-edit.el bench/bench-phases.el bench/bench-isolate.el test/djot-spec.el \
  test/djot-guide.el test/corpus/render.el
emacs -Q --batch -L . -l ./djot.elc -l ./djot-html.elc -l ./djot-incremental.elc \
  -l ./djot-mode.elc -l ./test/djot-tests.elc -l ./test/djot-mode-tests.elc \
  -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . -l test/djot-spec.elc \
  --eval "(ert-run-tests-batch-and-exit '(member djot-spec-upstream djot-spec-boundaries djot-spec-documents))"
emacs -Q --batch -L . -l test/djot-guide.elc -f ert-run-tests-batch-and-exit
python3 spec/snapshot.py
python3 spec/links.py
emacs -Q --batch -L . -l bench/bench-scaling.elc -f djot-bench-scaling
```

[固定边界样本](../test/fixtures/inline-boundaries.json) 同时检查 HTML 和逐事件读取的一致性。
其中包括早期的 11 个回退，以及另一批 13 个回退的原文与短例。
上游规范和实时差分的运行方法见
[测试说明](../README.md#running-tests)。新增语义用例时先核对参考输出，再把最短复现
加入 [ERT](../test/djot-tests.el)，保留能触发不同上下文的完整样本。

纯重构时，可用[第一阶段复核](../test/corpus/README.md#第一阶段复核)各组的 `cases.jsonl`
取出 `source`，保留原顺序和重复项。分别在两个干净的 Emacs 进程中显式加载前后版本。
每例先检查 `djot-parse` 的事件与逐次 `djot-parser-next` 一致，再比较列表渲染与直接渲染。
跨版本还要逐例比较完整事件和 HTML，避免两个入口同时改变却互相吻合。中途交接另用
`djot-test-handoff-at-every-event` 检查。

[增长基准](../bench/bench-scaling.el) 每组测三个规模。计时使用 64 MiB GC 阈值，
出现 GC 就中止该次测试。分配量和函数调用次数在计时之外采集。先看输入字节数、
倍增比和分配量，再判断是哪条路径重复扫描。`mixed-spans` 检查交替标记，
`delayed-label` 检查连续右方括号，`quoted-pairs` 和 `crossing-pairs` 检查作用域交叉。
`nested-simple` 检查分散开头，`unclosed-code` 检查多层未完成图片与反引号交叉。
[配对索引测量](history/parser/inline-pairs.zh-CN.md)同时列出 cons、向量槽位和字符串字符分配量。
这组测试不能证明所有输入都具有线性复杂度。

比较普通文档的历史版本时，按[性能基线的复现步骤](history/parser/guide-history.zh-CN.md#复现)
运行 [guide_history.py](../bench/guide_history.py)。各版本在新进程中使用同一份指南和计时函数，
计时后核对两条 HTML 路径。对照相邻提交时按轮次配对，同时检查输出摘要和分配量。
短计时波动明显时，加 `--interleave` 按单项交替运行各版的独立进程。
配合 `--include-create` 可同时分开计量解析器创建（含切行与预扫描）。
奇数个版本需要偶数个循环，让每个顺序都有反向对照，见[三版验收](history/parser/guide-acceptance.zh-CN.md#复现)。

原生编译时先核对加载的函数类型，见[字节码与原生对照](history/parser/native-comp.zh-CN.md)。
[优化等级与类型声明实验](history/parser/native-study.zh-CN.md)在隔离副本中比较 `speed` 和 `safety`。
全模块 `speed 3` 可能绕过 advice，调用计数为零时应先检查编译器是否生成了直接调用。

定位耗时时，加 `--phases` 运行[分阶段测量](history/parser/guide-phases.zh-CN.md)。
[阶段计时脚本](../bench/bench-phases.el)从直接渲染中分离预扫描、块读取、行内处理和写出，
再与无插桩的入口对照。标题行内解析包含在行内时间里，配对耗时也只算一次。

评估单项收益时参考[隔离实验](history/parser/guide-isolation.zh-CN.md)。
其中的跳过检查和结果回放只用于估算上限，不能移植到运行时。正式修改仍需重新核对
完整输出、旧快照、默认 GC 和深层输入。正式版本的[逐项复测](history/parser/guide-recovery.zh-CN.md)
使用 `djot-bench-recovery`，无需替换函数。

改动引用名缓存或图片事件时，运行 `djot-bench-output-sizes`。
[等事件数的三组输入](complexity.zh-CN.md#隐式引用事件载荷与-html-展开)分别检查临时字符串、
事件中保留的引用名和 HTML 中重复写出的网址。

定位多行容器的重复扫描时，按[块级测量](history/parser/block-scans.zh-CN.md)运行
`djot-bench-block-scans` 和 `djot-bench-block-visits`。前者分开测量解析器创建和
后续 Pull，后者用源码统计实际跳过的空白和去前缀后的字符数。对照同字节数的
`scan-lists` 与 `plain-tail`、`list-code` 与 `plain-code`，可以区分定义预扫描和块读取。
`djot-bench-pathological` 另按上游 20 组构造做缩放测量。

[缓存测量](history/parser/cache-space.zh-CN.md)分开检查累计向量分配、行内临时结构的峰值和
编辑后旧对象的存活情况。[测量脚本](../bench/bench-memory.el)在内存中的函数副本插入采样点。
更改行内循环或编辑索引结构时须核对插入位置。弱引用检查会主动触发 GC，应单独运行。

比较全量、Pull 和直接渲染时，按[事件分配与垃圾回收](history/parser/event-gc.zh-CN.md)运行
`djot-bench-events`。每条路径都从原文开始。默认设置下保留自动 GC，并分别记录首次调用
和整轮的回收次数。64 MiB 对照要求计时期间没有 GC。修改分批策略时，核对事件顺序、
非空批次数和最大批，尤其要比较多个独立段落与同一份内容放入一个 div 的结果。
另用 `djot-bench-frames` [比较首条事件与读完整篇](history/parser/block-frames.zh-CN.md)，
分开统计根帧、子正文帧与解析器数量。

修改编辑缓存时，按[大文档编辑与索引重建](history/editing/buffer-edit.zh-CN.md#复现)运行
[编辑基准](../bench/bench-edit.el)。`djot-bench-edit` 分离首次建索引、重复查询、编辑和完整预览。
`djot-bench-edit-rebuild` 分别在先查块和先取事件时统计清理旧索引的耗时。
`djot-bench-edit-check` 用固定种子回放修改，检查事件、块位置、HTML 和旧快照。
[整数索引复测](history/editing/integer-offsets.zh-CN.md)另检查多次编辑后才查询的情况，以及重建后的回收成本。

[深度基准](../bench/bench-depth.el)分开检查预扫描与完整解析。下面两条命令在上限 400 下，
分别复测[历史失败点](history/parser/block-depth.zh-CN.md)、每组的 N = 256 和对照组的 N = 1,024。
始终加载基准源码，只切换解析器。要从 1 逐一查找失败点，可改用较慢的 `djot-bench-depth`。

```sh
emacs -Q --batch -L . -l ./djot.el -l bench/bench-depth.el -f djot-bench-depth-check
emacs -Q --batch -L . -l ./djot.elc -l bench/bench-depth.el -f djot-bench-depth-check
```

## 整篇文档与保留的实现差异

[阶段复核](history/origins/stage-one.zh-CN.md)给出了每个回退的编号和对照输入位置。
执行[复核命令](../test/corpus/README.md#第一阶段复核)时先看 `regressions.jsonl`，再按集合查找
`cases.jsonl`。新版本输出如有变化，需要重新验证对照，不要直接沿用历史归因。

- 同名显式引用取文档中最后一条完整定义，网址和属性一起替换。容器预扫描共享显式引用表。
  标题隐式引用只填补空缺。顶层标题有显式 ID 时，属性组随 ID 放在 `section` 上。自动 ID 时其余属性留在标题。
  嵌套标题没有 section，保留自身属性。编辑定义后用全量解析核对前向引用。
- 引号属性值中的普通换行和相邻缩进合并为一个空格。保留同一行内的连续空格以及反斜杠显式连接的行为。
  ID 和类名仍采用上游功能样例中的 ASCII 范围，`word{#中文}` 保留字面文本。
- 生成标题 ID 前预留显式 ID，包括在后面出现的属性行，避免输出重复锚点。
  等宽嵌套 div 每个结束围栏关闭一层，跨实现写作建议外层围栏更长。代码内的冒号和列表或脚注段落里的围栏形文字
  不能改变外层边界。独立定义阻断题注回挂。
- 嵌套标签中的平衡方括号可保留为文字。残缺属性中的 `:x_y:` 保留完整符号。
  段尾转义空格的读法取决于文件是否有物理换行。判断它们的回归时，同时看源文和事件，见[兼容策略](compatibility.zh-CN.md)。
- 继续保留 jotdown 两项已知差异。图片描述去掉配对引号，带空格的 `| :-: |` 作为数据行。
  本地以 `djot-test-image-string-content` 和 `djot-test-table-alignment-changes` 验证。

`[a]{*b*}` 当前保留方括号并渲染后面的强调。
djot.js 0.3.2 会暂时将前一段识别为 span，后续属性解析失败时还可能撤销该判断。
修改这部分前应同时测试有效属性、未闭合属性和后续出现的另一组大括号。

## 单遍开放容器栈块解析器设计（B2a）

本节是 [Roadmap 2](roadmap2.zh-CN.md) 中 **B2a → B2b → B3 → B4** 的目标架构设计，
用于替代上文“整篇 `split-string` + 递归剥前缀重拼子 `lines` + 三处平行块扫描”的旧块级引擎。
设计定稿并完成 B2b/B4 后，再整体替换上文的旧块级说明。

### 总体数据流（两阶段，对齐 `jotdown`）

```mermaid
flowchart TD
    S["去属性原始字符串 src"] --> P1["Pass 1 · 单遍开放容器栈扫描"]
    P1 --> IR["块 IR 流（原生 beg/end 与行切片偏移）"]
    P1 --> TBL["定义表（links / footnotes / used-ids）"]
    P1 --> HID["Pass 1 尾部：标题自动 ID 消歧并补填 links"]
    HID --> TBL
    IR --> P2["Pass 2 · djot-parser（oclosure）按块懒展开"]
    TBL --> P2
    P2 --> INL["djot--push-inlines（按块懒执行）"]
    INL --> EV["公开只读事件流 / HTML 直出"]
```

核心变化有三点：

1. **单一原始字符串 + 整数偏移游标**：取消整篇 `split-string` 与子容器 `lines` 复制。
   行迭代只通过 `(string-search "\n" src pos)` 推进 `(line-beg, line-end, next-pos)`；
   若 `line-end > line-beg` 且前一字节为 `\r`，逻辑 `line-end` 减 1（忽略 CRLF 的 CR，
   保留独立 CR 字面量）。本机 Emacs 32.0.50 实测（`syntax.md` 25 KB × 50 轮）：原始串
   偏移扫描仅 **6.4 ms / 0 行串分配**，相比 `split-string` 方案（26.2 ms）快约 4×。
2. **彻底消除 `ctx-partial` 跨层传播**：全篇只需记住 `no-final-lf = (not (string-suffix-p "\n" src))`
   与 `src-len = (length src)`。任意段落、题注或未闭合代码块是否处于无尾换行 EOF，
   只需判断 `(and no-final-lf (= last-slice-end src-len))`。
3. **三处块扫描合为一处**：不再维护 `djot--scan-definitions`、`djot--scan-div`、
   `djot--read-blocks` 与 `djot--peel-container-chain` / `djot--strip-common-quotes`。
   Pass 1 一次性完成全部块边界划分、链接/脚注收集与标题 ID 预留，并产出紧凑的块 IR；
   Pass 2（`djot-parser-next` / `djot-events-to-html`）仅做顺序消费与按块懒执行行内解析。

### 分层数据结构（`cl-lib` + `oclosure`）

沿用“热路径纯数据 + 冷对象/带行为对象用 `oclosure`”的分层原则：

| 层级 | 类型机制 | 关键结构与字段 |
|---|---|---|
| 公开游标（冷对象） | `oclosure` | `djot-parser`：可 `(funcall parser)` 拉取下一事件，同时兼容 `(djot-parser-next parser)`，`(oclosure-type p)` 为 `djot-parser`、`(djot-parser-p p)` 为 `t`。槽位：`src`、`ctx`、`blocks`（Pass 1 块 IR 向量）、`state`（热路径可变游标 `djot--pstate`）。 |
| 块 IR 节点（热数据） | `cl-defstruct`（`(:type vector)` 或 record，按 B2b 实测选型） | `djot--ir`：`kind`、`beg`、`end`、`body-beg`（首个标记后正文起点）、`close-beg`（可选闭合围栏起点）、`attrs`、`meta`（按块类型存 `slices`/`level`/`id`/`info`/`indent`/`list-spec`/`rows`/`caption`）。 |
| Pass 1 容器帧（热数据） | `cl-defstruct` | `djot--cframe`：`kind`（`doc` / `div` / `blockquote` / `list` / `list-item` / `footnote-def`）、`ir`（指向已写入流的开容器 IR，用于闭合时原地回写 `end`/`tight`/`style`）、`indent`、`min-indent`、`width`、`pending-attrs`、`blank-seen`、`ended-with-sublist`、`prev-table`、`out-buf`。 |
| Pass 1 活动叶子（热数据） | `cl-defstruct` | `djot--leaf`：`kind`（`paragraph` / `heading` / `code` / `table` / `link-def` / `caption` / `orphan-caption`）、`beg`、`body-beg`、`attrs`、`slices`（逆序 `(raw-beg . raw-end)` 列表，每行仅 1 个 cons）、以及按类型附加的 `level`/`fence-ch`/`fence-width`/`fence-col`/`info`/`rows`/`label`/`target-table`。 |

说明：
- **就地回写定型**：`list` 的紧/松判定（`tight`）与单字母罗马/字母列表消歧（`style`/`start`）
  在 Pass 1 期间直接原地回写到该 `list` 的开容器 IR 节点上；Pass 2 消费时一切元数据均已定型，
  不需要再回溯或二次扫描。
- **块流扁平表示**：Pass 1 输出扁平的容器起止与叶子 IR 序列（`open-div` … `close-div`、
  `open-list` / `open-item` … `close-item` / `close-list`、叶子节点）。每个顶层块自带
  `ir-end`（指向闭合后下一顶层块索引），使 `djot-parser-next` 每次恰好展开**一个完整顶层块**、
  `djot-render-html` 按约 `djot--html-batch-lines` 批量展开，完整保持既有 Pull 粒度与中途交接语义。

### 单遍开放容器栈逐行算法

对每一行 `(line-beg, line-end)`，维护当前扫描列 `col = line-beg`（以及由容器前缀累计的
相对缩进基准），固定执行 4 步：

1. **Step 1 · 自外向内匹配开放容器栈**
   - `doc`：恒匹配。
   - `div`：恒匹配（不消耗列），记录当前最内层 `div` 的围栏宽度 `active-div-width`。
   - `blockquote`：跳过水平空白后若匹配 `>` 接 EOL / 空格 / 制表符（沿用 `djot--quote-content-start`
     的制表符空行规则），推进 `col` 至内容起点；否则失配。
   - `list`：跟随其活动 `list-item` 判定；若本行未进入项内，则留待 Step 4 检查是否为同级下一项。
   - `list-item` / `footnote-def`：空行暂不关闭（记 `blank-seen`）；非空行要求当前缩进
     `>= min-indent`（即 `> base-indent`），满足时消耗 `min-indent` 列并推进 `col`，否则失配。
   - **代码围栏优先保护**：若栈顶活动叶子是 `code` 且所有外层物理容器均已匹配，优先检测是否为
     匹配的闭合围栏（同字符且宽度 `>= fence-width`）；未闭合时整行直接收入 `code.slices`
     并结束本行——因此代码围栏内的空行不会令列表变松，其中的 `:::` 也不会闭合外层 `div`。

2. **Step 2 · 区分“懒延续”与“容器关闭”**
   - 若存在失配的内层容器，检查是否满足**懒延续条件**：本行非空、当前活动叶子允许懒延续
     （`paragraph` / `heading` / `caption` / `orphan-caption`）、未命中 `active-div-width`
     对应的闭合 `div` 围栏，且本行剩余部分在 `djot--block-line-kind` 下分类为普通 `'paragraph`
     （非新块起始符、非同级列表/引用/脚注标记）。
   - 满足懒延续：保持容器栈不动，直接把 `(first-nonblank . line-end)` 收入当前叶子并结束本行。
   - 否则：由内向外关闭全部失配容器及其活动叶子，依次回写 `end`；关闭 `footnote-def` 时
     按作用域规则把其局部 IR 写入 `footnotes` 表。

3. **Step 3 · 处理空行、闭合 `div` 与活动叶子续行**
   - **空行**：关闭当前活动叶子；清空当前容器的 `pending-attrs`；若最内层容器为 `list-item`
     （或 `list`），记录 `blank-seen`（定义列表项内首次空行标志着 `<dt>` 结束进入 `<dd>`）。
   - **闭合 `div` 围栏**（无类名且冒号数 `>= active-div-width`）：关闭活动叶子与内层容器直到
     弹出该最内层 `div`，记录 `close-beg`，结束本行。
   - **活动叶子续行**：
     - `paragraph` / `caption` / `orphan-caption`：直接收入 `(first-nonblank . line-end)`
       （Djot 禁止其他块在同容器内中断段落）；若该行是 `{...}` 独立属性形态，顺手预留其中
       显式 `id` 到 `used-ids`（与现 `djot--text-end` 一致）。
     - `heading`：同级 `#` 前缀或普通段落行继续收入，否则关闭标题并进入 Step 4。
     - `table`：有效管道行继续收入 `rows`；否则关闭表格（将其记入当前容器的 `prev-table`
       以承接后续题注）并进入 Step 4。
     - `link-def`：缩进严格大于定义行缩进且为单段无空白块时追加 URL 切片；否则关闭并写入
       `links`（后定义覆盖前定义，含附着属性）后进入 Step 4。

4. **Step 4 · 循环识别新块起始（同行嵌套一次走完）**
   - 在 `[col, line-end)` 按 Djot 固定优先级判定：
     1. 代码围栏（`` ` `` / `~` ≥ 3）→ 开 `code` 叶子（记录绝对 `fence-col`，统一处理
        `- ` / `[^n]: ` 同行起始与后续剥缩进后的相对缩进）；
     2. 块属性 `{...}`（支持空格开头的连续续行）→ 压入当前容器 `pending-attrs` 并预留显式 `id`；
     3. ATX 标题 `#`+ → 开 `heading` 叶子，入队 `headings` 待 Pass 1 尾统一分配自动 ID；
     4. 链接定义 `[label]:` → 开 `link-def` 叶子（消费 `pending-attrs`，清空 `prev-table`）；
     5. 脚注定义 `[^label]:` → 开 `footnote-def` 容器（独立 `out-buf` 与局部链接表，
        推进 `col` 后继续本循环，自然支持同行链式 `[^a]: [^b]: text`）；
     6. Div 围栏 `:::`（有类名或无待闭合外层 div）→ 开 `div` 容器（消费 `pending-attrs`
        并合并类名）；
     7. 题注 `^ ` → 若当前容器 `prev-table` 非空则开 `caption`（覆盖同一表格之前空行隔开的
        旧题注，消费 `pending-attrs`），否则开 `orphan-caption`；
     8. 引用 `>` → 开 `blockquote` 容器，推进 `col` 后**继续本循环**；
     9. 分隔线 `---`/`***` → 发出 `thematic-break` 叶子；
     10. 管道表格 `| ... |` → 开 `table` 叶子；
     11. 列表标记（bullet / ordered / task / definition）→ 若栈顶或刚闭合处存在兼容 `list`
         则追加新 `list-item`（同时完成单字母罗马/字母列表消歧），否则新开 `list` + `list-item`；
         推进 `col` 后**继续本循环**；
     12. 其余 → 开 `paragraph` 叶子，收入 `(first-nonblank . line-end)`。

### 关键规范边界对照

| 语法边界 | 新引擎处理方式 | 对齐依据 |
|---|---|---|
| 列表紧/松（`tight`） | 仅在项间空行（且前项未以子列表结尾）或项内非围栏、非紧接子列表的空行处将 `list.ir` 的 `tight` 置 `nil`。 | `djot--parse-list`、上游 `lists.test` |
| 单字母罗马/字母消歧 | 首项为单字母 `i`/`v`/`x`/`c`/`d`/`l`/`m` 时暂记为罗马；第二项到达且为紧邻字母（如 `i.` 后接 `j.`）时原地改写 `list.ir` 的 `style` 与 `start`。 | `djot--disambiguate-roman-style` |
| 定义列表（`: term`） | 若标记后紧接代码围栏，发出空 `term` 并将围栏放入 `definition`（续行多剥 1 空格）；否则首空行前文本形成 `term`，首空行后块形成 `definition`。 | `djot--push-definition-item` |
| 脚注作用域与合并 | 同层重复定义后写覆盖前写；嵌套脚注按源层级合并到外层且**只补缺不覆盖直接定义**；脚注正文内链接定义不污染外层 `links`，渲染时正文可见文档 `links`。 | `djot--finish-scan`、`djot-test-nested-footnote-order` |
| 顶层与嵌套标题 | 仅 `doc` 直接子级标题开关 `section`；有显式 `id` 时整组属性上移 `section`，自动 `id` 时用户属性留在标题；嵌套标题不发 `section`，直接带 `id`。 | `djot--push-heading` |
| 孤立题注与多题注 | 无所属表格的 `^ ` 形成 `orphan-caption`（不发公开事件，仅保留源坐标供编辑器高亮）；表格后空行隔开多份题注时仅保留最后一份。 | `djot--table-caption`、指南第 66 例 |
| 单行列表项与段尾空白 | 单行列表项段落标记 `single-item-p`，与 `partial-end-p` 一并传入 `djot--paragraph-last-line`，保留末尾转义空格（9365）规则。 | [兼容策略](compatibility.zh-CN.md#文件结束与实际换行) |

### 源码偏移换算（B3 / B4 地基）

每个文本叶子保存 `slices = [(raw-beg . raw-end) ...]`：

- **普通解析（零额外分配）**：单行叶子直接 `(substring src raw-beg raw-end)`；多行叶子按
  `slices` 拼出带 `\n` 的逻辑串交给 `djot--push-inlines`，不建坐标表。
- **源码查询 / 编辑器模式**：对当前多行段落构造轻量行偏移表 `[(logical-start raw-beg raw-end) ...]`
  （通常 1–5 项）。将行内逻辑下标 `k` 换算回原文偏移只需一次线性扫描或二分 $O(\log L)$：
  `raw = raw-beg + (k - logical-start)`。
- 该机制彻底取代 [djot-incremental.el](../djot-incremental.el) 的 `'djot--origin` 逐字文本
  属性打标（`djot--source-tag`）与 `djot--source-line-map` / `djot--source-splice` 双轨映射。

### Emacs 多字节字符串缓存约束（维护者必读）

Emacs C 层 `string_char_to_byte` 仅维护全局单槽位置缓存。若输入包含任意非 ASCII 字符
（`(> (string-bytes src) (length src))`），在顺序遍历大串 `src` 的过程中触碰另一个多字节
子串（如 `aref`/`string-search`），会立刻冲掉 `src` 的位置缓存，导致下一次对 `src` 的
`substring`/`string-search` 从字节 0 重新线性计数，使总复杂度退化为 $O(N^2)$。

因此 B2b 维护以下两条不变量：

1. **纯 ASCII 文档（`(= (string-bytes src) (length src))`）**：Emacs 走 $O(1)$ 指针直址，
   Pass 1 只存合并后的连续切片 `(beg . end)`，Pass 2 按需直切。
2. **多字节文档（`(> (string-bytes src) (length src))`）**：Pass 1 主循环仅对 `src` 做
   单调前向扫描与 `(substring src ...)` 切出叶子文本存入 IR，**严禁在主循环内扫描切出的
   多字节子串**（表格单元格拆分留在 Pass 2，标题去脚注推迟到 Pass 1 主循环结束后的
   `djot--resolve-pass1-headings`），确保 Pass 1 与 Pass 2 全程严格 $O(N)$。

### B2b 过渡期兼容与分步收尾

为确保 **B2b** 单独落地时现有 255 条 ERT（含增量编辑、源码路径与 `djot-mode` 测试）全部保持绿色，
同时避免把 B2b 与 B4 揉成一个失控大改动，过渡期采用三层隔离：

1. **公开 API 100% 保持兼容**：`djot-parser-create`、`djot-parser-next`、`djot-parse`、
   `djot-events-to-html`、`djot-render-html`、`djot-render-region`、`djot-render-buffer`、
   `djot-render-file` 行为、事件顺序与只读约束零变化；`djot-parser` 额外支持 `(funcall parser)`。
2. **B2b 内部薄桥接层**：过渡期保留 [djot-incremental.el](../djot-incremental.el) 依赖的
   最小内部适配（包括在 Pass 2 消费块 IR 时，当 `djot--source-block-function` /
   `djot--definition-function` / `djot--definition-item-function` 非空时直接用原生 `beg`/`end`/
   `body-beg`/`close-beg` 触发通知，以及保留 `djot--parser-ctx` 读取 `links`/`footnotes`）。
3. **B3 → B4 彻底拆除过渡层**：B3 拆解行内大函数并接入 `slices` 轻量行偏移换算后，
   B4 重写/瘦身 `djot-incremental.el` 直接消费原生偏移块 IR 与 `oclosure` 观察者，
   正式删除 5 个全局观察变量与 `'djot--origin` 文本属性打标。
