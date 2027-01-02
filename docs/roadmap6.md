# djot.el 第六轮开发清单（Roadmap 6 · 已归档）

> [!NOTE]
> 本轮已于 2027-01-02 以 [R5](#r5-工作区清理与发布收尾)（`0.3.0` 发布）收尾归档。
本轮从 `66678c2`（2027-01-02）开始，目标是先完成超长主模式及测试代码的模块化拆分，再完成面向架构整理与稳定发布的文档核对、静态体检与全量验收。

[第五轮](roadmap5.md)已于 2027-01-02 归档（完成 R0 核心四模块整理、RA.1～RA.8 `djot-mode.el` 全区走查加固及全文件局部状态台账核销、离线 CI 并行化）。本轮先执行 **R0 代码拆分**，随后开展 **R1 分模块架构走查与组件整理**，原第五轮的 R1～R4 顺延一个标号为本轮的 **R2～R5**。

本页维护当前进度。每次推进一项，验收后勾选并记录日期、验证结果和未验证范围，更新“下一项”。

## R0 代码拆分

- [x] **设计并实施模块代码拆分，降低单文件体量并保持公开接口与按需加载契约**（2027-01-02 本地验收，基于 `cabc232`）

  - **设计决策**：经 AST 依赖分析与打包/影响面审计，确认保留 `djot-incremental.el` 与 `djot-incremental-mode` 原名，按“视觉与单一生命周期总控留在 `djot-mode.el`（Leaf-in-Mode）”策略保持 `require` 立即加载，将 `djot-mode.el`（11,649 行）按严格 5 层无环 DAG 拆为根目录平铺的 **6 个文件**，并将 [test/djot-mode-tests.el](../test/djot-mode-tests.el)（11,426 行）按相同边界拆为 **6 个测试文件**；顺带修复 `djot-mode.el` 裸 `autoload` 覆盖 `djot-autoloads.el` 文档字符串的问题。依赖图与分层说明见[架构指南 · 模块分层与依赖图](architecture.md#模块分层与依赖图)。
  - **拆分前解耦与模块布局**：仅将 5 处跨层原语（`djot-code-block-mode-alist`、代码块语言模式解析簇、`djot--logical-eol`、`djot--link-close-delim-pos`）上移至 `djot-mode-base.el`，并将 `djot-structure-template-alist` / `djot-list-indent-width` 随所属域置于 `edit` / `blocks`，保留 `djot--detach-cloned-locals` 与 `djot--mode-cleanup` 于顶层 `djot-mode.el` 原位不动：
    - `djot-mode-base.el`（1,160 行，L0）：块/引用/CRLF 前缀原语、观察器锚点扫描、代码块语言模式解析。
    - `djot-mode-outline.el`（1,361 行，L1）：Imenu、Outline、原生折叠、标题升降级与子树重排。
    - `djot-mode-nav.el`（1,974 行，L2）：链接跳转与定义快照、`xref` 后端、Eldoc、CAPF 与 `djot-lint`。
    - `djot-mode-blocks.el`（2,727 行，L2）：结构感知折行、列表编辑、智能续行缩进、管道表格与 `djot-src-edit-mode`。
    - `djot-mode-edit.el`（2,018 行，L3）：行内标记切换、链接插入/改写、脚注命令与结构块模板。
    - `djot-mode.el`（2,520 行，L4）：面与定制项、键位图、Font Lock / 标记隐藏、内联图片预览、上下文分派、注释与生命周期总控。
  - **测试与配套同步**：拆分为 `test/djot-mode-tests.el`（1,942 行，20 测试 + 10 个共用辅助）、`test/djot-mode-font-lock-tests.el`（2,167 行，30 测试）、`test/djot-mode-outline-tests.el`（1,469 行，26 测试）、`test/djot-mode-nav-tests.el`（2,373 行，38 测试）、`test/djot-mode-edit-tests.el`（1,357 行，12 测试）与 `test/djot-mode-blocks-tests.el`（2,154 行，31 测试），共 157 测试一字未删；同步更新 [test/ci.py](../test/ci.py)、[test/fv_audit.py](../test/fv_audit.py)、[test/fv_mutations.py](../test/fv_mutations.py)、[test/release.py](../test/release.py)、[test/djot-package.el](../test/djot-package.el)、[test/corpus/matklad.py](../test/corpus/matklad.py)、[test/coverage.el](../test/coverage.el)、[test/README.md](../test/README.md)、[AGENTS.md](../AGENTS.md)、[docs/architecture.md](architecture.md) 与 [test/corpus/README.md](../test/corpus/README.md)，并清理历史清单失效行号片段以保持文档严格校验。
  - **验证**：Emacs `read` 顶层表单等价校验通过；按字母顺序独立严格编译全部 9 份源码及 6 份测试文件零警告；`python -B test/ci.py --full`、`python -B test/corpus/compare_rev.py HEAD`、独立 `.el` 下 `djot-mode` 6 套件 ERT（157/157）、`python -B test/check_docs.py`、`python -B test/test_inventory.py` 与 `git diff --check` 全部通过。
  - **配套离线 CI 分片与范围选跑**：同步改造 [test/ci.py](../test/ci.py) 并补齐 [test/test_ci.py](../test/test_ci.py)（在 [test/README.md](../test/README.md) 登记），将 `ERT .el` / `ERT .elc` 拆为 5 片并行（双轨合计各 616/616）、动态发现并分片 Python 测试与 FV 变异集成（3 片，共 58 项）、拆分 3 项 `bench-edit` 并行运行，并新增本地 `--scope {all,docs,mode}` 与 `--changed [REF]` 粗粒度选跑（默认及远端 CI 保持全量 `all`）；本机 12 核实测 `--full` 43.1s、`--changed`（`all`）34.5s、`--scope mode` 11.1s、`--scope docs` 1.8s。
  - **未验证范围**：`Emacs 30.1`（传统 GC）、Lean 4.22.0 / 78 项 FV8 变异与远程 GitHub Actions CI 留待 `R4`。

## R1 分模块架构走查与组件整理

维持 R0 的 6 文件主模式格局（`djot-mode-blocks.el` 保持单文件不拆，内联图片预览暂留 `djot-mode.el`）；核心三模块（78 项 FV8 变异锚点）默认只读，仅核查跨层契约面；文档行号总整理、包元数据与 `djot-parse` 边界统一、传统 GC 与 Lean 终检分属 `R2`～`R4`。

- [x] **R1.0 静态基线（只读）**（2027-01-02 完成，基于 `55cb6b9`）：全 15 份主模式与测试文件逐文件隔离严格字节编译全部通过（0 警告、0 残留 `.elc`），产出直接 `require` 缺口（`djot-mode-edit.el` 缺 `xref`、`djot-mode.el` 缺 `imenu` 及 6 份测试文件传递依赖）、跨模块 `defvar-local` 读写矩阵与超长函数/巨型测试基线；`djot.el`（2 公开 + 54 内部）、`djot-html.el`（2 公开 + 0 内部）、`djot-incremental.el`（3 公开 + 20 内部）跨层契约入账。
- [x] **R1.1 只读走查 · 波次 1（核心契约 + L0）**（2027-01-02 完成）：`W-Core-Contracts` 与 `W-L0-Base` 完成全部 1,160 行 `djot-mode-base.el` 及核心契约审计，确认核心三模块（78 项 FV8 变异锚点）**0 缺陷、0 改动**，定位 `djot--container-attr-steps` 脚注续行缩进 P0、内部核心调用缺 `case-fold-search nil`、9 个 L0 真错位符号及 5 个 L0 迁入/新增原语。
- [x] **R1.2 只读走查 · 波次 2（L1 + L2 正交分支）**（2027-01-02 完成）：并行完成 `W-L1-Outline`、`W-L2a-Nav`、`W-L2b1-FillList`、`W-L2b2-TableSrc` 全量读审，实证缩窄折叠错位/防只读回滚、Xref `%` 锚点与内联图片失配、CAPF 越界、折行占位符吞空格/反引号截断/硬换行盲切、列表嵌套引用与代码围栏逃逸、代码专编尾随空白围栏加宽截断与并发会话拉动等 P0 缺陷，并产出 L1/L2a/L2b 生命周期与测试拆分映射。
- [x] **R1.3 只读走查 · 波次 3（L3 + 双核 L4）**（2027-01-02 完成）：并行完成 `W-L3-Edit`、`W-L4a-FontLock`、`W-L4b-ImagesLife` 全量读审，实证 `djot-mode-edit.el` 缺 `(require 'xref)`、文末 `#` 标题崩溃、模板分隔线与注释块围栏/标题缺陷、图片 `:on-def` 恒空致 O(K·N) 复扫、缩窄前置 `{` 与 `clone-buffer` 丢失延迟刷新、标记隐藏同步重绘擦除展开区间及懒惰嵌套引用覆面等 P0 缺陷，并完成 L4 瘦总控生命周期对接与 S1–S9 测试拆分映射。
- [x] **R1.4 汇总裁决**（2027-01-02 维护者拍板）：① 批准将 `djot--fontify-buffers` 从 `base` 迁至 `djot-mode.el`（提取代码正文前预过滤 `'failed`，不再阻塞 `C-c '`）；② 批准在 `R1.5b` 一并删除 0 生产调用的 `djot--quote-cont-prefix` 并折叠 `djot--quote-prefix-string` 死分支（同步关闭 `R3` 对应项）；③ 批准按 `R1.5a`（P0 修复 + 最小回归）→ `R1.5b`（P1 架构收口 + 符号归位 + P2 长函数拆解）→ `R1.5c`（6 份测试拆细归位 + 文档 `#L` 同步）三批次分提交实施。
- [x] **R1.5a 批次 A：P0 行为修复与最小回归**（2027-01-02 本地验收，基于 `55cb6b9`）：按 `L0 → L1 → (L2a ∥ L2b) → L3 → L4` 修复台账全部 37 项 P0 缺陷（含 `djot-mode-edit.el` 补 `(require 'xref)`）并在 6 份 `test/djot-mode*-tests.el` 补齐 6 组最小 ERT 回归；`djot.el` / `djot-html.el` / `djot-incremental.el` 零改动；全 15 文件逐文件隔离严格编译零警告，本地 `Emacs 32.0.50` 下 `python -B test/ci.py --scope mode` 全通过（`163/163` `.el`/`.elc` 模式测试、`3/3` `.el`/`.elc` 不变量、5,520 步 Font Lock 回放、`checkdoc`/80 列、35 项文档单测、3,376 个链接、打包安装与 275 文件 LF）；`Emacs 30.1`/`30.2`/`31.1` 与远程 CI 留待 `R1.6`。
- [x] **R1.5b 批次 B：P1 架构收口与 P2 长函数拆解**（2027-01-02 本地验收，基于 `f3add4a`）：按 `L0 → L1 → (L2a ∥ L2b) → L3 → L4` 落地三元组生命周期（`djot--{outline,nav,blocks}-{setup,detach-clone,cleanup}`），完成跨层符号归位（含 `djot--fontify-buffers`、`djot--code-fontify-cache`、`djot--mode-owner` 与块选区命令上移至 `djot-mode.el`，`djot--{comment,uncomment}-region` 与 `djot--active-region-bounds` 归入 `djot-mode-edit.el`，`djot--insert-sibling-heading` 归入 `djot-mode-outline.el`，`djot--skip-string-quote-prefix` / `djot--strip-attr-quote-cont` / `djot--line-inside-restriction-p` / `djot--xref-event-url` / `djot--remove-invisibility-spec` 下沉 `djot-mode-base.el`），删除 7 处冗余 `djot--fold-global-state` 与 `djot--quote-cont-prefix` 等死代码、复用核心 `djot--escaped-p` / `djot--lm-body-start`、补齐 6 份测试直接 `require`，并拆解 16 组 P2 长函数，同步刷新 [docs/architecture.md](architecture.md#L439-L440) 的 `djot-mode.el` 行号链接；`djot.el` / `djot-html.el` / `djot-incremental.el` 零改动；全 15 文件逐文件隔离严格编译零警告，本地 `Emacs 32.0.50` 下 `python -B test/ci.py --scope mode` 全通过（`163/163` `.el`/`.elc` 模式测试、`3/3` `.el`/`.elc` 不变量、5,520 步 Font Lock 回放、`checkdoc`/80 列、35 项文档单测、3,376 个链接、打包安装与 275 文件 LF）；`Emacs 30.1`/`30.2`/`31.1` 与远程 CI 留待 `R1.6`。
- [x] **R1.5c 批次 C：6 份主模式测试拆细归位与文档行号同步**（2027-01-02 本地验收，基于 `bd31fb7`）：按“只拆不减、100% 保留断言”原则完成 6 份 `test/djot-mode*-tests.el` 拆细与跨层归位（`163 → 238` 项：`mode-tests` 42、`font-lock-tests` 39、`outline-tests` 34、`nav-tests` 51、`edit-tests` 25、`blocks-tests` 47，0 重名），`should*` 断言计数 `2,392 → 2,388`（仅将 5 处静态清理断言合并进 1 处 `djot-mode-test--check-cleanup` + 14 项钩子循环清理检查，净减 4 处，其余 100% 守恒），原样保留 `djot-mode-test-font-lock-replay`；生产代码零修改；同步刷新 [docs/architecture.md](architecture.md)（122 处）与 [test/corpus/README.md](../test/corpus/README.md)（2 处）指向 `djot-mode*` 及测试文件的 `#L` 行号锚点（126/126 精确命中目标定义）；全 15 文件逐文件隔离严格编译零警告，本地 `Emacs 32.0.50` 下 `python -B test/ci.py --scope mode` 全通过（`238/238` `.el`/`.elc` 模式测试、`3/3` `.el`/`.elc` 不变量、5,520 步 Font Lock 回放、`checkdoc`/80 列、35 项文档单测、3,377 个本地链接、打包安装与 275 文件 LF）；`Emacs 30.1`/`30.2`/`31.1` 与远程 CI 留待 `R1.6`。
- [x] **R1.6 整体收口验收**（2027-01-02 完成，基于 `de145b9`）：全 15 个核心/主模式与测试文件逐文件隔离严格编译全部通过（0 警告、0 残留 `.elc`）；核心三模块自 `55cb6b9` 起零改动（无需补跑 `compare_rev.py`）；本地 `Emacs 32.0.50` 下 `python -B test/ci.py --full`（53.3s，12 并发）全通过，含严格字节编译、`snapshot` / `links`、35 项文档单测（跳过 2 项 Lean 检查）、15 项 FV 变异单测、3 分片 FV 变异集成（跳过 1 项 Lean 控件）、39 项 Python 单测、3,377 个本地链接（`check_docs.py` 0 错误）、`Lisp style`（`checkdoc` + 80 列）、打包安装、`.el` / `.elc` 双轨 ERT（各 `697/697`，含模式测试 `238/238`）、10 项 FV 扩展校验、40,366 块源码路径、5,520 步 Font Lock 回放、`depth`、`edits` 与 275 文件 LF；`test_inventory.py` 与 `git diff --check` 通过；推送 `de145b9` 后远程 GitHub Actions CI（`#66`，`1m 47s`）三组矩阵 `test (30.1)`（`1m 27s`）、`test (30.2)`（`1m 37s`）、`test (31.1)`（`1m 33s`）全部通过。

### R1.5 执行台账（基于 `55cb6b9`，供压缩后直接实施）

#### 1. 跨波硬约束与兼容陷阱（全阶段禁止违反）
1. **单参 `defvar` 跨 `.elc` 陷阱**：`djot-mode-blocks.el:18` 与 `djot-mode.el:491` 各自保留 1 参 `(defvar treesit-auto-install-grammar)`（单参 `defvar` 不写入 `.elc` 字节码，迁往 `base` 会在 Emacs 30.1/30.2 上退化为词法绑定导致编译与弹窗抑制失效）。
2. **`djot--table-parse-line` 缩窄约束**：`djot-mode-blocks.el:1591-1596` 的加宽 CRLF 检查**不得**改用不加宽的 `djot--logical-eol`（`djot--table-goto-cell` 会在缩窄 CRLF 表格中调用它）。
3. **`djot--block-body-beg` 缩窄契约**：保留 `djot--block-body-beg` 在窄代码块内的既有行为（`test/djot-mode-tests.el:1106-1114`），不强行无条件 `widen`；由先加宽扫 `path` 的调用侧（`A-L1-2`）在 `widen` 内调用。
4. **Emacs 30.1 未脱离克隆会话保留**：`djot--blocks-detach-clone` 与 `djot--blocks-cleanup` 必须按 `(eq (djot--src-session-source s) (current-buffer))` 保留本缓冲会话与 `kept-ovs`（兼容 `make-indirect-buffer(..., t)` 延迟脱离场景）。
5. **L4 `djot--mode-cleanup` 析构顺序**：必须严格保持 `owned` 快照 → `(djot--image-apply-state nil)` → `(setq djot--mode-owner nil)` → 共享文本状态交接或清零 → `(djot--markup-apply-state nil)` → `(djot-incremental-mode -1)` 最后（`markup` 清理仍需查询 `djot-source-path-at-point`）。
6. **`djot--skip-string-quote-prefix` 与 `had-pending` 契约**：新增 L0 `djot--skip-string-quote-prefix` 必须支持**部分跳过**（遇首个缺失 `>` 即停并返回到达位置而非 `nil`，保留 `djot--fill-strip-prefix` 懒惰续行 `>notquote` 语义）；`djot--detach-cloned-locals` 必须在清空外部 marker **前**以 `(and (markerp m) (marker-position m))` 计算 `had-pending`（避开复用空 marker 假阳性）。

#### 2. 批次 A（`R1.5a`）：P0 缺陷逐层清单（按 `L0 → L1 → L2a ∥ L2b → L3 → L4`）
- **L0 `djot-mode-base.el`（2 项）**：
  - `A-L0-1` `djot--container-attr-steps`（`djot-mode-base.el:353-355`）：`'footnote-definition` 改用 `(djot--block-body-beg item)` 定位 `[^1]:` 算 `ibeg`，修复缩进/带属性脚注续行最小缩进（解决注释包裹仅缩 3 格破坏语法及 `djot--block-body-beg` 跳过缩进续行属性问题）。
  - `A-L0-2` 内部调用缺 `(case-fold-search nil)`：`djot--link-close-delim-pos`（`djot-mode-base.el:514`）、`djot--edit-parser`（`djot-mode-base.el:667`）、`djot--navigation-unused-notes`（`djot-mode-base.el:671`）统一绑定，防止默认 `case-fold-search t` 下 `[a-zA-Z]` 误匹配 Unicode 折叠字符 `ſ`/`K`。
- **L1 `djot-mode-outline.el`（4 项）**：
  - `A-L1-1` `djot--separate-heading-p`（`djot-mode-outline.el:859-869`）：外包 `(save-match-data (let ((case-fold-search nil)) ...))`。
  - `A-L1-2` `djot--fold-block-target`（`djot-mode-outline.el:504`）与 `djot--fold-global-blocks`（`djot-mode-outline.el:596-607`）：在 `(save-restriction (widen) ...)` 内调用 `djot--block-body-beg`（保留 `djot--fold-trim-end`、`line-end-position` 与 `djot--fold-make` 在缩窄态），消除缩窄折叠错位与 `djot-narrow-to-subtree` 下反复重建索引。
  - `A-L1-3` `djot-insert-heading-respect-content`（`djot-mode-outline.el:1231-1258, 1328-1358`）：先执行 `(atomic-change-group (save-excursion ...))` 完成插入，成功后再执行改造后的 `djot--fold-prepare-insert (ins-beg ins-end limit)`（以 `(overlays-in ins-beg (min (point-max) (1+ ins-end)))` 判定伸缩或清除）、重置 `djot--fold-global-state` 并 `(goto-char target)`，防 `text-read-only` 失败破坏折叠/状态/光标。
  - `A-L1-4` `djot--move-subtree` 与状态边界：`djot-mode-outline.el:986-990` 的 `atomic-change-group` 内包 `save-excursion` 防 `text-read-only` 光标滞留 `a-beg`；`djot--fold-isearch-open`（`djot-mode-outline.el:246-248`）在 `overlay-buffer` 重置 `djot--fold-global-state nil`；`djot--imenu-refresh-if-active`（`djot-mode-outline.el:125`）补 `(> imenu-max-item-length 0)`。
- **L2a `djot-mode-nav.el`（5 项）**：
  - `A-L2a-1` `case-fold-search nil`：`djot--autolink-trailing-attrs`（`djot-mode-nav.el:51`，兼补 `save-match-data`）、`djot--link-extract-suffix`（`djot-mode-nav.el:73`，同时保护 L4 `djot--image-extract-target`）、`djot--xref-identifier-from-node`（`djot-mode-nav.el:829`）。
  - `A-L2a-2` 原始 `%` 编码显式锚点：`djot--xref-lookup-name`（`djot-mode-nav.el:1199`）改 `(if (eq kind 'anchor) ...)`，`djot--xref-references`（`djot-mode-nav.el:657`）改 `(when (and (eq mode 'anchor) (not (eq kind 'anchor))) ...)`，修复 `[a](#a%20b)`（`kind = 'inline`）的 `M-.` 跳不到 `{id="a%20b"}` 与 `M-?` 漏匹配 `[b](#a%2520b)`。
  - `A-L2a-3` 内联图片 `#fragment` 误判：`djot--xref-identifier-from-node`（`djot-mode-nav.el:827, 853`）与 `djot--xref-inline-name`（`djot-mode-nav.el:639`）为图片目标标 `'image-inline`，在 `djot--xref-ref-mode`（`djot-mode-nav.el:596` 前）映射为 `(cons 'url identifier)`，阻止 `![pic](#Sec)` 误按标题锚点解析。
  - `A-L2a-4` `djot--completion-at-point` 缩窄越界（`djot-mode-nav.el:1661, 1687-1689`）：在 `(widen)` 前捕获 `pmin = (point-min)`，用 `(<= pmin (car open))` 替代无效的 `(<= (point-min) (car open))`，防止截断代码围栏返回 `start < pmin` 抛 `args-out-of-range`。
  - `A-L2a-5` `match-data` 保护：`djot--eldoc-trim`（`djot-mode-nav.el:1407`）、`djot--xref-summary`（`djot-mode-nav.el:746`）与 `djot--xref-resolve-file`（`djot-mode-nav.el:771-791` 覆盖 `L779 string-trim`）包 `save-match-data`。
- **L2b `djot-mode-blocks.el`（13 项，与 L2a 零冲突并行）**：
  - `A-L2b-1` `djot--fill-protect-spans`（`djot-mode-blocks.el:219`）：调 `djot--push-inlines` 补 `(let ((case-fold-search nil)) ...)`。
  - `A-L2b-2` `djot--fill-close-paren` / `djot--fill-close-bracket`（`djot-mode-blocks.el:120-146`）：删掉忽略反引号的手写扫描，改用尾字符 `?\)/?\]` O(1) 快筛 + `djot--inline-pairs` 回退（或复用 L0 公共后缀定位）。
  - `A-L2b-3` `djot--fill-split-hardbreaks`（`djot-mode-blocks.el:97-118, 439-441, 467-478`）：改为先对拼接段落算出受保护行内区间，再按区间外位置切分硬换行，并补全无尾随 LF 的 EOF 硬换行（`"text \\"` / `"text \\\t"`）。
  - `A-L2b-4` `djot--fill-protect-spans`（`djot-mode-blocks.el:179-181, 196-197, 208-209`）：含 `\\[ \t]*\r?\n` 时保留 `orig` 原样（不把 `foo\\\nbar` 改成字面 `\\`），属性多空格跨行折叠 `[ \t]*\r?\n[ \t]*` 为单空格或原样保留。
  - `A-L2b-5` `djot--fill-segment`（`djot-mode-blocks.el:297-299`）：占位符 `propertize` 补 `'rear-nonsticky t`，修换行拼接处 `insert-and-inherit` 把分隔空格吞进 `djot--fill-id` 的缺陷。
  - `A-L2b-6` `djot--fill-replace`（`djot-mode-blocks.el:369-392`）：`atomic-change-group` 后补 `(djot--fold-reveal-range beg (+ beg (length new-text)))`。
  - `A-L2b-7` `djot--list-path-scan`（`djot-mode-blocks.el:509-519`）：独立记录 `item-qdepth`（仅命中 `list-item` 时快照外层 `qdepth`），禁止把列表项内部的 `blockquote` 计入 `qdepth`。
  - `A-L2b-8` `djot--innermost-list-context`（`djot-mode-blocks.el:486-536`）：`djot--list-path-scan` 在 `code`/`code-block`/`raw-*` 被屏蔽时返回 `'blocked`；碰到 `'blocked` 立即终止，且仅在尾随空白时执行 `alt` 回退。
  - `A-L2b-9` `djot-dedent-item`（`djot-mode-blocks.el:802, 821-822`）：删掉过期整数 `orig-bol` 与错跳逻辑，只保留 `pt-mark`。
  - `A-L2b-10` `djot--shift-list-continuation`（`djot-mode-blocks.el:1158`）与 `djot--renumber-list-from`（`djot-mode-blocks.el:1185-1199`）：下限改 `(- w (1+ item-col))` 保住最小 1 空格续行；缩窄态含 `sync` 时同步校验对应兄弟项完整 `djot--list-item-line-bounds` 在 `lower..upper` 内。
  - `A-L2b-11` `djot-edit-code-block`（`djot-mode-blocks.el:2526`）与 `djot--src-edit-replace`（`djot-mode-blocks.el:2589-2591`）：`:close-len` 按 `(skip-chars-forward (char-to-string fence-char) close-end)` 仅计围栏字符，不计闭合围栏尾随空白。
  - `A-L2b-12` `djot--src-edit-replace`（`djot-mode-blocks.el:2592-2594`）：开围栏加宽 `(goto-char open)` 改 `(goto-char (1+ open))`，防拉动前相邻会话 `:body-end`（`insertion-type t`）。
  - `A-L2b-13` `djot--src-edit-setup-buffer`（`djot-mode-blocks.el:2441-2442`）与 `djot--src-edit-detach-clone`（`djot-mode-blocks.el:2244-2251`）：补齐 `clone-buffer-hook` 注册与卸载。
- **L3 `djot-mode-edit.el`（7 项）**：
  - `A-L3-1` 直接 `require`：`djot-mode-edit.el:14-18` 补齐 `(require 'xref)`（`L1072` 直接调用 `xref-push-marker-stack`）。
  - `A-L3-2` `djot--collect-numeric-footnotes`（`djot-mode-edit.el:1172-1231`）：① `on-def` 补 `(not (eq table 'heading))` 与 `(< (1+ pos) (length src))` / `(eq (aref src pos) ?\[)` 防文末空标题 `#` 越界崩溃；② 全函数外层包 `(save-excursion (save-restriction (widen) (let ((case-fold-search nil)) ...)))` 修复缩窄态 Pass 2 与未用脚注 IR 误改 `[^20]:`。
  - `A-L3-3` `djot--container-prefix-end`（`djot-mode-edit.el:285-320`）与 `djot--template-container-info`（`djot-mode-edit.el:1358-1380`）：传入完整物理行 `bol..eol` + `limit`，在完整行上按 `djot--thematic-break-p` 拦截 `- - - ` / `- - -` / `- >foo`，并在 `[^1]: >` / `- >` 末尾裸 `>` 设 `need-space = t` 与前缀补 `" "`。
  - `A-L3-4` `djot--insert-quote-template`（`djot-mode-edit.el:1676-1681`）：无 `trail-nl` 且后接 `next-nonblank` 时 `L1680` 改 `(concat nl blank)`（去掉多余 `nl` 防劈裂外层引用块）。
  - `A-L3-5` `djot--insert-comment-template` 与 `djot--comment-chunk-hits-div-closer-p`（`djot-mode-edit.el:1779-1799, 1854-1916`）：① `container` 过滤 `(< (plist-get entry :beg) beg)`；② 遇 `blockquote`/`footnote-definition` 屏障重置 `min-div`；③ `div` 使用 `(djot--block-body-beg entry)` 兼容前置属性；④ 删去 `inner` 计数直接检测 `djot--div-closer-colons >= min-div`；⑤ 统一空行与尾块冲刷的 `(and in-heading first-chunk)` 判断。
  - `A-L3-6` `djot--strip-attr-key` 与 `djot--strip-attr-group-key`（`djot-mode-edit.el:700-789`）：改用 `djot--inline-attr-start-p` + `djot--parse-attrs-at` 替代手写 `{...}` 扫描；`.class`/`#id`/裸值停点同时识别 `%` 与空白。
  - `A-L3-7` `djot--inline-node-at`（`djot-mode-edit.el:79-87`）与 `djot--unwrap-inline-node`（`djot-mode-edit.el:123`）：校验 `(< pos (point-max))` 后在 `(save-restriction (widen) ...)` 内查 `djot-source-path-at-point`，命中节点定界符越出缩窄范围时抛 `user-error`，防缩窄在代码块内解包 `*hello*`。
- **L4 `djot-mode.el`（6 项）**：
  - `A-L4-1` `djot--image-block-targets`（`djot-mode.el:1551`）与 `djot--image-doc-target`（`djot-mode.el:1601-1607`）：`:on-def` 改 `(unless (eq table 'heading) ...)`，且在 `doc-cell` 跨块缓存 `'fallback` 的 `djot--image-doc-targets` 结果（消除 O(K·N) 复扫）。
  - `A-L4-2` `djot--image-prior-brace-p`（`djot-mode.el:1616-1622`）：将 `(search-backward "{" floor t)` 移入 `(save-restriction (widen) ...)` 内。
  - `A-L4-3` `djot--detach-cloned-locals`（`djot-mode.el:2342-2352`）：在清空外部 pending marker **前**用 `(and (markerp m) (marker-position m))` 判定 `had-pending`。
  - `A-L4-4` `djot--markup-restore-revealed` / `djot--markup-reveal-update` / `djot--markup-apply-state`（`djot-mode.el:973-1012, 1052-1055, 1132-1150`）：在 `restore-revealed` 触发重绘前先清旧 revealed state，调用方仅在 `same-tick` 分支清理状态，防止非 JIT 同步重绘刚记下的展开区间被擦除。
  - `A-L4-5` `djot--font-lock-match`（`djot-mode.el:1314-1322`）：局部过期 tick 重绘重叠 `mbeg..mend` 时无论 `pt-in-old` 均先清 state 并调 `djot--font-lock-flush-outside`，防止丢失多行父节点内层展开标记。
  - `A-L4-6` `djot--font-lock-paint-lines`（`djot-mode.el:319-321`）：改用部分跳过 `(car (djot--skip-quote-prefix bol eol qdepth t))`，修复懒惰嵌套引用（`> > > a\n> b\n`）覆盖外层 `>` 的 `djot-markup` 面。

#### 3. 批次 B（`R1.5b`）：P1 架构收口、符号归位与 P2 长函数拆解
- **统一生命周期三元组**：
  - L1 `djot-mode-outline.el`：`djot--outline-{setup,detach-clone,cleanup}`（接管 `imenu`/`outline`/`which-func`/`add-log` 钩子与局部设置、`djot--outline-index`/`djot--fold-target-memo`/`djot--fold-global-state`/`djot-fold` 覆盖层；前置将 `djot--remove-invisibility-spec` 下沉至 L0 `base`）。
  - L2a `djot-mode-nav.el`：`djot--nav-{setup,detach-clone,cleanup}`（接管 `eldoc`/`capf`/`xref` 钩子与 `djot--defs-cache`/`djot--lint-report`；另可选显式 `(require 'button)`）。
  - L2b `djot-mode-blocks.el`：`djot--blocks-{setup,detach-clone,cleanup}`（接管 `paragraph-*`/`fill`/`indent` 与 `djot--src-edit-sessions`/overlays/`djot--table-context-memo`；严守跨波约束 #4；`djot--paragraph-{start,separate}-re` 留在 `blocks` 零跨层导出）。
  - L3 `djot-mode-edit.el`：保持 0 `defvar-local` 无状态，无需 `detach-clone`/`cleanup`。
  - L4 `djot-mode.el`：消除全部下层私有槽穿透、`imenu`/`outline`/`xref` 传递依赖，并移出 3 个 forward `defvar`（`add-log-current-defun-function` & `which-func-functions` → L1，`eldoc-documentation-functions` → L2a；L4 仅留 `treesit-auto-install-grammar`、`font-lock-{beg,end}` 与 5 个 `comment-*`）；`djot--mode-cleanup` 合并非交接清理至 `djot--markup-set-bounds-on`。
- **跨层符号迁移总表**：
  - `base` → `mode`：`djot--mode-owner`、`djot--code-fontify-cache`、`djot--fontify-buffers`（L4 新增 `djot--fontify-mode-failed-p` 在 `djot--font-lock-code-block` 提取正文前过滤 `'failed`）、`djot--current-block` / `djot-mark-block` / `djot-narrow-to-block`。
  - `base` → `nav`：`djot--anchor-lookup`、`djot--anchor-frag-matches-p`、`djot--buffer-has-footnote-ref-p`。
  - `base` → `edit`：`djot--active-region-bounds`。
  - 迁入/新增 `base`：`djot--strip-attr-quote-cont`（`nav:862`）、`djot--line-inside-restriction-p`（`blocks:1485`）、`djot--xref-event-url`（`nav:607`）、`djot--remove-invisibility-spec`（`mode:772`）、新增 `djot--code-block-mode-ready-p`（5L，保留 `djot--ts-mode-ready-p`）与 `djot--skip-string-quote-prefix`（~10L，部分跳过版）；`base` 内将 `djot--code-block-language-names` & `djot--ts-mode-ready-p` 移入 `Code block mode resolution` 节，对齐 `djot--block-attr-cont-p` / `djot--block-body-beg` 使用 `djot--logical-eol`。
  - `mode` → `edit`：`djot--uncomment-region`、`djot--comment-region`（配 `(declare-function comment-region-default "newcomment" (beg end &optional arg))` 保持 `newcomment` 懒加载）。
  - `mode` → `outline`：从 `djot-meta-return`（91L）抽出的 `djot--insert-sibling-heading`（~55L）；`outline` 内 `djot--heading-block-beg` 前移至 S1。
- **删冗余、去死代码、复核心、补测试 `require`**：
  - 删除 `blocks`（6 处：`L1040,1070,1861,1896,2623,2710`）与 `edit`（1 处：`L1069`）共 7 处冗余 `djot--fold-global-state` 写入；
  - 删除 `djot--quote-cont-prefix`（及 `test/djot-mode-tests.el:931` 孤立断言）并将 `djot--quote-prefix-string` 折叠为 ~20L `djot--quote-blank-prefix`；
  - 清理死代码与杂项：`djot--ts-mode-name-p` 永真后缀、`djot--fill-protect-spans` 死 `'autolink`、`djot--font-lock-face` 3 个不可达分支、`djot--image-notify-peers` 未用 `(beg end)`、`djot--insert-list-item-line` 重复 `marker`/`lm` 与 `wrong-number-of-arguments` 绕过、`djot--fill-paragraph` O(N) EOF CRLF 字符串复制改 `search-backward`、`djot--record-shadowed-gap`（`edit:1149`）补 `djot--thematic-break-p`、`djot-insert-footnote`（`edit:1037`）缩窄空行后接缩进行保护、`djot--lint-add-ids`（`nav:1734`）补非空守卫、`djot--attrs-span-raw-id`（`nav:903`）支持后续 `{id=""}` 清空、删 `djot--paragraph-attr-id`（`nav:962`）冗余 `heads` 复查；
  - 用核心 `djot--escaped-p` 替换 4 处反斜杠计数（`blocks:87, 1738`、`edit:199`、`nav:1513`）；用 `djot--lm-body-start` 替换 2 处 `(aref lm 5)`（`base:270`、`edit:311`）；6 份 `test/djot-mode*-tests.el` 补齐直接 `(require 'cl-lib)` / `(require 'ert)` / `imenu` / `xref` / `subr-x`（删 `djot-mode-tests.el:9` 未用 `(require 'outline)`）。
- **16 组高收益 P2 长函数拆解（其余单遍内聚函数保持不动）**：
  - `base`：`djot--wrap-anchor-observers`（156L → 类型常量表 + `cl-defstruct` 队列 + 3 辅助）、`djot--attr-hint-at-p`（74L 零分配公共扫描）、`djot--parse-local-target`（64L 抽 `djot--strip-file-url`）。
  - `outline`：`djot-insert-heading-respect-content`（67L 抽共享插入尾段）、`djot--subtree-swap-plan`（69L 抽 `djot--subtree-swap-indices`）。
  - `nav`：`djot--lint-collect`（101L）与 `djot--xref-references`（88L，共享 20L `image-alt`/`autolink-pairs` 过滤辅助）、`djot--xref-identifier-from-node`（68L 合并双份 `:on-inline`/`:on-ref`）、`djot--explicit-anchor-at-point`（67L 抽 `djot--block-explicit-anchor`）、`djot--completion-at-point`（64L 抽 `djot--capf-inline-context`）。
  - `blocks`：`djot--insert-list-item-line`（100L）与 `djot--move-item`（98L，抽 `djot--item-visible-bounds` 合并 4 处缩窄检查 + `djot--move-item-renumber-spec`）、`djot--fill-paragraph`（89L 抽 `target`/`line-ending`）、`djot--fill-protect-spans`（86L 抽 `merge-spans`/`nbsp-spans`）、`djot-dedent-item`（75L 抽 `djot--list-item-min-indent`）、`djot-edit-code-block`（101L 抽 `cursor-offset`/`start`）、`djot--src-edit-replace`（78L 抽 `djot--src-edit-sync-ticks`）。
  - `edit`：`djot--insert-comment-template`（130L 抽 `wrap-context`/`wrap-multiline`）、`djot--collect-numeric-footnotes`（97L 抽 `inactive-footnote-refs`）、`djot--insert-quote-template`（88L）/ `djot--insert-fenced-template`（83L）/ `table-template`（共享 `djot--template-lead-context` 与 `djot--strip-template-line-prefix`）、`djot--toggle-inline`（76L 抽 `toggle-inline-region`）、`djot-insert-link`（67L 抽 4L `check-link-text`）。
  - `mode`：`djot--markup-reveal-update`（67L）与 `djot--markup-apply-state`（62L，共享 `has-revealed-p`/`install-revealed`）、`djot--font-lock-code-block`（69L 抽 `paint-code-block-runs`）、`djot--image-collect-rows`（70L 抽 `collect-incremental`）、`djot--image-refresh-range`（65L 抽 `reuse-overlay`）、`djot-meta-return`（91L 迁出 `djot--insert-sibling-heading`）。

#### 4. 批次 C（`R1.5c`）：6 份测试文件拆分与归位台账（100% 保留断言）
- `test/djot-mode-tests.el`：拆分 `ra1-prefix`/`ra1-cross`/`ra1-audit`（391L）、`ra8`（641L）与 3 个混合测试（`interactive-usability-guards`、`provisional-damage-and-lazy-images`、`hmeta-indirect-sync-and-fast-filters`），提取局部辅助 `djot-mt--with-image-dir`；跨层用例分别归位至 `nav-tests`（跨文件 `#fn`/编码/`lint-report-clone`）、`edit-tests`（`comment-region-guards`/空模板/行内空行守卫）、`blocks-tests`（表格头分隔守卫/`src-edit-clone-lighter`）、`font-lock-tests`（`auto-reveal-off`）与 `outline-tests`（CRLF 空折行），并补全 `L1857-1873` 钩子移除断言。
- `test/djot-mode-font-lock-tests.el`：保留 `djot-mode-test-font-lock-replay` 名称及 0 参签名；将 3 份 RA.2 测试（171L + 136L + 386L）拆为 10 个主题测试 + 1 合并；将 `block-comments`（L148-188）3 项非着色用例分别归位到 `blocks-tests`、`nav-tests`、`outline-tests`；`markup-reveal-shared-text` 尾部归入折叠/引用块测试。
- `test/djot-mode-outline-tests.el`：将 2 份 RA.3 测试（208L + 318L）拆为 7 个主题测试，并将 `djot-edit-code-block` 折叠揭示测试（`L1445-1466`）归位至 `blocks-tests`。
- `test/djot-mode-nav-tests.el`：将 2 份 RA.4 测试（291L + 339L）拆为 10 个主题测试 + 归位 2 处细小跨层断言（`djot--block-body-beg` → `mode-tests`，`djot--format-link` → `edit-tests`），并把 `navigation-overrides-and-readonly-prompts`（121L）与 `autolink-clone-and-command-edges`（135L）中编辑/块/克隆用例归位到 `edit-tests` / `blocks-tests` / `mode-tests`。
- `test/djot-mode-blocks-tests.el`：将 `ra6-audit-fixes`（272L）拆为 6 个新测试 + 3 项合并归位，将 `ra7-table-and-src-edit-audit-fixes`（476L）拆为 6 个主题测试；12 个独立表格/专编测试保持原样。
- `test/djot-mode-edit-tests.el`：将 `ra5` 两份巨型测试（300L + 358L）拆为 5 + 5 个主题测试，并将 `attributed-blocks-and-escaped-footnotes`（69L）与 `link-edit-at-point-hooks-and-memos`（69L）中的导航/折叠/钩子/表格记忆用例分别归位至 `nav-tests`、`outline-tests`、`mode-tests`、`blocks-tests`。
- **链接同步**：同步刷新 [docs/architecture.md](architecture.md) 与 [test/corpus/README.md](../test/corpus/README.md) 指向上述源码及 6 份测试文件的 `#L` 行号锚点（确保 `python -B test/check_docs.py` 0 错误）。

## R2 文档、源码引用与公开说明总整理

- [x] **核对并同步全仓公开文档、源码行号引用与测试计数**（2027-01-02 完成，基于 `6152d6b`）：

  - **公开与导航文档**：更新 [README.md](../README.md) 与 [CHANGELOG.md](../CHANGELOG.md)，同步 9 模块源码布局与 6 份模式测试加载命令，补齐 `C-c C-l` 原地改写/剥离、非标题显式 `{#id}` 与 `#fn<N>`/`#fnref<N>` 锚点接入（`C-c C-o`、`xref`、Eldoc、CAPF、`C-c C-l` 与 `[#name]` 命名空间隔离）、`djot-src-edit-mode` 键表、`djot-structure-template-alist` 定制入口、表格插行/插列方向与独立移动命令、`djot--fontify-buffers` 失败缓存说明，以及当前 `697` 项 ERT / `97` 项 Python 单测计数；同步更新 [test/README.md](../test/README.md)、[bench/README.md](../bench/README.md) 与 [docs/history/README.md](history/README.md)。
  - **轻量模块契约与技术文档 `#L` 同步**：在 [docs/architecture.md](architecture.md#模块分层与依赖图) 刷新 6 模块行数、补充全 6 层“局部状态/生命周期三元组”契约简表与 R1.5 六项跨模块硬不变量，同步刷新 [docs/architecture.md](architecture.md)（26 处非主模式锚点）、[docs/reading-djot.md](reading-djot.md)（52 处锚点，并修正 `L162` 4 元组 `(nth 3 ev)` 示例并在 Emacs 中实测全部 14 段示例）、[docs/formal-verification.md](formal-verification.md)（30 处）、[docs/complexity.md](complexity.md)（1 处）、[docs/fv-candidates.md](fv-candidates.md)（21 处）与 [docs/fv-mutations.md](fv-mutations.md)（8 处）共 283 处本地 `.el` `#L` 锚点（0 失配）。
  - **验证**：`python -B spec/snapshot.py`、`python -B spec/links.py`、`python -B test/check_docs.py`（108 份 Markdown 共 3,378 个本地链接，0 错误）、`python -B -m unittest discover -s test -p "test_inventory.py"` 与 `python -B test/ci.py --scope docs`（2.3s，含 35 项文档单测/2 skipped 与 275 文件 LF）全部通过。

## R3 元数据、打包与静态体检

- [x] **核对全包元信息、自动加载、静态规则与打包安装**（2027-01-02 本地验收，基于 `b0f8b8e`）：

  - **包头、许可与模块契约**：[LICENSE](../LICENSE) 与全部 9 份运行时模块版权年份统一为 `2026-2027`，SPDX 空行风格一致；核对 [djot.el](../djot.el) 包头字段（`Version 0.2.0`、`Package-Requires ((emacs "30.1"))`、`Keywords`、`URL`）并为 `defgroup djot` 补齐 `:prefix "djot-"`；为 6 份 `djot-mode*.el` 的 `;;; Commentary:` 补充与[模块分层与依赖图](architecture.md#模块分层与依赖图)对齐的模块契约摘要，并同步刷新 [docs/architecture.md](architecture.md) 与 [docs/reading-djot.md](reading-djot.md) 行号锚点及 Mermaid 行数。
  - **公开接口、定制项与静态体检**：逐项复核 15 处 `;;;###autoload`、全部 15 个显式 `defcustom` 的 `:type` widget 匹配与 `:group 'djot`、核心 9 模块 `checkdoc`（`checkdoc-verb-check-experimental-flag t`）零警告、全仓 Lisp 80 列、17 份源码/测试文件逐文件隔离严格字节编译零警告；统一 `djot-parser-create` 与 `djot-parse` 非字符串入参错误信号为 `(wrong-type-argument stringp ARG)`（与 `djot-parser-next` 一致），在 [test/djot-tests.el](../test/djot-tests.el) 新增 `djot-test-parser-non-string-errors` 并清理 `djot-test-public-entry-points` 重复项（总 ERT `698` 项）。
  - **打包与 `.nosearch` 评估**：加强 [test/djot-package.el](../test/djot-package.el) 对 `djot.el` 摘要/`:url`/`:keywords`/`:maintainer` 与安装态 autoload 错参信号的核验，并通过 [test/release.py](../test/release.py) 离线 tar 安装与按需加载检查（`Emacs 32.0.50 verified djot-0.2.0`）；核查 Emacs 源码（`loaddefs-gen.el`、`bytecomp.el`、`package.el`）证实 `loaddefs-generate` 本身不递归子目录，而 `byte-recompile-directory` 与 `package--native-compile-async` 均忽略 `.nosearch`（`.nosearch` 仅影响 `normal-top-level-add-subdirs-to-load-path`），故**不**在 `test/`、`bench/` 放置无效 `.nosearch`，维持 [README.md](../README.md) 推荐的 `test/release.py` tar 安装路径。
  - **验证与未验证范围**：`python -B test/ci.py`（42.8s，12 并发）全部通过，含严格字节编译、35 项文档单测（2 skipped）、15 项 FV 变异单测、39 项 Python 单测、3,379 个本地链接、`Lisp style`（`checkdoc` + 80 列）、打包安装、`.el`/`.elc` 双轨 ERT 各 `698/698`（核心 381、模式 238、不变量 27、FV 52）、40,366 块源码路径、5,520 步 Font Lock 回放、`depth`、`edits` 与 275 文件 LF；`python -B test/corpus/compare_rev.py HEAD` 对照 `b0f8b8e` 的 11,573 份输入事件与 HTML 零差异；`Emacs 30.1`（传统 GC）、Lean 4.22.0 / 78 项 FV8 变异与远程 GitHub Actions CI 留待 `R4`。

## R4 全量验收、传统 GC 基线与形式化终检

- [x] **完成离线扩展验收、传统 GC 复测、Lean/FV8 复核与远程 CI 核对**（2027-01-02 完成，基于 `e45ff45`）：

  - **离线扩展验收**：在 `Emacs 30.1`（`45.5s`）与 `Emacs 32.0.50`（`42.9s`）分别通过 `python -B test/ci.py --full`，含严格编译、`.el`/`.elc` 双轨 ERT 各 `698/698`、全部 10 组 `-check-full` 扩展 FV 校验、3,387 个本地链接、打包安装、40,366 块源码路径、5,520 步 Font Lock 回放与 275 文件 LF 检查。
  - **传统 GC 基线复测**：修复 [bench/bench-research.el](../bench/bench-research.el) 控制标题改用首行 `#` ↔ `##` 触发全文重建（兼容单行顶层标题局部更新，同步 [bench/README.md](../bench/README.md)）；在 `Emacs 30.1` 经典 GC 下独占复测 [bench-scaling.el](../bench/bench-scaling.el) 与 [bench-research.el](../bench/bench-research.el)（合成矩阵与 [syntax.md](../spec/djot/doc/syntax.md) `--table-at 13505`），确认 `allocation counters available` 与 `Timed GCs: 0`，代表性基线数据为 `syntax.md`：`djot-parse` 1.7140 ms / 6,693 cons、`djot-render-html` 2.1210 ms / 9,519 cons、`refresh` 2.5840 ms / 8,016 cons、`table/fused` 0.2040 ms vs `separate` 0.3040 ms；合成宽表 `table/fused` 6.4205 ms vs `separate` 9.8927 ms；`mixed/refresh` 5.0100 ms / 25,798 cons。
  - **Lean 4.22.0 与 FV8 终检**：本地 Lean 4.22.0 `-DwarningAsError=true` 零警告通过全部 3 份证明文件（[AttrCache.lean](../test/lean/AttrCache.lean)、[Inline.lean](../test/lean/Inline.lean)、[IntervalIndex.lean](../test/lean/IntervalIndex.lean)，仅依赖标准公理）；`DJOT_FV8_TEST_LEAN=1` 运行 `test_fv*.py` 共 `40/40` 通过（0 skipped，确认向量一致）；全量 78 项 FV8 变异（Emacs 30.1 `.elc` 68 项 + Lean 4.22.0 10 项）`75 Killed`、`3 Equivalent`、`0 Survived`（`auditable: true`）。
  - **远程 GitHub Actions CI**：推送 `e45ff45` 后运行 `#67`（总耗时 `2m 30s`）三组矩阵 `test (30.1)`（`1m 50s`）、`test (30.2)`（`1m 56s`）、`test (31.1)`（`2m 26s`）全部通过。

## R5 工作区清理与发布收尾

- [x] **收尾版本元数据与发布说明**（2027-01-02 完成）：

  - **工作区与历史清理**：按维护者决定移除全部 7 个历史 worktree 与本地分支（含 `codex/event-vector`、`codex/djot-carbon`、`codex/quality-audit-5*`、`ra4`、`ra5`），同步移除 [AGENTS.md](../AGENTS.md) 中的保留条款；仅清理 `scratch/` 下 117 个 `ci-*` / `compare-rev-*` 临时目录，保留工具、语料与研究资料。
  - **版本升级与更新日志**：包版本由 `0.2.0` 升至 `0.3.0`（同步 [djot.el](../djot.el#L7)、[spec/versions.json](../spec/versions.json#L2)、[spec/README.md](../spec/README.md#L10) 与 [README.md](../README.md#L24)）；采用分节结构整理 [CHANGELOG.md](../CHANGELOG.md)，在新增的 `0.3.0` 正式节中完整记录破坏性变更（4 元组 `start`、3 元组 `footnote-ref`、统一 `djot-render-html`、非字符串/非游标错参异常、`djot-incremental-mode` 去 lighter 与 6 文件拆分）、第四/五/六轮用户可见修复与源码/包安装升级提示，并保留精炼准确的 `0.2.0` 历史基线节。
  - **打包验证与打标**：构建并通过 [test/djot-package.el](../test/djot-package.el) 安装校验 `scratch/release/djot-0.3.0.tar`（SHA-256 `eb95fcd3e79396226b96850f514cc568636534a0d1da8305527d1ac881d4128d`），本地 `python -B test/ci.py` 与远程 GitHub Actions CI 确认全绿后打附注标签 `v0.3.0` 并推送。

## 候选方向（不纳入本仓库核心）

- **轻量 `flymake` 诊断桥接（可选）**：复用无外部 I/O 的 `djot--lint-collect` 产出 `(BEG END MESSAGE)`，评估在主模式或独立扩展中提供可选 `flymake-diagnostic-functions` 后端（默认不自动开启 `flymake-mode`）。
- **无上下文离线公式（`math2ml`）**：拟作为独立纯 Elisp 包开发，通过 `djot-html-options` 的 `:math-handler` 接入，不进入 `djot.el` 本仓库（原设计记录见[第四轮归档](roadmap4.md#候选方向)）。
- **博客与批量发布**、[实时排版预览](roadmap-pesudo.md)、内置 TOC / 模板引擎 / 文内元数据等继续保持暂缓或不内置，理由见[第四轮归档](roadmap4.md#候选方向)。

## 查阅记录

- [第一轮](roadmap.md) · [第二轮](roadmap2.md) · [第三轮](roadmap3.md) · [第四轮](roadmap4.md) · [第五轮](roadmap5.md) · [暂缓的实时排版预览](roadmap-pesudo.md)
- [五轮质量专项](history/README.md#五轮质量专项) · [形式化验证](formal-verification.md) · [变异复核](fv-mutations.md)
- [公开事件规格](events.md) · [架构指南](architecture.md) · [复杂度](complexity.md) · [测试总览](../test/README.md) · [基准索引](../bench/README.md)
