# djot.el 维护者架构指南

第一次读解析器，可以先跟着[源码阅读指南](reading-djot.md)追踪一份文档的 36 个事件。
按语法章节定位实现和测试时，先看[章节对应表](../spec/conformance.md)。
当前实现的规范版本和上游升级方法见[规范快照](../spec/README.md)。
选择读取接口或评估优化时，参阅[时间与空间复杂度](complexity.md)。

从一个症状定位代码时，先看事件，再看 HTML。用同一份输入分别调用
`djot-parse` 和 `djot-render-html`。如果事件已经错位，先检查块边界和行内配对。
如果只有 HTML 不符合预期，先看渲染器怎样消费这些事件。

| 要排查的现象 | 从这里读起 | 相关测试 |
|---|---|---|
| 标题 ID 或前向链接错误 | `djot--block-parse`、`djot--resolve-pass1-headings` | `djot-test-heading-punctuation`、`djot-test-forward-heading-references` |
| 列表续行掉到外面 | `djot--pass1-open-list-item`、`djot--pass1-try-list-sibling` | `djot-test-indented-list-prefixes` |
| 引号、强调穿过标签边界 | `djot--inline-pairs`、`djot--pop-through` | `djot-test-crossing-quote-boundaries`、`djot-test-label-scope` |
| 图片描述或隐式引用丢字 | `djot--label-piece`、`djot--finish-reference`、`djot--push-image` | `djot-test-nested-implicit-labels` |
| 脚注顺序不一致 | `djot--record-footnote-ref`、`djot--next-footnote` | `djot-test-nested-footnote-order`、`djot-test-image-note-numbering` |
| 只在编辑之后出错 | `djot--edit-before`、`djot--edit-after`、`djot--edit-refresh` | `djot-test-incremental-local-edits`、`djot-test-block-index-edits` |
| 选区或模式切换异常 | `djot--current-block`、`djot--mode-cleanup` | `djot-mode-test-mark-and-narrow`、`djot-mode-test-switch`、`djot-mode-test-kill` |

