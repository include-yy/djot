# djot --- djot pull parser and djot major mode for Emacs

纯 Emacs Lisp、零外部依赖的拉取式（Pull）[Djot](https://djot.net/) 解析器、HTML5 渲染器与编辑主模式，架构受 [hellux/jotdown](https://github.com/hellux/jotdown) 启发。

需要 **Emacs 30.1 及以上版本**；原生编译（`native-comp`）可选，开启后常见文档解析吞吐可达 40～75 MiB/s。

- **快速入口**：[安装](#安装) · [公开接口](#公开接口) · [公开事件规格](docs/events.md) · [运行测试与基准](#运行测试与基准)
- **规范与兼容**：[规范快照](spec/README.md) · [补漏规范](spec/clarifications.md) · [章节与测试对应表](spec/conformance.md)
- **架构与历史**　[djot.el 源码阅读指南](docs/reading-djot.md) · [维护者架构指南](docs/architecture.md) · [演进历史与性能研究](docs/history/README.md)
- **变更与计划**　[更新日志](CHANGELOG.md) · [第四轮开发清单](docs/roadmap4.md)

## 特性概览

- **拉取式解析核心（`djot.el`）**：纯 Emacs Lisp、零外部依赖（仅用内置 `cl-lib`、`subr-x` 与 `oclosure`），支持按块按需拉取事件（`djot-parser-next`）或一次性收集只读事件列表（`djot-parse`），严格编译与 `checkdoc` 零警告。
- **HTML5 渲染与整页导出（`djot-html.el`）**　支持片段渲染、缓冲区与选区预览、文件写出和独立 UTF-8 HTML5 页面导出。可[自定义符号、公式、代码块、原始内容和链接的输出](#自定义-html-输出)。
- **无标记增量缓存（`djot-incremental.el`）**：不依赖 overlay/marker，基于延迟偏移索引在局部编辑时复用未变动块事件，支持块级查询与嵌套源码路径定位。
- **一体化编辑主模式（[`djot-mode.el`](#使用-djot-mode-编辑文档)）**：共享增量缓存，提供解析器驱动的高亮与围栏代码块语言着色、Imenu / Outline 导航、`C-c C-o` / `xref` 跳转、`djot-lint` 引用检查，以及列表、标题、注释与折行辅助。
- **完整 Djot 语法与自维护补漏规范**：涵盖通用属性、围栏容器、管道表格与题注、嵌套脚注、数学公式、大括号定界符与智能标点等完整规范；仓库随附固定[上游语法快照](spec/djot/doc/syntax.md)、[djot.js 用例集](spec/djot.js/test/)与 53 条[自维护补漏规范](spec/clarifications.md)（250 个可执行示例）。

各入口的时间与空间复杂度见[复杂度说明](docs/complexity.md)：Pull 游标在初始化阶段会执行一次全文扫描建立块级 IR、引用定义与标题 ID；深层嵌套容器与极密真命中嵌套引用等边界仍可能产生二次开销。

## 安装

四个模块（`djot.el`、`djot-html.el`、`djot-incremental.el`、`djot-mode.el`）须保持同一提交版本。当前包版本为 `0.2.0`，同一版本内的开发快照请用 Git 提交号区分。由于 `package-vc` 默认会克隆完整仓库历史与文档，且在当前根目录布局下会递归编译 `test/`、`bench/` 等子目录，此处不推荐使用 `package-vc` 安装。

> 提示：若 Emacs 开启了原生编译（`native-comp`），首次安装或加载时后台原生编译 `djot.el` 可能需要较长时间，完成前会先以字节码运行。

### 直接从源码检出加载

将仓库根目录加入 `load-path`（例如检出在 `~/.emacs.d/site-lisp/djot/`）：

```elisp
(add-to-list 'load-path (expand-file-name "~/.emacs.d/site-lisp/djot/"))
(require 'djot-mode)  ; 编辑文档时自动启用增量缓存
```

| 直接加载源码时的用途 | 加载入口 |
|---|---|
| 解析文本、拉取事件 | `(require 'djot)` |
| 渲染、导出 HTML，同时获得解析接口 | `(require 'djot-html)` |
| 编辑文档、用快捷键预览或导出 | `(require 'djot-mode)` |

**从旧配置升级**　直接从源码调用 HTML 函数时，把 `(require 'djot)` 换成
`(require 'djot-html)` 即可。只为编辑文档加载 `djot-mode` 时，
`C-c C-v` 和 `C-c C-e` 仍会在首次调用时加载渲染器。由 `package.el` 激活的安装包保留自动加载。

建议先在仓库根目录字节编译四个模块。

```sh
emacs -Q --batch -L . -f batch-byte-compile djot.el djot-html.el djot-incremental.el djot-mode.el
```

不改个人配置即可在仓库根目录快速试用（输出 `<p>Hello <strong>world</strong>!</p>`）：

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el --eval '(princ (djot-render-html "Hello *world*!"))'
```

### 通过 package.el 安装

仓库的[打包脚本](test/release.py)可生成只包含四个核心模块、包元数据与 MIT 许可的干净 tar 包（不含文档、测试与基准；需要 Python 3 与 Emacs）：

```sh
python3 -B test/release.py
```

脚本会核对[规范快照](spec/versions.json)并在干净 Emacs 环境中完成[安装验证](test/djot-package.el)，通过后写入 `scratch/release/djot-0.2.0.tar`（可用 `--emacs` 与 `--output` 指定路径）。随后在 Emacs 中运行 `M-x package-install-file` 选择该 tar 包即可，激活后会自动编译并关联 `.dj` / `.djot` 文件。若此前安装过同版本号的旧构建，请先卸载并重启 Emacs，避免新旧代码混载。

## 快速上手

```elisp
(require 'djot-html)

;; 直接渲染为 HTML5 片段
(djot-render-html "# Hello *Djot*\n\nA [span]{.note} and $`e^{i\\pi}+1=0`.\n")

;; 拉取式逐个消费事件
(let ((parser (djot-parser-create "Hello _world_!"))
      ev)
  (while (setq ev (djot-parser-next parser))
    (message "%S" ev)))

;; 一次性收集事件，稍后再渲染
(djot-render-html (djot-parse "Hello *world*!"))

;; 导出为完整独立的 UTF-8 HTML5 页面
(djot-export-html "# 标题\n\n正文。\n" '(:lang "zh-CN"))
```

## 使用 djot-mode 编辑文档

激活安装包或加载 `djot-mode.el` 后，打开 `.dj` / `.djot` 文件即自动进入 `djot-mode`，也可手动运行 `M-x djot-mode`。该主模式派生自 `text-mode`（继承 `RET` 与 `TAB`），局部启用 `djot-incremental-mode`，让 Imenu、Outline、Font Lock、`xref` 与块命令共享同一份缓存；切换主模式或关闭缓冲区时自动释放。

| 快捷键          | 命令                   | 功能                                                                       |
|-----------------|------------------------|----------------------------------------------------------------------------|
| `C-c C-SPC`     | `djot-mark-block`      | 选中光标所在的顶层块（含前置属性与末尾换行）。                             |
| `C-c @`         | `djot-mark-subtree`    | 选中当前章节子树（含前置属性与全部子节）。                                 |
| `C-x n b` / `s` | `djot-narrow-to-block` / `djot-narrow-to-subtree` | 缩窄至当前顶层块或当前章节子树（用 `C-x n w` 恢复）。 |
| `C-c C-n` / `p` | `djot-next-visible-heading` / `djot-previous-visible-heading` | 跳到下一个/上一个可见章节标题（自动跳过折叠隐藏的子标题）。 |
| `C-c C-f` / `b` | `djot-forward-heading-same-level` / `djot-backward-heading-same-level` | 在当前父节内跳到下一个/上一个同级标题。 |
| `C-c C-u` / `j` | `djot-up-heading` / `djot-goto` | 跳到父级标题，或交互式面包屑补全跳转到任意章节（`M-,` 返回）。 |
| `C-c C-o`       | `djot-follow-link`     | 跟随光标处最内层的链接、图片或脚注；`M-,` 返回。                           |
| `C-c C-l`       | `djot-insert-link`     | 插入 `[text](url)` / `[text][ref]` 链接（支持 `#id` 与 `[ref]` 补全及剪贴板 URL 默认值），或包裹、改链、剥离选区。 |
| `C-c '`         | `djot-edit-code-block` | 在对应语言的独立缓冲中编辑围栏代码块或原始块（`C-c '` / `C-c C-c` 写回关闭、`C-x C-s` 写回、`C-c C-k` 放弃）。 |
| `C-c C-,`       | `djot-insert-structure-template` | 单键插入或包裹选区为结构块模板：`s` 代码块、`d` `:::` div、`q` 引用、`h` `=html`、`c` 注释、`t` 表格骨架。 |
| `C-c C-s b/e/c` | `djot-toggle-strong` 等 | 对选区或光标处包裹/切换 `*strong*`、`_emph_`、`` `code` ``（自动选反引号长度）。 |
| `C-c C-s m/d/i` | `djot-toggle-mark` 等  | 对选区或光标处包裹/切换 `{=mark=}`、`{-del-}`、`{+ins+}`。                 |
| `C-c C-s ^/~/s` | `djot-toggle-superscript` 等 | 对选区或光标处包裹/切换 `^sup^`、`~sub~` 与 `[span]{}`。             |
| `C-c C-s f / C` | `djot-insert-footnote` / `djot-insert-code-block` | 插入自动编号脚注并跳至文末定义（`M-,` 返回），或插入/包裹围栏代码块。 |
| `C-c C-x C-v`   | `djot-toggle-inline-images` | 在当前缓冲区开关本地图片原地内联预览（`C-u` 强制刷新重载图片）。       |
| `C-c C-x C-m`   | `djot-toggle-markup-hiding` | 在当前缓冲区开关行内标记隐藏与光标自动展开。                           |
| `C-c C-x f`     | `djot-footnote-action` | 上下文脚注操作：正文插入新脚注、引用↔定义双向跳转、`C-u` 按首次引用顺序重排纯数字脚注。 |
| `C-c C-t a`     | `djot-table-align`     | 按显示宽度对齐管道表格各列与分隔行（兼容中文宽字符、转义与对齐冒号）。   |
| `TAB` / `S-TAB` | `djot-cycle` / `djot-global-cycle` 等 | 上下文分发：管道表格行跳转单元格（末格 `TAB` 追加新行）；标题与代码块/div/引用/多行列表/脚注首行循环折叠；`S-TAB`（或 `C-u TAB`）在非表格行全局循环 `OVERVIEW → CONTENTS → SHOW ALL`；普通正文与空行回退正常缩进。 |
| `C-c C-t r / R` | `djot-table-insert-row` / `djot-table-delete-row` | 在当前表格行下方插入空行（表头行自动跳过分隔行；`C-u` 插上方，拒绝插在分隔行上方）或删除当前数据行并重对齐（保护表头与分隔行；表格内亦可用 `M-S-<down>` / `M-S-<up>`）。 |
| `C-c C-t c / C` | `djot-table-insert-column` / `djot-table-delete-column` | 在当前列右侧插入空列（`C-u` 插左侧）或删除当前列并同步更新分隔行（表格内亦可用 `M-S-<right>` / `M-S-<left>`）。 |
| `C-c C-c`       | `djot-ctrl-c-ctrl-c`   | 上下文快捷操作：对齐管道表格、脚注引用↔定义双向跳转、切换任务复选框 `[ ]` / `[x]` 或重排有序列表编号（支持 `C-u N` 指定起始编号）。 |
| `M-RET`         | `djot-meta-return`     | 上下文插入：在列表项后续写同类列表项（任务项续为 `[ ]`，有序项自动递增，多行定义项落在释义末尾），在标题行后插入同级新标题（折叠态落在子树末尾）。 |
| `M-S-RET`       | `djot-insert-todo-item` | 在当前列表项后插入未完成任务列表项 `- [ ] `（保留缩进、引用与无序标记符）。 |
| `C-RET`         | `djot-insert-heading-respect-content` | 在当前章节子树末尾（自动跳过全部子节与内容）插入同级新标题并展开必要折叠。 |
| `M-<left>` / `M-<right>` | `djot-promote-or-dedent` / `djot-demote-or-indent` | 在标题行升降级（支持 `C-u` 子树）、在列表项反缩进/缩进、在表格行左右交换列（连同对齐分隔符）；正文与代码块内保留 `text-mode` 按词移动。 |
| `M-S-<left>` / `M-S-<right>` | `djot-promote-subtree-or-dedent` / `djot-demote-subtree-or-indent` | 在标题行一键升降整棵章节子树、在列表项反缩进/缩进、在表格行删列/左插列；正文与代码块内不拦截。 |
| `C-c <right>` / `C-c <left>` | `djot-indent-item` / `djot-dedent-item` | 缩进/反缩进当前列表项及子项（紧邻兄项时自动补空行以符合 Djot 嵌套规则）。 |
| `M-<up>` / `M-<down>` | `djot-move-up` / `djot-move-down` | 上下移动当前章节子树（含前置属性）、同级列表项（有序列表自动维持连续编号）或管道表格数据行（保护表头与分隔行）。 |
| `C-c <`         | `djot-promote-heading` | 当前标题升一级；带 `C-u` 连同子树一起升级。                                |
| `C-c >`         | `djot-demote-heading`  | 当前标题降一级；带 `C-u` 连同子树一起降级。                                |
| `C-c C-v`       | `djot-render-buffer`   | 在 `*djot-html*` 中按需查看当前可见区域的 HTML 源码。                          |
| `C-c C-e`       | `djot-export`          | 将当前可见区域（含未保存编辑）导出为独立 UTF-8 HTML5 页面。                |
| `M-x djot-lint` | `djot-lint`            | 检查全文缺失引用、脚注与本地锚点，生成 `*Djot Lint*` 报告。                |

常用内置编辑集成：
- **注释（`M-;`）**：`comment-dwim` 原生使用 Djot 注释语法 `{% ... %}`。
- **结构感知折行与续行缩进（`M-q` / `TAB`）**：`fill-paragraph` 感知块与容器边界，保护代码块、表格与列表/引用前缀；局部 `indent-line-function` 对齐列表续行与引用续行（含 `>` 前缀与 `RET` 后的新行），连按空行自动退出，代码块、标题与普通段落保持原样。列表项缩进步长可通过 `djot-list-indent-width`（默认 `2`）定制。
- **独立移动命令**：除上下文分派的 `M-<up>` / `M-<down>` 外，也可直接调用 `djot-move-subtree-up`/`down` 与 `djot-move-item-up`/`down`。
- **块边界细节**：在列表项内选中块会选中整个列表；在分隔空行上执行块命令会提示用户错误；缩窄状态下预览与导出仅视可见文本为独立文档。

结构化编辑会在写入前检查操作范围。

- 在专用代码缓冲内缩窄，保存仍写回整块。源文档已被修改或缩窄到只剩部分代码块时，命令保留编辑缓冲并提示原因。
- 表格命令只改连续表行，保留前置属性与题注。移动章节时仅在交界处需要时补空行。如未闭合围栏会吞并另一章节，先闭合围栏再移动。
- `M-x djot-renumber-footnotes` 按首次引用顺序重排数字脚注，保留标签中的空白和换行。定义与围栏、列表或嵌套脚注同行时，按编号宽度变化调整冒号后的空白，维持正文缩进。若空白不足，可先在冒号后补空格再重试。

### 链接跳转与 xref

光标位于链接标签或目标上时按 `C-c C-o`（或在 `djot-mode` 中使用标准 `xref` 键位 `M-.` 跳转定义与标识符补全、`M-?` 反查全文引用、`M-,` 返回）：

- `[read *this*][guide]`、`[guide][]` 与 `[^note]` 支持在引用与有效定义间双向跳转。
- `M-?`（`xref-find-references`）可从链接定义、脚注定义标记、标题或任意引用处反查全文所有引用点（含折叠格式化引用、隐式标题引用与未引用脚注内的引用，自动跳过代码块）。
  从链接处反查会区分参考式引用名、直接目标和标题锚点，支持带括号或跨行的地址和自动邮箱链接。
  `xref` 使用行内链接和图片生效的 `href` 与 `src`。地址与引用名同名时，编辑后再跳转仍按原类型定位。
- 标题引用与页内锚点（如 `[intro](#Introduction)`）会跳转到目标标题的 `#` 处，必要时自动展开折叠或解除缩窄。
- `http`/`https`/`mailto` 链接交由 Emacs `browse-url` 打开；本地路径打开对应文件，支持 `notes.dj#Introduction` 跨文件定位到目标标题。
- `M-,`（`xref-go-back`）可逐级退回位置（不恢复先前的折叠或缩窄；外部浏览器跳转不计入 Emacs 跳转栈）。
- 缺失定义、未知标题 ID 以及围栏代码中的字面示例不会移动光标。
- **Eldoc 上下文提示**：启用 Eldoc（Emacs 默认开启 `global-eldoc-mode`）后，光标停留在链接、图片或脚注引用上时会在 echo area 展示目标地址、文内标题摘要或脚注首行摘要，未定义引用给出温和提示；普通正文与代码块静默且不触发全文扫描。
- **CAPF 补全（`C-M-i` / `M-TAB`）**：局部注册 `completion-at-point-functions`（`:exclusive 'no`，原生兼容 Corfu/Company），在 `[text][` / `![alt][`（链接与标题别名）、`[^`（脚注）、`[text](#`（文内锚点）以及围栏代码块开启行语言标签处自动补全并附目标摘要或对应模式名；自动跳过代码块正文、行内代码、注释与原始块。

### 引用完整性检查

在 Djot 缓冲区运行 `M-x djot-lint` 会检查整篇文档（包括未保存修改与缩窄区之外的内容），在只读 `*Djot Lint*` 报告中按源码顺序列出缺失的链接/图片/脚注定义、未解析本地锚点、孤立表格题注以及紧列表中被省略的段落块属性（行列号从 1 开始）：

| 快捷键          | 功能                                 |
|-----------------|--------------------------------------|
| `TAB` / `S-TAB` | 在各条问题间移动。                   |
| `RET`           | 跳到源缓冲区对应位置（`M-,` 返回）。 |
| `g`             | 重新检查并刷新报告。                 |
| `q`             | 关闭报告窗口。                       |

编辑源文档后建议先按 `g` 刷新再跳转。该检查仅在手动调用时运行：接受空行内目标，跳过代码字面量，也会检查未被引用的脚注内部，核对所有 Djot 显式及自动生成的 ID，不解析原始 HTML，也不访问外部文件或网络。

### 章节导航与 Imenu

`djot-mode` 提供 Org 风格的章节跳转与子树操作：`C-c C-n` / `C-c C-p` 在可见章节标题间移动（自动跳过折叠隐藏的子标题），`C-c C-f` / `C-c C-b` 在当前父节内沿同级标题前后移动，`C-c C-u` 跳到父级标题，`C-c C-j`（`djot-goto`）通过面包屑补全跳转到任意章节并自动展开折叠、压入 `xref` 返回栈（`M-,` 返回）。同时提供 `C-x n s`（缩窄至当前章节子树）、`C-c @`（选中当前章节子树含前置属性）与 `C-RET`（在当前节末尾插入同级新标题）。

也可使用 `M-x imenu` 跳转到章节标题：含子章节的标题展开为子菜单，选择其中的 `..` 可跳到父标题本身；跳转落点始终在首个 `#`（即使标题上方有属性）。遵循 `imenu-use-markers` 跟踪编辑位置并在主模式中默认启用局部 `imenu-auto-rescan`，既保证 `M-x imenu` 实时准确，又不会在打字期间清空 `imenu--index-alist` 导致 `breadcrumb` 等插件闪烁。

Imenu 严格按 Djot 章节层级组织：引用、列表、div 和脚注内部的标题不构成顶层章节，代码块中的 `#` 示例会被忽略；多行标题合并为单行显示并保留行内标记，同级重名标题自动追加 `(2)`、`(3)` 后缀。同时已接入 `add-log-current-defun-function` 与 `which-func-functions`，启用 `which-function-mode` 或生成变更日志时可自动显示当前嵌套章节路径（如 `Intro > Setup > Windows`）。

### 标题升降级

将光标置于章节标题任意一行：例如 `C-c <` 把 `### Methods` 升为 `## Methods`，`C-u C-c <` 将整个子树统一升一级并保持相对层级差，作用范围止于下一个同级或更高级标题；一次撤销（undo）即可完整还原。

命令会同步调整多行标题的重复前缀，保留普通续行与附带属性；若相邻标题调整后会粘连成多行标题，会自动插入空行分隔。拒绝越过缩窄范围、升至一级以上、或在正文/代码块/容器内标题上执行。

### 章节折叠

`djot-mode` 开箱内置原生章节与块级折叠（无需额外启用 `outline-minor-mode`），与增量搜索（`C-s`）、链接跳转、标题升降级、子树移动及缩窄自动联动：

- **章节标题行按 `TAB`（`djot-cycle`）**：在 `FOLDED`（隐藏整节）→ `CHILDREN`（仅露直接子标题，支持跳级）→ `SUBTREE`（全部展开）间循环，下一标题前的属性行保持可见。
- **块级首行按 `TAB`**：在围栏代码块、原始块、fenced div（`:::`）、多行引用块、多行列表项（保留项间空行）与多行脚注定义首行直接切换折叠/展开；单行块与普通正文继续回退到正常缩进。
- **全局循环 `S-TAB` / `C-u TAB`（`djot-global-cycle`）**：在 `OVERVIEW`（仅露最浅级标题，无标题时折叠全部顶层多行块）→ `CONTENTS`（仅露全部标题）→ `SHOW ALL` 间循环；也可运行 `M-x djot-fold-show-all` 全部展开。

同时继续保留 `outline-search-function` 与 `outline-level`，如需 `consult-outline` 等外部工具或手开 `M-x outline-minor-mode` 依然完全兼容。

### 语法高亮与代码块着色

启用 Font Lock 后，`djot-mode` 基于解析器源码范围高亮标题、行内格式、链接、图片说明、脚注、数学与代码，保留原始标记可见并支持嵌套样式叠加（例如链接内的粗体同时保留链接样式）；围栏代码中的 `#` 或 `*` 不会被误判为 Djot 语法。

**围栏代码块按语言原生着色**：当代码块带有语言标签时，`djot-mode` 默认在临时缓冲区调用对应语言的 major mode 提取高亮面并映射回正文，可通过 `M-x customize-group RET djot RET` 调整：

- `djot-fontify-code-blocks`（默认 `t`）：设为 `nil` 时所有代码块统一使用 `djot-code` 面。
- `djot-fontify-code-block-max-size`（默认 `8192` 字符）：超过该长度的代码块自动回退为单一 `djot-code` 面，避免大块代码拖慢编辑；设为 `nil` 表示不限。
- `djot-code-block-mode-alist`：语言标签（大小写无关）到 major mode 的映射表，内置 `elisp`/`python`/`sh`/`js`/`json`/`c`/`cpp`/`html`/`css`/`sql`/`diff`/`tex`/`org` 等常见语言；未列入的标签会自动尝试 `<lang>-mode`。解析得到的模式会自动遵循 `major-mode-remap`（`major-mode-remap-alist` / `major-mode-remap-defaults`），自动支持用户配置的 `*-ts-mode`，若 Tree-sitter grammar 缺失或模式初始化失败则安全回退至原经典模式或 `djot-code`。

**可选行内标记隐藏与光标自动展开**：默认保持原始标记可见；可按 `C-c C-x C-m`（`djot-toggle-markup-hiding`）在当前缓冲区局部开关，或在配置中设置定制项：

- `djot-hide-markup`（默认 `nil`）：启用后隐藏行内富文本定界符（`*strong*`、`_emph_`、`` `code` ``、`` `raw`{=fmt} ``、`{=mark=}`、`{+ins+}`、`{-del-}`、`^sup^`、`~sub~`、`[span]{...}` 及附带行内属性如 `` `setf`{.verbatim} ``）与含非空白标签的链接/图片起止标记及目标后缀（`[label](url)`、`[ref][id]`、`<url>`、`![alt](img)`）；空标签链接/图片（如 `![](./2.png)`）、标题 `#`、代码块围栏、脚注引用、数学与注释始终保留可见。
- `djot-hide-markup-auto-reveal`（默认 `t`）：启用隐藏时，光标移入可隐藏元素（含嵌套链接与行内样式）自动显露当前祖先路径的标记，移出后自动重新隐藏；只读缓冲区可用且不污染撤销栈或修改状态。

**本地图片内联预览**：在图形界面的 Emacs 中按 `C-c C-x C-v`（`djot-toggle-inline-images`）可在当前缓冲区原地预览本地相对/绝对路径图片（含 `![](./2.png)` 空标签、中文百分号编码、引用图片与跨行图片），自动跳过代码块、原始块、行内代码、注释、远程 URL、TRAMP、UNC 共享路径与缺失文件；按 `C-u C-c C-x C-v` 可强制刷新并重载修改过的图片文件。编辑时自动合并延迟局部刷新（未变图片原地复用），支持只读与缩窄缓冲区，终端环境优雅降级，离开模式或关闭缓冲区时彻底清理：

- `djot-inline-image-max-width`（默认 `nil`）：`nil` 按显示窗口宽度自适应缩小（不放大小图），正整数指定最大像素宽度，`'original` 按原图尺寸显示。
- `djot-startup-with-inline-images`（默认 `nil`）：设为 `t` 时进入 `djot-mode` 自动显示本地内联图片。

全部 face 均继承自当前主题。编辑影响后续块结构（例如删掉围栏闭合行导致后文标题变成代码）时，重着色区域会自动向后延伸。

## 公开接口

```mermaid
flowchart LR
    S["Djot 字符串"] -->|djot-parse| E["只读事件列表"]
    B["编辑缓冲区"] -->|djot-buffer-events| E
    S -->|djot-parser-create| P["Pull 游标"]
    P -->|djot-parser-next| N["单条事件或 nil"]
    E -->|djot-render-html| H["HTML5 片段字符串"]
    P -->|djot-render-html| H
    S -->|djot-render-html| H
    S -->|djot-export-html| D["完整 HTML5 页面"]
    E -->|djot-export-html| D
    P -->|djot-export-html| D
```

直接加载源码时，解析入口由 `(require 'djot)` 提供，HTML 入口由 `(require 'djot-html)` 提供。
默认渲染产出 HTML5 片段（无外层页面包装），原始 HTML 块/行内片段会原样透传，嵌入不可信来源前请自行清洗。
片段渲染、预览、文件写出和整页导出均可在最后一个参数 `options` 中传入[渲染回调](#自定义-html-输出)。

**核心解析与 HTML 片段渲染**

- `(djot-render-html source &optional options)`

  将 Djot 字符串、可复用的只读事件列表或 [Pull 游标](#从-pull-游标切换至-html-渲染)渲染为 HTML5 片段字符串；空串、`nil` 或耗尽游标返回 `""`。

- `(djot-parse str)`

  按文档顺序返回完整只读事件列表。

- `(djot-parser-create str)`

  返回可调用的 `djot-parser`（`oclosure`）：先运行 Pass 1 建立块 IR、定义与标题 ID，再按块惰性吐出事件。

- `(djot-parser-p obj)`

  判断 `obj` 是否为 `djot-parser-create` 创建的游标。

- `(djot-parser-next parser)` / `(funcall parser)`

  消费一条只读事件；到达末尾后持续返回 `nil`。

**预览与独立页面导出**

- `(djot-render-region beg end &optional options)`

  将 `[beg, end)` 作为独立文档渲染并展示于 `*djot-html*`，返回预览缓冲区。

- `(djot-render-buffer &optional options)`

  渲染当前缓冲区可见区域至 `*djot-html*` 并返回该缓冲区（缩窄时不含区外定义）。

- `(djot-render-file input-file &optional output-file options)`

  按 UTF-8 读取并写出 LF 换行的 UTF-8 HTML 片段，返回输出路径；默认将末尾扩展名替换为 `.html`（无扩展名则追加）。

- `(djot-export-html source &optional options)`

  将 Djot 字符串、事件列表或 Pull 游标包装为独立 UTF-8 HTML5 页面。除了渲染回调，`options` plist 还支持 `:title`（自动转义）、`:default-title`（无 `:title` 且无标题时回退）、`:lang` 与 `:viewport`（转义属性；`:viewport` 默认输出 `width=device-width, initial-scale=1`，传 `nil` 或 `""` 可省略），以及原样插入的 `:head`、`:preamble`、`:postamble`。

- `(djot-export &optional output-file options)`

  将当前缓冲区可见区域（含未保存修改；缩窄时视作独立文档）原子写出为独立 UTF-8 HTML5 页面。

- `(djot-export-file input-file &optional output-file options)`

  读取 UTF-8 `input-file` 并写出独立 UTF-8 HTML5 页面，沿用 `djot-render-file` 的默认命名与防覆盖规则。

渲染与导出默认选项可在 `djot` 定制组通过 `defcustom` 配置：`djot-html-options`（所有 HTML 片段、预览与导出入口共享的默认 `options` plist，默认 `nil`）以及整页专用的 `djot-export-language`、`djot-export-viewport`、`djot-export-head`、`djot-export-preamble`、`djot-export-postamble`。逐键优先级为：`显式 options > djot-html-options > 现有默认 / djot-export-*`（显式传入 `nil` 可单次关闭继承的回调或清空默认值）。

**预览与写文件安全保证**：
- 预览命令支持只读源缓冲区与缩窄；复用 `*djot-html*` 但拒绝覆盖只读、关联文件、间接或与源缓冲区共享文本的目标；渲染中断或报错时自动恢复原有预览内容、光标与缩窄状态。
- `djot-render-file`、`djot-export` 与 `djot-export-file` 拒绝输出路径与输入文件相同（如输入 `page.html` 时需另指定输出名），会在目标目录暂存完整文件后原子重命名替换（遵循目标符号链接）。在 Windows 上会临时移开旧文件，安装失败时尝试还原，若还原亦失败则在错误中给出保留原文件的路径。

**缓冲区增量缓存**（通过 `(require 'djot-incremental)` 加载）

- `(djot-incremental-mode &optional arg)`

  传入 `1` 启用缓冲区局部缓存，`-1` 关闭；关闭时保留此前已返回的快照。

- `(djot-buffer-events)`

  返回可见区域的只读事件快照；未缩窄且开启模式时复用未变块。

- `(djot-block-at-point)`

  返回光标处顶层块的 `(:type TYPE :beg BEG :end END)`，无块返回 `nil`（`END` 排他）。

- `(djot-source-path-at-point)`

  返回从外到内的[源码路径](#定位嵌套标记路径)；顶层空行或 `point-max` 返回 `nil`。

主模式交互命令、键位表 `djot-mode-map`、高亮配置项与 `defface` 见[使用 `djot-mode` 编辑文档](#使用-djot-mode-编辑文档)（均归属 `djot` 定制组）。个人配置请优先使用以上公开接口；`djot--` 前缀为内部实现，随版本演进可能调整。`test/corpus/` 下的结构查询原型仅用于仓库研究，包内不提供独立查询语言或 Tree-sitter 兼容层。

### 自定义 HTML 输出

可以把常用回调与选项放进全局 `djot-html-options` plist，让 `C-c C-v`、`C-c C-e` 及各程序入口共享；
单次调用传入的 `options` 会按需逐键覆盖（传 `nil` 可关闭本次继承的回调），不修改原 plist。
如需按项目或命令切换配置，可用 `let` 临时重绑 `djot-html-options` 或自定义包装命令传入 `options`。
回调返回 `nil` 时，渲染器按默认规则输出当前元素。下面只替换 `:smile:` 和一个链接，保留其他符号。

```elisp
(require 'djot-html)
(setq djot-html-options
      (list :symbol-handler
            (lambda (name) (and (equal name "smile") "😄"))
            :url-handler
            (lambda (url kind _attrs)
              (and (eq kind 'link) (equal url "guide.dj") "guide.html"))))

(djot-render-html ":smile: [指南](guide.dj) :other:")
;; => "<p>😄 <a href=\"guide.html\">指南</a> :other:</p>\n"

;; 单次关闭符号回调，继续沿用全局链接回调
(djot-render-html ":smile: [指南](guide.dj)" '(:symbol-handler nil))
;; => "<p>:smile: <a href=\"guide.html\">指南</a></p>\n"
```

| 选项 | 回调形参 | 传入内容和返回值 |
|---|---|---|
| `:symbol-handler` | `(name)` | `name` 不含两侧冒号。返回替换该符号的 HTML。 |
| `:math-handler` | `(tex display-p attrs)` | `tex` 为未转义的公式正文，展示公式的 `display-p` 为 `t`，行内为 `nil`。返回完整 HTML 或 MathML。 |
| `:code-highlighter` | `(code lang attrs)` | 接收代码正文和语言标签，无标签时 `lang` 为 `""`。返回整块 HTML，或返回 `(cons 'code inner-html)` 仅替换内部内容，保留 `<pre>`、`<code>` 及属性。 |
| `:raw-handler` | `(format content block-p)` | 接收格式名、原文和块标志（块为 `t`，行内为 `nil`）。返回替换内容，返回 `""` 可省略该片段。默认仅透传 `"html"` 格式。 |
| `:url-handler` | `(url kind attrs)` | 接收已解析的地址，`kind` 为 `link` 或 `image`。返回新的 URL 字符串，渲染器负责 HTML 属性转义。未解析的引用不调用此函数。 |

`attrs` 是属性关联表（alist）。回调收到字符串和属性表的副本，应通过返回值提供输出。
渲染器在回调结束后恢复当前缓冲区，并丢弃返回字符串的 Emacs 文本属性。
图片的 `alt` 和自动页面标题按原事件提取纯文本，不嵌入回调生成的 HTML。
文件入口保留了输出文件名参数，使用默认文件名时可写作 `(djot-render-file "post.dj" nil options)`。

**URL 的优先级**　回调只改写由目标地址派生的值。按照 [HTML-02](spec/clarifications.md#html-02-html-派生属性与用户属性唯一性)，
显式小写 `href` 或 `src` 仍可覆盖它。沿用上例，`[指南](guide.dj){href=other}` 的目标为 `other`，
写作 `{HREF=other}` 时则保留 `guide.html`。

**处理不可信输入**　除 URL 外，回调返回的 HTML 字符串会直接写入输出。请在拼入正文或属性前按上下文转义。
仅去掉原始 HTML 或改写派生 URL 无法保证最终页面安全，嵌入前仍需清洗。

## 事件流与增量解析说明

### 事件流约定

`djot-parse` 按文档顺序返回事件列表。例如 `(djot-parse "One *word*.")` 返回：

```elisp
((start paragraph nil nil) (str "One ") (start strong nil nil) (str "word")
 (end strong) (str ".") (end paragraph))
```

- 容器事件统一为固定 4 元组 `(start KIND ATTRS PROPS)` 与 `(end KIND)`：`ATTRS` 始终是用户属性 alist 或 `nil`，`PROPS` 始终是结构字段 plist 或 `nil`（完整事件类型与字段见[公开事件规格](docs/events.md)）。
- 叶子事件包括 `(str TEXT)`、`(softbreak)`、`(hardbreak)`、`(thematic-break ATTRS)`、`(footnote-ref LABEL ATTRS)` 等。被引用的脚注正文按首次引用顺序附在主文档之后。不含可见内容的输入（包括只有定义的文档）返回 `nil`。
- **只读约定**：返回的列表、事件单元及嵌套元数据均视为不可变对象。不同解析结果与缓冲区快照可能共享事件结构；同一列表可反复渲染，如需重排请先拷贝。

### 从 Pull 游标切换至 HTML 渲染

每个 `djot-parser` 都是独立、单向的游标，按需读取原始字符串。在游标消费完毕前不要原地修改源字符串（如需修改请传入 `(copy-sequence source)`）。可将尚未消费完的游标直接交给 `djot-render-html` 渲染剩余部分：

```elisp
(require 'djot-html)
(let ((parser (djot-parser-create "One\n\nTwo")))
  (dotimes (_ 3) (djot-parser-next parser)) ; 跳过第一段：start、str、end
  (list (djot-render-html parser)
        (djot-parser-next parser)
        (djot-render-html parser)))
;; => ("<p>Two</p>\n" nil "")
```

- 渲染器不会重复已消费的事件；若在容器内部交接，会照常补发待闭合的结束标签（如 `</p>`）。
- 图片在起始事件即输出；若在图片说明内部交接，会跳过剩余 alt 文本。
- 代码块和公式只在读到起始事件时调用扩展。若已拉取起始事件，再交给 HTML 渲染器时，剩余正文及结束标签按默认规则输出。
- 已拉取过的脚注引用仍决定脚注编号和文末输出集合；若某脚注的最后一段已闭合，回链会落在独立段落中。因此中途交接的输出未必是整篇 HTML 的逐字节后缀。
- 需要完整片段时，请传入全新游标或完整事件列表（截断的事件列表尾部不含解析器上下文）。
- 将部分消费的游标传入 `djot-export-html` 会保留相同上下文；自动页面标题仅统计尚未读取起始事件的标题，可用 `:title` 显式指定。

### 脚注与图片标签

- 脚注引用统一为 3 元组 `(footnote-ref LABEL ATTRS)`，无属性时第三项为 `nil`，例如 `[^n]{.small}` 产出 `(footnote-ref "n" (("class" . "small")))`。HTML 渲染器保留 `href`、`role` 与首个锚点的回链 ID；不冲突的用户 `id` 会落在首次引用的 `<sup>` 或后续引用的 `<a>` 上，与当前脚注 `fnN`/`fnrefN` 同名的 `id` 在 HTML 中忽略（原始事件仍保留）。
- 引用定义缺失的完整图片语法仍产出图片节点：例如 `![alt][missing]` 的起始事件带 `:src nil` 与 `:reference "missing"`，渲染为 `<img>` 并保留显式属性；而空行内目标 `![alt]()` 拥有空字符串目标，渲染为 `<img alt="alt" src="">`。
- 图片 `alt` 与隐式引用名取自标签纯文本内容（如 `![a *word*...](url)` 的 `alt` 为 `a word...`）。此类标签内的成对引号事件可能携带第二元素 `paired`，供调用方区分引号定界符与撇号。
- 脚注内段落支持懒续行：空行后缩进超过定义标记即可开启新段落，该段后续行可省略缩进；空行后接无缩进文本则返回主文档。
- 段尾反斜杠接水平空白与换行产出硬换行；文件末尾反斜杠转义空格产出不换行空格；文件末尾裸反斜杠保留 djot.js 的硬换行行为。

### 嵌套行内与块级结构

- 行内解析使用显式栈处理强调、跨度、链接与图片，不依赖递归深度（无需调高 `max-lisp-eval-depth`）。例如 `*[a *b*](u)*` 的内层 `*` 归属链接标签，而 `_[bar_](url)` 的 `_` 闭合外层强调、方括号与圆括号退化为字面文本；未闭合后缀如 `[x_y](x_` 仍会隔离标签与目标的定界符。
- 隐式引用（如 `[a *word*][]`）先完成标签内部解析再查表；深层嵌套延迟引用按外层组一次性规范化，避免重复拼接。
- 块级扫描同样采用显式栈，支持同行连续嵌套列表标记与缩进续行段落，且一次性合并嵌套脚注定义表。

### 自动 ID、属性与链接规则

- 同一引用标签若多次显式定义，以最后一条为准（含其附带属性）。
- 标题携带显式 ID 时，整组属性提升到外层 `<section>`；使用自动 ID 时，其余属性留在 `<hN>` 上。带引号属性值内的未转义换行及周边缩进折叠为单个空格。
- 自动标题 ID 按 djot.js 标点规则生成（如 `# A/B` → `A-B`，`# That's all!` → `That's-all`）。标题内的软换行与硬换行在自动 ID 与纯文本隐式引用名中均计为空格（例如 `# a\` 换行 `b` 生成 `a-b`，正文仍渲染 `<br>`，标题前后的 `[a b][]` 都指向它）。需要固定公开锚点时，可在标题上方放置显式 `{#id}`。
- 同一 HTML 标签内的属性名按 ASCII 大小写无关去重：`class` 按事件顺序拼接，其余键优先保留精确小写拼写，缺少小写时取首个出现项（例如 `[x](u){HREF=v}` 保留生成的 `href="u"`）。公开事件列表及 Djot 显式 ID 自身的大小写敏感规则保持不变。
- 链接或图片目标中的未转义 `[` 可启动新标签（`[x](a[^n])` 目标为 `a[^n]` 且不创建脚注；`[x](a[b](u))` 内层链接胜出）。URL 中的字面方括号请转义，如 `[local](http://\[::1\]/)`。
- 更多歧义边界裁决见[自维护补漏规范（53 条规则）](spec/clarifications.md)，第六轮列出的四项均已裁决归档（见其末尾的[待裁决事项](spec/clarifications.md#待裁决事项)）。

### 缓冲区增量解析

如不加载主模式，也可单独启用增量缓存：

```elisp
(require 'djot-incremental)
(require 'djot-html)  ; 用于下方的预览命令
(djot-incremental-mode 1)
(djot-buffer-events) ; 首次构建快照与索引
;; 编辑缓冲区后再次查询或预览
(djot-buffer-events)
(djot-render-buffer)
```

- 首次整篇查询（包括 HTML 预览）会一并构建可编辑区间与顶层块索引；嵌套源码路径按块惰性计算。
- 两个索引均存储整型字符偏移（延迟累加偏移，不在缓冲区挂载大量 marker），详见[整型偏移索引测量](docs/history/editing/integer-offsets.md)。
- 编辑变动累积到下次查询时一次处理。独立普通段落（含附带属性与多段连续替换）、结构稳定的管道表格、
  符合条件的[单行顶层标题](docs/architecture.md#单行顶层标题的局部更新)、闭合围栏代码块正文，
  以及简单顶层列表或显式引用块内的单行文本编辑，均可局部重解析并复用未变块的事件。
- 修改对齐行、题注、围栏边界、引用或脚注定义、首次脚注引用顺序，或改变列表缩进、标记、空行等结构时，
  会回退到全量重建。标题改名涉及冲突的自动 ID 或隐式引用时也会重建。
- `M-x djot-render-buffer` 仅在启用增量缓存且缓冲区未缩窄时复用事件。缩窄后按独立文档解析可访问范围。

### 定位顶层块

`djot-block-at-point` 返回光标所在的**最外层**顶层块（例如位于列表项内时返回整个列表），范围 `[BEG, END)` 为绝对字符位置（`END` 排他），包含附带属性行与末尾换行；位于分隔空行或 `point-max` 时返回 `nil`。

可能的块类型：`paragraph`、`heading`、`list`、`blockquote`、`div`、`code-block`、`raw-block`、`table`、`thematic-break`、`link-definition`、`footnote-definition`、`caption`、`comment`、`attributes`。其中以 `^ ` 或 `^\t` 开头的题注块在附着表格时并入表格范围，孤立存在时不产出 HTML，但仍按 `caption` 报告（需要字面 `^` 请写 `\^`）；未附着到后续块的孤立块注释（`{% ... %}`）与孤立块属性（`{.a}`）同样不产出 HTML，分别按 `comment` 与 `attributes` 报告。

```elisp
(with-temp-buffer
  (insert "# A\n\nBody\n")
  (goto-char 6)
  (djot-block-at-point)) ; => (:type paragraph :beg 6 :end 11)
```

开启 `djot-incremental-mode` 后，块查找在刷新编辑后使用二分查找；未开启或处于缩窄状态时独立解析可见文本。

### 定位嵌套标记路径

在 Djot 缓冲区执行 `M-: (djot-source-path-at-point)`，可获得从最外层块一路向下到光标所在最内层元素的路径列表：

```elisp
(with-temp-buffer
  (insert "> - [a *b*](url)\n")
  (goto-char 9) ; 字母 b
  (let ((path (djot-source-path-at-point)))
    (list (mapcar (lambda (item) (plist-get item :type)) path)
          (car (last path)))))
;; => ((blockquote list list-item paragraph link strong)
;;     (:type strong :beg 8 :end 11 :open (8 . 9) :close (10 . 11)))
```

所有位置均为绝对字符位置（排他结束）；可选 `:open` / `:close` 标出起始标记与闭合后缀（例如链接的 `:close` 覆盖 `](url)`，未闭合代码跨度无 `:close`）。多行范围包含中间换行、缩进与续行前缀。路径描述源码标记结构；生成的章节和解析后的链接目标请通过事件接口获取。首次查询某块时局部重读该块，开启缓存后后续查询可在前文平移后继续复用块内相对位置。

## 运行测试与基准

在包含 `1fab2fd` 与 `86b0e07` 的完整检出中，使用 Git、Python 3.10+ 和 Emacs 30.1+ 即可离线验证。
从仓库根目录运行与 [GitHub Actions CI](.github/workflows/ci.yml)（Emacs 30.1 / 30.2 / 31.1）相同的入口。

```sh
python3 -B test/ci.py
```

可用 `--emacs` 指定可执行文件，用 `--expect-version 30.1` 校验版本。驱动会在 `scratch/` 下新建目录，保存 `ci.log` 与[逐例差分报告](test/corpus/README.md#持续集成)。
各项检查的输入、命令与复现条件见[测试总览](test/README.md)。

离线 CI 忽略 `DJOT_JS` 和 `DJOT_TEST_DIR`。它发现 91 项 Python 单元测试（`test/` 顶层 52 项、`test/corpus/` 39 项），
默认运行 88 项，另三项按需启用[真实 Lean 对照](docs/fv-mutations.md#可复现变异工具)。CI 还会
检查[全仓 Markdown 本地链接与锚点](test/check_docs.py)、[测试资产清单](test/test_inventory.py)、规范快照与索引、临时包安装及 LF 行尾。
源码和严格编译后的字节码各运行 587 项 ERT，含 51 项[形式化验证配套测试](docs/formal-verification.md)，无需安装 Lean。
另核对 14,500 份冻结语料无新增回退，执行源码路径与 Font Lock 编辑回放及深度和编辑压测。

### 常用分项命令

**快速源码 ERT（含核心、主模式与不变量测试）**：

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-tests.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-invariants.el -f ert-run-tests-batch-and-exit
```

**规范快照、章节索引与离线规范套件（311 条上游 HTML 例 + 250 条补漏例 + 边界例 + 文档摘要）**：

```sh
python3 -B spec/snapshot.py
python3 -B spec/links.py
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit '(member djot-spec-upstream djot-spec-clarifications djot-spec-boundaries djot-spec-documents))"
```

对照本地编译的 `djot.js` 时，按[实时差分说明](test/README.md#按需差分与压测工具)设置 `DJOT_JS` 并核对已知差异。升级上游快照请见[升级流程](spec/README.md#升级流程)。

**语法指南套件（74 例，设 `DJOT_GUIDE_STRICT=1` 启用严格比对）**：

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-guide.el -f ert-run-tests-batch-and-exit
```

### 语料库、三方差分与覆盖率

- **14,500 例固定语料**：`python3 -B test/corpus/check.py` 检查当前工作区（加 `--baseline` 仅校验历史基线 `1fab2fd`）；`python3 -B test/corpus/report.py --previous HEAD --output scratch/reports/review` 生成[逐例差分 HTML 报告](test/corpus/README.md#逐例差分报告)。
- **三方差分与版本逐字节对照**　`python3 -B test/corpus/compare_rev.py HEAD` 对照工作区与当前提交的 11,573 份输入事件流及 HTML。与固定版本的 `djot.js` 和 Rust `jotdown` 比较时，见[三方差分指南](test/corpus/tri_diff.md)。纯 Emacs 分支覆盖率可运行 `emacs -Q --batch -L . -l ./test/coverage.el -f djot-cov-run`。
- **真实文档与专项回放**：包括 [matklad 211 篇真实博客校验](test/corpus/README.md#matklad-真实文档)（`python3 -B test/corpus/matklad.py`）、[自动缩减回放](test/corpus/README.md#自动缩减失败样本)（`reduce.py --replay`）、[差异归因与兼容性裁决](docs/compatibility.md)（`triage.py`、`compat.py`）、[块结构差分](test/corpus/README.md#块结构差分)与[残缺输入回放](test/corpus/README.md#残缺输入与编辑回放)。

### 性能与复杂度基准

从[基准索引](bench/README.md)选择当前或历史版本的入口。[第四轮代表性负载](bench/README.md#第四轮代表性负载)
使用 [bench-research.el](bench/bench-research.el) 复测长标签、宽表编辑后查路径及缓存分阶段重建。默认使用合成输入，也可传入真实文档。

- **文档吞吐与缩放曲线**：`emacs -Q --batch -L . -l bench/bench-scaling.el -f djot-bench-documents` 与 `-f djot-bench-scaling`（支持 `djot-bench-events` 对照默认 GC 与局部 64 MiB 阈值，另见[块扫描基准](docs/history/parser/block-scans.md)与[事件分配与 GC 测量](docs/history/parser/event-gc.md)）。
- **原生编译与多构建实测**：见[第三轮专项 J7 热点与七组合矩阵报告](docs/history/quality-audit-3/profiling.md)（Emacs 30.1 / 32.0.50 Classic GC / MPS × 字节码 / 原生编译）及早期[原生编译研究](docs/history/parser/native-comp.md)。解析器不修改调用者的编译与 GC 设置。

## 后续计划

当前进度与候选方向见[第四轮开发清单](docs/roadmap4.md)。已完成 **E1.5 复用 HTML 渲染配置**，
交互命令与程序入口现可通过全局 `djot-html-options` 共享[五种渲染回调](#自定义-html-输出)及页面选项，
并由单次 `options` 逐键覆盖。后续候选方向将按实际文档与站点需要再行选定。

[实时排版预览](docs/roadmap-pesudo.md)已暂缓。现有的 `C-c C-v` 查看 HTML 源码、
`C-c C-e` 导出独立页面和 `C-c C-x C-v` 本地图片内联预览均可继续使用。

过往工作见[第一轮](docs/roadmap.md)、[第二轮](docs/roadmap2.md)和[第三轮](docs/roadmap3.md)归档。
[五轮质量专项](docs/history/README.md#五轮质量专项)和[形式化验证](docs/formal-verification.md)均已验收。

## 许可

`djot.el` 及其可选模块采用 [MIT 许可](LICENSE)发布。仓库同时完整保留了 [Djot 规范](spec/djot/LICENSE) 与 [djot.js](spec/djot.js/LICENSE) 的原始许可声明。
