# 更新日志

## 0.2.0（2026-12-27）

本版汇总自初版 `0.1.0` 以来的主线演进。同一版本号下的开发检出请结合 `git rev-parse HEAD` 区分源码提交，用 SHA-256 摘要区分本地构建的 tar 安装包。

### 主要变更

- **核心解析器与 Pull 事件流**：
  - 首遍开放容器栈扫描建立块级 IR、引用定义与文档序标题自动 ID；Pull 游标（`oclosure`）按块惰性吐出只读事件，容器开始事件统一为固定 4 元组 `(start KIND ATTRS PROPS)`（属性 alist 与结构 plist 分槽）、脚注引用统一为 3 元组 `(footnote-ref LABEL ATTRS)`（见[公开事件规格](docs/events.md)），并支持消费中途无缝交接给 `djot-render-html` 或 `djot-export-html`（保留待闭合标签与脚注编号上下文）。
  - 行内与块级嵌套全部改用显式栈，消除深层递归限制；修复定界符竞争、嵌套链接/图片、属性归属、同行嵌套列表基线、列表紧密度渲染栈、fenced div 跨宽闭合、表格分隔行与多行定义词条内部空白等大量边界问题。
  - 修复四处与规范或两家参考实现不符的输出。
    含标记的标题可以在它之前引用，如 `[a b][]` 后接 `# a *b*`（[HEADING-05](spec/clarifications.md#heading-05-标题的隐式引用不分前后)）；
    `c. d. e.` 读成一个字母列表（[LIST-06](spec/clarifications.md#list-06-罗马数字与小写字母列表前瞻消歧)）；
    连续的表格分隔行以最后一行为准（[TABLE-04](spec/clarifications.md#table-04-连续分隔行以最后一行为准)）；
    自动链接接受 `<user@localhost>`、国际化邮箱和 `<tel:>`（[INLINE-01](spec/clarifications.md#inline-01-邮箱自动链接须含合法域名部分)）。
  - 修复跨层退栈时重新启用已失效方括号的问题，保留 `[[*[]]*]()` 等输入中[外层链接的完整标签](docs/formal-verification.md#为什么退栈要先检查头槽)。
  - **性能与复杂度改进**：嵌套脚注作用域改为 Pass 1 末尾按开启顺序一次性合并（消除二次转移）；非空引用表下的深层嵌套隐式引用按外层组一次性规范化（消除重复拼接）；表格行校验与拆格合并为单遍 C 级扫描（宽表提速 19%～27%，分配 +0）。
- **HTML5 渲染与整页导出（`djot-html.el`）**：
  - 将片段入口 `djot-render-html` 统一为与 `djot-export-html` 一致的 `source` 参数（接受 Djot 字符串、只读事件列表或 Pull 游标；`nil` 视为空事件列表返回 `""`），并移除冗余入口 `djot-events-to-html`。
  - 新增独立 HTML5 页面导出接口与命令：`djot-export-html`、`djot-export`、`djot-export-file` 及定制项 `djot-export-language`、`djot-export-viewport`、`djot-export-head`、`djot-export-preamble`、`djot-export-postamble`。
  - 片段渲染、预览、文件写出与整页导出支持通过全局 `djot-html-options` 共享默认选项并由按次传入的 `options` 逐键覆盖（显式 `nil` 可关闭继承项），可定制[符号、公式、代码高亮、原始内容与链接输出](README.md#自定义-html-输出)。回调返回 `nil` 时沿用该元素的默认输出。
  - 同一 HTML 标签内的属性名按 ASCII 大小写无关去重（`class` 按序拼接，其余键优先精确小写），不改动公开事件列表与 Djot 显式 ID 语义。
  - 预览命令失败或中断时恢复旧预览内容、光标与缩窄状态；文件写出拒绝覆盖输入文件，采用目录内暂存后原子替换。
- **增量解析与源码索引（`djot-incremental.el`）**：
  - 提供基于延迟整型偏移的无 marker 区间索引与不可变分片事件快照；段落（含多段替换与孤立属性防护）、结构稳定表格、无 ID/引用冲突的单行顶层标题、闭合围栏代码块（含安全语言标签编辑与局部 JIT 重绘）及简单列表/引用内单行编辑可局部重解析并复用未变块事件。
  - 提供 `djot-block-at-point`、按快照周期复用的顶层章节标题缓存与惰性按块计算的 `djot-source-path-at-point`（含 `:open` / `:close` 标记边界）。
- **编辑主模式（[`djot-mode.el`](README.md#使用-djot-mode-编辑文档)及内部子模块）**：
  - 将 `djot-mode.el` 按严格 5 层无环 DAG 拆分为 `djot-mode-{base,outline,nav,edit,blocks}.el` 与顶层 `djot-mode.el`（[test/djot-mode-tests.el](test/djot-mode-tests.el) 同步拆为 6 份主题化测试文件），统一 `djot--{outline,nav,blocks}-{setup,detach-clone,cleanup}` 生命周期，修复克隆缓冲区局部状态隔离、缩窄编辑与边界退化。
  - 打开 `.dj` / `.djot` 文件自动激活，共享增量缓存，提供块/子树选中（`C-c C-SPC` / `C-c @`）、缩窄（`C-x n b` / `C-x n s`）、HTML 片段预览（`C-c C-v`）与整页导出（`C-c C-e`）。
  - [语法高亮与代码块着色](README.md#语法高亮与代码块着色)：解析器驱动的 Font Lock，支持围栏代码块按语言标签委派原生 major mode 着色（跨修改计数按内容复用相对高亮区间，可配置 `djot-fontify-code-blocks`、`djot-fontify-code-block-max-size` 与 `djot-code-block-mode-alist`，遵循 `major-mode-remap` 自动支持 `*-ts-mode`，缺失 grammar 或初始化失败时缓存失败状态并安全回退且不阻塞 `C-c '`），可选的行内标记隐藏与光标自动展开（`djot-hide-markup`、`djot-hide-markup-auto-reveal`、`C-c C-x C-m`），以及本地图片原地内联预览（`djot-toggle-inline-images` / `C-c C-x C-v`、`djot-inline-image-max-width`、`djot-startup-with-inline-images`，解析器驱动、延迟局部刷新、无图形优雅降级与完整生命周期清理）。
  - 写作辅助：行内格式包裹/切换（`C-c C-s b/e/c/m/d/i/^/~/s`）、结构块单键模板（`C-c C-,`，由 `djot-structure-template-alist` 定制，支持代码块、`:::` div、引用、`=html`、注释与表格骨架）与链接/脚注/代码块模板插入（`C-c C-l` 支持 `#id`/`#fn<N>`/`[ref]` 补全、剪贴板 URL 默认值与既有链接原地改写/剥离、`C-c C-s f/C`、`C-c C-x f` 脚注上下文插入/双向跳转/纯数字按序重排）、代码块专用语言编辑缓冲（`C-c '`，`djot-src-edit-mode` 支持 `C-c '` / `C-c C-c` 保存退出、`C-x C-s` 原地保存、`C-c C-k` 放弃）、管道表格列宽对齐/单元格跳转/行列移动与增删（`C-c C-t`、`C-c C-c`、表格内 `TAB`/`S-TAB`/`M-方向`/`M-S-方向`，另有独立 `djot-table-move-row-*` / `djot-table-move-column-*` 命令）、上下文 `C-c C-c`（表格对齐 / 脚注双向跳转 / 复选框切换 / 有序列表重排）、`M-RET`（列表项续写 / 同级新标题）、`M-S-RET`（插入任务列表项）、`C-RET`（节末插入同级新标题）、条件 `M-<left>` / `M-<right>`（标题升降级 / 列表缩进 / 表格换列，正文保留词移动）与 `M-S-<left>` / `M-S-<right>`（一键升降子树 / 表格删插列）、列表项缩进/反缩进（`C-c <right>` / `C-c <left>`）、章节子树与列表项/表格行上下移动（`M-<up>` / `M-<down>`）、列表与引用续行缩进（`indent-line-function`）、原生 `{% ... %}` 注释（`M-;`）及块结构感知折行（`M-q`）。
  - 导航、折叠与诊断：Org 风格章节导航（`C-c C-n/p/f/b/u/j` 可见标题、同级标题、父标题与面包屑补全跳转）、[Imenu](README.md#章节导航与-imenu)与章节面包屑（`add-log` / `which-function-mode`）、[原生章节与块级折叠](README.md#章节折叠)（开箱 `TAB`/`S-TAB` 循环折叠标题子树与代码块/div/引用/多行列表/脚注，同时保留 `outline-minor-mode` 兼容）、[标题升降级](README.md#标题升降级)（`C-c <` / `C-c >`，支持 `C-u` 子树）、[链接与脚注跳转、`xref` 后端（定义跳转 `M-.`、引用反查 `M-?`、返回 `M-,`）、Eldoc 上下文提示与 CAPF 补全](README.md#链接跳转与-xref)（将非标题显式 `{#id}` 与 `#fn<N>`/`#fnref<N>` 锚点统一接入链接跳转、`xref`、Eldoc、CAPF 与 `C-c C-l`，并隔离 `[#name]` 引用键与 `#id` 命名空间）、[按需引用检查](README.md#引用完整性检查)（`M-x djot-lint`，覆盖缺失引用、失效锚点、孤立表格题注与紧列表省略段落属性）。
  - 修复专用代码缓冲缩窄写回截断、列表前缀重复、表格命令覆盖题注和章节移动吞并相邻标题的问题。数字脚注重排识别跨行和带空白的标签，保护同行块的缩进。
  - 修复标题改名释放自动编号、合段引入参考式链接以及文件末尾单独 CR 导致的增量结果偏差。
  - 本地图片预览跳过网络共享路径。`xref` 反查支持嵌套括号、跨行引用、自动邮箱链接与图片 `src` 覆盖。修复过期或跨缓冲标识符跳到同名定义的问题。修复深层标记显露时的递归溢出，保留其他包设置的不可见属性。复用代码着色缓冲时允许语言模式清除旧状态。
- **标准补漏与质量保障**：
  - 建立自维护[补漏规范（Djot Clarified Profile）](spec/clarifications.md)，沉淀 53 条显式边界裁决与 250 个可执行 `.test` 示例（含标题换行 `HEADING-01`、非 ASCII `#id` `ATTR-06`、块属性预留 `ATTR-08` 等）。
  - 新增[不变量测试](test/djot-invariants.el)与[固定版本三方差分](test/corpus/tri_diff.md)。完成[五轮独立质量审查](docs/history/README.md#五轮质量专项)、[第六轮规范与证明复核](docs/history/quality-audit-6.md)和[七组字节码与原生编译对照](docs/history/quality-audit-3/profiling.md)。
  - [第四轮](docs/history/quality-audit-4/hotspots.md)减少多字节引用名的重复定位，修正长英文标签的扫描退化。编辑宽表后立即查询当前表格路径时，符合条件的局部更新可共用一次事件展开。[F2 重建评估](docs/history/quality-audit-4/rebuild.md)后暂缓跨编辑复用行内事件。
  - W 阶段整理了文档索引和[测试资产](test/README.md)。离线 CI 新增[全仓 Markdown 链接与锚点检查](test/check_docs.py)、[资产清单检查](test/test_inventory.py)和自维护 Markdown 的 LF 检查。
  - 新增[形式化验证](docs/formal-verification.md)与[变异复核](docs/fv-mutations.md)。源码和严格字节码各运行 697 项 ERT，Python 单测发现 97 项（默认运行 94 项，另有 3 项可选 Lean 集成测试）。离线 CI 并行分片执行并支持 `--scope` / `--changed` 本地选跑。闭合围栏的选择有了完整证明，[模型向量](docs/formal-verification.md#模型向量与代码漂移)在不装 Lean 时也能发现证明与代码脱节。
  - 新增约 52 万份[短输入穷举](test/corpus/tri_diff.md#穷举短输入)，供三方差分和 `compare_rev.py --enum` 使用。离线 CI 加入 Emacs 31.1、`checkdoc`、80 列检查和 `--full` 扩展检查。`.gitattributes` 覆盖全部文本，Windows 检出不再转换换行。
  - 新增 [bench-research.el](bench/bench-research.el) 复测长标签、表格定位和分阶段重建。修复 [matklad.py](test/corpus/matklad.py) 隔离编译漏带 HTML 模块的问题，并用内置样文验证。

### 升级注意事项

- **直接加载源码的用户**　`(require 'djot)` 只加载解析器。调用 HTML 渲染或导出函数时改用
  `(require 'djot-html)`，它会一并加载解析器。主模式的预览和导出快捷键仍按需加载，
  `package.el` 安装包的自动加载入口保持不变。见[源码加载示例](README.md#直接从源码检出加载)。
- **最低版本提升至 Emacs 30.1**（原为 29.1），原生编译可选，详见[安装说明](README.md#安装)。
- 返回的事件列表及嵌套元数据均视为**只读**；Pull 游标为单向消耗，需要重复渲染完整片段时请使用新游标或完整事件列表。
- 标题自动 ID 现遵循 djot.js 标点规则，且软/硬换行在自动 ID 与纯文本隐式引用名中统一计为空格（例如 `# A/B` → `A-B`，`# a\` 换行 `b` → `a-b`）。需要固定外部锚点时请在标题上方添加显式 `{#stable-id}`。
- `djot-render-file` 与 `djot-export-file` 需要目标目录写权限；在 Windows 上替换旧文件时目标名可能短暂消失，若还原失败会在报错中提示原文件保留路径。

### 兼容性与已知限制

- 固定上游基线见 [spec/versions.json](spec/versions.json)（Djot 语法指南 `d77f8a0`、djot.js `0.3.2` / `f39060e`）。离线套件校验 311 条上游 HTML 用例、74 条严格指南例、250 条补漏规范例与 194 条边界用例；[14,500 例固定压力语料](test/corpus/README.md#持续集成)当前保持 14,021 份匹配、479 份差异（主要为残缺输入与已裁决的旧版 djot.js 差异，不代表常见文档兼容率）。
- [公开接口](README.md#公开接口)会原样透传原始 HTML；嵌入不可信内容前请自行做安全清洗。
- 在容器内部交接 Pull 游标可能产出未配对的闭合标签或独立段落中的脚注回链。
- Pull 游标初始化仍需扫描全文；极端深层容器与多链全命中嵌套引用仍存在[超线性边界](docs/complexity.md)。
- [实时排版预览](docs/roadmap-pesudo.md)已暂缓。`C-c C-v` 按需显示 HTML 片段源码，本地图片内联预览不受影响。后续工作见[第六轮开发清单](docs/roadmap6.md)。
