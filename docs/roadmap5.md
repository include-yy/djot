# djot.el 第五轮开发清单（Roadmap 5）

**下一项：[RA.3　章节大纲、原生折叠与标题子树编辑/导航](#ra-主模式分区走查与专项复核)。**
本轮从 `99733cd` 开始，目标是面向 `1.0` 发布做最后的全面整理、静态体检与全量验收，不再新增大功能模块。

[第四轮](roadmap4.md)已于 2027-01-01 归档（完成 E1.5 全局渲染配置、E2 `djot-mode` 体验打磨、E3 `djot-render-html` 统一入口与 E4 4 元组公开事件规格，离线公式 `math2ml` 决定作为独立包移入候选）。

本页维护当前进度。每次推进一项，验收后勾选并记录日期、验证结果和未验证范围，更新“下一项”。

## R0 核心四模块代码最后整理

逐文件通读并整理四个核心模块；纯重构与行为修复分开验证，涉及解析器与增量核心时遵循[基础模块维护边界](architecture.md#基础模块的维护边界)。

- [x] **R0.1　`djot.el`（Pull 解析器）**：核对文件头与注释、公开 4 入口、内部辅助命名与分节结构，排查遗留死代码或陈旧注释；如无明确缺陷或瓶颈，不动核心算法与不变量。（2027-01-01 本地验收，基于 `9d7cf47`）
  - **体检结论**：严格编译与 `checkdoc`（含动词检查）零警告；287 个定义中仅 `djot--make-observer`、`djot--slice-map-end` 在本文件无调用，均供增量缓存、主模式与测试使用，无死代码、TODO 或陈旧说法；公开入口 `djot-parse`、`djot-parser-create`、`djot-parser-next`、`djot-parser-p` 与 README 一致；核心算法与不变量未动。
  - **文档字符串**：补齐 14 处遗漏的参数说明（`checkdoc` 未报出），修正 `djot--list-marker-at` 引号与 `djot--pass1-close-leaf` 中的非符号引用。
  - **纯重构**：`djot--parser-refill`、`djot--record-footnote-ref` 的参数按实际改为 `PSTATE`，删除仅测试依赖的双类型分派 `djot--parser-state`（3 处测试改用 `djot-parser--state`）；`djot--parse-blocks` 更名为 `djot--emit-remaining-blocks`，`djot--push-paragraph-slices` 更名为 `djot--emit-paragraph-ir`，同步 `reading-djot.md` 与 `spec/conformance.md`（`spec/links.py --refresh` 后逐条核对 39 处行号对应符号）。历史文档保留原名。
  - **验证**：`python -B test/ci.py` 全部通过（双轨 ERT 各 587/587）；`test/corpus/compare_rev.py HEAD` 11573 个输入的事件与 HTML 一致；`spec/snapshot.py`、`spec/links.py`、`test/check_docs.py`、`git diff --check` 通过。
  - **未验证范围**：本机 Emacs 为 32.0.50，Emacs 30.1 复核与远程 CI 留待 R3；`reading-djot.md` 其余已偏移的源码行号留待 R1；文件头版本与版权年份留待 R2。
  - **外观整理（基于 `fdac3bc`）**：新增 `djot--start-with-attrs`，把 11 处“无属性共享常量开头、有属性新建开头”的重复写法收为一处，集中表达共享事件只读约定；`djot--block-starter-table` 三段 `while` 改为单循环，`djot--pair-close-paren` 中 `balance` 更名为 `saved-brackets`（同步 FV2-05 变异锚点）。`compare_rev.py HEAD` 11573 个输入一致；FV2-05 在 `.el`/`.elc` 下均 Killed；`ci.py --full` 通过。同构建 7 轮交替中位数（64 MiB GC 阈值）：`syntax.md` / 属性密集 / 纯文本为 `0.968x` / `0.985x` / `1.009x`，在噪声带内；当前 MPS 构建下 `gcs-done` 与分配计数不可作 GC 证据，标为不可测。
  - **收尾判断**：长函数拆分与 `djot--normalize-ref`、括号配对、嵌套引用等本质复杂处收益低于风险（另受 38 处变异锚点约束），`djot.el` 按稳定维护边界封存，后续仅在规范变更、可复现缺陷或实测瓶颈时调整。
- [x] **R0.2　`djot-html.el`（HTML5 渲染与整页导出）**：通读渲染循环、选项合并、扩展回调隔离、预览回滚与原子写盘路径，核对文件头、注释、边界错误处理及多余中间层。（2027-01-01 本地验收，基于 `b8822cd`）
  - **体检结论**：严格编译与 `checkdoc`（含动词检查）零警告，全部定义无大写参数说明遗漏、无死代码；公开 7 入口（`djot-render-html`、`djot-render-region`、`djot-render-buffer`、`djot-render-file`、`djot-export-html`、`djot-export`、`djot-export-file`）与 6 项 `defcustom` 与 README 一致；核心流式渲染循环、选项合并与 Pull 中途交接恢复未动（12 项 FV6/FV7 变异锚点保持原位）。
  - **清理遗留中间层（纯重构）**：移除缓冲流式插入时代遗留的单调用点包装 `djot--insert-html` 与 `djot--write-output`，让 `djot-render-file` 与 `djot-export` / `djot-export-file` 统一在调用方缓冲区完成纯字符串渲染（由 `djot--render-html-string` 统一收口 `djot--plain-string` 剥离文本属性）后再交 `djot--write-file-atomically` 原子写出；`djot--write-file-atomically` 直接接收已校验的 `(target . exists)` 偶对，消除每次写盘的双倍文件系统探测与闭包分配；`djot--replace-preview-fn` 收敛为直接接收字符串的 `djot--replace-preview`（移除流式时代手工拼装 `buffer-undo-list` 与抑制变更钩子的遗留包袱）；`djot--html-attr-key` 对全小写属性名免除冗余拷贝，`djot--push-image` 补齐无属性图片快速输出分支。同步更新 `docs/architecture.md`、`spec/conformance.md`（`Security` 入口改指 `djot--escape-html-str` 并刷新行号）及 `test/djot-tests.el` 中 4 处旧内部辅助调用。
  - **边界修复**：① 新增 `djot--buffer-visited-file`，修复 `djot-export` 在关联文件的间接缓冲区中仅对覆盖保护回退到基缓冲区、而交互默认路径、无参默认输出名与 `:default-title` 仍读局部 `buffer-file-name`（恒为 `nil`）的不一致，并将 `djot-export` 交互提示改为 `format-prompt` + `DEFAULT-FILENAME`（省略阻碍跨目录遮蔽与改名的 `INITIAL`）；② `djot--display-preview` 在 `*djot-html*` 已派生自 `html-mode` 时改为调用 `font-lock-flush`（配合正常变更钩子刷新 `syntax-ppss` 语法缓存），避免每次刷新重跑 `html-mode` 清空预览缓冲区的局部状态；③ 新增 `djot--prepare-file-target` 与 `djot--check-string`，统一三个文件命令的非字符串入参错误信号，并让 `djot-render-file` / `djot-export-file` 在自覆盖检查后先读取 `input-file`，修复缺失输入路径被误报为输出不可写的问题；补充回归断言。
  - **验证**：`python -B test/ci.py --full` 全部 28 项检查通过（双轨 ERT 各 587/587）；`djot-html.el` 关联 12 项 FV6/FV7 变异双轨全部符合预期（20 Killed / 4 Equivalent）；`test/corpus/compare_rev.py b8822cd` 11,573 个输入的事件与 HTML 一致；`spec/snapshot.py`、`spec/links.py`、`test/check_docs.py`、`git diff --check` 通过。
  - **未验证范围**：`docs/architecture.md` 中指向 `djot-html.el` 的偏移行号留待 R1 统一刷新；文件头版本与版权年份留待 R2；Emacs 30.1 与远程 CI 留待 R3。
- [x] **R0.3　`djot-incremental.el`（增量缓存与源码索引）**：补齐版权头，通读区间索引、局部重解析、源码路径、标题缓存与快照生命周期，核对注释与失效边界；不无故改核心失效算法。（2027-01-01 本地验收，基于 `30fe57f`）
  - **体检结论**：严格编译与 `checkdoc`（含动词检查）零警告；13 个结构体与 128 个函数/宏加上 `djot-incremental-mode` 无死代码（5 个本文件无自调用入口均由 `djot-mode` 及测试消费）；公开 4 入口（`djot-incremental-mode`、`djot-buffer-events`、`djot-block-at-point`、`djot-source-path-at-point`）与 README 及 `djot-package.el` 一致；延迟偏移索引、失效与局部重解析核心算法及 22 项 FV4/FV5/FV7 变异锚点保持原位。
  - **文档、依赖与陈旧逻辑清理**：补齐文件版权声明头、显式 `(require 'subr-x)` 与 15 节 `;;;;` 大纲路标（每节控制在 80～330 行），补充 `djot--cache` 全部槽位说明（含 `OWNER`、`TICK`、`CONTEXT`、`DIRTY`、`PENDING`、`SPAN`、`DEF-GEN`），统一 `djot--edit-same-block-p` 与 `djot--edit-heading-suffix-used-p` 谓词祈使句首行，修复 5 个函数共 8 处独立大写参数标识遗漏（`djot--edit-expand-offsets` 的 `OFFSET`、`djot--edit-code-body-safe-p` 与 `djot--edit-code-slices` 的 `CH`/`CNT`、`djot--edit-splice-chunks` 的 `COUNT`、`djot--map-source-blocks` 的 `ITEMS`/`OFFSET`），复跑 AST 参数符号边界扫描确认 128 处定义 0 遗漏；移除 `djot--edit-paragraph-tail` 中自 `72eb200` 外层 `widen` 后恒为真的 `(not (buffer-narrowed-p))` 冗余判断（同步 `docs/architecture.md`）及 `djot--edit-table` 中关于题注查询 `used-ids` 的陈旧注释与冗余共享。
  - **边界修复与同源缓冲区隔离加固**：① `djot--edit-track-refs` 在 `after-change-functions`（`djot--edit-after`）路径中调用 `search-forward` 检测新增 `][` 时补齐 `save-match-data` 与 `case-fold-search` 绑定，修复缓冲区编辑引入引用链接语法时覆写调用方全局 `match-data` 的问题；② `djot--edit-table-block` 改用 `when-let*` 校验 `djot--edit-locate` 返回值，对齐全文件越界安全约定；③ `djot--edit-sync-peer` 跨缓冲刷新兄弟缓冲区时外层补加 `save-excursion` 保护其光标，`djot--edit-clone-cache` 一并共享不可变的 `:headings` 向量快照，且 `djot--edit-commit-prose` / `djot--edit-publish-ranges` 在原子发布 `chunks` 时对称清空 `:result`；补充回归测试 `djot-test-incremental-change-hook-preserves-match-data` 与 `djot-test-incremental-peer-and-locate-guards`。
  - **验证**：`python -B test/ci.py --full` 全部 28 项检查通过（双轨 ERT 各 589/589）；`djot-incremental.el` 关联 22 项 FV4/FV5/FV7 变异双轨全部符合预期（42 Killed / 2 Equivalent / 0 Survived）；`test/corpus/compare_rev.py 30fe57f` 11,573 个输入的事件与 HTML 一致；`spec/snapshot.py`、`spec/links.py`、`test/check_docs.py`、`git diff --check` 通过。
  - **未验证范围**：公开文档中指向 `djot-incremental.el` 的偏移行号留待 R1 统一刷新；版权年份与包元数据统一留待 R2；Emacs 30.1（传统 GC）与远程 CI 留待 R3。
- [x] **R0.4　`djot-mode.el`（编辑主模式）**：此前尚未全文件细看，按模块分节逐段精读与整理（定制项与面、键位图、Font Lock / 代码块着色 / 标记隐藏 / 内联图片、导航与折叠、结构化编辑与表格/脚注、`xref` / Eldoc / CAPF / `djot-lint`），补齐版权头，清理重复/冗余辅助，复核撤销、选区、缩窄、只读保护及切换/关闭缓冲区时的资源释放。（2027-01-01 本地验收，基于 `d8cb790`）
  - **体检结论**：严格编译与 `checkdoc`（含动词检查）零警告；全文件 351 个函数/宏/主模式定义无死代码（单函数最长 77 行），AST 参数符号边界扫描 0 遗漏；公开命令、定制项、`;;;###autoload` 与 README 及 `djot-package.el` 一致；复核撤销、选区、缩窄、只读保护、间接缓冲区克隆脱离（`djot--detach-cloned-locals`）及退出/销毁清理（`djot--mode-cleanup`）均闭环。
  - **文档、依赖与结构整理**：补齐版权声明头与显式 `(require 'subr-x)`，将原有的超长复合分节按自底向上依赖与局部状态归属细化为全文件 28 节 `;;;;` 大纲路标（每节控制在 77～523 行，收拢列表全部辅助与命令、将续行缩进独立成节、将 `djot--mode-owner` 归入底层共用区并将 `djot--detach-cloned-locals` 与 `djot--mode-cleanup` 并置收口，消除跨功能节向前调用）；抽离 `djot--link-close-delim-pos` 供 Font Lock 链接后缀着色与链接编辑复用；补齐 3 个函数共 5 处独立大写参数标识（`djot--markup-concealable-p` 的 `OPEN`/`CLOSE`、`djot--font-lock-block` 的 `START`/`LIMIT`、`djot--fold-direct-children` 的 `IDX`）。
  - **契约断层与边界修复**：
    1. **非标题显式 `{#id}` 与脚注锚点统一解析**：新增 `djot--wrap-anchor-observers`、`djot--buffer-has-explicit-id-p` 与 `djot--explicit-anchor-at-point`，将围栏块、表格、题注、分隔线、展示/行内公式、跨度、紧邻词、自动链接、图片及已发布脚注（`#fn<N>` / `#fnref<N>`）产出的锚点统一接入 `djot--scan-document`、`djot--defs-snapshot`、`djot-follow-link`（含跨文件 `file.dj#id`）、`xref`（支持光标直接位于 `{#id}` 属性块、被修饰块首行或行内元素上执行 `M-.` / `M-?`）、Eldoc、`[#` CAPF 补全与 `C-c C-l` 候选，严格对齐 `djot-lint` 语义（排除紧列表被省略的段落属性、图片 `alt` 内部、孤立题注及未引用脚注），且在不含显式锚点或 `#fn` 链接的常规缓冲区保持 0 Pass-2 事件与局部编辑 0 重扫快速路径。
    2. **前置块属性（`{.attr}`）坐标对齐**：新增共用 `djot--block-body-beg` 统一跳过前置块属性与注释区间（同步化简 `djot--table-rows`），修复 `djot--definition-at-point` 在带属性链接/脚注定义上 `M-?` 失配、`djot--footnote-context-at-point` 在带属性脚注定义上 `C-c C-c` / `C-c C-x f` 失效、`djot--fold-block-target` 在带属性块引用首行 `TAB` 无法折叠，以及无标题文档中 `djot--fold-global-blocks`（`S-TAB`）遇到跨行块属性时误把块开启行折入隐藏区的问题。
    3. **转义右方括号脚注标签（`[^a\]b]`）统一解析**：`djot--eldoc-summary` 与 `djot--footnote-context-at-point` 移除手写 `[^]\r\n]+` 正则，统一复用解析器 `djot--footnote-def-match`。
    4. **钩子隔离、热路径缓存与 `C-c C-l` 原地编辑**：为 `djot--image-after-change`（`after-change-functions`）与 `djot--current-heading-path`（`which-func-functions`）补齐 `save-match-data` 保护；新增单槽缓存 `djot--table-context-memo`（在克隆脱离与模式清理时同步清空）消除表格键位 `:filter` 与表格命令间的重复解析，并在 `djot-ctrl-c-ctrl-c` 中复用单次 `djot--ordered-list-info` 扫描结果；新增 `djot--bracket-link-at-point` 与 `djot--replace-or-unwrap-link`，支持 `djot-insert-link`（`C-c C-l`）在无选区且光标位于既有方括号链接内时直接替换目标（保留尾部 `{...}` 属性）或输入空目标剥离为纯文本（编辑既有链接时不默认填入剪贴板 URL，避免空回车无法剥离）；新增 3 组回归测试。
  - **验证**：`python -B test/ci.py --full` 全部 28 项检查通过（双轨 ERT 各 592/592，5,520 步 Font Lock 编辑回放与 14,503 篇源码路径校验通过）；`test/check_docs.py`、`git diff --check` 通过。
  - **补充复核**（2027-01-02，基于 `a7a2178`）：① 分节重排 `d519ed4` 按顶层表单逐个 `read` 比对（447 → 447），除 `djot--lint-tight-update` 更名为 `djot--tight-stack-update` 及其 2 个调用方外全部表单 `equal`，确认为纯移动；② 锚点统一前后（`b5b86cf^` 对 HEAD，同构建、64 MiB GC 阈值、3 轮交替各 15 次）冷启动 `djot--defs-snapshot` 在 103 KB 文档上无回退：无 `{#`/`#fn` 文档 4.9 / 4.9 ms，含显式锚点文档 19.4 / 19.1 ms（中位数）；③ `python -B test/ci.py` 全部通过（52 s）。
  - **未验证范围**：`djot-mode.el` 逐功能区人工走查与交叉会话复核归入下方 **RA**；公开文档中关于锚点跳转说明的扩展同步与偏移源码行号留待 R1；文件头版本与版权年份统一留待 R2；Emacs 30.1（传统 GC）与远程 CI 留待 R3。

## RA 主模式分区走查与专项复核

`djot-mode.el`（7,924 行、28 个 `;;;;` 分节）体量接近其余三个核心模块之和（占核心总代码近半）。在进入 R1 文档封板前，按自底向上依赖职责划为 **8 个互不重叠的连续分区**（每区 767～1,361 行），逐区完成维护者人工走查与独立会话交叉审查：

- **通用编辑与状态准绳**：所有写缓冲区的命令统一复核**只读前置拦截**（不在读取交互输入后才报只读）、**缩窄越界保护**、**选区与光标落点**及**单步 `undo` 原子性**；各区登记本区持有的 `defvar-local`、Overlay、Marker 与 Timer，在 `RA.8` 集中核销克隆脱离与退出释放。
- **单区验收与留痕**：纯整理与行为修复分开验证；无代码改动时记录走查结论，发生修改时刷新后续分区的行号锚点、在 [test/djot-mode-tests.el](../test/djot-mode-tests.el) 补最小回归并跑双轨 ERT（涉及 `RA.2` / `RA.8` 加跑 Font Lock 编辑回放），8 区全部收口后复跑 `python -B test/ci.py --full`。

- [x] **RA.1　底座设施：定制项、键位图、块/引用前缀与观察器锚点扫描**（第 1～4 节，[djot-mode.el](../djot-mode.el#L1-L1080)，1,080 行）（2027-01-02 本地验收，基于 `a7a2178`）
  - **分节范围**：`Customization and faces`（`L36–261`）· `Keymaps`（`L262–338`）· `Shared block and prefix helpers`（`L339–640`）· `Observer scan and anchor tracking`（`L641–1080`）。
  - **走查结论与局部状态台账**：9 项 `defcustom` 默认值全部通过 `widget-apply :match` 校验（将 `djot-inline-image-max-width` 与 `djot-fontify-code-block-max-size` 的数值分支由 `integer` 收紧为 `natnum`）；`djot-mode-map`、`djot-style-map`、`djot-table-map` 全部绑定均为有效命令且严格遵守 Emacs 主模式键位约定（零 `C-c <字母>` 占用，兼容终端 `C-c C-@` 与 `text-mode` 继承，与 README 键表一致）；`djot-mark-block` / `djot-narrow-to-block` 只读与缩窄安全，`djot--block-body-beg` 与 `djot--strip-code-body` 跨行属性及代码体剥离映射闭环；本区仅持有 1 个局部状态 `djot--mode-owner`（无 Overlay / Timer / 持久 Marker，待 `RA.8` 核销）。
  - **边界修复**：
    1. **Djot `>` 块引用标记边界与续行前缀补齐**：新增 `djot--quote-marker-at-p` 对齐解析器 `djot--quote-content-start`（`>` 后须接水平空白或行尾），修复 `djot--quote-prefix-info`、`djot--skip-quote-prefix` 与 `djot--quote-prefix-string` 将懒续行正文开头的字面 `>text` 误判为块引用前缀、导致列表缩进（`djot-indent-item`）与智能缩进（`TAB`）吞掉正文 `&gt;` 的缺陷；将 `djot--quote-prefix-string` 扫描中止标志与剩余计数 `rem` 解耦，修复非空懒续行未补齐缺失 `"> "` 的问题；`djot--block-cont-prefix` 在抹平 `[^...]:` 脚注标记时保留标签内与冒号后的 `\t`，维持字符计数与视觉列宽一致。
    2. **带引号/注释属性块 `{#id}` 嗅探与转义词锚点定位**：新增与 `djot--parse-attrs-at` 词法分支一一对应的无回溯正则 `djot--explicit-id-hint-re`，修复 `djot--buffer-has-explicit-id-p` 在 `{data-x="}" #id}`、`{% a " % #id}` 上提前截断漏判（同时消除 `{title="#1"}` 与 `{% #id %}` 假阳性）；`djot--wrap-anchor-observers` 在 `'escape` 观察点将 `last-end` 设为转义起点 `beg`（顺带移除冗余状态 `last-type`），修复 `word1\*word2{#id}`、`[link](u)\*{#id}` 等回扫越过转义落到前方元素或注释闭合符上的偏移问题。
    3. **`match-data` 隔离与间接缓冲相对路径解析**：为 `djot--decode-link`、`djot--buffer-has-explicit-id-p` 与 `djot--parse-local-target` 补齐 `save-match-data`；`djot--parse-local-target` 统一优先按所访问文件目录（含回退读取 `buffer-base-buffer` 的关联文件）解析本地相对目标（消除冗余 `fallback-dir` 参数），并兼容 `file:///C:\...` 反斜杠写法；新增回归测试 `djot-mode-test-ra1-prefix-anchor-and-target-boundaries`。
  - **验证**：严格字节编译与 `checkdoc`（含动词检查）、80 列及 LF 检查通过；双轨 ERT `djot-mode-tests` 134/134 通过；5,520 步 Font Lock 编辑回放通过；14,500 份冻结语料 + 对抗样本上 `djot--wrap-anchor-observers` 块/行内 FIFO 队列 1:1 双射 0 偏差、非纯脚注锚点集合与 `djot--lint-add-ids` 0 差异。
  - **补充修复**（2027-01-02，基于 `5c0ae38`）：`djot--explicit-id-hint-re` 中的 `\(?:[^}%"]\|%[^%}]*%\|"…"\)*` 在单个 `{` 后接超长未闭合文本（约 13 万字符内无 `}`、`{"` 后长串引号未闭合或 `{` 后接 2 万行词文本）时会因分支星号循环累积回退点触发 `Stack overflow in regexp matcher`，导致 `djot--buffer-has-explicit-id-p` 抛错并波及 `M-.`、Eldoc、`[#` 补全、`djot-lint` 与链接跳转；移除 `djot--explicit-id-hint-re`，改为正则仅定位 `{` 与 `#fn(?:ref)?[0-9]`，`{` 之后交 `djot--attr-hint-at-p` 用 `skip-chars-forward` 手写跳过普通字符、`\` 转义双引号串与 `%...%` 注释查找未加引号的 `#`，不命中时回退至该 `{` 之后继续搜索以保持逐位置重试语义，补充回归测试 `djot-mode-test-explicit-id-hint-long-unclosed-braces`（修复前复现栈溢出，修复后双轨 ERT `djot-mode-tests` 各 137/137 与 `python -B test/ci.py` 全部通过，双轨全量 ERT 各 596/596，`checkdoc` 零警告）。
  - **多视角交叉审查补充修复**（2027-01-02，基于 `810bd63`）：① **严格 $O(N)$ 显式 ID 嗅探、`{id=...}` 与跨文件/编码 `#fn` 锚点**：`djot--attr-hint-at-p` 取消回退至 `resume` 的二次方重试，改为单调线性推进并在引号/注释内同时出现 `{` 与 `#`/`=`（或出现 `#fn`/`#%`）时保守返回 `t`，新增 `djot--attr-id-key-before-p` 识别 `{id=foo}` / `{id="foo"}`（排除 `data-id=`），外层放行 `#%[0-9A-Fa-f]{2}` 以覆盖 `[back](#%66n1)`，同时为 `djot--scan-document` / `djot--defs-snapshot` 增加按需 `force-anchors` 供 `djot--link-at-point` 在跨文件 `peer.dj#fn1` / `#fnref1` 未命中时按需补扫（不破坏常规文档 0 Pass-2 快路径）；② **块正文起点、显式锚点反查、引用前缀与本地目标细节**：`djot--block-body-beg` 校验属性/注释跨度后至行尾仅余水平空白（避免误跳 `{% inline %} hello`）、续行跳过引用前缀且仅在节点越出当前缩窄区时才 `widen`；`djot--attrs-span-id` 剥离续行引用前缀并遍历多行独立属性组，`djot--explicit-anchor-at-point`（配合 `djot--paragraph-attr-id`）在 `widen` 下取行界并校验段落前置块属性确有该 `#id`（消除 `foo{#id} bar` 在 `bar` 上的假阳性，同时保持容器内嵌带属性块首行识别）；`'escape` 观察点 `last-end` 对齐解析器 `run-start` 设为 `(1+ beg)`；`djot--parse-local-target` 将 `doc.dj#` 空片段规范为 `nil` 并兼容 `file:///C%3A/...`；`djot--quote-prefix-string` 在 `blank-p` 截断时裁去尾随空白，`djot--quote-marker-at-p` 拒绝 EOF 裸 `>\r`，`djot--skip-quote-prefix` 对齐 `djot--quote-content-start` 的纯空白 `>\t` 行推进；③ **定制项、键位过滤与文档**：`djot-list-indent-width` 与 `djot-inline-image-max-width` 数值分支收紧为正整数，`djot-structure-template-alist` 收窄为 6 种合法模板并拦截空表防 `read-char-choice` 死循环，`djot-hide-markup-auto-reveal` 补 `:set` 且关闭时自动收回残留展开，`djot--tab-key-filter` 优先放行 `C-u TAB` 全局折叠，`djot--meta-lr-key-filter` 改用 `(> (point-max) (point-min))` 且列表判定不再越界 `widen`（`M-<up>`/`M-<down>` 因 `text-mode` 无默认绑定且既有测试锁定无条件绑定，保留原设计；`README.md` 补列 `C-c C-t n/p`）；新增回归 `djot-mode-test-ra1-cross-review-edges`（`python -B test/ci.py` 全部通过，双轨 ERT `djot-mode-tests` 各 140/140，双轨全量 ERT 各 599/599）。
- [x] **RA.2　Font Lock、代码块语言着色与行内标记隐藏**（第 5～8 节，[djot-mode.el](../djot-mode.el#L1081-L2203)，1,123 行）（2027-01-02 本地验收，基于 `c34f34c`）
  - **分节范围**：`Parser-driven Font Lock`（`L1081–1290`）· `Code block language fontification`（`L1291–1572`）· `Inline markup hiding`（`L1573–2007`）· `Font Lock dispatcher and JIT Lock region extension`（`L2008–2203`）；关联增量桥接 [djot-incremental.el](../djot-incremental.el#L1213-L1233)（`djot--edit-provisional-damage`）、[djot-incremental.el](../djot-incremental.el#L2334-L2354)（`djot--edit-take-damage`）与 [djot-incremental.el](../djot-incremental.el#L2413-L2436)（`djot--map-buffer-source-blocks`）。
  - **走查结论与局部状态台账**：① 任意中段起绘按外到内恢复祖先面，LF/CRLF、开关隐藏下按 1/2/5/11/37 字符分片绘制的面、`invisible` 与 `djot-conceal` 逐字符与一次性全量绘制一致，缩窄可见区一致；② 子模式隐藏缓冲按模式全局复用，修改钩子与 `syntax-ppss` 语法缓存正常失效，`djot--fontifying-code-block` 阻断递归（初始化失败记为 `failed`，会话内不重试，留待 R1 评估是否补文档说明）；③ 超 `4096` 字符损伤区仅同步扩展界内部分、界外标为未绘制交 JIT Lock 懒刷，`damage` 单次消费且缩窄编辑放宽后重绘一致；④ 着色、显隐切换与自动展开不污染 `buffer-modified-p`、撤销栈与 `match-data`；⑤ **局部状态台账**：本区持有 8 个 `defvar-local`（`djot--code-fontify-cache`、`djot--markup-concealed-p`、`djot--revealed-spans`、`djot--revealed-tick`、`djot--reveal-beg`、`djot--reveal-end`、`djot--reveal-point`、`djot--font-lock-tick`，含 3 个复用 Marker）、不可见规格 `'djot-markup` 及 2 个局部钩子（`post-command-hook` → `djot--markup-reveal-update`、`font-lock-mode-hook` → `djot--markup-font-lock-sync`），无 Overlay / Timer，待 `RA.8` 核销。
  - **纯整理**：化简 `djot--code-block-extract` 直接接收 `djot--font-lock-code-block` 已算出的正文区间 `BODY-BEG..BODY-END`，消除重复的行定位与大小上限判断（单独核对双轨 ERT 与 5,520 步 Font Lock 回放等价）。
  - **边界修复**：
    1. **关闭 `font-lock-mode` 时同步暂停标记隐藏**：新增 `djot--markup-font-lock-sync` 挂载于局部 `font-lock-mode-hook`（并在 `djot--mode-cleanup` 对称移除），关闭 Font Lock 时清理隐藏状态避免 `insert-and-inherit` 继承不可见属性，重新开启时恢复隐藏并立即更新光标处展开（保留 `djot-hide-markup` 取值不变）；新增回归 `djot-mode-test-markup-hiding-follows-font-lock`。
    2. **共享文本同源缓冲区的光标展开协同与残留属性清理**：新增 `djot--markup-shares-text-p` 供 `djot--markup-active-point` 与 `djot--markup-shared-active-p` 复用，选中窗口显示同源且实际处于隐藏状态（同时校验 `buffer-live-p`、`djot-hide-markup` 与 `djot--markup-concealed-p`）的兄弟缓冲区时采用其光标，避免基缓冲区重绘把克隆刚展开的定界符重新隐藏，同时防止已关闭 Font Lock 的克隆阻塞基缓冲区退出 `djot-mode` 时清理共享 `invisible` 属性；新增回归 `djot-mode-test-markup-reveal-shared-text`。
    3. **懒续行字面 `>text` 着色与子模式初始化 `match-data` 保护**：`djot--font-lock-blockquote` 续行改用 `djot--quote-marker-at-p` 判定块引用定界符，修复 `> > hello\n> >literal` 将正文 `&gt;` 误涂 `djot-markup` 面的问题；`djot--fontify-buffer-for-mode` 首次初始化子模式时补加 `save-match-data`。
  - **验证**：严格字节编译、`checkdoc`（含动词检查）、80 列及 LF 检查零警告；双轨 ERT `djot-mode-tests` 136/136 通过；5,520 步 Font Lock 编辑回放通过。
  - **补充修复**（2027-01-02，基于 `a2a38ba` / `e1b8d98`）：多视角交叉审查与二次复核后补齐以下边界：
    1. **代码块语言模式安全过滤、别名/Autoload 识别、只读兼容与统一容器引用前缀**：`djot--code-block-mode-usable-p` 通过 `djot--resolve-mode-symbol` 穿透 `defalias` 别名链（恢复 `common-lisp-mode`、`shell-script-mode` 等 13 个内置主模式别名并拦截指向 minor mode 的别名），对 autoload 优先按首行 `major mode` 放行（恢复文档后文提及 `minor mode` 的 `bibtex-mode`）并按无 `\n\n(fn ` 零参签名与首行非 `Toggle`/`Turn on`/`minor mode` 拦截未加载的 `cua-mode`、`server-mode` 等全局/局部次模式（同时 `djot--code-block-modes` 改用 `assoc-string` 忽略 `djot-code-block-mode-alist` 键大小写）；`djot--fontify-buffer-for-mode` 激活后校验主模式非 `fundamental-mode`/`djot-mode` 且关闭 `buffer-read-only`，`djot--code-block-fontify-runs` 绑定 `inhibit-read-only t` 并扩大 `djot--fontifying-code-block` 覆盖初始化窗口；将 `djot--quote-prefix-info` 统一升级为基于 `djot--block-cont-prefix`（移除重复的 `djot--code-block-prefix-info`），使列表/脚注内嵌块引用（`- > ...`）下的代码块、标题、双层引用与表格统一识别引用深度。
    2. **Font Lock 缩窄/共享 tick、任意分片引用续行保面与容器内表格体边界**：`djot--font-lock-extend` 共享全缓冲 tick 且缩窄时不覆盖，避免 `widen` 后吞掉积压 `damage` 及间接缓冲切换误清整篇 `fontified`；`djot--font-lock-paint-lines` 始终从物理行首按整行跳过 `qdepth` 个引用前缀（修复子行分片起绘覆盖 `>` 的不一致）并接入 `djot--font-lock-blockquote`（修复双层引用内层 `djot-blockquote` 反压外层续行 `>` 的 `djot-markup` 面）；`djot--table-in-body-p` 仅校验 `beg` 所在首行之后的中间行（修复列表项 `- | a | b |` 与脚注 `[^1]: | a | b |` 内表格分隔行高亮丢失的回退），同时继续排除多行 caption 中形如 `|---|---|` 的伪分隔行。
    3. **行内标记隐藏 `rear-nonsticky`、活跃 `djot-mode` 共享宿主交接与 Font Lock 门控**：将 `invisible` 与 `djot-conceal` 加入局部 `text-property-default-nonsticky`；通过 `djot--shared-text-owner` 与 `djot--handoff-shared-text-state`（并在 `djot--detach-cloned-locals` 同步置空克隆的 `djot--font-lock-tick`）将共享 tick 与展开态托管于活跃 `djot-mode` 宿主缓冲（基缓冲在 `djot-mode` 时 `O(1)` 直取，基缓冲切出 `text-mode` 时原子交接给存活的 `djot-mode` 克隆且不向非 `djot-mode` 基缓冲写入局部状态，基缓冲切回 `djot-mode` 时自动收回），`djot--font-lock-match` 在 `djot-hide-markup-auto-reveal` 关闭或光标移出重绘覆盖既有展开区间时同步剔除陈旧 `djot--revealed-spans`，`djot--markup-restore-revealed` 同 tick 分支补齐 `widen`；`djot--markup-apply-state` 在 `font-lock-mode` 关闭时保持休眠，并为 `djot-hide-markup` 补齐 `:set` 同步与 `djot--markup-font-lock-sync` 兜底清理；新增与扩展回归 `djot-mode-test-ra2-code-block-and-font-lock-edges`、`djot-mode-test-ra2-markup-hiding-and-shared-edges`（`python -B test/ci.py` 全部通过，双轨 ERT `djot-mode-tests` 各 139/139，双轨全量 ERT 各 598/598）。
- [ ] **RA.3　章节大纲、原生折叠与标题子树编辑/导航**（第 9～12 节，[djot-mode.el](../djot-mode.el#L2204-L3251)，1,048 行）
  - **分节范围**：`Section navigation and Outline`（`L2204–2341`）· `Native folding`（`L2342–2736`）· `Heading level changes and subtree reordering`（`L2737–2992`）· `Heading motion, goto and subtree selection`（`L2993–3251`）；关联标题索引桥接 [djot-incremental.el](../djot-incremental.el#L2501-L2521)（`djot--headings`）。
  - **重点核查**：Imenu 标记清理与缩窄可见性、`outline-minor-mode` 与原生 `djot-fold` overlay 混用、`TAB` / `S-TAB` 状态机与 `isearch` 自动展开、标题升降级与子树交换时的空行粘连保护及未闭合围栏吞并检测。
- [ ] **RA.4　链接解析、Xref 后端、Eldoc、CAPF 补全与引用完整性检查**（第 13～16 节，[djot-mode.el](../djot-mode.el#L3252-L4612)，1,361 行）
  - **分节范围**：`Link resolution and navigation`（`L3252–3644`）· `Xref backend`（`L3645–4111`）· `Eldoc and CAPF completion`（`L4112–4406`）· `Reference integrity lint`（`L4407–4612`）；关联私有缓存桥接 `:def-gen`、[djot-incremental.el](../djot-incremental.el#L201-L217)（`djot--edit-locate`）与 [djot-incremental.el](../djot-incremental.el#L249-L258)（`djot--edit-expand-offsets`）。
  - **重点核查**：`djot--defs-snapshot` 缓存失效与零扫描偏移重定位条件（尤其核查单独增删改块/行内显式 `{#id}` 时是否会误走 `:def-gen` 未变的 `djot--relocate-defs` 快路径，以及无 `#fn<N>` 正文的目标文档被跨文件 `notes.dj#fn1` / `[#` CAPF 查询时的 `#fn`/`#fnref` 解析边界）、阴影局部脚注定义裁剪、百分比编码路径与跨文件 `#fragment` 定位、`xref` 字符串属性携带的精确目标防串味、Eldoc/CAPF 在代码块与注释内的静默边界、`djot-lint` 报告缓冲区的源缓冲生命周期检查。
- [ ] **RA.5　行内标记切换、链接/脚注命令与结构块模板**（第 17～19 节，[djot-mode.el](../djot-mode.el#L4613-L5379)，767 行）
  - **分节范围**：`Inline markup and link commands`（`L4613–4921`）· `Footnote commands`（`L4922–5138`）· `Structure templates`（`L5139–5379`）。
  - **重点核查**：行内代码反引号防撞包裹与剥离、`C-c C-l` 选区/光标处原地改链与尾部属性保留、数字脚注按引用序重排时的同行容器缩进空白补偿、结构块模板包裹多行/半行选区时的围栏长度防撞与单步 `undo`。
- [ ] **RA.6　结构感知折行、列表编辑与智能续行缩进**（第 20～23 节，[djot-mode.el](../djot-mode.el#L5380-L6246)，867 行）
  - **分节范围**：`Paragraph filling`（`L5380–5612`）· `List structure and indentation commands`（`L5613–5822`）· `List markers, checkboxes, renumbering and item motion`（`L5823–6101`）· `Smart line indentation`（`L6102–6246`）。
  - **重点核查**：`M-q` 在嵌套引用/列表/定义项中的续行前缀保持与 `\` 硬换行/CJK 宽度处理、紧邻列表项缩进时自动补空行语义、同行嵌套列表移动禁令与有序列表重编号（数字/字母/罗马数字边界）、`djot--indent-line` 在空行与代码块内的退出契约。
- [ ] **RA.7　管道表格编辑与专用代码块编辑（`djot-src-edit-mode`）**（第 24～25 节，[djot-mode.el](../djot-mode.el#L6247-L7134)，888 行）
  - **分节范围**：`Pipe table editing`（`L6247–6769`）· `Dedicated code block editing`（`L6770–7134`）。
  - **重点核查**：单元格内转义 `\|` 与行内代码反引号中的管道符跳过、宽字符列宽对齐、表头/分隔行删移保护与题注保留、`djot--table-context-memo` 失效边界；`C-c '` 编辑会话的源块变动/缩窄检测、容器前缀回写、围栏碰撞自动加长及多会话缓冲销毁清理。
- [ ] **RA.8　本地图片内联预览、上下文分派与模式生命周期**（第 26～28 节，[djot-mode.el](../djot-mode.el#L7135-L7924)，790 行）
  - **分节范围**：`Inline image previews`（`L7135–7611`）· `Context-sensitive dispatch`（`L7612–7786`）· `Mode lifecycle and major mode entry`（`L7787–7924`）；关联私有缓存桥接 `:refs`（`'stale-links`）与 `djot--edit-provisional-damage`。
  - **重点核查**：远程 URL 与越界路径阻断、远端 `[id]: img.png` 定义变更时引用图片预览的失效与刷新范围、空闲定时器回调在缓冲已关闭/切换主模式/克隆间接缓冲时的防御、窗口宽度缩放与强制重载、`RA.1` 键位表 4 个 `:filter` 谓词开销及 `M-RET` / `M-方向键` / `TAB` / `C-c C-c` 上下文优先级一致性，以及 `djot--detach-cloned-locals` / `djot--mode-cleanup` 对全文件 19 个 `defvar-local` 状态（含未置空的 `djot--font-lock-tick`、`djot--inline-images-active`、`djot--lint-source` 等在 `clone-indirect-buffer` 下的自洽性）、全部局部钩子（含 `RA.2` 新增 `font-lock-mode-hook` → `djot--markup-font-lock-sync`）、overlay 与 invisibility-spec 的总账核销。

## R1 文档、源码引用与公开说明总整理

- [ ] **核对并同步全仓公开文档、源码行号引用与测试计数**

- 补写 R0.4 新增的用户可见行为：非标题显式 `{#id}` 与 `#fn`/`#fnref` 锚点接入 `C-c C-o`、`xref`、Eldoc、`[#` 补全与 `C-c C-l` 候选，`C-c C-l` 原地改写或剥离既有链接。
- 通查 [README.md](../README.md)、[CHANGELOG.md](../CHANGELOG.md)、[docs/events.md](events.md)、[docs/architecture.md](architecture.md)、[docs/reading-djot.md](reading-djot.md)、[docs/formal-verification.md](formal-verification.md)、[test/README.md](../test/README.md)、[bench/README.md](../bench/README.md) 与 [docs/history/README.md](history/README.md)。
- 核对公开函数签名、定制项、键绑定、事件形状示例与当前源码一致，刷新 [docs/reading-djot.md](reading-djot.md) 中已偏移的 `../djot.el#L...` 源码行号并人工核对对应符号。
- 核对 `python -B spec/snapshot.py`、`python -B spec/links.py`、`python -B test/check_docs.py` 与 `python -B test/test_inventory.py` 零错误。

## R2 元数据、打包与静态体检

- [ ] **核对全包元信息、自动加载、静态规则与打包安装**

- 统一核对四个核心模块的版权/SPDX 许可年份、包头字段（`Version`、`Package-Requires`、`Keywords`、`URL`）与 `Commentary` 一致性。
- 逐项复核公开符号的 `;;;###autoload`、`defcustom` 类型与分组、核心 `checkdoc`（含 `checkdoc-verb-check-experimental-flag t`）零警告、全仓 80 列、严格字节编译零警告，以及 `djot-parser-create` / `djot-parse` 非字符串入参的边界错误信号一致性。
- 核对 [test/djot-package.el](../test/djot-package.el) 源码与 tar 包安装及按需加载检查，确认符合 `package.el` / MELPA 常规要求；评估在 `test/`、`bench/` 子目录放置 `.nosearch`（同步更新清单校验）以阻止 `package-vc` 递归编译测试与基准子目录。

## R3 全量验收、传统 GC 基线与形式化终检

- [ ] **完成离线扩展验收、传统 GC 复测、Lean/FV8 复核与远程 CI 核对**

- 运行 `python -B test/ci.py --full`（含扩展形式化校验），确保全部检查通过。
- 在传统 GC（Emacs 30.1）上复测 `bench-scaling.el` 与 `bench-research.el`（验证 `memory-use-counts` 探针有效、计时窗口 0 GC），记录收尾基线数据。
- 使用本地 Lean 4.22.0 复跑全部证明文件（`-DwarningAsError=true`）、向量一致性校验（`DJOT_FV8_TEST_LEAN=1`）与全量 78 项 FV8 变异复核（确认 0 Survived）。
- 确认远程 GitHub Actions CI（Emacs 30.1 / 30.2 / 31.1）全绿。

## R4 工作区清理与发布收尾

- [ ] **收尾版本元数据与发布说明**

- 核对工作区与分支整洁度（按约定保留 `codex/event-vector` 实验分支及关联工作区，清理不再需要的临时文件与残留配置）。
- 敲定目标版本号（如 `1.0.0`），整理 [CHANGELOG.md](../CHANGELOG.md) 正式发布节与升级注意事项（明确记录 4 元组 `start`、3 元组 `footnote-ref`、统一 `djot-render-html` 等破坏性变更），按维护者确认执行打标与推送。
- 发布说明同时汇总 R0 的用户可见修复：间接缓冲区导出、预览刷新保留 `*djot-html*` 局部状态、文件命令对非字符串参数与缺失输入的报错、`C-c C-l` 编辑既有链接、显式锚点跳转与补全、带前置属性块的折叠与脚注命令。另补回旧版升级提示：HTML 函数需 `(require 'djot-html)`，`djot-mode` 只为 `C-c C-v` / `C-c C-e` 声明 `autoload`。

## 附带改进

- [x] **离线 CI 并行化**（2027-01-01 本地验收）：`test/ci.py` 先严格编译，再以 `--jobs`（默认 CPU 逻辑核数）并行运行其余互不依赖的检查，日志按固定顺序记录输出与各项耗时；`--jobs 1` 保留串行行为。本机 12 逻辑核下 `--full` 从串行 193s 降至 49～60s，不带 `--full` 约 53s；串行与并行均全部通过，28 项检查一致，双轨 ERT 各 587/587。当前关键路径为 ERT `.el`（约 45～55s）与 Python 单测（约 37～43s，主要是 `test_fv_mutations`）。远程 GitHub Actions 的提速效果未验证。

## 候选方向（不纳入本仓库核心）

- **轻量 `flymake` 诊断桥接（可选）**：复用无外部 I/O 的 `djot--lint-collect` 产出 `(BEG END MESSAGE)`，评估在主模式或独立扩展中提供可选 `flymake-diagnostic-functions` 后端（默认不自动开启 `flymake-mode`）。
- **无上下文离线公式（`math2ml`）**：拟作为独立纯 Elisp 包开发，通过 `djot-html-options` 的 `:math-handler` 接入，不进入 `djot.el` 本仓库（原设计记录见[第四轮归档](roadmap4.md#候选方向)）。
- **博客与批量发布**、[实时排版预览](roadmap-pesudo.md)、内置 TOC / 模板引擎 / 文内元数据等继续保持暂缓或不内置，理由见[第四轮归档](roadmap4.md#候选方向)。

## 查阅记录

- [第一轮](roadmap.md) · [第二轮](roadmap2.md) · [第三轮](roadmap3.md) · [第四轮](roadmap4.md) · [暂缓的实时排版预览](roadmap-pesudo.md)
- [五轮质量专项](history/README.md#五轮质量专项) · [形式化验证](formal-verification.md) · [变异复核](fv-mutations.md)
- [公开事件规格](events.md) · [架构指南](architecture.md) · [复杂度](complexity.md) · [测试总览](../test/README.md) · [基准索引](../bench/README.md)
