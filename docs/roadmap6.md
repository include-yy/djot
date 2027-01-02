# djot.el 第六轮开发清单（Roadmap 6）

**下一项：[R1 分模块架构走查与组件整理](#r1-分模块架构走查与组件整理)**。
本轮从 `66678c2`（2027-01-02）开始，目标是先完成超长主模式及测试代码的模块化拆分，再完成面向架构整理与 `1.0` 发布的文档核对、静态体检与全量验收。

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

- [ ] **R1.0 静态基线（只读）**：全 15 份主模式与测试文件逐文件隔离严格编译、非预载符号直接 `require` 自足性扫描（拦截依赖侧载/传递加载的 `345b2d1` 同类隐患），并导出跨模块私有状态读写矩阵。
- [ ] **R1.1 只读走查 · 波次 1（核心契约 + L0）**：`W-Core-Contracts`（核心三模块跨层契约面，只读红线）与 `W-L0-Base`（`djot-mode-base.el` 1,160 行 + 块/RA.1 测试；排查 L0 真错位符号、`djot--quote-prefix-string` 死分支、17 个 `quote` 辅助、待下沉原语与 156 行长函数），先产出公共原语与拟迁移符号表。
- [ ] **R1.2 只读走查 · 波次 2（L1 + L2 正交分支）**：并行走查 `W-L1-Outline`（`djot-mode-outline.el` 1,361 行 + 26 项大纲测试）、`W-L2a-Nav`（`djot-mode-nav.el` 1,974 行 + 38 项导航测试）、`W-L2b1-FillList`（`djot-mode-blocks.el` L1–1557 + 折行/列表测试）与 `W-L2b2-TableSrc`（`djot-mode-blocks.el` L1558–2727 + 表格/专编测试）。
- [ ] **R1.3 只读走查 · 波次 3（L3 + 双核 L4）**：并行走查 `W-L3-Edit`（`djot-mode-edit.el` 2,018 行 + 12 项编辑测试；含缺 `xref` 直接 `require` 与 5 大长函数）、`W-L4a-FontLock`（`djot-mode.el` S1–S6 + 30 项着色测试）与 `W-L4b-ImagesLife`（`djot-mode.el` S7–S9 + 20 项主模式测试）。
- [ ] **R1.4 汇总裁决**：按 `P0`（缺陷/缺 `require`/泄漏）、`P1`（边界/7 处冗余 `djot--fold-global-state`/死分支/状态收口）、`P2`（65–156 行长函数与巨型用例整理）、`P3`（转交 `R2`～`R4`）统一分级；冻结子模块 `detach-clone`/`cleanup` 统一入口协议与跨层符号迁移总表。
- [ ] **R1.5 按 DAG 分波实施与测试拆细**：沿 `L0 → L1 → (L2a ∥ L2b) → L3 → L4` 顺序落地修复与纯重构（分离提交验证），包括补全直接 `require`、删 7 处冗余 `djot--fold-global-state` 写入、归位错位符号、迁出 `djot--comment-region`/`djot--uncomment-region` 并消除 `L4` 状态穿透；顺手将 6 份 `test/djot-mode*-tests.el` 中的巨型 RA 用例（208–641 行）按主题拆细并归位（只拆不减，保留 100% 断言并同步 [docs/architecture.md](architecture.md) 与 [test/corpus/README.md](../test/corpus/README.md) 的 `#L` 链接）；每波收口跑逐文件隔离编译与 `python -B test/ci.py --scope mode`。
- [ ] **R1.6 整体收口验收**：全 15 文件隔离严格编译、`python -B test/ci.py --full`、`python -B test/check_docs.py`、`python -B -m unittest discover -s test -p "test_inventory.py"`、`git diff --check`（若触及核心或公共原语补跑 `compare_rev.py`），并核对远程 GitHub Actions（`Emacs 30.1` / `30.2` / `31.1`）全绿。

## R2 文档、源码引用与公开说明总整理

- [ ] **核对并同步全仓公开文档、源码行号引用与测试计数**

- 补写第五轮 R0.4 与 RA.1～RA.8 新增或调整的用户可见行为：非标题显式 `{#id}` 与 `#fn`/`#fnref` 锚点接入 `C-c C-o`、`xref`、Eldoc、`[#` 补全与 `C-c C-l` 候选，`C-c C-l` 原地改写或剥离既有链接，以及 RA.2/RA.7 留待补齐的 `djot-src-edit-mode` 键表、`djot-table-move-*`、插列方向和代码着色子模式初始化失败缓存说明。
- 同步 R0 代码拆分后的目录约定、模块职责、源码加载说明与源码链接。
- 通查 [README.md](../README.md)、[CHANGELOG.md](../CHANGELOG.md)、[docs/events.md](events.md)、[docs/architecture.md](architecture.md)、[docs/reading-djot.md](reading-djot.md)、[docs/formal-verification.md](formal-verification.md)、[test/README.md](../test/README.md)、[bench/README.md](../bench/README.md) 与 [docs/history/README.md](history/README.md)。
- 核对公开函数签名、定制项、键绑定、事件形状示例与当前源码一致，刷新 [docs/reading-djot.md](reading-djot.md)、[docs/architecture.md](architecture.md) 等文档中已偏移的源码行号并人工核对对应符号。
- 核对 `python -B spec/snapshot.py`、`python -B spec/links.py`、`python -B test/check_docs.py` 与 `python -B test/test_inventory.py` 零错误。

## R3 元数据、打包与静态体检

- [ ] **核对全包元信息、自动加载、静态规则与打包安装**

- 统一核对全部核心与拆分后模块的版权/SPDX 许可年份、包头字段（`Version`、`Package-Requires`、`Keywords`、`URL`）与 `Commentary` 一致性。
- 逐项复核公开符号的 `;;;###autoload`、`defcustom` 类型与分组、核心 `checkdoc`（含 `checkdoc-verb-check-experimental-flag t`）零警告、全仓 80 列、严格字节编译零警告，以及 `djot-parser-create` / `djot-parse` 非字符串入参的边界错误信号一致性；评估是否收敛或清理仅被既有测试引用的 `djot--quote-cont-prefix`。
- 核对 [test/djot-package.el](../test/djot-package.el) 源码与 tar 包安装及按需加载检查，确认符合 `package.el` / MELPA 常规要求；评估在 `test/`、`bench/` 子目录放置 `.nosearch`（同步更新清单校验）以阻止 `package-vc` 递归编译测试与基准子目录。

## R4 全量验收、传统 GC 基线与形式化终检

- [ ] **完成离线扩展验收、传统 GC 复测、Lean/FV8 复核与远程 CI 核对**

- 运行 `python -B test/ci.py --full`（含扩展形式化校验），确保全部检查通过。
- 在传统 GC（Emacs 30.1）上复测 `bench-scaling.el` 与 `bench-research.el`（验证 `memory-use-counts` 探针有效、计时窗口 0 GC），记录收尾基线数据。
- 使用本地 Lean 4.22.0 复跑全部证明文件（`-DwarningAsError=true`）、向量一致性校验（`DJOT_FV8_TEST_LEAN=1`）与全量 78 项 FV8 变异复核（确认 0 Survived）。
- 确认远程 GitHub Actions CI（Emacs 30.1 / 30.2 / 31.1）全绿。

## R5 工作区清理与发布收尾

- [ ] **收尾版本元数据与发布说明**

- 核对工作区与分支整洁度（按约定保留 `codex/event-vector` 实验分支及关联工作区，清理不再需要的临时文件与残留配置/工作区）。
- 敲定目标版本号（如 `1.0.0`），整理 [CHANGELOG.md](../CHANGELOG.md) 正式发布节与升级注意事项（明确记录 4 元组 `start`、3 元组 `footnote-ref`、统一 `djot-render-html` 等破坏性变更），按维护者确认执行打标与推送。
- 发布说明同时汇总第五轮 R0/RA 的用户可见修复（间接缓冲区导出、预览刷新保留 `*djot-html*` 局部状态、文件命令对非字符串参数与缺失输入的报错、`C-c C-l` 编辑既有链接、显式锚点跳转与补全、带前置属性块的折叠与脚注命令、管道表/代码块专编/`xref`/内联图片预览与原生折叠加固）以及 R0 模块拆分的用户侧变更说明。另补回旧版升级提示：HTML 函数需 `(require 'djot-html)`，`djot-mode` 只为 `C-c C-v` / `C-c C-e` 声明 `autoload`。

## 候选方向（不纳入本仓库核心）

- **轻量 `flymake` 诊断桥接（可选）**：复用无外部 I/O 的 `djot--lint-collect` 产出 `(BEG END MESSAGE)`，评估在主模式或独立扩展中提供可选 `flymake-diagnostic-functions` 后端（默认不自动开启 `flymake-mode`）。
- **无上下文离线公式（`math2ml`）**：拟作为独立纯 Elisp 包开发，通过 `djot-html-options` 的 `:math-handler` 接入，不进入 `djot.el` 本仓库（原设计记录见[第四轮归档](roadmap4.md#候选方向)）。
- **博客与批量发布**、[实时排版预览](roadmap-pesudo.md)、内置 TOC / 模板引擎 / 文内元数据等继续保持暂缓或不内置，理由见[第四轮归档](roadmap4.md#候选方向)。

## 查阅记录

- [第一轮](roadmap.md) · [第二轮](roadmap2.md) · [第三轮](roadmap3.md) · [第四轮](roadmap4.md) · [第五轮](roadmap5.md) · [暂缓的实时排版预览](roadmap-pesudo.md)
- [五轮质量专项](history/README.md#五轮质量专项) · [形式化验证](formal-verification.md) · [变异复核](fv-mutations.md)
- [公开事件规格](events.md) · [架构指南](architecture.md) · [复杂度](complexity.md) · [测试总览](../test/README.md) · [基准索引](../bench/README.md)