核心解析器见 [djot.el](../djot.el)，HTML 渲染与交互命令见 [djot-html.el](../djot-html.el)，
编辑缓存见 [djot-incremental.el](../djot-incremental.el)，主模式见 [djot-mode.el](../djot-mode.el)
及其内部子模块（见[模块分层与依赖图](#模块分层与依赖图)）。
在 Emacs 中用 `M-x imenu` 跳转到符号。公开调用约定见 [README](../README.md#公开接口)。

## 基础模块的维护边界

第五轮复核后，解析器和缓存算法进入稳定维护期。新的规范裁决、可复现的错误、版本兼容问题，
或经过对照测量的瓶颈，都可以重新评估相应实现。先保留反例或基准，缩小改动范围。
测试、独立差分和不变量检查可以继续加强。

| 模块 | 已稳定的部分 | 后续开发的边界 |
|---|---|---|
| `djot.el` | 两遍解析、行内显式栈、观察者、事件顺序和 Pull 中途交接 | 以 `6a43210` 为复核基线，FV2 的 `d01fa4a` 修复了[方括号退栈](formal-verification.md#为什么退栈要先检查头槽)。渲染回调放在消费端。已知的深层容器和多字节目标开销见[复杂度说明](complexity.md) |
| `djot-incremental.el` | 两套位置索引、延迟偏移、局部提交与回退、只读快照 | 顶层块与事件分片没有一一对应关系，不能向消费者暴露可变索引或取走 Font Lock 的重绘范围 |
| `djot-html.el` | 默认片段、整页导出及两种事件来源的既有行为 | 扩展回调放在渲染端。解析器保持独立，回调不得污染事件或写错缓冲区 |
| `djot-mode.el` | 既有编辑命令、键位、缓存与清理约定（含 5 个内部子模块 `djot-mode-{base,outline,nav,edit,blocks}.el`） | 保留按需查看 HTML 及本地图片内联显示。按缓冲区管理状态和清理资源，不为[暂缓的排版预览](roadmap-pesudo.md)引入后台任务 |

## 一份输入的三条读取路径

```mermaid
flowchart TD
    S["去属性原始字符串 src"] --> P1["Pass 1 · 单遍开放容器栈扫描 (djot--block-parse)"]
    P1 --> IR["扁平块 IR 向量 + 定义表 (links / footnotes / used-ids)"]
    IR --> P2["Pass 2 · 按块懒展开 (djot--emit-ir-range / djot--push-inlines)"]
    P2 --> A["全量解析 (djot-parse) · 正文整体反转"]
    P2 --> Q["Pull (djot-parser-next / funcall) · 按块补队列，逐事件返回"]
    P2 --> H["HTML (djot-render-html / djot-export-html) · 按批消费"]
    A --> L["文档顺序的只读事件列表"]
    Q --> N["逐个返回事件"]
    H --> R["HTML 渲染器 (djot-html.el)"]
    L --> R
```

`djot-parser-create` 调用 `djot--block-parse` 完成 Pass 1：直接以原始字符串偏移扫描整篇文档，
生成扁平块 IR 向量，同时收集显式链接和脚注定义。块属性中的显式 ID 全局预留，
包括脚注内的 ID。随后按文档顺序为各层标题分配自动 ID。
因此即使调用者只要第一条事件，也要先完成全局块扫描。含标记的标题此时已解析一次行内内容，用来生成自动 ID 和纯文本引用名。
Pass 1 结束后引用表不再变化，Pass 2 只按消费方式展开正文。

- `djot-parse` 一次收集正文 IR 展开后的事件，然后按首次引用顺序追加脚注。
- `djot-parser-next`（或直接 `(funcall parser)`）每次返回一个事件或 EOF 的 `nil`。
  空队列由 `djot--parser-refill` 补充。正文阶段跳过不发事件的定义与孤立题注，
  读到首个产生事件的顶层块为止。脚注阶段按项补充。
- [djot-render-html](../djot-html.el#L1011) 统一接受 Djot 字符串、事件列表或
  Pull 游标（字符串路径为其创建新解析器），与 `djot-export-html` 共用
  `djot--render-html-string`。
  各 HTML 入口均可复用 `djot-html-options` 或传入单次[渲染回调](../README.md#自定义-html-输出)。
  直接消费解析器时，`djot--html-batch-lines` 默认 32，按每行 64 字符估算为 2,048 字符，
  批次在完整顶层块边界结束。紧列表 `<p>` 抑制由布尔栈
  `tight-stack` 跟踪（进入 `blockquote`/`div` 时压入 `nil` 隔离，并在 `djot--html-resume` 中同步恢复）。

`djot--make-parser` 返回一个可调用的 `djot-parser` `oclosure`（`djot-parser-p`），持有
`ctx`、`blocks`（Pass 1 块 IR 向量）和 `state`（热路径可变游标 `djot--pstate`）。
阶段依次是 `blocks → footnotes → done`。正文结束时先调用 `djot--close-sections` 关闭章节。
读脚注正文也可能发现新引用，必须等候选队列耗尽才能结束。

**事件所有权。** 构造批次时用 `push` 逆序累积，交给消费者前再恢复文档顺序。
共享的事件常量和已返回的快照都应视为只读。当前批次要补写元数据时，替换私有
链表节点的 `car`。直接改一个共享的 `(start strong nil nil)` 会影响其他位置。

- `djot--plain-string` 可借用无文本属性的输入。Pull 游标耗尽前，调用方应保持源串不变。
  `djot--record-footnote-ref` 只向当前游标的私有队列追加项。
- `djot--attrs-update` 和 `djot--attrs-alist` 改写私有累加器。`djot--attrs-merge`
  可以共享未变键值。HTML 层折叠大小写时仅替换新建列表中的节点。
- `djot-buffer-events` 拼接分片时复制列表骨架，允许复用只读事件和尾部。
  编辑刷新只替换私有分片槽。测试 `djot-invariants-retained-endnotes` 在源缓冲区
  销毁后再次导出旧列表，检查属性与尾注引用仍然可用。

### 从 Pull 交给 HTML

`djot-parser-next` 交付的是只读事件，解析器自身是可推进的游标。`djot-render-html`
接收完整列表时不会修改它，接收解析器时会从当前位置读到 EOF。比如读掉 `# Title` 的
`start section` 和 `start heading` 后，剩余 HTML 为 `Title</h1>\n</section>\n`。
重新开始渲染需要新解析器或完整事件列表。

渲染器需要知道已打开的标题级别、列表标签、表头单元格、脚注编号和紧凑列表项深度。
`djot--pstate-batch-head` 只保存部分已读批次的表头，队列仍由 `djot--pstate-events` 指向。
最后一条事件交付时清空 `batch-head`。只有中途切换才由 `djot--html-resume` 回看当前批次的已读前缀。
图片在开始事件处由 `djot--push-image` 输出，切换时若已进入图片描述，就跳过余下描述及其中嵌套的图片。
跨批次的章节和脚注区有固定的 HTML 结束标签。HTML 直接消费局部队列，只恢复结束标签需要的状态，
无需构造通用游标的完整开放容器快照。

整页导出也直接消费原游标。需要自动标题时，`djot--html-consider-title` 从未读的标题开始事件
在当前批内向前看，优先首个非空一级标题，保留首个非空标题作后备。标题查找不移动实际游标。
同一标签上的属性名大小写冲突由 `djot--html-attrs` 在写出时处理，规则见
[HTML-02](../spec/clarifications.md#html-02-html-派生属性与用户属性唯一性)。

`djot--render-html-string` 接管解析器的队列后，用局部游标逐条消费事件，把片段收集到逆序字符串列表，
分批拼接后返回完整片段。`close-stack` 只存结束时还需要的数据。
标题和脚注项分别压入级别和编号，列表和单元格压入标签名。
常规渲染与中途交接共用 `djot--html-list-tag` 和 `djot--html-cell-tag`。
若新增需要回看开始事件的结束标签，应同时检查正常分派和 `djot--html-resume` 的压栈与出栈。

脚注编号可跨批次。`djot--pstate-footnotes` 内的 `djot--fn-numbers` 记录首次引用分配的编号，
Pull 和渲染器共用。已交付的段落结尾无法回写，若此时遇到脚注项结尾，回链会单独占一段。
`djot-test-render-partial-notes` 和 `djot-test-handoff-at-every-event` 覆盖这些边界。

### 渲染回调的边界

[五个可选回调](../README.md#自定义-html-输出)由各公开入口通过 `djot--resolve-html-options`
（整页导出另经 `djot--resolve-export-options` 校验标题与页面字符串选项）
将单次 `options` 逐键合并到全局 `djot-html-options` 之上（不原地修改任一 plist，显式 `nil`
可关闭继承项，独立页面键依次回退到五个 `djot-export-*` 定制项），在进入 `*djot-html*`、
临时写盘缓冲区、读写磁盘或接管外部 Pull 游标之前完成校验与解析。片段和整页共用
`djot--render-html-string`，自动标题和图片描述直接从原始事件提取。
代码块和数学公式在读到开始事件时才收集正文并调用相应函数。若交接前已读过开始事件，
后续正文与结束标签按默认规则输出。回调返回 `nil` 时用原始内容执行默认转义和包装。

调用回调时传入字符串和属性表的副本，连同属性键值一起隔离，防止影响原始事件、默认回退和缓存快照。
回调结束后恢复当前缓冲区，返回的字符串去掉 Emacs 文本属性，避免预览内容继承 `read-only` 而无法再次刷新。
回调自身应通过返回值提供输出，避免直接写入源缓冲区或预览缓冲区。

`:url-handler` 的调用顺序是先改写链接或图片的派生地址，再合并显式属性并转义。
例如 `[x](u){href=w}` 将 `u` 交给回调，最终仍由显式小写属性写出 `w`。
维护时应同时验证小写覆盖、大写冲突、未解析引用和嵌套图片，避免把这个扩展点当作最终 URL 过滤器。
未解析的具名图片省略默认 `alt`，HTML 路径只需越过描述，避免拼接会被丢弃的字符串。

## 块边界与缩进

核心解析器采用**两阶段单遍开放容器栈**模型（详情见下文[单遍开放容器栈块解析器设计](#单遍开放容器栈块解析器设计b2a)）：

- **Pass 1（`djot--block-parse` / `djot--pass1-process-line`）**　直接在原始字符串 `src` 上用
  `(string-search "\n" src pos)` 推进 `(line-beg, line-end, next-pos)`，不预先创建整篇行向量。
  每行沿开放容器栈 `djot--bstate-cstack` 自外向内匹配容器前缀（`div`、`blockquote`、`list`、
  `list-item`、`footnote-def`），产出扁平块 IR 向量（`djot--ir`）。
- **Pass 2（`djot--emit-top-batch` / `djot--emit-ir-range`）**　顺序消费已定型的块 IR，按需调用
  `djot--push-inlines` 展开行内事件。容器开头 IR 的 `end-idx` 指向闭合节点，供分批时跳到下一块。

Pass 1 关闭容器时回写开头 IR 的 `end` 与 `end-idx`。列表紧密度（`tight`）及单字母罗马/字母列表的
消歧结果（`djot--pass1-list-compatible-p`）写入列表的 `meta`。`djot--pass1-open-code`、`djot--pass1-open-div`、
`djot--pass1-open-blockquote` 与 `djot--pass1-open-list` 均在同一条行扫描循环内处理同行嵌套，
不再需要独立的双轨工作栈或前缀剥离器。

### 段落、容器与题注

- **段落与懒延续**：`djot--pass1-try-leaf-cont` 在所有外层容器匹配时继续活动叶子；
  若内层容器失配，Case D 借助 `djot--block-line-kind` 判定是否允许懒延续（`paragraph`、
  `heading`、`caption`、`orphan-caption`、`term`），且优先尊重外层 `div` 闭合围栏
  （`djot--div-closer-colons` / `djot--cstack-matching-div`）。段落内看起来像定义、标题或围栏的行不会登记为独立块。
- **列表与定义列表**：`djot--list-plausible-p` 快速过滤非列表行，再由 `djot--list-marker-match`
  提取标记与缩进。命中外层 `div` 闭合符时，`djot--pass1-note-item-blanks` 只对 `div` 之外的祖先
  列表项生效，避免将 `div` 内正常结束的列表误标为 loose。定义列表标记后同一行直接跟
  任意非属性块级标记（如列表、标题、围栏代码块、引用、表格等）时，`djot--pass1-open-blocks`
  确认块类型后，由 `djot--pass1-start-block` 发出空 `term` 并打开 `definition` 承接该块。
  标题和非空词条保留行尾空白，只在关闭叶子时裁剪最后一条内容行。此时切片仍按逆序排列，首个切片记录末行的终点。
  这样跨行代码中的空格、制表符和定界符位置都能保留。
- **多行块属性**　`djot--attr-src` 在原串上维护行末与下一行的绝对偏移。续行从容器前缀后的
  `col` 开始，显式连接的引号值可保留前导空白。失败时不推进主游标。
  第一次需要续行时，[`djot--attr-context`](../djot.el#L1333) 把实际匹配的容器转成两项信息。
  物理前缀依次记录引用标记和缩进，连续的列表项与脚注缩进可以相加。`list` 与 `div` 自身不消费字符。
  另一项是最近的引用或脚注定义以内，所有 `div` 中最小的围栏宽度。列表项不会遮住外层 `div`。
  试读只需知道围栏能否关闭任一容器。主扫描仍用 `djot--cstack-matching-div` 选出具体帧。
  首次跨行失败后，当前 `djot--bstate` 才建立 `attr-misses`。后续试读以 `(col . state)` 为键，
  其中 `col` 是前缀后的绝对偏移，`state` 区分属性之间、注释内和引号内。
  整次试读失败才记录路径。各键共用本次的前缀与围栏宽度，不保留容器帧。
  只有物理前缀相同且新围栏条件至少同样严格时才复用失败。
  见[正确性推导、反例与空间代价](complexity.md#多行块属性的失败试读)。
- **标题名称**　`djot--heading-plain-text` 把原始换行留给行内解析器。提前把换行替换为空格，
  会把硬换行的反斜杠和新空格误读成不换行空格，导致两侧文字粘连。
  `djot--label-piece` 对两种换行都返回 LF，`djot--slugify` 和 `djot--normalize-ref`
  分别把它折叠为 ID 分隔符和引用名空格，见 [HEADING-01](../spec/clarifications.md#heading-01-标题换行在自动-id-和纯文本引用名中按空格处理)。
  [Pass 1](../djot.el#L2551) 先去除原文中的脚注标签，再由 `djot--normalize-ref` 折叠换行。
  含标记的标题另有纯文本引用名，在所有标题的原文登记之后补入，两次都由 `djot--register-heading-link` 只填空缺。
  因此 `[H][]` 在 `# *H*` 前后都指向 `#H`，见 [HEADING-05](../spec/clarifications.md#heading-05-标题的隐式引用不分前后)。
- **表格与题注**　Pass 1 在行首找到竖线后，用 `djot--table-row-p` 检查末尾竖线。
  [末端检查](../djot.el#L926)搜索反斜杠、反引号与 LF，避免从文档原串的一行搜入后续行。
  Pass 2 的 `djot--table-row` 先识别对齐分隔行，数据行交给
  [djot--split-table-cells](../djot.el#L1005) 在拆格的同一遍扫描中确认末尾竖线可见。
  末尾竖线被转义或落在未闭合的代码跨度内时返回 `nil`。普通路径与 `with-maps` 路径
  都用 `djot--trim-content-end` 按反斜杠奇偶性保留尾部转义空格。转义竖线自身非空白，
  只需在原行上裁掉首段开头和末段结尾的空白，再拼接文字并按需建立映射。单遍指数据行拆格，仍须区分
  [块边界检查和编辑签名](#表格的局部更新)。
  紧跟表格（允许间隔空行）的 `^ ` 形成 `caption` 并挂在 `djot--table-meta-caption` 上，
  多份题注取最后一份；无所属表格的 `^ ` 记为 `orphan-caption`（不发公开事件，仅向 observer 报告源码范围）。
- **无换行末行（EOF）**：`djot--ctx-no-final-lf` 与 `djot--partial-slice-end-p` 统一取代旧的跨层
  `partial` 传播——任意叶子只需检查末切片终点是否等于 `(length src)` 且源码无尾换行即可判断。
  单行列表项标记 `single-item-p`，保留段尾转义空格的兼容规则。
  `djot-test-caption-block-edits` 和 `djot-test-definition-block-edits` 检查编辑后归属变化及快照稳定性。

### 脚注边界与引用顺序

`djot--pass1-open-footnote` 在当前行压入 `footnote-def` 容器帧，并为其分配独立的 `out` 缓冲区与
`djot--fn-scope` 作用域。脚注首段可从冒号后同行开始；段落内普通续行可省略缩进，空行后另起一段
须缩进到脚注标记右侧；无缩进的新块或同级定义会触发容器回卷并结束脚注。代码围栏内的空行保留，
围栏关闭后的正文不会被当成续行。[指南第 71 例](../spec/djot/doc/syntax.html#L1700)覆盖前两段惰性续行。

脚注正文中的 `[^b]: text` 若仍在未闭合段落内，按行内引用和文字处理；空行后缩进则开启子脚注。
定义作用域按下列规则合并。

- `djot--pass1-close-frame` 关闭脚注时将正文 IR 向量写入所属作用域的 `direct` 表，
  同表内后写覆盖前写。父级 IR 只保留 `footnote-def` 定位节点。
- 首次开启子定义时，[djot--pass1-register-note-table](../djot.el#L1996) 为所属脚注创建
  `direct` 表，压入文档作用域的 `nested` 列表。每张表只有所属作用域负责写入。
  所有容器关闭后，[djot--pass1-merge-notes](../djot.el#L1816) 恢复作用域开启顺序，
  每张表只遍历一次，只补顶层缺失的键。未包含子定义的脚注无需登记表。
  因此同名嵌套定义以先开始的作用域为准，父作用域先于后代，顶层直接定义始终优先。
- 脚注内部的 `link-def`（含未引用与嵌套脚注）按文档顺序直接写入根作用域 `links` 表并触发 `on-def`
  （[REF-03](../spec/clarifications.md#ref-03-脚注定义内的链接定义全局生效)），同时发射源码 IR 节点供编辑器定位。
  见[合并依据与开销](history/quality-audit-3/notes.md)、`djot-invariants-note-winners`
  和 `djot-invariants-nested-note-transfers`。

输出编号由 `djot--record-footnote-ref` 按首次可见引用分配。图片描述中的引用既不入队也不触发
`inline footnote-ref` 回调，重复引用复用编号。`djot--next-footnote` 逐项展开已入队脚注的 IR 正文，
新发现的引用追加到队列尾部。缺失定义保留空段落，由 HTML 渲染器插入回链。
`djot-test-footnote-queue-and-backlinks` 与 `djot-test-lazy-note-edits` 覆盖这些边界。

## 行内主循环

`djot--push-inlines` 在同一个字符串上移动游标。`beg` 和 `len` 表示当前半开区间
`[beg, len)`，其中 `len` 是绝对结束位置。`i` 指向下一个待处理的字符。
正则表达式 `djot--inline-special-re` 跳过普通文字。`next-hit` 保存下一个触发位置，未命中时取整串长度。
子层只推进到自己的终点。退回父层或进入连续定界符的间隙时，只要 `i` 没有越过 `next-hit`，就沿用该结果。
每轮必须前进、进入更小的子区间或退出当前层。解析失败时尤其要检查游标是否仍在原处。

| 状态 | 作用范围 | 维护时要注意 |
|---|---|---|
| `run-start`、`chunks` | 尚未输出的文本 | 转义和注释可能断开源字符串。进入子层前用 `djot--flush-text` 合并片段 |
| `pairs` | 同一行内字符串 | 按需建立的配对索引。进入子层时继续使用，不重复猜测外层边界 |
| `child`、`frames` | 当前嵌套路径 | 子层指定开始、结束、关闭事件和父层恢复位置。退出时恢复父层的局部状态 |
| `run-gaps`、`active-gaps` | 一串连续定界符 | 分别属于即将进入的子层和当前层。处理两个闭合标记之间的文字时，当前帧仍在栈上 |
| `deferred`、`ref-depth`、`labels` | 隐式引用 | `deferred` 随子层入栈。只对待补写的开头计数，计数归零时解析收集的标签区间 |
| `pending` | 正在检查的链接或图片目标 | 配对阶段暂存标签开头、结束位置和进入目标前的方括号栈 |
| `replay` | 当前行内输入的属性恢复区间 | 用一对位置跳过区间内的属性候选，仍允许其他行内规则处理文字 |

### 跟踪一次嵌套

遇到 `*plain*` 这样的简单叶节点，`djot--inline-read-delimiter` 检查开头，
`djot--plain-delimiter-close` 检查结尾，主循环可以直接输出
（`{_` 和 `{-` 在行内均保留给显式定界符，见下文）。
第一次需要处理竞争的开头时，`djot--inline-pair-at` 调用 `djot--inline-pairs`，从左向右确定配对。
此后主循环和所有子层只读这份索引。纯文字、转义符或简单强调可以完全跳过建表；
如果当前区间内找不到 `]` 或 `}`，`djot--istate` 用 `no-rbracket` 或 `no-rbrace`
记住这次失败。后续标签开头也跳过全文左花括号检查，避免在一串未闭合的 `[` 之后有
一个 `{` 时反复扫描。确认后面没有 `}` 后，遇到 `{` 时跳过属性组试读，仍处理显式引号。
简单强调、行内代码和数学公式也通过 `djot--inline-attr-index` 复用这次判断。
只有尚未建表时才使用这些标志，进入子层后由共享索引决定配对。
自动链接直接在主循环中读取，无须创建 `djot--istate`。后接属性仍单独报告源码范围。

在尚未建表且整份行内输入没有 `{` 时，词内撇号和完整的简单链接、图片也能跳过建表。
`djot--inline-unbraced-p` 缓存检查结果。`djot--plain-label-suffix` 只接收完整的简单目标或引用键。
只找到 `]` 仍需建表，后面的 `]` 可能另接后缀。左花括号限制同样适用于撇号，
因为建表与否会影响后续属性和显式定界符的竞争，见[反例](history/parser/guide-recovery.md#行内捷径的边界)。

输入 `*[a *b*](u)*` 时，先确定内层 `*b*`，再确定链接和外层强调。
发出事件时仍按源码顺序，先输出外层开头。

```elisp
((start paragraph nil nil)
 (start strong nil nil)
 (start link nil (:href "u"))
 (str "a ")
 (start strong nil nil) (str "b") (end strong)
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
  此时裸 `]` 只把方括号头槽退到前一个候选，原来的帧仍在 `stack` 上。以后跨层退栈时，
  只有当前槽还指向所弹帧时才能写回其 `prev`，否则会重新启用已失去资格的方括号。
  见[双重降级反例](formal-verification.md#为什么退栈要先检查头槽)。
  `[a]b](x)` 则允许后面的 `]` 接上后缀。`[x_y](x_` 虽然没有完整目标，`](` 仍会截断标签内部的配对。
  `][` 会暂存标签末尾，引用名中若有定界符先闭合到外层，暂存的标签也会失效。
- 自动链接 `<...>` 与反引号代码、符号一样在配对扫描阶段整体跳过，其内部的 `]`、`)`
  与定界符不参与外层标签、链接目标或强调配对；未构成自动链接的 `<` 由局部回退立即放行。
- `[a *word*][]` 必须拿到子事件才能确定引用名 `a word`。`djot--finish-reference`
  将结果写回预留节点。`deferred` 的结构是 `(CELL . ATTRS)`，`CELL` 指向逆序事件链表中
  为开头预留的那个节点。补写时只替换这个节点的 `car`，不改变其他事件。
  纯文字标签可立即解析。对延迟解析的标签，若引用表为空且无需给图片保留引用名，
  跳过文字拼接。浅层用 `djot--label-content` 直接读取，只有一层待解析祖先时，外层至多再读一次。
- [djot--finish-reference](../djot.el#L3500) 在需要取名且已有至少两层待解析祖先时，
  把开闭事件单元记入 `djot--label-span`，后续待解析标签也加入同一组，按闭合次序逆序收集。
  开头暂存种类和属性，允许继续附加属性。最外层关闭时，`djot--label-text` 沿逆序
  事件链走一次，记录相对规范化文字末尾的距离。空白只在两段非空文字之间写入一个空格，
  子标签边界的分隔空格由父标签使用。原始事件文字不变，图片 alt 继续从原事件读取。
- [djot--resolve-labels](../djot.el#L3462) 复用与上一次相同的非空区间查找结果。
  引用表非空且累计取键长度超过规范化文字长度与键数之和时，才建立本组的键长索引。
  覆盖整串的键直接复用规范化文字。每个引用单独合并属性，查找结果不跨组保留。
  相同长度的候选仍需精确匹配，
  未解析图片仍须提供 `:reference`。见[标签区间与剩余成本](history/quality-audit-3/labels.md)。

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
  索引中的 `note-end` 让目标内已配对的脚注标签保留反斜杠。目标的其余部分按
  `djot--scan-destination` 的规则解码。显式引用后缀 `[key]` 单独取原文并规范化空白。
- `[x](a[b])` 中，`[b]` 没有后缀，内层 `[` 仍可能接后续标记，外层目标无法确认。
  `[x](a[b](u))` 中，第二个 `](` 改为读取内层目标。`[x](][b)` 中，同一个标签开头被改作引用，
  原来的 `)` 不再能确认链接。所有情形都复用同一轮配对，不沿目标递归。
- 复杂目标只在确认后解码。未闭合的目标仍可输出内部已完成的行内事件。
  已确认的 `)` 限制解码阶段的正则搜索范围。内部连续的 `)` 一次跳过，原样保留在目标中。
  参阅 `djot-test-destination-labels`、`djot-test-destination-precedence` 和
  `djot-test-nested-label-ownership`。`target-parens` 与 `target-labels` 分别测量目标内的圆括号和标签增长。

### 属性归属与失败恢复

- `djot--parse-attrs-at` 同时识别注释的两种结束方式，即下一个 `%` 或属性组的 `}`。
  `djot--parse-consecutive-attrs` 合并连续的有效组，后续组出错时保留已经完整的部分。
  行内的 `{_k=v}` 保留为字面量，`{_k=v_}` 形成显式强调，`{ _k=v}` 才能设置属性。
  块属性独立处理。参见 [ATTR-01](../spec/clarifications.md)。
- 已有配对索引时，`djot--inline-attrs` 读取其中的属性和结束位置。没有竞争开头的简单文字可以直接读属性。
  `djot--index-inline-attrs` 用 `replay` 保存候选起点和已经检查过的注释或带引号的值的结束位置。
  如果解析失败，这段原文仍可形成符号、链接或脚注，里面的左花括号不再开启另一个属性组。
  位于失败范围内的后缀不能向前抓取范围外的标签。
- 纯文字上的属性修饰最后一段可见文字中的末词。转义和注释能把几个源片段合并成同一条 `str` 事件，
  `djot--wrap-last-word` 在原串的最后一段内向前查找词首，再输出先前的片段和带属性的词。
  空组或注释前的空格不紧邻其后的硬换行。
- `(footnote-ref LABEL ATTRS)` 统一为 3 元组，无属性时第三项为 `nil`。收集和增量更新继续按第二项识别脚注，
  `djot--push-note-reference` 在渲染各次引用时才决定 ID 归属。图片描述中跳过引用及其属性。
  具体冲突策略见[兼容策略](compatibility.md#属性恢复与脚注锚点)。

### 段落末尾的转义

Pass 1 不再预先切行，而是直接记录原始字符串的半开行切片，并结合 `djot--ctx-no-final-lf` 判断末行是否有物理换行。
`djot--paragraph-slices-text` 与 `djot--paragraph-last-end` 去掉普通尾随空格：
若文件直接结束，最后一串反斜杠的奇偶数决定紧随其后的空格是否被转义；
行内读取器仍需要看到制表符，以区分字面空白和硬换行前的空白。

`djot--hardbreak-end` 只在最外层使用段落的终止信息。闭合标签或强调的子区间不能借用段尾的换行。
未闭合的反引号延伸到段尾，其中反斜杠是字面字符。局部重读 `djot--edit-paragraph` 时，
末尾的 LF 可能刚被添加或删除，须检查当前缓冲区切片，不复用旧上下文中的标记。

`djot-test-incremental-drafts` 检查逐字输入、删除和恢复。完整的[编辑回放](../test/corpus/README.md#残缺输入与编辑回放)
还核对 3331、13552 的原文与短例，具体取舍见[残缺标签](compatibility.md#残缺标签与失效后缀)。

## 预览和文件输出的失败处理

`djot--display-preview` 先在源缓冲区完成 HTML 字符串渲染并校验目标预览缓冲区，
只读源可以正常预览；渲染回调看到的是源缓冲区及其目录，首次预览若在渲染、模式钩子或显示阶段出错不会残留孤立的 `*djot-html*`。
目标只读、正在访问文件或是间接缓冲区时拒绝替换。
预览内容、光标和缩窄范围要一起恢复，因此 `save-excursion` 和 `save-restriction`
包住整个 `atomic-change-group`，回滚时先撤销更改，再恢复原有位置。
`djot--replace-preview` 在同一更改组内一次性擦除并插入整段 HTML 字符串，保留正常的缓冲区变更钩子以刷新语法与着色缓存；
若 `*djot-html*` 已派生自 `html-mode` 则调用 `font-lock-flush` 保留既有局部次模式，否则初始化 `html-mode`。
调用 `display-buffer` 也在更改组内，显示动作仍在源缓冲区中执行。
模式钩子的其他副作用和窗口布局不受文本撤销保护。

`djot-export`（通过 `djot--buffer-visited-file` 兼容间接缓冲区的关联文件）经 `djot--check-output-target` 校验输出目标；
`djot-render-file` 与 `djot-export-file` 经 `djot--prepare-file-target` 先拒绝覆盖输入文件，再读取 UTF-8 源文件并校验输出路径可写（缺失输入优先报 `file-missing`）。
三者均在调用方缓冲区完成字符串渲染（整页导出由 `djot--wrap-html-page` 包装独立 HTML5 页面），再交 `djot--write-file-atomically` 原子写出。
写入前先解析目标的符号链接，通过 `djot--same-file-target-p` 拒绝覆盖输入，检查写权限，然后在目标目录下创建临时子目录。
使用原文件名写出，保留按文件名选择处理程序的行为。已有目标沿用普通权限位。
替换会改变文件身份，其他硬链接仍指向旧文件。

`djot--install-output` 在 Windows 上先移开旧文件，避免覆盖式重命名失败时丢失原件。
安装失败时尝试移回，若恢复也失败，错误信息会指向保留下来的原件。
`djot--cleanup-output` 只删除临时文件和空目录。Windows 上两次移动之间目标名可能暂时不存在，
这套处理不保证断电恢复或并发写入隔离。`djot-test-render-file-interrupted-write` 与
`djot-test-export-file-and-protection` 通过文件名处理程序模拟读取错误、部分写入、重命名和恢复失败。

## 编辑缓存

开启 `djot-incremental-mode` 后，变更钩子仅记录范围。下次查询由
`djot--edit-refresh` 决定局部替换或完整重建。多个脏区间必须全部通过检查后
才能一起替换。段落边界、引用上下文、脚注顺序或围栏发生变化时需要重新验证。

`djot-buffer-events` 可以共享未修改的事件，但编辑后首次返回完整列表仍需遍历事件。
无编辑的重复查询直接返回缓存。首次全文查询时，`djot--edit-rebuild` 直接消费 Pass 1 的顶层块 IR，
同时建立可编辑范围（`djot--range`）和顶层块索引（`djot--block`），不再另做二次预扫描。
两个索引都用整数记录字符位置，不为边界创建 Emacs marker。
缩窄缓冲区时把可见文本当成独立文档，返回的缓冲区位置仍然是绝对位置。

预览、块查询、路径查询和高亮都通过 `djot--edit-refresh` 刷新缓存。`djot--edit-rebuild`
按顶层块 IR 登记包括定义和孤立题注在内的所有顶层块（`djot--edit-ir-block-type`），
可分项读取的列表在切分私有事件组时一并保存项边界。空文档也有两个空向量。首次预览会多保存这些边界，
随后首次定位不再重建全文，块内区间和高亮失效跟踪仍各自按需建立。
参阅[首次查询成本对照](history/editing/first-query.md)。

### 模块加载与交叉调用

箭头从提供方指向使用方。实线表示直接 `require`，虚线表示运行时按需使用。

```mermaid
flowchart LR
    P["djot.el"] --> I["djot-incremental.el"]
    I --> M["djot-mode.el（及 5 个子模块）"]
    P --> H["djot-html.el"]
    H -. "按需提供预览和导出命令" .-> M
    I -. "提供全缓冲区快照" .-> H
```

主模式内部按无环分层进一步拆分为 6 个文件，详细拓扑见[模块分层与依赖图](#模块分层与依赖图)。
直接从源码加载时，`(require 'djot)` 只加载解析器。[增量缓存](../djot-incremental.el#L22)
和 [HTML 渲染器](../djot-html.el#L23)各自加载解析器。[主模式](../djot-mode.el#L31)加载增量缓存与内部子模块，
核心解析器直接提供[标题 ID 提取](../djot.el#L2532)与[引用名规范化](../djot.el#L237)。
HTML 和增量模块还会读取核心的块 IR 和 Pull 私有状态。两条线都要留意这些结构的变更。

- **编辑命令调用 HTML**　进入主模式时[启用增量缓存](../djot-mode.el#L2403)。
  [两个自动加载声明](../djot-mode.el#L2409-L2412)让 `C-c C-v` 和 `C-c C-e` 首次调用时再加载渲染器。
- **HTML 读取快照**　[缓冲区预览](../djot-html.el#L1212-L1223)与[缓冲区导出](../djot-html.el#L1395-L1398)
  仅在[启用缓存且未缩窄](../djot-html.el#L1142-L1144)时读取
  [`djot-buffer-events`](../djot-incremental.el#L2359) 返回的只读事件。关闭缓存或缩窄时直接解析可访问文本。
  选区独立解析，字符串与文件入口无需编辑模块。渲染器不读取增量索引，也不消费 Font Lock 重绘范围。

安装包由 `package.el` 根据各模块的 `;;;###autoload` 生成入口与文件关联。
[加载测试](../test/djot-package.el)把裸源码与安装包放在不同的 Emacs 进程中核对。

### 结构查询的边界

| 任务 | 入口及归属 | 结果的有效期 |
|---|---|---|
| 顺序处理文档内容和渲染语义 | 核心的 Pull 和事件接口，缓存的 `djot-buffer-events` | Pull 单向消费，已返回的只读事件快照可以保留 |
| 读取光标所在块或嵌套标记 | 缓存的 `djot-block-at-point`、`djot-source-path-at-point` | 返回独立的绝对半开坐标，编辑后重新查询 |
| 建文档目录 | 缓存内部的 `djot--headings`，主模式的 `djot--imenu-tree` | 遵循 `imenu-use-markers` 与局部 `imenu-auto-rescan`，编辑期间保留旧目录供外部插件消费 |
| 章节折叠与导航 | 主模式的 `djot--outline-search` 按 `djot--headings` 生成的前缀查找 | 正文修改后，下次搜索重建前缀向量 |
| 链接与脚注导航 | 主模式的 `djot--link-at-point` 解析目标，`djot-follow-link` 执行跳转 | 定义坐标只在本次命令中使用，返回位置交给 xref |
| 按需检查引用 | 主模式的 `djot-lint` 在一次独立解析中收集引用和锚点 | 报告保存原文版本和整数坐标，正文修改后须重新检查 |
| 按窗口着色 | 缓存内部的 `djot--map-buffer-source-blocks`，主模式的 `djot--font-lock-block` | 回调期间只读借用定位单元，不能保存私有向量 |

[公开约定](../README.md#公开接口)涵盖事件、块和路径。配置可以试用 `djot--` 函数，但需要自行适配版本变化。
节点身份、父序号、向量布局和内部回调签名均不承诺兼容。仓库中的[节点](history/query/query-nodes.md)、
[路径语法](history/query/query-semantics.md)和[捕获执行器](history/query/query-execution.md)
仅供离线对照。安装包不提供 `djot-query` 模块或 Tree-sitter 查询兼容承诺。

[Imenu 对照](../test/corpus/README.md#q4-imenu-对照)表明，列出章节只需筛选顶层标题。
沿用着色遍历会连普通段落、列表和代码块也重读一遍。[高亮实验](history/query/query-font-lock.md)
表明，着色需要标记边界和跨窗口祖先，单靠捕获的起止位置不足。现有样式按类型即可决定。
如果以后需要按祖先改变样式，可以在现有窗口遍历中试验父链匹配，复跑逐字符对照和局部重画基准。
撤回实验时直接使用主模式的匹配函数。个人配置里的私有调用失效时，单点操作可退回公开路径，
章节跳转可交给 Imenu。公开路径不提供全文枚举或跨编辑跟踪。

[章节读取](../djot-incremental.el#L2503)由 `djot--headings` 返回按源码顺序排列的
`(级别 绝对位置 标题源码)`（传 `t` 时附排他块末位置）。这与 `djot--emit-heading-ir` 只为顶层标题开启章节的规则一致。
引用、列表、div、脚注内部的标题可以通过源码路径访问，不参与文档章节分组。
启用增量缓存且未缩窄时，首次刷新后由 `djot--edit-headings` 扫描顶层块、只对标题还原延迟偏移并缓存于
`djot--cache-headings`（编辑使快照失效时同步清空，每次返回由 `djot--copy-headings` 复制的新列表单元）。
`djot--edit-heading` 直接对该块切片调用 `djot--block-parse` 取得块 IR（`djot--ir-beg`）及其
`djot--heading-meta`（含 `level` 与 `slices`），再经 `djot--slices-text` 合并换行、保留行内标记。
此过程不建立块内索引，也不依赖上一次完整解析时的行号。
缩窄或关闭缓存时，在临时缓冲区按可访问文本计算，再加回起点偏移。

### 从缓冲区读取行

`djot--edit-rebuild` 与局部重读直接通过 `buffer-substring-no-properties` 取出无属性文本交给
`djot--block-parse` 或 `djot--edit-paragraph`。
`djot--edit-strip-container` 在局部重读列表项和块引用正文时直接去掉容器缩进或 `> ` 前缀，
避免重建整篇文档的行向量。公开事件不持有指向整篇旧文档的切片对象。
参阅[复制量和存活性实验](history/editing/string-copies.md)。

### 块内源码路径

`djot-source-path-at-point` 先按 `djot-block-at-point` 的规则定位顶层块，再查该块内的
[扁平区间向量](history/editing/ranges.md)。每个条目为 `djot--srow`
（`[beg end type open-end close-beg parent]`）。父序号只在本向量内有效。
行内元素的开头为 `[beg, open-end)`，结尾为 `[close-beg, end)`，无对应标记时省略。
链接的结尾含目标和附属属性。顶层块的完整范围由原有索引提供，保留附属属性行和末尾换行，
其标记边界单独保存。返回时才加上当前块起点，并为调用者新建列表和标记区间。

1. 一般路径由 `djot--source-index` 调用 [djot--source-collect](../djot-incremental.el#L1272)。
   它用 `djot--make-observer` 创建观察者（`on-block` 与 `on-inline`），再由
   `djot--source-emit` 对当前块切片调用 `djot--make-parser` 与 `djot--emit-ir-range`。
   块级范围直接来自 Pass 1 块 IR 的原生字符偏移；行内逻辑偏移通过 `djot--slice-map-create`、
   `djot--slice-map-pos` 和 `djot--slice-map-end` 换算回原文坐标，不再给文本打私有属性。
   普通解析不挂载观察者，零额外分配。脚注按定义正文读取，即使当前块没有引用它。
2. 表格题注可以先于各行产生事件，列表项也可能先于正文收集。按 `djot--source-before` 排序
   （起点升序、末尾降序，同范围用 `djot--source-rank` 容器优先级消歧）。
   由 `djot--source-fill` 顺序填入父序号后，二分查找起点不晚于光标的最后一行，再沿父链跳过已经结束的元素。
3. 缓存结构 `djot--cache` 的 `paths` 哈希表以顶层块或列表项条目的对象身份为键，只保存查过的范围。
   局部编辑即使长度不变，也会移除受改块的记录。后面未改块的内部坐标不变。
   完整重建、关闭增量模式时清空整张表。缩窄或关闭缓存时只在本次查询中使用结果。

普通段落的事件刷新与路径读取分开执行。路径请求可以和[表格的局部更新](#表格的局部更新)
共用一次展开，但不会跨编辑保留整篇旧 IR。参见[分阶段重建评估](history/quality-audit-4/rebuild.md)。

路径表示原文中的连续区间。跨行元素的起止点之间可以有续行的引用前缀和缩进。
普通文字和换行没有单独的路径节点。解析时合成的章节、链接解析结果与脚注编号请查完整事件。
见[调用示例](../README.md#定位嵌套标记路径)和[批量验证](../test/corpus/README.md#持续集成)。

### 整数位置和延迟偏移

每个缓冲区通过局部变量 `djot--edit-cache` 持有单一的 `djot--cache` 结构体（含
`owner`、`tick`、`context`、`blocks`、`index`、`chunks`、`tail`、`result`、`paths`、
`dirty`、`pending`、`span`、`damage`、`refs`、`headings`）。

两个有序向量（`index` 与 `blocks`）复用相同的前三个字段 `[beg end shift]`（`djot--node` 基结构）。
编辑范围（`djot--range`）还保存事件组槽号 `chunk`、重读规则 `rule` 和脏标志 `dirty`；
块位置索引（`djot--block`）保存块类型 `type` 和可选的逐项向量 `items`。两个向量的条目数和序号通常不同。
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
- 脏队列 `dirty` 只保存编辑范围序号。多处编辑后，`djot--edit-refresh` 按序号重新计算当前位置。
  通常只更新原有条目。拆段和合段需要重新排列索引，其他块数变化走完整重建。

局部替换更新 `chunks` 向量中的事件片段，保留最近一次完整重建的 `djot--cache-context`（含全局定义表）。
因此某块修改后，读取当前文本应始终使用缓冲区位置，不回读旧上下文里的原始 `src`。
结构重建时，新条目与旧索引会短暂共存。`djot--edit-clear` 只清空 `djot--edit-cache`。
外部调用者自行保存的事件快照仍然有效。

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
  逐段操作可以分别进入脏队列，见[回放与测量](history/editing/change-notifications.md)。
  单次跨段替换需要单独验证整段范围，见[拆段与合段](#拆段与合段)。

### 段尾空行

普通段落的编辑范围止于正文末尾，块范围还包含末行 LF，后续空行不属于任何块。
例如在 `text\n\nnext` 的 `text` 后按两次回车，第二次修改已经落在原有正文之外。

1. `djot--edit-before` 在解除缩窄的全文坐标下找不到包含修改的范围时，若索引干净，
   `djot--edit-paragraph-tail` 查找前一可编辑段落。正文末尾到修改旧终点必须全是 LF，
   旧终点之后必须还有两个 LF，或者已经到达文末或最后一个 LF。这样后续块仍有空行隔开。
   查找位置用二分，检查分隔符用时与检查过的 LF 数量成正比。
2. 此时 `djot--cache-pending` 的第六项记录跨过的 LF 数量。通知匹配后，
   `djot--edit-after` 把这些 LF 临时纳入当前段落的读取范围。块本来就包含首个 LF，
   因此在文末没有后续 LF 时少加一个字符。只把实际编辑长度差传给后缀偏移。
3. 刷新时，`djot--edit-trim-tail` 把范围末尾连续的 LF 排除在正文之外，块只保留第一个。
   这一步只修正两个终点。脏标志仍在，中断后可以直接重试。重新解析时仍读入末行 LF，
   因为行尾反斜杠等语法取决于这行是否结束。光标所在空行的块和路径查询依旧返回空值。
4. 输入首字后，分隔符位于读取范围内部，走下方的拆段检查。
   仅末尾 LF 数量变化时，索引条目数保持不变。见[段尾逐键回放](history/editing/paragraph-tails.md)。

### 拆段与合段

只处理连续的、可独立读取的顶层普通段落。可编辑范围不含末行 LF，顶层块包含它。
一次替换的旧段数和新段数可以不同。入口取决于修改前能否确定单个可编辑范围。

- **段内修改**　`djot--edit-refresh-ranges` 先按原范围重读，全部成功才替换事件片段。
  若单个脏段落重读失败，`djot--edit-try-repartition` 尝试重新分段。这条路径的后缀偏移已由钩子更新。
- **跨范围修改**　索引有效、没有其他脏范围且通知精确匹配时，`djot--cache-span`（`djot--span` 结构）保存
  `[tick beg old-end delta]`。后续修改须完全落在新范围 `[beg, old-end + delta]` 内，
  可在两端插入。这样先删后插、撤销和粘贴时附带的属性修改可以合并。越界或漏报就完整重建。
  `djot--edit-try-span` 用旧坐标找到两端的段落。修改从分隔空行开始时也要检查前一段。
  后缀长度差仅在提交替换时计入一次。

两条路径共用 `djot--edit-prepare-prose`。旧范围全部消失时，`djot--edit-remove-prose`
尝试把相邻普通段落纳入检查，保留可拼接的相邻槽位。没有安全的邻段时重建。

1. `djot--edit-prose-block` 核实首尾边界与块数。`djot--edit-prose-compatible-p` 逐项核对
   中间块也是普通段落、共享同一个只读规则对象且 `chunks` 槽位连续。
   `djot--edit-prose-rule` 只在中间仅含空白时共享规则。
   例如 `x\n\n{#H}\n\ny` 的孤立属性没有对应事件，却会预留标题 ID。跨过它编辑时
   需要重建，单独修改左右段落仍可局部处理。新旧坐标间的长度差还须与末尾块边界吻合。
2. `djot--edit-read-prose` 在候选范围内重新执行块解析。只接受普通段落，
   排除附属属性、定义和预留 ID，核对整批[脚注首次引用顺序](#全局引用依赖)。
   通过后新范围沿用原规则，事件存入 `djot--prose-parts`。
3. 设索引长度为 n，涉及 k 个段落。段数不变时，`djot--edit-localize` 按原二分路径换算新条目的相对位置，
   开销为 O(k log n)。提交时 `djot--edit-overwrite` 只把净长度变化施加到末项及其后缀，
   沿用各个中点的延迟偏移，逐项替换并移除失效的定位缓存。
4. 段数变化时，`djot--edit-resize` 展开旧偏移，在两套新向量中插入新条目并移动后缀，
   用位置缓存的副本转移键。即使重读文本很少，重排时间和临时空间也随索引长度线性增长。
5. `djot--edit-commit-prose` 禁止中断，发布准备好的事件和位置，合并重画范围。
   准备阶段被打断仍可重试。旧快照保持原值。详见[多段替换和分阶段计时](history/editing/prose-spans.md)。

### 带属性的代码围栏

`djot--edit-range` 直接从 Pass 1 块 IR 取得开围栏行首与闭合围栏位置，只有闭合的顶层围栏才登记范围。
范围从开围栏行首起，到闭围栏行首为止。属性和闭围栏仍属于公开块。
`djot--edit-code` 重新匹配首行开围栏并沿用原开头事件中的属性：只要定界符字符、长度、缩进和
`code-block`／`raw-block` 类别均未改变，编辑语言标签或正文均可局部更新，并在
`djot--edit-provisional-damage` 中将重绘限定到当前代码块。
原始格式块按核心读取器的规则不附加属性。若正文产生更早的闭围栏、原闭围栏不再单独成行，
或修改触及属性、围栏长度/缩进/类别或闭围栏，仍走全文重建。嵌套在列表、引用或 div 中的围栏没有独立的顶层范围。

### 单行顶层标题的局部更新

核心的 `djot--heading-bounds` 返回标题级别和正文区间。主模式升降级时只需据此识别前缀。
增量模块的 `djot--heading-match` 只接收完整行，再按行尾转义规则裁剪正文，返回级别和文本供局部重读。

对后接空行或文件尾的单行顶层标题，`djot--edit-range` 可以登记 `heading` 可编辑范围，
从标题行首开始，不含前置属性。
[djot--edit-heading-match-line](../djot-incremental.el#L1153) 检查缩进、级数与单行边界。
只有紧邻 LF 的 CR 属于行尾，文件末尾单独的 CR 留在标题文本中。
`djot--edit-reparse-heading` 保留原有 `(end section)` 前缀，仍需核对脚注首次引用顺序。
`djot--edit-provisional-damage`
在单个标题满足局部重读条件时，将预估重绘范围限定在当前标题块。

- **自动 ID**　显式 ID 无需随标题改名。自动 ID 必须来自未加后缀的非空词干，改名时还要确认
  新 ID 可用，旧 ID 没有重名依赖。`a-1` 自身计数为 1 时，生成第二个 `a` 仍可能跳过它。
  [检查词干计数](../djot-incremental.el#L1517)时，若旧 ID 形如 `a-N` 且 `a` 的计数已推进，
  就回退重建。`s-N` 还要看空词干计数。只在整批验证成功后替换 `used-ids` 和事件。
- **隐式别名**　单段和跨段变更都先由 [djot--edit-track-refs](../djot-incremental.el#L1043)
  搜索改动文本及左右各一个字符。删去两段间的空行也能拼出 `][`。
  `refs` 从 `nil` 变为 `t` 后，改标题会触发重建。若标题先局部更新，发布时将 `nil` 标为
  `stale-links`，表示旧别名表暂不影响现有事件。此时出现 `][`，单段重读和跨段重分都不能
  使用旧表。下一次查询重新解析全文，刷新自动或显式 ID 对应的别名。

[标题编辑回归](../test/djot-invariants.el#L1135)对照冷启动事件、HTML、逐字符路径与旧快照，
覆盖改名与合段的两种顺序，以及中途查询和延迟查询。

### 编辑后需要重新着色的范围

`djot--edit-take-damage` 是给着色代码用的内部接口。在变更钩子之外调用，取出按当前缓冲区
字符位置表示的半开区间 `(BEG . END)`。首次调用建立索引并返回整个可访问区间，此后没有编辑时
返回 `nil`。关闭增量模式或缩窄时始终返回可访问区间，缩窄查询不消耗全文待处理的修改。
该接口由单个调用方消费，快照、预览、块和路径查询都可以先刷新解析结果。

第一次读取后，`djot--cache-damage`（`djot--damage` 结构）用 `[tick beg end shift]` 单独保存待处理范围。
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

`djot--edit-container` 直接检查顶层容器的 IR 切片与生成的事件列表。以下入口均保留原有公开块边界。

- 无附属属性的无序、有序和任务列表要求标记顶格，由 `djot--edit-list-parts` 验证。
  首行正文从标记末尾开始，续行必须缩进。空行分开的多段正文仍属于同一项。每项都须有可核对的直接段落事件和项结束事件。
  `item` 规则保存项序号、首行标记宽度和单行标志。单行列表项在文末保留转义空格的特殊处理。
- 无属性块引用由 `djot--edit-quote-parts` 验证，要求每个非空正文行显式使用 `> `，单独的 `>` 可以分段。
  按照 `quote` 规则重读时，首行从正文起点开始，后续行跳过两个前缀字符和缩进。路径仍以整块引用为单位，首次定位要读取整块。
- 两类容器只处理可直接配对的普通正文。遇到惰性续行、嵌套块、可能的定义 `]:`、不确定的段首或事件不符，
  整个容器放弃分段。所有检查完成后才由 `djot--edit-partition` 切分未发布的事件片段。
  `djot--edit-body-safe-p` 在修改前后检查行内范围和首词。改动标记、缩进、首字符、换行或容器开闭时仍重建。
- 带属性的独立顶层段落用 `attributed` 规则。按块 IR 的正文偏移跳过属性行，用新段落正文配回原开始事件。
  空属性组也占源码位置，不能单凭开始事件上的属性值判断。定位时重新读取含属性的完整块。

按项建立定位索引会增加首次全文着色的开销。见[按段、按项与整块读取的对照](history/editing/container-edits.md)。

### 定义列表的局部更新

事件重读和重画使用段落边界，源码区间按列表项缓存，公开块查询返回整张列表。
`djot-block-at-point` 仍返回完整列表。即使其他项只需整体平移，外层列表的末尾也可能变化。

1. `djot--edit-definitions` 限于无缩进且没有附属属性的顶层定义列表，直接遍历该列表的 IR 序列
   （`term`、`open-definition`、`paragraph`、`close-definition`）。
   如果列表源码中出现 `]:`，整张列表保守回退，避免分项读取时让同名脚注覆盖掉的正文重新出现。
   `djot--edit-def-item-ranges` 要求该项各段都对应直接的无属性段落事件，且非空行均有缩进。
   遇到惰性续行或复杂子块时，放弃该项的事件局部更新。其他项仍可登记。
2. 在事件首次发布前，`djot--edit-partition` 按段落锚点将事件切分为独立片段存入 `chunks`，
   重读规则保存项序号。后续刷新只替换对应 `chunks` 槽位，已有快照不变。
   脚注顺序不一致时，沿用整批重建。
3. 有可编辑段落的列表在块条目的 `items` 槽保存项向量。坐标相对列表起点，采用同样的延迟偏移。
   改动前文只移动整张列表。改动列表内部时，更新段落、顶层块和项索引，并只移除受改项的路径缓存。
   路径查询将项内的子节点拼在公开列表范围之后。项间空行只返回列表本身。
4. `djot--edit-body-safe-p` 在修改前后检查同一物理行。不能跨换行、改动缩进或触及首字符。
   若修改涉及首词，要求其前后均为字母数字串。通过检查的单段修改可以把 JIT Lock 通知限制到该段。
   行内标记不会跨越分段空行。列表、列表项和定义的末尾可能移动，但这些容器的正文没有独立样式，
   前面的列表标记也没有改变。若将来按容器范围着色，需重新检查这一条件。
   其他情况保留保守通知，避免先查看远处文字时漏掉围栏改变。

参见[实测与回退边界](history/editing/definition-edits.md)。

### 表格的局部更新

顶层表格以整张表为更新单位。对齐分隔行可以改变上一行的表头身份，也影响后续单元格的对齐方式。
`djot--edit-range` 利用表格 IR 起点跳过属性行，把第一行至题注末尾纳入同一范围。没有题注时范围止于
末行。与段落一样，末行 LF 留在范围外。

`djot--edit-table-sig` 在建索引和局部重读时用 `djot--table-row` 提取签名。
按行记录缩进及数据行列数或分隔行对齐方式，题注保存包含附属属性的原文，不固定其绝对位置。
签名检查和表格事件发射分别拆格。
`djot--edit-table` 先以当前文本运行 `djot--block-parse`，确认仍是单张表格，检查表体与题注签名后
调用 `djot--emit-table-ir`。引用表在 Pass 1 之后不变，重读可以直接使用。
脚注首次引用顺序须与原事件组一致。

当编辑后的第一次查询直接索取这张表的源码路径，且更新范围从块首开始时，
[djot--edit-refresh-ranges](../djot-incremental.el#L2005) 把路径请求传给局部读表函数，
在私有解析上下文挂载源码观察者。一次展开同时得到事件和源码行，题注排序、坐标转换与
父序号仍由 `djot--source-collect` 统一处理。重读期间直接返回 `(events . data)` 而不修改缓存，
整批通过后才把结果存入 `paths`。中断或任何范围失败都不会发布这份路径。

表前存在属性行时，局部更新范围不含属性，仍要从块首重新读取路径。仅预览、先消费重绘区间、
查询其他块或在 EOF 查询时不提前构造表格路径。
参见[中断与重试回归](../test/djot-tests.el#L6555)、[表格编辑测量](history/editing/table-edit.md)
和[重复展开复核](history/quality-audit-4/hotspots.md)。

### 全局引用依赖

脚注的待输出队列只受每个标签第一次出现的位置影响。`djot--edit-note-order` 从实际事件中收集标签，
按事件顺序保留每个标签的第一次出现，表格题注可能先于其上方的单元格。
只修改新分配的标签列表，完整事件仍保留所有重复引用和各自的属性。
对于任意相同的前文，队列中已有的标签都会被跳过。若新旧局部序列相同，跳过的结果也相同，
所以后续脚注正文的读取顺序、编号和嵌套引用仍可复用。

- 普通事件组各自检查。拆合段落时，`djot--edit-chunks-notes` 遍历受影响的连续 `chunks` 切片，
  `djot--edit-list-notes` 遍历新生成批次列表，分别按文档顺序提取首次出现的脚注标签列表并比对。
- 这是一条充分条件。若新增的引用在更早的段落中已经出现，本段的首次引用序列仍可能改变。
  此时保留完整重建。修改脚注定义也重建，即使当前没有引用。
- 链接和标题仍按全局上下文处理。显式定义可以改变前文，同名标签会覆盖，后面的显式 ID 会影响
  前面自动生成的 ID。标题的引用名都在 Pass 1 登记，所以任何一块都可以用最终的链接表重读，
  标题自身改变而文中有 `][` 时仍须重建。
  运行时不维护反向索引，见[依赖实验](history/editing/dependencies.md)。

## 主模式

[djot-mode.el](../djot-mode.el) 从 `text-mode` 派生。加载主模式会按拓扑序加载
`djot-mode-{base,outline,nav,edit,blocks}.el`、编辑缓存和核心；
单独加载核心或缓存不会注册文件关联。安装包通过自动加载声明关联 `.dj` 和 `.djot`。
进入模式时启用 `djot-incremental-mode` 并设置 Imenu、Outline 和 Font Lock，首次查询或着色才建立索引。

### 模块分层与依赖图

所有 `.el` 文件平铺在仓库根目录，主模式按自底向上严格无环的 5 层 DAG 组织，
并将热路径高亮与单一总控生命周期（`djot--detach-cloned-locals` / `djot--mode-cleanup`）保留在顶层 `djot-mode.el`：

```mermaid
flowchart BT
    P["djot.el (4737L)"] --> H["djot-html.el (1427L)"]
    P --> INC["djot-incremental.el (2526L)"]
    INC --> BASE["L0: djot-mode-base.el (1214L)"]
    BASE --> OUT["L1: djot-mode-outline.el (1478L)"]
    BASE --> NAV["L2: djot-mode-nav.el (1998L)"]
    OUT --> NAV
    BASE --> BLK["L2: djot-mode-blocks.el (2762L)"]
    OUT --> BLK
    BASE --> EDIT["L3: djot-mode-edit.el (1993L)"]
    OUT --> EDIT
    NAV --> EDIT
    BASE --> MODE["L4: djot-mode.el (2418L)"]
    OUT --> MODE
    NAV --> MODE
    BLK --> MODE
    EDIT --> MODE
    H -. "C-c C-v / C-c C-e (autoload)" .-> MODE
    INC -. "djot-buffer-events" .-> H
```

| 层级 | 模块 | 职责与对应测试 |
|---|---|---|
| L0 | [djot-mode-base.el](../djot-mode-base.el) | 块/引用/CRLF 前缀原语、观察器锚点扫描、代码块语言解析（随 [主模式核心测试](../test/djot-mode-tests.el) 验证） |
| L1 | [djot-mode-outline.el](../djot-mode-outline.el) | Imenu、Outline、原生折叠、标题升降级与子树重排（[大纲与折叠测试](../test/djot-mode-outline-tests.el)） |
| L2 | [djot-mode-nav.el](../djot-mode-nav.el) | 链接跳转与定义快照、`xref` 后端、Eldoc、CAPF 与 `djot-lint`（[导航与 Lint 测试](../test/djot-mode-nav-tests.el)） |
| L2 | [djot-mode-blocks.el](../djot-mode-blocks.el) | 结构感知折行、列表编辑、智能续行缩进、管道表格与 `djot-src-edit-mode`（[块编辑测试](../test/djot-mode-blocks-tests.el)） |
| L3 | [djot-mode-edit.el](../djot-mode-edit.el) | 行内标记切换、链接改写/插入、脚注命令与结构块模板（[行内与模板测试](../test/djot-mode-edit-tests.el)） |
| L4 | [djot-mode.el](../djot-mode.el) | 键位图、Font Lock / 标记隐藏、内联图片预览、上下文分派与生命周期清理（[主模式核心测试](../test/djot-mode-tests.el)、[Font Lock 测试](../test/djot-mode-font-lock-tests.el)） |

#### 模块契约与跨模块硬不变量

- **局部状态与生命周期三元组**（修改局部状态或克隆清理时同步核对）：

| 模块 | 允许依赖 | 缓冲局部状态与资源 | 生命周期入口 |
|---|---|---|---|
| `base`（L0） | `djot-incremental` | 0 个 `defvar-local`、0 个钩子/overlay/timer/marker（仅全局 `djot-code-block-mode-alist`） | 无（纯无状态原语） |
| `outline`（L1） | L0 | `djot--outline-index`、`djot--fold-global-state`、`djot--fold-target-memo`；局部钩子 `imenu-after-jump-hook`、`which-func-functions`；`djot-fold` overlay | `djot--outline-{setup,detach-clone,cleanup}` |
| `nav`（L2） | L0、L1 | `djot--defs-cache`、`djot--lint-report`、`djot--lint-source`、`djot--lint-tick`；局部钩子 `eldoc-documentation-functions`、`completion-at-point-functions`、`xref-backend-functions`、`xref-after-jump-hook` | `djot--nav-{setup,detach-clone,cleanup}` |
| `blocks`（L2） | L0、L1 | `djot--table-context-memo`、`djot--src-edit-sessions`、`djot--src-edit-session`；专编与克隆钩子（`kill-buffer-hook`、`clone-*-hook`）；`make-overlay` 与编辑区 marker | `djot--blocks-{setup,detach-clone,cleanup}` |
| `edit`（L3） | L0～L2（仅公开或本层内部跳转） | 0 个 `defvar-local`、0 个钩子/overlay/timer/marker | 无 |
| `mode`（L4） | L0～L3 | `djot--code-fontify-cache`、`djot--mode-owner`、5 个标记隐藏状态、3 个 Font Lock 同步状态、5 个内联图片状态；Font Lock / 图片 / 克隆 / 清理钩子；`djot-image` overlay、空闲定时器与复用 marker | 总控 `djot--detach-cloned-locals`、`djot--mode-cleanup` |

- **跨模块硬不变量**：
  1. **单参 `defvar` 跨 `.elc` 边界**：`djot-mode-blocks.el` 与 `djot-mode.el` 各自保留单参 `(defvar treesit-auto-install-grammar)`，不得挪入 `base`（单参 `defvar` 不写入 `.elc` 符号表，跨文件会在 Emacs 30.1/30.2 下退化为词法绑定导致编译与弹窗抑制失效）。
  2. **`djot--table-parse-line` 缩窄安全**：`djot--table-parse-line` 的 CRLF 检查在 `(save-restriction (widen) ...)` 内进行，不得替换为不加宽的 `djot--logical-eol`（`djot--table-goto-cell` 会在缩窄表格中调用）。
  3. **`djot--block-body-beg` 缩窄契约**：保留 `djot--block-body-beg` 在缩窄代码块内尊重当前限制的语义，由需要先取全文语法边界的折叠路径（`djot--fold-block-target`、`djot--fold-global-blocks`）在外侧包裹 `save-restriction` + `widen`。
  4. **未脱离克隆会话保留**：`djot--blocks-detach-clone` 与 `djot--blocks-cleanup` 必须按 `(eq (djot--src-session-source s) (current-buffer))` 区分归属并保留仍指向当前缓冲区的会话及 `kept-ovs`（兼容 Emacs 30.1 `make-indirect-buffer` 延迟脱离）。
  5. **`djot--mode-cleanup` 析构顺序**：必须保持 `owned` 快照 → `(djot--image-apply-state nil)` → 共享局部状态清空/交接 → `(djot--markup-apply-state nil)` → 调用各子模块 cleanup → 最后 `(djot-incremental-mode -1)`（标记清理期间仍依赖 `djot-source-path-at-point`）。
  6. **引用前缀部分跳过与克隆交接判定**：L0 `djot--skip-string-quote-prefix` 遇到首个缺失 `>` 即返回当前位置而非 `nil`（保留懒惰续行语义）；`djot--detach-cloned-locals` 必须在清理外部复用 marker **之前**用 `(and (markerp m) (marker-position m))` 计算 `had-pending`。

`djot-mark-block` 和 `djot-narrow-to-block` 调用 `djot-block-at-point`，共用顶层块的半开区间。
光标在无末尾换行的文末时，命令向前取一个字符查询，底层接口在 `point-max` 仍返回 `nil`。
缩窄后预览只解析可访问的正文。快捷键见 [README](../README.md#使用-djot-mode-编辑文档)。

切换主模式和关闭缓冲区共用 `djot--mode-cleanup`，移除本地 `xref`、`which-func`、`eldoc`、`completion-at-point-functions` 与标记展开的 `post-command-hook` 钩子，清除原生折叠覆盖层与 `djot-markup` 不可见属性及复用标记，分离并清理活动的代码块编辑会话，清空代码块着色结果并关闭增量缓存。
[主模式测试](../test/djot-mode-tests.el) 用普通缓冲区验证关闭时的状态，
因为 `with-temp-buffer` 会抑制关闭钩子。

### 段落、注释、行内编辑与列表操作

- 主模式设置 `paragraph-start`、`paragraph-separate` 和 `{% … %}` 注释边界。
  `M-q` 调用 [djot--fill-paragraph](../djot-mode-blocks.el#L468)，按源码路径选取普通段落，
  跳过标题、表格、代码块、词条等结构。保留首行前缀和续行缩进，按硬换行分段，
  在临时缓冲区调用 `fill-region-as-paragraph`，最后仅替换去掉公共前后缀的变化范围。
- 行内包裹与模板插入复用 `djot-source-path-at-point` 和 `atomic-change-group`：
  [djot--toggle-inline](../djot-mode-edit.el#L511) 支持 `*strong*`、`_emph_`、`` `code` ``、`{=mark=}`、
  `{-del-}`、`{+ins+}`、`^sup^`、`~sub~` 与 `[span]{}` 的选区包裹/切换与无选区光标处剥离或插入（拒绝跨空行选区；代码跨度自动选取安全反引号长度并按规范加/去边界空格）；
  [djot-insert-link](../djot-mode-edit.el#L846) 支持 `#id` 与 `[ref]` 补全、剪贴板 HTTP(S) URL 默认值及选区包裹、改链、剥离与空模板插入；
  [djot-insert-footnote](../djot-mode-edit.el#L1000) 自动分配最小可用编号并按需在可访问区末尾追加定义，同时压入 `xref` 返回栈；
  [djot-footnote-action](../djot-mode-edit.el#L1319)（`C-c C-x f`）与 [djot-renumber-footnotes](../djot-mode-edit.el#L1281)
  提供正文插入、引用↔定义双向跳转与纯数字脚注重排。
  [收集标签](../djot-mode-edit.el#L1200)时按事件中的首次引用顺序编号，未引用定义按源码顺序排在后面。
  只对归一化后全为数字的键定位数字串，跳过命名脚注与代码字面量。
  跨行引用通过 `smap` 映回原文，保留换行、引用前缀和属性。
  同行起始的围栏、列表和嵌套脚注依赖原列，编号位数变化时等量增减冒号后的空白。
  若不足以保留一个分隔字符，或修改超出缩窄范围，则在写入前拒绝整次重排。
  见[标签、缩进和撤销测试](../test/djot-mode-edit-tests.el#L333)。
  [djot-insert-code-block](../djot-mode-edit.el#L1564) 按需保留引用前缀并在选区含反引号时自动加长围栏；
  [djot-insert-structure-template](../djot-mode-edit.el#L1914)（`C-c C-,`）按 `djot-structure-template-alist`
  提供单键插入/包裹围栏代码块、`:::` div（含防内层冒号冲突加长）、引用块（空行写无尾空格 `>`）、`=html` 原始块、
  注释与管道表格骨架。
  见[行内包裹测试](../test/djot-mode-edit-tests.el#L12)、[模板插入测试](../test/djot-mode-edit-tests.el#L131)、[结构模板测试](../test/djot-mode-edit-tests.el#L221)与[链接补全与扩展样式测试](../test/djot-mode-edit-tests.el#L494)。
- 列表与上下文结构命令共享源码路径判定，围栏代码块和原始块内拒绝操作：
  [djot-toggle-checkbox](../djot-mode-blocks.el#L980) 还排除行内代码和原始行内标记，只改任务框中间的字符；
  [djot-renumber-list](../djot-mode-blocks.el#L1271) 重排当前层级有序列表编号（保留首项起始值，前缀可重置），并与表格对齐、脚注双向跳转、任务框切换共用 `C-c C-c` 的
  [djot-ctrl-c-ctrl-c](../djot-mode.el#L2238) 上下文入口（透传前缀参数给有序列表重排）；
  [djot-insert-item](../djot-mode-blocks.el#L1085) 在当前物理行后追加同前缀的标记（多行定义项落在完整释义后并补空行），
  任务框重置为空，十进制和单字母 `a`～`y`、`A`～`Y` 递增，其他标记原样续写（`M-RET` 绑定到
  [djot-meta-return](../djot-mode.el#L2175)，在标题行则插入同级新标题并在折叠态落在子树末尾；`M-S-RET` 绑定到
  [djot-insert-todo-item](../djot-mode-blocks.el#L1092) 插入 `- [ ] ` 任务项）；
  [djot-indent-item](../djot-mode-blocks.el#L752) 与 [djot-dedent-item](../djot-mode-blocks.el#L816) 按
  `djot-list-indent-width` 整项缩进/反缩进（紧邻兄项时自动补空行以符合 Djot 子列表语法，引用块内保留 `>` 前缀，拒绝同行嵌套标记）；
  [djot--move-item](../djot-mode-blocks.el#L1311) 枚举当前列表直接子项并保留项间分隔符原子交换（可见有序列表自动保持连续编号）；
  [djot-move-up](../djot-mode.el#L2105) / `djot-move-down` 按光标上下文在章节子树、表格数据行与列表项间分派；
  [djot-promote-or-dedent](../djot-mode.el#L2141) / `djot-demote-or-indent` 与
  [djot-promote-subtree-or-dedent](../djot-mode.el#L2159) / `djot-demote-subtree-or-indent` 通过条件 `:filter`
  在标题、列表项与表格行上分别绑定到 `M-<left>`/`M-<right>` 与 `M-S-<left>`/`M-S-<right>`，正文与代码块内保留 `text-mode` 词移动。
  见[列表缩进与移动测试](../test/djot-mode-blocks-tests.el#L402)、[Org 风格快捷测试](../test/djot-mode-tests.el#L302)与[脚注与有序列表测试](../test/djot-mode-edit-tests.el#L414)。
- 续行缩进由局部 `indent-line-function`（[djot--indent-line](../djot-mode-blocks.el#L1523)）提供：
  复用 `djot--fill-cont-prefix` 对齐列表续行与引用续行，支持紧接非空列表/引用行后的新空行自动缩进，
  遇到空行/空引用行则退出；代码块、表格、标题、列表标记首行与普通段落返回 `'noindent`。
  见[续行缩进测试](../test/djot-mode-blocks-tests.el#L476)。
- 管道表格编辑由 `djot-table-map`（`C-c C-t`）、`C-c C-c` 与条件 `TAB` / `<backtab>` / `M-方向` / `M-S-方向` 绑定提供，
  非表格行自动交由原生折叠或回退 `text-mode` 缩进行为。
  [djot--table-context](../djot-mode-blocks.el#L1654) 从 `djot-source-path-at-point` 确认表格。
  [收集物理行](../djot-mode-blocks.el#L1623)跳过完整的前置属性，只取第一段连续管道行，含分隔行。
  复用 `djot--table-code-end`、`djot--table-separator-alignments` 与 `djot--slice-table-cell`，
  保护转义竖线与行内代码。题注续文即便像表行也不能进入替换区间。外层列表标记留在首行，交换数据时前缀留在原行。
  见[题注与容器回归](../test/djot-mode-blocks-tests.el#L632)。
  [djot-table-align](../djot-mode-blocks.el#L1918) 按 `string-width` 对齐列宽与无前导空格的合法 Djot 分隔行并保留前缀；
  [djot-table-next-cell](../djot-mode-blocks.el#L1932) / `djot-table-previous-cell` 跳过分隔行并在末格追加新行（只读下仅跳转不改文本）；
  [djot-table-insert-row](../djot-mode-blocks.el#L1998) / `djot-table-delete-row`、
  [djot-table-insert-column](../djot-mode-blocks.el#L2060) / `djot-table-delete-column` 与
  [djot-table-move-row-up](../djot-mode-blocks.el#L2122) / `down`、
  [djot-table-move-column-left](../djot-mode-blocks.el#L2155) / `right` 在单步 `atomic-change-group` 内同步重对齐并保护表头与分隔行。
  见[表格对齐测试](../test/djot-mode-blocks-tests.el#L560)、[单元格跳转测试](../test/djot-mode-blocks-tests.el#L712)、[行列增删测试](../test/djot-mode-blocks-tests.el#L771)与[表格方向键测试](../test/djot-mode-blocks-tests.el#L1142)。
- 代码块专用编辑缓冲由 [djot-edit-code-block](../djot-mode-blocks.el#L2529)（`C-c '`）与
  [djot-src-edit-mode](../djot-mode-blocks.el#L2189) 提供：复用 `djot-source-path-at-point` 与
  `djot--code-block-modes` 打开对应语言主模式（兼容 `major-mode-remap`、`-ts-mode` 回退与 `=html` 等原始块），
  剥离外层前缀与围栏缩进，记录原始编辑文本、源缓冲区修改计数与标记。[djot--src-edit-write-back](../djot-mode-blocks.el#L2633)
  读取完整编辑缓冲，不因专用缓冲缩窄而截断。源文档有并发修改或块未完整可见时拒绝写回。
  编辑文本未变就保留源文原样。实际[替换](../djot-mode-blocks.el#L2563)时原子写回正文与必要的围栏修改。
  续行只保留缩进与引用标记，引用内空行的 `>` 后不加空格。
  仅在正文会提前闭合围栏时补足开头和已有结尾的长度，未闭合块保持未闭合。
  见[缩窄与前缀测试](../test/djot-mode-blocks-tests.el#L930)。
  关闭编辑缓冲或切换/关闭源缓冲时自动清理覆盖层与标记。
  见[代码块编辑往返测试](../test/djot-mode-blocks-tests.el#L833)与[守卫与清理测试](../test/djot-mode-blocks-tests.el#L1078)。

### 链接与脚注导航

[跟随链接](../README.md#链接跳转与-xref)需要知道引用选中了哪条定义。两个定义可以指向同一个地址，
链接事件只保留目标及属性，块内源码路径又缺少全文的定义上下文。
[djot--link-at-point](../djot-mode-nav.el#L401) 先临时放宽限制。传入目标片段时直接查询按
`(current-buffer)` 与 `buffer-chars-modified-tick` 缓存的全文定义快照（[djot--defs-snapshot](../djot-mode-nav.el#L165)）。
启用增量模式且未传入目标片段时，[djot--block-inline-at-pos](../djot-mode-nav.el#L304) 刷新块索引并仅重读光标所在块：
非链接位置、普通内联目标（含显式小写 `href` / `src` 属性覆盖）与自动链接无需建立全文快照即可直接返回；
参考式引用、文内片段与脚注（含未被遮蔽的脚注定义块内部）在局部提取行内跨度后直接查同一份全文定义快照；
仅关闭增量缓存或当前块含有被后文覆盖的同名脚注定义时回退独立全文 Pull 解析（共用 `djot--scan-document`）。
该解析不改写已返回的事件，也不消费重绘范围。

1. Pass 1 写入定义或合并脚注时，`djot--obs-def` 通知[位置记录函数](../djot-mode-base.el#L723)
   （`djot--navigation-record`）。每张链接表和脚注表各有自己的位置表，按规范化键记录左方括号。
   合并脚注时只传递实际写入的键，因而前向引用、重复定义和嵌套脚注都沿用解析器的选择。普通解析不建立这些位置表。
2. 行内回调使用去掉容器前缀的逻辑文本，按原文的半开范围判断光标是否命中。外层先报告，
   内层链接、图片或脚注可以覆盖外层候选。只对命中处重读后缀，隐式标签复用文本提取规则。
   显式定义优先跳到定义行。标题引用从链接表取目标。
3. 生成标题时记录实际 ID 和首个 `#` 的位置。对重复的显式 ID 取首次输出，自动编号沿用解析器。
   正文之后按引用顺序读取脚注。未引用的脚注里也可以跟随链接，其中的标题不向页面提供锚点。
4. [djot-follow-link](../djot-mode-nav.el#L489) 确认目标后才将内部跳转的出发点交给 xref。
   访问其他 Djot 文件时在目标缓冲区查找标题。HTTP、HTTPS 与邮件链接交给 `browse-url`。

主模式在缓冲区局部注册 [xref 后端](../djot-mode-nav.el#L782)。`M-.` 与 `M-?` 从光标源码路径提取标识符：
引用处优先取最内层链接、图片或脚注（折叠引用如 `![a *word*][]` 按可见文本归一化），在字符串属性中记录
缓冲区、位置、修改计数和标识类型。[块内观察者](../djot-mode-nav.el#L672)按节点起点
对齐逻辑文本和源码，直接读取事件里的目标。这样能保留平衡括号、转义和跨行目标，引用块前缀不会混入标签。
链接定义提供引用名类型，即使名称形如 `#A`，也能和标题锚点区分。非引用处若位于链接定义、标题或脚注定义标记上，则由
[djot--definition-at-point](../djot-mode-nav.el#L575) 提取权威定义名（正文 prose 不误触）。
`M-.` 对直接目标使用已提取的地址，包括显式小写 `href` 和 `src` 的覆盖。
标识过期或来自其他缓冲区时，[按类型重新查找](../djot-mode-nav.el#L1189)。
普通 URL 走本地文件解析，页内片段查标题锚点，参考式引用只查链接定义和隐式标题别名。
`[#A]:` 的引用名不会被标题覆盖，手输 `#A` 仍定位标题锚点。见[属性覆盖和定位回归](../test/djot-mode-nav-tests.el#L731)。
补全使用按修改计数复用的
[当前文档的定义表](../djot-mode-nav.el#L549)，包括标题别名、链接定义、`[^name]` 与 `#id`。
`M-?` 调用 [djot--xref-references](../djot-mode-nav.el#L709) 在放宽后的全文（含未引用脚注）按语义
收集引用位置：脚注按归一化标签、锚点按解析后的 `#id`（同时覆盖显式锚点与未被覆盖的隐式标题引用）、
链接键按参考式引用名、直接链接按相同 URL 匹配。自动链接只报告行内范围，邮箱目标需要加 `mailto:`。
格式化隐式标签的引用回调可能收到尚未填好的事件单元，等解析结束后再读取其目标。
结果按源码位置排序去重。手输普通名称仍优先使用同名定义。
见[目标语法与反查回归](../test/djot-mode-nav-tests.el#L662)。
跨文件定义限可读的本地文件，优先使用已有缓冲区。
浏览器目标不作为 xref 定义。
见[链接跳转测试](../test/djot-mode-nav-tests.el#L18)、[xref 测试](../test/djot-mode-nav-tests.el#L382)
与[引用反查测试](../test/djot-mode-nav-tests.el#L569)。

**Eldoc 上下文提示。** 主模式局部注册 [djot--eldoc-function](../djot-mode-nav.el#L1468)（支持同步回调与直接返回），
通过 [djot--eldoc-at-point](../djot-mode-nav.el#L1347) 复用源码路径、单块行内定位与按修改计数缓存的全文定义快照：普通正文、标题、
代码块与文末立刻返回 `nil` 不触发全文解析；行内链接与自动链接仅在当前块内解析；参考式链接、文内锚点与脚注
在单块提取跨度后复用缓存定义表输出截断后的单行摘要（脚注标记行空时顺延首条缩进正文）。
见[Eldoc 测试](../test/djot-mode-nav-tests.el#L802)。

**CAPF 补全。** 主模式局部注册 [djot--completion-at-point](../djot-mode-nav.el#L1672)（`:exclusive 'no`）。
先用 `djot-source-path-at-point` 排除原始块、代码块正文、行内代码、数学与注释：在围栏代码块开启行提供
`djot-code-block-mode-alist` 语言标签补全（附 `major-mode-remap` 后的模式名注释）；在正文语境下按
`][`、`[^`、`](#` 顺序识别未转义触发符，复用 `djot--xref-definitions-table` 补全链接定义/标题别名、
脚注名与文档锚点 ID（附目标行摘要，缩窄下自动放宽读取全文定义）。
见[CAPF 测试](../test/djot-mode-nav-tests.el#L899)。

### 按需检查引用

[交互命令](../djot-mode-nav.el#L1941)临时放宽限制，读取当前缓冲区的未保存内容。
它复用导航的源码标记、定义表和未引用脚注读取逻辑。没有为每个引用重新调用全文导航，
也不消费编辑缓存的失效范围。

1. [收集引用](../djot-mode-nav.el#L1835)时，先将带 `on-ref` 的观察者传给 `djot--edit-parser`，
   在行内展开时由[观察宏](../djot.el#L114)分派。
   它把逻辑文本中的半开范围换成原文的绝对位置，同时临时保存事件所在的列表单元。
   对 `[a *word*][]` 这样的隐式引用，开始事件等到标签闭合才填入，因此不能在看到左括号时判定缺失。
   普通解析不创建检查记录，公开事件格式不变。
2. 按 Pull 顺序读取正文和脚注，收集标题、显式属性及脚注产生的 ID。图片描述只贡献替代文字；
   紧列表项中因省略 `<p>` 而不落入 HTML 的段落属性同样不计入有效页面锚点，并按其前置属性区间直接报告省略提示。
   未引用的脚注也检查其正文，但其中的标题不提供页面锚点。原始 HTML 内的 ID 不在检查范围内。
3. [判定问题](../djot-mode-nav.el#L1730)时沿用事件中的目标。链接和图片的 `nil` 表示未解析，空字符串表示
   合法空目标。脚注查定义表，不能凭渲染器生成的空脚注项认定已有定义。文内片段在全部锚点收集后
   再核对，考虑 `href` 属性覆盖和百分号编码。按原文位置排序，保留同一问题的多处引用。
4. 每份源码有独立的只读报告。按钮保存引用起止位置。跳转前核对源缓冲区及正文修改计数，
   失效时提示用 `g` 刷新。命中时沿用 4.4a 的跳转和返回历史。见[交互测试](../test/djot-mode-nav-tests.el#L292)。

### Imenu 章节目录

[目录构造](../djot-mode-outline.el#L85)从后向前处理新建的标题记录。遇到级别数值更小的标题时，
将栈顶所有更深的目录项按源码顺序收为子项。跳级不补空目录。父标题保留 `..` 跳转项，
空标题显示为 `(untitled)`。按同级显示名消歧，给编号预留 `imenu-max-item-length` 内的空间。

位置遵循标准 `imenu-use-markers`（默认使用 `insertion-type` 为 `t` 的 marker 实时跟踪编辑偏移，设为 `nil` 时返回纯整数），并在主模式中局部启用 `imenu-auto-rescan`；不再在 `after-change-functions` 中清空 `imenu--index-alist`，避免 `breadcrumb` 等按空闲周期重扫的外部插件在打字时闪烁消失。标题升降级与子树移动完成后原地刷新活动目录，离开主模式或关闭缓冲区时调用 `imenu--cleanup` 释放所属 marker（克隆间接缓冲区不回收基缓冲区 marker）。
标准 Imenu 调用会先放宽限制，直接调用索引函数则服从当前缩窄范围。
运行时只用专用遍历。[离线对照](../test/corpus/README.md#q4-imenu-对照)另用查询和事件检查。

章节面包屑由 [djot--current-heading-path](../djot-mode-outline.el#L150) 复用 `djot--headings` 计算当前位置之前的
递增标题祖先栈（用 `" > "` 拼接，空标题记为 `(untitled)`），同时注册到局部
`add-log-current-defun-function` 与 `which-func-functions`，自动服从当前缩窄范围。
见[面包屑测试](../test/djot-mode-outline-tests.el#L411)。

Org 风格章节导航与子树命令复用 `djot--fold-visible-headings`、`djot--fold-subtree-end-idx` 与
`djot--heading-block-beg`：[djot-next-visible-heading](../djot-mode-outline.el#L1100)（`C-c C-n`）/
`djot-previous-visible-heading`（`C-c C-p`）跳过被折叠隐藏的子标题，`C-c C-f` / `C-c C-b`
限制在当前父节内同级移动，`C-c C-u` 逐级跳至父标题，[djot-goto](../djot-mode-outline.el#L1217)（`C-c C-j`）
以面包屑补全跳转并自动展开折叠、压入 `xref` 栈；[djot-narrow-to-subtree](../djot-mode-outline.el#L1230)（`C-x n s`）、
`djot-mark-subtree`（`C-c @`）与 [djot-insert-heading-respect-content](../djot-mode-outline.el#L1332)（`C-RET`）
共用包含前置属性且保护下一标题属性的子树边界。
见[章节跳转测试](../test/djot-mode-outline-tests.el#L733)与[子树操作测试](../test/djot-mode-outline-tests.el#L798)。

### 原生折叠

`djot-mode` 开箱内置不依赖 `outline-minor-mode` 的原生折叠引擎，使用带 `djot-fold` 标记、
`evaporate t` 与 `isearch-open-invisible` 回调的 overlay 及缓冲区局部 `(djot-fold . t)` 不可见规格
（退出主模式时全部清理），并在链接跳转、标题升降级与子树移动时自动展开受影响折叠：

- [djot-cycle](../djot-mode-outline.el#L727)（条件 `TAB`，`C-u TAB` 转全局循环）：在标题行复用 `(djot--headings t)`
  与 `djot--heading-block-beg` 实现 `FOLDED → CHILDREN → SUBTREE` 三态循环（支持跳级子标题并保护下一标题前的属性行）；
  在围栏代码块、原始块、fenced div、引用块、多行列表项（剥离尾随分隔空行）与多行脚注定义首行复用
  `djot-source-path-at-point` 切换块折叠；普通正文、单行块与空行由行首正则快筛直接回退正常缩进。
- [djot-global-cycle](../djot-mode-outline.el#L701)（非表格 `<backtab>` / `S-TAB`）：在可访问区域内执行
  `OVERVIEW → CONTENTS → SHOW ALL` 全局循环（单级标题跳过重复 `CONTENTS`，无标题文档则折叠全部可折顶层多行块）。
  见[标题折叠测试](../test/djot-mode-outline-tests.el#L567)与[块级与全局折叠测试](../test/djot-mode-outline-tests.el#L663)。

### Outline 章节折叠

同时保留 `outline-search-function` 与 `outline-level` 供外部生态及可选 `outline-minor-mode` 使用。
[首次搜索](../djot-mode-outline.el#L182)临时放宽限制，沿用 Imenu 的顶层标题读取器，
防止从围栏或容器内部开始缩窄时误认标题。只保留按源码排序的整数区间
`(行首 . 最后一个 # 之后的位置)`。同一正文版本内重复搜索复用向量，着色和折叠不会使它失效。
关闭增量模式时，构造向量所需的解析索引是临时的，Outline 仍按正文修改计数复用前缀。

[双向搜索](../djot-mode-outline.el#L203)按起点或终点二分，要求整个前缀位于可访问范围及搜索边界内。
命中从行首算起，级别只数缩进后的 `#`。光标处匹配只设置匹配数据，不移动光标。
见[命令和边界测试](../test/djot-mode-outline-tests.el#L136)及[批量对照](../test/corpus/README.md#q4-imenu-对照)。

### 调整标题级别

[升降级命令](../README.md#标题升降级)沿用 Imenu 和 Outline 的章节判定。
`(djot--headings t)` 在每条记录末尾附上块的排他终点。规划时临时放宽限制，
从第一个 `#` 所在行到块尾都可以发起修改，属性行除外。指定前缀参数时按修改前的级别划定子树，
保留内部的级别差。任何待改标题不完整可见时拒绝整次操作。

[编辑计划](../djot-mode-outline.el#L793)只对确认为标题前缀的行增删一个 `#`。
在 `# A` 和紧邻的 `## B` 之间没有空行时，提升 B 会让两行变成同一标题。
因此检查改动范围的两端，仅在相邻标题将同级且没有分隔时，按原行尾补一个空行。
[按位置倒序应用](../djot-mode-outline.el#L830)使后续修改不影响尚未使用的坐标。
用 `atomic-change-group` 保证中途失败可回滚。完成后展开原来遮住当前标题正文的折叠，
避免把新的同级章节继续藏在其中。其他章节的折叠保持原样。见[回归测试](../test/djot-mode-outline-tests.el#L261)。

[章节子树上下移动](../djot-mode-outline.el#L1001)复用 `(djot--headings t)` 与 `djot-block-at-point`
连同前置属性一起定位兄弟子树边界，分离尾随空行以保留章节间距。
[检查交换前端、中间和尾端](../djot-mode-outline.el#L874)时，段落、题注和孤立属性须有空行分隔。
其他情况只用第一遍解析试读相邻两块，核对右侧仍是顶层标题且拥有原属性。
先尝试原有分隔，仅在相邻同级标题会合并或块会吞并标题等情况下补一个空行。
未闭合围栏等导致标题仍被吞并时拒绝移动。
命令检查缩窄边界、展开过期折叠并保持相对光标偏移与单步撤销。
见[交界回归](../test/djot-mode-outline-tests.el#L494)及[子树移动测试](../test/djot-mode-outline-tests.el#L445)。

### Font Lock 分区着色

主模式用 `font-lock-defaults` 注册一个匹配函数，保留 Emacs 的区域清理和用户追加的关键词。
`djot--font-lock-match` 一次处理请求区间内的所有标记，自行添加 `face` 属性后返回 `nil`。
着色复用[源码路径](#块内源码路径)的块内向量。关闭增量缓存时，临时缓冲区只为本次着色建立索引。
Font Lock 默认先放宽限制，因此缩窄到围栏内部时仍然能识别代码。缩窄预览和显式路径查询
仍按独立文档处理。

1. `djot--map-buffer-source-blocks` 用整数索引跳过请求区域以前的顶层块和块间空行。
   `djot--font-lock-block` 在块内二分找到首个起点落入区域的元素，再沿前一项的父链恢复
   跨越区域起点的标记。先处理外层，再按原文顺序处理后续元素，只写请求范围内的字符。
2. `djot--font-lock-row` 按类型分派。标题使用继承 `outline-1`～`outline-6` 与 `djot-heading`
   的六级 face，超过六级沿用第六级。同级续行的 `#` 按标记着色。引用正文、列表标记、定义术语、
   表格分隔、表头和题注分别使用独立 face。内层 face 优先并保留外层未覆盖属性。
3. `djot--edit-after` 在 JIT Lock 的变更钩子之前更新待处理区间。`djot--font-lock-after-change`
   放宽限制后向 `djot--edit-provisional-damage` 查询局部范围。需要恰好一个脏范围。
   普通段落要求修改局限于同一物理行、在该行首词后，且行首不能是潜在的围栏、属性或定义标记。
   列表项、定义正文和显式块引用须通过修改前后的行首和换行检查。该查询不解析、不消费待重画范围。
   它返回 `nil` 表示范围不确定，此时主模式通知 JIT Lock 检查全文，避免漏掉远处已经过期的高亮。
4. 真正着色前，`djot--font-lock-extend` 取出[失效范围](#编辑后需要重新着色的范围)。
   首次请求只建立跟踪状态，按需着色。发生修改后，将请求扩展到同时包含编辑影响范围的连续区间。
   Font Lock 清除这个区间里的旧 face，再应用新的样式。

**围栏代码块。** [djot--font-lock-code-block](../djot-mode.el#L665) 先检查 `djot-fontify-code-blocks`
和正文大小。默认上限 `djot-fontify-code-block-max-size` 为 8,192 个字符，设为 `nil` 则不限。
[djot--code-block-modes](../djot-mode-base.el#L641) 从 `djot-code-block-mode-alist` 查找小写语言名（或回退
`<lang>-mode`），并优先查询 `major-mode-remap`（支持 `*-ts-mode`）同时保留基础模式作回退；
若 `-ts-mode` 缺少 Tree-sitter grammar（无 `treesit-parser-list` 且无 `font-lock-defaults`）或初始化报错，
则在首次着色时即自动回退基础模式，全部不可用时使用 `djot-code`。

隐藏缓冲区按语言模式复用，初始化时使用 `delay-mode-hooks`。
[替换代码正文](../djot-mode.el#L564)时只在隐藏缓冲区内重新允许修改钩子运行。
例如 CC Mode 通过 `c-before-change` 清理旧的类型名，继承外层 Font Lock 的钩子抑制会让上个代码块影响下一个。
见[跨次着色回归](../test/djot-mode-font-lock-tests.el#L571)。
正文着色前去掉引用前缀及围栏缩进，
将语言模式返回的相对 face 区间按 `(MODE . TEXT)` 缓存在源缓冲区局部的 `djot--code-fontify-cache`
（上限 128 项，跨修改计数复用，不因其他块编辑或偏移变化重跑外部 `font-lock`），绘制时再映回原文并叠加到
`djot-code-block` 上。见[围栏测试](../test/djot-mode-font-lock-tests.el#L592)、
[围栏局部重绘测试](../test/djot-mode-font-lock-tests.el#L732)、[重映射测试](../test/djot-mode-font-lock-tests.el#L684)、
[着色回放](../test/corpus/README.md#font-lock-着色回放)
和[主题配置](../README.md#语法高亮与代码块着色)。

**可选行内标记隐藏与光标自动展开。** `djot-hide-markup` 默认关闭（零额外开销），可经
[djot-toggle-markup-hiding](../djot-mode.el#L1194) 局部切换。启用后，
[djot--font-lock-conceal](../djot-mode.el#L948) 在 Font Lock 阶段仅对 `djot--concealable-types`
且内容含非空白字符的行内元素（跳过 `![](./2.png)` 等空标签链接/图片）贴上 `'djot-conceal t` 与
`'invisible 'djot-markup` 文本属性（精确清除仅针对 `'djot-markup`，不碰第三方 `invisible` 属性，
并与基于 overlay 的原生折叠完全正交）。开启 `djot-hide-markup-auto-reveal`（默认 `t`）时，
缓冲区局部 `post-command-hook`（[djot--markup-reveal-update](../djot-mode.el#L1057)）在普通正文处
按 `'djot-conceal` 常数时间直接返回，光标落入可隐藏区间时复用 `djot-source-path-at-point` 按当前祖先路径
差量显露与恢复标记；在 `djot--font-lock-match` 重绘期间同样读取活跃窗口光标位置以防止编辑闪烁，
并用一对复用 marker 在跨修改恢复时回退局部 `font-lock-flush`。
[光标路径](../djot-mode.el#L967)从外向内，分别收集开、闭标记后只需反转开标记列表再拼接。
分区重绘可能重复遇到同一祖先，每轮匹配结束后统一排序去重。恢复时同步前进新旧两个有序列表，
已有其他 `invisible` 值的字符保持原样。见[深层与属性回归](../test/djot-mode-font-lock-tests.el#L1115)。
见[标记隐藏测试](../test/djot-mode-font-lock-tests.el#L889)与[自动展开测试](../test/djot-mode-font-lock-tests.el#L1177)。

**本地图片内联预览。** [djot-toggle-inline-images](../djot-mode.el#L2039)（`C-c C-x C-v`，与
`C-c C-x C-m` / `C-c C-x f` 共享视图前缀）及 `djot-startup-with-inline-images`（默认 `nil`）
按需在图形界面下原地渲染本地图片。
[djot--image-refresh-range](../djot-mode.el#L1855) 复用 `djot--map-buffer-source-blocks`
（绝不消费 Font Lock 专用的 `djot--edit-take-damage`）定位真实
`image` 源码区间，单行行内与显式引用图片走轻量局部提取与惰性 Pass 1 链接表，隐式引用或跨行图片按需经
[djot--image-doc-targets](../djot-mode.el#L1525) 读取解析器 `on-ref` 生效地址（含显式小写 `src` 属性覆盖）；
[本地路径判定](../djot-mode-base.el#L1161)拒绝远程 URL、非本机的 `file://` 主机和 TRAMP。
对百分号解码后及展开后的路径分别排除 UNC 前缀，以覆盖相对路径继承共享目录的情形。
只有本地候选才会检查文件存在性和可读性。随后通过内置 `create-image`
（受 `djot-inline-image-max-width` 控制，默认自适应显示窗口宽度）挂载专属 `djot-image` overlay
（`'evaporate t`，与原生折叠和标记隐藏正交，刷新时原地复用位置/路径/宽度未变的旧 overlay，
正前缀强制刷新并调用 `image-flush`）。
开启后通过局部 `after-change-functions`（[djot--image-after-change](../djot-mode.el#L1988)）
合并到短 buffer-local idle timer 做局部刷新（涉及链接定义或非局部边界变更时回退整区刷新），
离开主模式或关闭缓冲区时由 `djot--mode-cleanup` 取消定时器并 `widen` 清理全部 `djot-image`
overlay。见[本地边界与延迟回调测试](../test/djot-mode-tests.el#L489)、[图片解析与降级测试](../test/djot-mode-tests.el#L385)与
[图片生命周期测试](../test/djot-mode-tests.el#L531)。

## 验证修改

从含完整历史的仓库根目录运行 `python -B test/ci.py` 可完成离线验证，包括文档链接、安装、
上游测试、补漏规范、指南、不变量、语料对照和源码与字节码 ERT。
只改文档时可单独运行 [Markdown 检查](../test/check_docs.py)及其单测。
修改规范索引时另用 `spec/links.py` 检查章节、实现与测试映射，定义行号有变动时加
`--refresh` 并人工核对差异。

```sh
python -B test/check_docs.py
python -B -m unittest discover -s test -p test_check_docs.py
python -B spec/snapshot.py
python -B spec/links.py
```

Markdown 检查扫描工作区中的自维护文档，跳过 `.git/`、`scratch/` 和两份上游原件目录。
指向原件的本地链接仍会核对。检查器按 [GitHub 章节链接规则](https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#section-links)
处理标题与重名后缀，也识别显式锚点。源码行号检查只验证范围，无法判断该行是否仍对应原符号。
外部 URL 不联网检查。历史报告引用已移除的实现时，可用固定提交的链接，
再用 `git show <提交>:<路径>` 在本地核对原行。

以下命令供 POSIX shell 分步复核。字节编译在源码旁生成本地文件，加载时显式指定后缀。
计时和分配统计请用经典 GC。严格指南模式要求每个示例与参考输出一致。

```sh
export DJOT_GUIDE_STRICT=1
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode-base.el -l ./djot-mode-outline.el -l ./djot-mode-nav.el \
  -l ./djot-mode-edit.el -l ./djot-mode-blocks.el -l ./djot-mode.el \
  -l ./test/djot-tests.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-mode-font-lock-tests.el -l ./test/djot-mode-outline-tests.el \
  -l ./test/djot-mode-nav-tests.el -l ./test/djot-mode-edit-tests.el \
  -l ./test/djot-mode-blocks-tests.el \
  -l ./test/djot-spec.el -l ./test/djot-guide.el -l ./test/djot-invariants.el \
  -l ./test/djot-fv.el -l ./test/djot-fv-prefix.el -l ./test/djot-fv-attrs.el \
  -l ./test/djot-fv-stack.el -l ./test/djot-fv-inline.el \
  -l ./test/djot-fv-text.el -l ./test/djot-fv-index.el \
  -l ./test/djot-fv-edits.el -l ./test/djot-fv-events.el \
  -l ./test/djot-fv-cost.el -l ./test/djot-fv-model.el \
  --eval "(ert-run-tests-batch-and-exit '(not (member djot-spec-differential)))"
emacs -Q --batch -L . -L test \
  --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile djot.el djot-html.el djot-incremental.el \
  djot-mode-base.el djot-mode-outline.el djot-mode-nav.el \
  djot-mode-edit.el djot-mode-blocks.el djot-mode.el \
  test/djot-tests.el test/djot-mode-tests.el \
  test/djot-mode-font-lock-tests.el test/djot-mode-outline-tests.el \
  test/djot-mode-nav-tests.el test/djot-mode-edit-tests.el \
  test/djot-mode-blocks-tests.el \
  test/djot-spec.el test/djot-guide.el \
  test/djot-invariants.el test/djot-fv.el test/djot-fv-prefix.el test/djot-fv-attrs.el \
  test/djot-fv-stack.el test/djot-fv-inline.el \
  test/djot-fv-text.el test/djot-fv-index.el \
  test/djot-fv-edits.el test/djot-fv-events.el test/djot-fv-cost.el \
  test/djot-fv-model.el \
  test/djot-package.el test/coverage.el \
  test/fv-scan.el test/fv-trace.el test/fv-examples.el \
  test/corpus/render.el test/corpus/compare-rev.el test/corpus/tri-render.el \
  test/corpus/matklad.el bench/*.el
emacs -Q --batch -L . -l ./djot.elc -l ./djot-html.elc -l ./djot-incremental.elc \
  -l ./djot-mode-base.elc -l ./djot-mode-outline.elc -l ./djot-mode-nav.elc \
  -l ./djot-mode-edit.elc -l ./djot-mode-blocks.elc -l ./djot-mode.elc \
  -l ./test/djot-tests.elc -l ./test/djot-mode-tests.elc \
  -l ./test/djot-mode-font-lock-tests.elc -l ./test/djot-mode-outline-tests.elc \
  -l ./test/djot-mode-nav-tests.elc -l ./test/djot-mode-edit-tests.elc \
  -l ./test/djot-mode-blocks-tests.elc \
  -l ./test/djot-spec.elc -l ./test/djot-guide.elc -l ./test/djot-invariants.elc \
  -l ./test/djot-fv.elc -l ./test/djot-fv-prefix.elc -l ./test/djot-fv-attrs.elc \
  -l ./test/djot-fv-stack.elc -l ./test/djot-fv-inline.elc \
  -l ./test/djot-fv-text.elc -l ./test/djot-fv-index.elc \
  -l ./test/djot-fv-edits.elc -l ./test/djot-fv-events.elc \
  -l ./test/djot-fv-cost.elc -l ./test/djot-fv-model.elc \
  --eval "(ert-run-tests-batch-and-exit '(not (member djot-spec-differential)))"
emacs -Q --batch -L . -l ./djot.elc -l ./bench/bench-scaling.elc -f djot-bench-scaling
```

[固定边界样本](../test/fixtures/inline-boundaries.json) 同时检查 HTML 和逐事件读取的一致性。
其中包括早期的 11 个回退，以及另一批 13 个回退的原文与短例。
上游规范和实时差分的运行方法见
[测试说明](../README.md#运行测试与基准)。新增语义用例时先核对参考输出，再把最短复现
加入 [ERT](../test/djot-tests.el)，保留能触发不同上下文的完整样本。

纯重构时，运行 `python -B test/corpus/compare_rev.py HEAD` 可将未提交的解析器与渲染器
同当前提交逐例对照。已提交的改动请把 `HEAD` 换成改动前的版本。
另可用[第一阶段复核](../test/corpus/README.md#第一阶段复核)各组的 `cases.jsonl`
取出 `source`，保留原顺序和重复项。分别在两个干净的 Emacs 进程中显式加载前后版本。
每例先检查 `djot-parse` 的事件与逐次 `djot-parser-next` 一致，再比较列表渲染与直接渲染。
跨版本还要逐例比较完整事件和 HTML，避免两个入口同时改变却互相吻合。中途交接另用
`djot-test-handoff-at-every-event` 检查。

[增长基准](../bench/bench-scaling.el) 每组测三个规模。计时使用 64 MiB GC 阈值，
出现 GC 就中止该次测试。分配量和函数调用次数在计时之外采集。先看输入字节数、
倍增比和分配量，再判断是哪条路径重复扫描。`mixed-spans` 检查交替标记，
`delayed-label` 检查连续右方括号，`quoted-pairs` 和 `crossing-pairs` 检查作用域交叉。
`label-autolinks` 把多个 `<` 或 `<s:a>` 放在同一标签内，检查失败候选是否在当前 `<` 停止而不向后重扫。
`nested-deletes` 与 `nested-links` 检查退栈时的普通文本扫描，`nested-urls` 检查嵌套链接中的复杂目标解码。
`nested-simple` 检查分散开头，`unclosed-code` 检查多层未完成图片与反引号交叉。
[配对索引测量](history/parser/inline-pairs.md)同时列出 cons、向量槽位和字符串字符分配量。
这组测试不能证明所有输入都具有线性复杂度。

比较普通文档的历史版本时，按[性能基线的复现步骤](history/parser/guide-history.md#复现)
运行 [guide_history.py](../bench/guide_history.py)。该脚本只提取 `djot.el`，限于 HTML 拆分之前的版本。各版本在新进程中使用同一份指南和计时函数，
计时后核对两条 HTML 路径。对照相邻提交时按轮次配对，同时检查输出摘要和分配量。
短计时波动明显时，加 `--interleave` 按单项交替运行各版的独立进程。
配合 `--include-create` 可同时分开计量解析器创建（含切行与预扫描）。
奇数个版本需要偶数个循环，让每个顺序都有反向对照，见[三版验收](history/parser/guide-acceptance.md#复现)。

原生编译时先核对加载的函数类型，见[字节码与原生对照](history/parser/native-comp.md)。
[优化等级与类型声明实验](history/parser/native-study.md)在隔离副本中比较 `speed` 和 `safety`。
全模块 `speed 3` 可能绕过 advice，调用计数为零时应先检查编译器是否生成了直接调用。

复测上述历史版本时，可加 `--phases` 运行[分阶段测量](history/parser/guide-phases.md)。
[阶段计时脚本](../bench/bench-phases.el)从直接渲染中分离预扫描、块读取、行内处理和写出，
再与无插桩的入口对照。标题行内解析包含在行内时间里，配对耗时也只算一次。

评估单项收益时参考[隔离实验](history/parser/guide-isolation.md)。
其中的跳过检查和结果回放只用于估算上限，不能移植到运行时。正式修改仍需重新核对
完整输出、旧快照、默认 GC 和深层输入。正式版本的[逐项复测](history/parser/guide-recovery.md)
使用 `djot-bench-recovery`，无需替换函数。

改动引用名缓存或图片事件时，运行 `djot-bench-output-sizes`。
[等事件数的三组输入](complexity.md#隐式引用事件载荷与-html-展开)分别检查临时字符串、
事件中保留的引用名和 HTML 中重复写出的网址。

定位多行容器的重复扫描时，按[块级测量](history/parser/block-scans.md)运行
`djot-bench-block-scans` 和 `djot-bench-block-visits`。前者分开测量解析器创建和
后续 Pull，Calls 分别计开启块的轮次和展开 IR 区间的次数。后者用源码统计水平空白扫描、
跳过的空白量、去除的缩进量、引用与分隔线检查次数。新旧探针的计数口径不同。对照同字节数的
`scan-lists` 与 `plain-tail`、`list-code` 与 `plain-code`，可以区分定义预扫描和块读取。
`djot-bench-pathological` 另按上游 20 组构造做缩放测量。

[缓存测量](history/parser/cache-space.md)分开检查累计向量分配、行内临时结构的峰值和
编辑后旧对象的存活情况。[测量脚本](../bench/bench-memory.el)在内存中的函数副本插入采样点。
`djot-bench-memory-inline` 与 `djot-bench-memory-indexes` 依赖旧源码的插桩位置，
只能按报告中的历史版本重放。弱引用检查会主动触发 GC，应单独运行。

比较全量、Pull 和直接渲染时，按[事件分配与垃圾回收](history/parser/event-gc.md)运行
`djot-bench-events`。每条路径都从原文开始。默认设置下保留自动 GC，并分别记录首次调用
和整轮的回收次数。64 MiB 对照要求计时期间没有 GC。修改分批策略时，核对事件顺序、
非空批次数和最大批，尤其要比较多个独立段落与同一份内容放入一个 div 的结果。
另用 `djot-bench-frames` [比较首条事件与读完整篇](history/parser/block-frames.md)，
当前脚本统计解析器创建、块扫描、容器关闭和队列补充次数，历史报告中的根帧和子正文帧口径已停用。

修改编辑缓存时，按[大文档编辑与索引重建](history/editing/buffer-edit.md#复现)运行
[编辑基准](../bench/bench-edit.el)。`djot-bench-edit` 分离首次建索引、重复查询、编辑和完整预览。
`djot-bench-edit-rebuild` 分别在先查块和先取事件时统计清理旧索引的耗时。
`djot-bench-edit-check` 用固定种子回放修改，检查事件、块位置、HTML 和旧快照。
[整数索引复测](history/editing/integer-offsets.md)另检查多次编辑后才查询的情况，以及重建后的回收成本。

[深度基准](../bench/bench-depth.el)分开检查预扫描与完整解析。下面两条命令在上限 400 下，
分别复测[历史失败点](history/parser/block-depth.md)、每组的 N = 256 和对照组的 N = 1,024。
始终加载基准源码，只切换解析器。要从 1 逐一查找失败点，可改用较慢的 `djot-bench-depth`。

```sh
emacs -Q --batch -L . -l ./djot.el -l bench/bench-depth.el -f djot-bench-depth-check
emacs -Q --batch -L . -l ./djot.elc -l bench/bench-depth.el -f djot-bench-depth-check
```

## 整篇文档与保留的实现差异

[阶段复核](history/origins/stage-one.md)给出了每个回退的编号和对照输入位置。
执行[复核命令](../test/corpus/README.md#第一阶段复核)时先看 `regressions.jsonl`，再按集合查找
`cases.jsonl`。新版本输出如有变化，需要重新验证对照，不要直接沿用历史归因。

- 同名显式引用取文档中最后一条完整定义，网址和属性一起替换。容器预扫描共享显式引用表。
  标题隐式引用只填补空缺。顶层标题有显式 ID 时，属性组随 ID 放在 `section` 上。自动 ID 时其余属性留在标题。
  嵌套标题没有 section，保留自身属性。编辑定义后用全量解析核对前向引用。
- 引号属性值中的普通换行和相邻缩进合并为一个空格。保留同一行内的连续空格以及反斜杠显式连接的行为。
  类名、键名与无引号值仍采用 ASCII 标识符范围（`word{.中文}` 保留字面文本）；`#id` 接受 ASCII `A-Za-z0-9_:-` 与非 ASCII 非空白字符（见 [`ATTR-06`](../spec/clarifications.md#attr-06-非-ascii-属性标识符与属性值边界)）。
- 生成标题 ID 前预留块级显式 ID，包括后面的属性行与未引用脚注中的块属性。
  行内显式 ID 不参与此轮预留，同名显式 ID 之间也不自动去重。
  等宽嵌套 div 每个结束围栏关闭一层，跨实现写作建议外层围栏更长。代码内的冒号和列表或脚注段落里的围栏形文字
  不能改变外层边界。独立定义阻断题注回挂。
- 嵌套标签中的平衡方括号可保留为文字。残缺属性中的 `:x_y:` 保留完整符号。
  段尾转义空格的读法取决于文件是否有物理换行。判断它们的回归时，同时看源文和事件，见[兼容策略](compatibility.md)。
- 继续保留 jotdown 两项已知差异。图片描述去掉配对引号，带空格的 `| :-: |` 作为数据行。
  本地以 `djot-test-image-string-content` 和 `djot-test-table-alignment-changes` 验证。

`[a]{*b*}` 当前保留方括号并渲染后面的强调。
djot.js 0.3.2 会暂时将前一段识别为 span，后续属性解析失败时还可能撤销该判断。
修改这部分前应同时测试有效属性、未闭合属性和后续出现的另一组大括号。

## 单遍开放容器栈块解析器设计（B2a）

本节记录现行单遍开放容器栈块解析器与分层数据结构的详细设计（最初作为 [Roadmap 2](roadmap2.md)
B2a 架构方案定稿，现已在 [djot.el](../djot.el) 与 [djot-incremental.el](../djot-incremental.el) 中完整落地）。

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

核心设计有三点：

1. **单一原始字符串与整数偏移游标**　主循环用 `(string-search "\n" src pos)` 查找物理行末。
   仅当找到 LF 且其前一字符是 CR 时，逻辑 `line-end` 才减 1。没有 LF 时保留独立的 CR。
   偏移以字符计数。跨行属性可推进 `djot--bstate-next-pos`，下轮从该位置继续。
2. **统一无尾换行 EOF 判定**：`djot--ctx-no-final-lf` 记录
   `(and (> len 0) (not (eq (aref src (1- len)) ?\n)))`（空串返回 `nil`）。
   任意段落、题注或未闭合代码块是否处于无尾换行 EOF，只需由 `djot--partial-slice-end-p`
   检查 `(and no-final-lf (= end (length src)))`。
3. **单一块解析状态机**　Pass 1 负责块边界、定义收集和标题 ID 分配，产出紧凑的块 IR。
   Pass 2 顺序展开事件，同时维护章节栈。脚注按[首次引用顺序](#脚注边界与引用顺序)输出。

### 分层数据结构（`cl-lib` + `oclosure`）

沿用“热路径纯数据 + 冷对象/带行为对象用 `oclosure`”的分层原则：

| 层级 | 类型机制 | 关键结构与字段 |
|---|---|---|
| 公开游标（冷对象） | `oclosure` | `djot-parser`：可 `(funcall parser)` 拉取下一事件，同时兼容 `(djot-parser-next parser)`，`(djot-parser-p p)` 为 `t`。槽位：`ctx`、`blocks`（Pass 1 块 IR 向量）、`state`（热路径可变游标 `djot--pstate`）。 |
| 解析观察者（冷对象） | `oclosure` | `djot--observer`（`djot--make-observer`）：可选挂载 `on-block` / `on-inline` / `on-def` / `on-ref` 回调，普通解析为 `nil`、零额外分配。 |
| 块 IR 节点（热数据） | `cl-defstruct` (`:type vector`) | `djot--ir`：`kind`、`beg`、`end`、`body-beg`、`close-beg`、`attrs`、`end-idx`、`meta`、`attr-beg`、`attr-spans`。 |
| Pass 1 容器帧（热数据） | `cl-defstruct` (`:type vector`) | `djot--cframe`：`kind`（`doc` / `div` / `blockquote` / `list` / `list-item` / `footnote-def`）、`ir`、`indent`、`min-indent`、`same-line-col`、`same-line-body`、`pending-attrs`、`pending-attrs-beg`、`pending-attr-spans`、`blank-seen`、`ended-with-sublist`、`prev-table`、`out`、`last-end`、`extra`。 |
| Pass 1 活动叶子（热数据） | `cl-defstruct` (`:type vector`) | `djot--leaf`：`kind`（`paragraph` / `heading` / `code` / `table` / `link-def` / `caption` / `orphan-caption` / `term`）、`beg`、`end`、`body-beg`、`attrs`、`slices`（逆序 `(raw-beg . raw-end)` 列表）、`extra`、`single-item-p`、`attr-beg`、`attr-spans`。 |

说明：
- **就地回写定型**：`list` 的紧/松判定（`tight`）与单字母罗马/字母列表消歧（`style`/`start`）
  在 Pass 1 期间直接原地回写到该 `list` 的 `djot--list-meta`；Pass 2 消费时一切元数据均已定型。
- **块流扁平表示**：Pass 1 输出扁平的容器起止与叶子 IR 序列（`open-div` … `close-div`、
  `open-list` / `open-list-item` … `close-list-item` / `close-list`、叶子节点）。每个顶层容器 IR
  保存闭合索引 `end-idx`。正文补队列时，`djot--emit-top-batch` 可读到一个产生事件的顶层块，
  也可按 HTML 渲染器的字符预算展开多个完整块。`djot-parser-next` 每次只取一个事件。

### 单遍开放容器栈逐行算法

[djot--block-parse](../djot.el#L2574) 在只剩文档根帧时直接处理空行、无缩进新块、
无缩进段落续行和部分代码行。其余输入进入 [djot--pass1-process-line](../djot.el#L2401)，
从 `col = line-beg` 开始沿 `djot--bstate-cstack` 匹配。
活动叶子在续行时只更新自己的末端，关闭时才把最终位置交给当前容器。
`djot--pass1-unwind-to` 先关闭叶子，再从内到外弹出容器，保留文档根帧。

1. **Step 1 · 自外向内匹配开放容器栈**
   - `doc`：恒匹配。
   - `div`：恒匹配（不消耗列），置位 `has-div`。
   - `blockquote`：跳过水平空白后由 `djot--quote-content-start` 匹配 `>` 接 EOL / 空格 / 制表符，
     推进 `col` 并重置 `fpos` 与 `has-div`；否则失配。
   - `list`：跟随其活动 `list-item` 判定；若未进入项内，留待 Case E 的 `djot--pass1-try-list-sibling`
     检查同级下一项。
   - `list-item` / `footnote-def`：复用同一次水平空白扫描结果 `fpos`；空行暂不关闭；非空行要求
     当前缩进 `>= min-indent`，满足时消耗 `min-indent` 列并推进 `col`（`footnote-def` 同步重置
     `has-div`），否则失配。
2. **Case A · 代码围栏优先保护**：活动叶子为 `code` 且所有物理容器均匹配时，优先以
   `djot--code-fence-close-p` 检查闭合围栏；未闭合时整行收入 `slices` 并结束本行。
3. **Case B / C · 空行处理**。Case C 先回卷失配容器与悬空 `list`。
   `djot--pass1-handle-blank` 关闭活动叶子，清空栈顶帧的 `pending-attrs`。
   若栈顶是 `list-item`，则只为该项设置 `blank-seen`。若该项仍在等待定义词条，
   则先补一个空词条，转入释义部分。
4. **Case D · 懒延续**　内层容器失配、本行非空、活动叶子允许懒延续且 `djot--block-line-kind`
   判为 `'paragraph` 时，把本行收入当前叶子。该检查已排除所有合法 `div` 围栏，闭合匹配留给 Case E。
5. **Case E · 回卷、闭合 `div`、续行与开新块**：
   - 先回卷失配容器，检查是否匹配同级列表项或闭合外层 `div`（仅对 `div` 之外的祖先列表项调用
     `djot--pass1-note-item-blanks`）；
   - 未闭合 `div` 时先尝试 `djot--pass1-try-leaf-cont`。段落、题注的续行属于行内文本，
     行首的 `{...}` 不预留块 ID。若无法续行，则关闭叶子，
     由 `djot--pass1-open-blocks` 按字符分派表 `djot--block-starter-table` 循环开启容器或叶子。

### 关键规范边界对照

| 语法边界 | 现行实现 | 验证入口 |
|---|---|---|
| 列表紧/松（`tight`） | `djot--pass1-note-item-blanks` 与 `djot--pass1-try-list-sibling` 仅在项间或项内非围栏、非紧接子列表且非结束于闭合 `div` 的空行处将 `tight` 置 `nil`。 | `lists.test`、`djot-test-div-close-list-tightness-and-link-cont` |
| 单字母罗马/字母消歧 | `djot--pass1-list-compatible-p` 在单字母罗马首项后遇到只能作字母的单字母项时，原地改写 `djot--list-meta` 的 `style` 与 `start`。此前各项都是单字母时一直保留歧义，出现多字母标记后不再改判。 | `djot-test-roman-numeral-lists` |
| 定义列表（`: term`） | `djot--pass1-open-blocks` 在标记同行直跟任意非属性块级标记时自动发出空 `term` 并在 `definition` 内打开该块；否则首空行前为 `term`、其后为 `definition`。 | `definition_lists.test`、`djot-test-div-close-list-tightness-and-link-cont`、`djot-test-differential-fuzz-regressions` |
| 脚注作用域与合并 | `djot--pass1-close-frame` 与 `djot--pass1-merge-notes` 保证同作用域后写覆盖、嵌套只补缺不覆盖直接定义；脚注内 `link-def` 不写入文档 `links`。 | `djot-test-nested-footnote-order`、`djot-test-observer-consistency-edges` |
| 顶层与嵌套标题 | `djot--resolve-pass1-headings` 与 `djot--emit-heading-ir` 仅对顶层标题开关 `section`，有显式 `id` 时属性组上移 `section`，自动 `id` 时属性留在标题；嵌套标题直接带 `id`。 | `djot-test-heading-attribute-owner` |
| 孤立题注与多题注 | `djot--pass1-open-caption` 区分 `caption` 与 `orphan-caption`；空行隔开多份题注时后者覆盖 `djot--table-meta-caption`。 | `djot-test-caption-block-edits`、指南第 66 例 |
| 单行列表项与段尾空白 | `djot--paragraph-slices-text` 与 `djot--paragraph-last-end` 结合 `single-item-p` 和 `partial` 处理末行转义空格。 | [兼容策略](compatibility.md#文件结束与实际换行) |

### 源码偏移换算

段落、标题、题注等文本叶子保存 `((raw-beg . raw-end) ...)` 切片列表，连续的物理行可合并。
普通解析无需构造行内位置映射。对不连续的切片，按逻辑换行连接正文后展开行内事件。

需要报告行内范围时，`djot--slice-map-create` 对单切片返回整数起点，对多个切片返回
`[logical-start logical-end raw-beg]` 组成的向量。表格单元格中的 `\|` 会去掉转义符，
因此同一行也可能对应多段映射。设分段数为 s，`djot--slice-map-pos` 对整数起点直接相加，
向量不超过 8 段时顺序查找，更多时用二分查找，耗时 $O(\log s)$。
`djot--slice-map-end` 另需逐字符跳过尾部空白，再把最后一个非空白字符换算回原文。

### Emacs 多字节字符串缓存约束（维护者必读）

在本轮测试的 Emacs 32.0.50（`0ce5e0d`）中，`src/fns.c` 的 `string_char_to_byte`
与反向换算共享一个字符串位置缓存。字节数等于字符数时直接返回下标。否则可利用同串
上次的位置，从候选边界中选较近的一端开始扫描。中途按字符访问另一条多字节字符串会
替换缓存，随后回到长串时可能需要从首端或末端重新计数。反复切换会产生二次增长。

- Pass 1 顺序扫描多字节原文时，尽量只复制叶子文本，避免立即按字符扫描子串。
  表格拆格留在 Pass 2，标题去脚注推迟到 `djot--resolve-pass1-headings`。
  纯 ASCII 输入可在 Pass 2 按需读取连续切片。
- 对链接定义名、脚注定义名及行内脚注名，[djot--normalize-ref](../djot.el#L237) 在原串上先裁尾再裁首。
  裁后不足 12 个字符的区间直接扫描。达到 12 个字符时先取候选键，按键本身的字节数和字符数分流。
  两者相等时用 `djot--ref-fold-p` 快筛，即使文档其余部分含中文也适用。多字节键在原串上搜索，
  以指定终点的右方括号为界。提前遇到转义括号或没有确定的闭括号时，回到有界循环检查。
  无需折叠时复用候选键，确需折叠时可能多分配一份临时切片。
  见[长标签复核](history/quality-audit-4/hotspots.md#复核后修正长标签区间)
  和[混排回归](../test/djot-tests.el#L6736)。
- 对普通字符串形式的完整标签，先用未指定起点的 `string-search` 搜索 ASCII 空白。
  搜索未命中时无需换算字符下标，普通单空格也无需逐字重写。
- URL 的冒号由 `djot--autolink-re` 的第二个捕获组标记。显式引用键与纯文字隐式标签
  在原串区间上规范化，可以复用已有的标签副本。
- 跨行引号属性、复杂链接目标和格式化隐式引用可能已由多段文字拼成。
  继续扫描原串前，[`djot--text-chars`](../djot.el#L194) 仅在字节数大于字符数时用 `vconcat`
  取得临时字符向量，供折行、裁边和嵌套标签共享。取整串时可复用原文字，取局部时
  `djot--chars-slice` 保持多字节表示，避免把未解码的八位字符退回单字节。
  [`djot--join-lines`](../djot.el#L207) 对目标去掉 CR 与 LF，对引号值只合并含 LF 的水平空白段。
  显式续行在此前已处理，普通单行引号值无需向量。
  这些局部改动不能推出全程线性。见[实测与边界](history/quality-audit-4/hotspots.md)和[复杂度说明](complexity.md)。
