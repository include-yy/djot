# djot.el 第六轮开发清单（Roadmap 6）

**下一项：[R0 代码拆分](#r0-代码拆分)。**
本轮从 `66678c2`（2027-01-02）开始，目标是先完成超长主模式及测试代码的模块化拆分，再完成面向 `1.0` 发布的文档核对、静态体检与全量验收。

[第五轮](roadmap5.md)已于 2027-01-02 归档（完成 R0 核心四模块整理、RA.1～RA.8 `djot-mode.el` 全区走查加固及全文件局部状态台账核销、离线 CI 并行化）。本轮先执行 **R0 代码拆分**，预留 **R1 待定**，原第五轮的 R1～R4 顺延一个标号为本轮的 **R2～R5**。

本页维护当前进度。每次推进一项，验收后勾选并记录日期、验证结果和未验证范围，更新“下一项”。

## R0 代码拆分

- [ ] **设计并实施模块代码拆分，降低单文件体量并保持公开接口与按需加载契约**

- 现状：`djot-mode.el` 经第五轮 R0.4 与 RA.1～RA.8 加固后已增至 11,649 行（28 个 `;;;;` 分节），体量超过其余三个核心模块之和（`djot.el` 4,735 行、`djot-html.el` 1,427 行、`djot-incremental.el` 2,526 行），对应主模式测试 [test/djot-mode-tests.el](../test/djot-mode-tests.el) 达 11,426 行；优先聚焦超长模块及对应测试的拆分方案，核心解析器与增量缓存如无必要继续遵循[基础模块维护边界](architecture.md#基础模块的维护边界)。
- 设计先行：先明确子模块划分边界、内部共享层、依赖拓扑（无循环依赖）、局部状态台账与字节编译声明，经维护者确认后再实施。
- 兼容与打包约束：保持纯 Elisp、Emacs 30.1+、无外部运行时依赖，保持公开入口（`djot` / `djot-html` / `djot-incremental` / `djot-mode`）与 `;;;###autoload` 按需加载契约；同步更新 [test/djot-package.el](../test/djot-package.el)、[test/ci.py](../test/ci.py)、[test/test_inventory.py](../test/test_inventory.py) 与相关构建脚本。
- 验证口径：纯结构拆分与行为修改分开验证，每步守住严格字节编译、`checkdoc`（含动词检查）、80 列、LF、双轨 ERT `.el`/`.elc`、Font Lock 编辑回放及 `python -B test/ci.py --full`。

## R1 待定

- [ ] **待定**（待 [R0 代码拆分](#r0-代码拆分)完成后，按实际情况确定本项内容，或跳过并推进至 [R2](#r2-文档源码引用与公开说明总整理)）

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
