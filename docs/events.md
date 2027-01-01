# Djot 公开事件规格

本页记录 `djot-parse`、`djot-parser-next`（含 `(funcall parser)`）与 `djot-buffer-events` 返回的公开事件形状与约定，便于编写事件流分析、事件变换或自定义输出后端。

## 通用契约

- **事件顺序**：严格按文档顺序产出，容器成对出现 `(start KIND ATTRS PROPS)` 与 `(end KIND)`。不含可见内容的输入（含仅定义、孤立题注、孤立块注释或孤立块属性）返回 `nil`。
- **只读与共享**：事件列表、事件单元、属性表、`PROPS` 与字符串均视为不可变对象。解析器与增量缓存可能跨调用共享常量事件（如 `'(end paragraph)`、无属性开标签、层级 `PROPS`）和未变动块分片；如需改写或重排，请构造新列表/新单元，不要原地 `setcar`/`setcdr`/`nconc`。
- **属性表（`ATTRS`）**：以字符串键值的关联表 `((NAME . VALUE) ...)` 表示，无属性时为 `nil`。
  - 同一精确键名在解析阶段已合并：`class` 按出现顺序以空格拼接，其余键取后者；
  - 键名按原样保留大小写（大小写无关去重属于 HTML 渲染层规则，见 [HTML-02](../spec/clarifications.md#html-02-html-派生属性与用户属性唯一性)）。
- **属性与结构分槽**：所有 29 种容器统一采用固定 4 元组 `(start KIND ATTRS PROPS)`——第 3 项 `ATTRS` 永远是用户属性 alist 或 `nil`，第 4 项 `PROPS` 永远是结构字段 plist 或 `nil`（绝不混入 `:attrs`）。`pcase` 匹配可直接写 `` `(start ,kind ,attrs ,props) ``，无需按 `KIND` 分支猜测第 3 项类型。
- **不产事件的语法**：链接定义、未被引用的脚注定义、孤立表格题注、注释（`{% ... %}`）与未附着的孤立块属性均不进入事件流（需源码范围时请用 [增量块与源码路径接口](../README.md#定位顶层块)）。

## 容器事件：`(start KIND ATTRS PROPS)` / `(end KIND)`

### 1. 无结构字段的容器（`PROPS` 固定为 `nil`）

| `KIND` | 层级 | `ATTRS` 说明 |
|---|---|---|
| `section` | 块 | 顶层章节外层容器。标题使用自动 ID 时 `ATTRS` 为 `(("id" . ID))`；标题带显式 `id` 时整组标题属性提升至此。 |
| `paragraph` | 块 | 普通段落（列表项内的紧段落仍产出 `paragraph`，由外层 `list-item` 的 `:tight` 控制是否省略 `<p>`）。 |
| `blockquote` | 块 | 引用块。 |
| `div` | 块 | 围栏容器（`:::`）；围栏首行类名以 `("class" . CLASS)` 并入 `ATTRS`。 |
| `table` | 块 | 管道表格。 |
| `caption` | 块 | 附着于表格的题注，作为 `table` 内的首个子容器出现。 |
| `term` | 块 | 定义列表（`list` `:kind definition`）内的词条；`ATTRS` 固定为 `nil`。 |
| `definition` | 块 | 定义列表内的释义体；`ATTRS` 固定为 `nil`。 |
| `footnote-section` | 块 | 文末被引用的脚注总容器（仅当至少存在一条被引用的脚注时出现），内部按首次引用顺序包含 `footnote-item`；`ATTRS` 固定为 `nil`。 |
| `emphasis` | 行内 | 强调（`_..._`）。 |
| `strong` | 行内 | 加粗（`*...*`）。 |
| `code` | 行内 | 行内代码（`` `...` ``），子事件为 `str`。 |
| `span` | 行内 | 跨度（`[...]{...}` 或字面词附行内属性）。 |
| `mark` | 行内 | 高亮（`{=...=}`）。 |
| `insert` | 行内 | 插入（`{+...+}`）。 |
| `delete` | 行内 | 删除（`{-...-}`）。 |
| `superscript` | 行内 | 上标（`^...^`）。 |
| `subscript` | 行内 | 下标（`~...~`）。 |
| `inline-math` | 行内 | 行内公式（`` $`...` ``），子事件为 `str`。 |
| `display-math` | 行内 | 展示公式（`` $$`...` ``），子事件为 `str`。 |

### 2. 带结构字段的容器（`PROPS` 为非空 plist）

| `KIND` | `ATTRS` 说明 | `PROPS` 形状与字段说明 |
|---|---|---|
| `heading` | 顶层标题带显式 `id` 时属性已提升至 `section`，`ATTRS` 为 `nil`；无显式 `id` 时其余属性留在 `ATTRS`；容器内嵌套标题无 `section`，`id` 与属性均在 `ATTRS`。 | `(:level N)`，`N` 为正整数标题级数（`>= 1`）。 |
| `code-block` | 块属性 alist 或 `nil`。 | `(:lang LANG)`，`LANG` 为语言标签字符串（无标签时为 `""`）；子事件为 `str`。 |
| `list` | 块属性 alist 或 `nil`。 | `(:kind K :tight TIGHT :style STYLE :start START)`。`:kind` 为 `bullet`、`ordered`、`task` 或 `definition`；`:tight` 为 `t`/`nil`；仅有序列表设置 `:style`（`decimal`、`lower-alpha`、`upper-alpha`、`lower-roman`、`upper-roman`）与非负整数 `:start`，其余列表两者为 `nil`。 |
| `link` | 行内属性与链接定义属性合并后的 alist 或 `nil`。 | `(:href HREF)`，`HREF` 为解析后的 URL 字符串（空行内目标 `[x]()` 为 `""`，未解析引用为 `nil`）。 |
| `image` | 行内属性与图片定义属性合并后的 alist 或 `nil`。 | `(:src SRC)` 或 `(:src nil :reference KEY)`。`SRC` 为解析后的图片地址（空行内目标 `![alt]()` 为 `""`）；仅当引用图片未找到定义时附带 `:reference KEY`（规范化引用键，空引用 `![alt][]` 为 `""`）。子事件为图片说明行内事件。 |
| `list-item` | 固定为 `nil`。 | `(:task TASK :tight TIGHT)`。`:task` 为 `checked`、`unchecked` 或 `nil`；`:tight` 为 `t`/`nil`（进入内部 `blockquote`/`div` 时重置段落紧密度）。 |
| `table-row` | 固定为 `nil`。 | `(:head HEAD)`，表头行为 `t`，数据行为 `nil`。 |
| `table-cell` | 固定为 `nil`。 | `(:head HEAD :align ALIGN)`。`:head` 为 `t`/`nil`；`:align` 为 `default`、`left`、`center` 或 `right`。 |
| `footnote-item` | 固定为 `nil`。 | `(:label LABEL :num NUM)`。`LABEL` 为脚注标签字符串；`NUM` 为 1 起算的首次引用序号。 |

## 叶子事件

| 形状 | 说明 |
|---|---|
| `(str TEXT)` | 文本、转义字符、代码或公式正文片段（同一段正文可能拆为多条连续 `str`）。 |
| `(softbreak)` | 软换行。 |
| `(hardbreak)` | 硬换行。 |
| `(non-breaking-space)` | 转义空格产生的不换行空格（`\ `）。 |
| `(left-single-quote)` / `(left-single-quote paired)` | 左单引号；附带 `paired` 时表示标签内的成对引号定界符（用于图片 `alt` 等纯文本提取区分引号与撇号）。 |
| `(right-single-quote)` / `(right-single-quote paired)` | 右单引号或撇号；可选 `paired` 同上。 |
| `(left-double-quote)` / `(left-double-quote paired)` | 左双引号；可选 `paired` 同上。 |
| `(right-double-quote)` / `(right-double-quote paired)` | 右双引号；可选 `paired` 同上。 |
| `(ellipses)` | 省略号（`...`）。 |
| `(en-dash)` | 短破折号（`--`）。 |
| `(em-dash)` | 长破折号（`---`）。 |
| `(symbol NAME)` | 符号（`:name:`），`NAME` 不含两侧冒号。 |
| `(raw-inline FORMAT CONTENT)` | 行内原始内容（`` `...`{=fmt} ``），`FORMAT` 不含 `=`。 |
| `(raw-block FORMAT CONTENT)` | 块级原始内容（围栏 `=fmt`），`FORMAT` 不含 `=`。 |
| `(thematic-break ATTRS)` | 分隔线；`ATTRS` 为属性 alist 或 `nil`。 |
| `(footnote-ref LABEL ATTRS)` | 脚注引用；固定 3 元组，`ATTRS` 为行内属性 alist 或 `nil`。 |
