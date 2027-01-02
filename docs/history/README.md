# 演进历史与性能研究索引

## 什么时候查哪份

| 要查的问题 | 入口 | 主线覆盖范围 |
|---|---|---|
| 某项实验的报告和数据存在哪里？ | 本页的[目录结构](#目录结构)、[五轮质量专项](#五轮质量专项)与[早期吞吐图](#早期-60-提交吞吐演化) | 按主题归档首版至质量专项收尾（`f73ec0e` 至 `9c70a4a`）的资料；后续主线见下方各轮清单。本页吞吐图覆盖第 1–60 项。 |
| 哪个阶段引入主模式、局部编辑或单遍块扫描？ | [演进编年与历史还原指南](chronicle.md) | 第 1–153 项（`f73ec0e` 至 `ee35472`）的阶段总览，含第 98–153 项逐提交续表和复核命令。 |
| 早期代码由哪次提交引入，原始证据和后续推断如何区分？ | [早期提交索引](provenance.md) | 第 1–97 项（`f73ec0e` 至 `7cae97c`），含测试入口、决策证据和惰性 Pull 走查。 |
| 早期某个改动相对父提交快了多少，影响哪条路径？ | [逐提交改进记录](commit-history.md) | 第 1–61 项（`f73ec0e` 至 `f93bc6c`）。第 61 项沿用第 60 项的数据，另列 `codex/event-vector` 分支实验。 |

编号按 `git log --reverse --first-parent` 排列。第 153 项之后的改动，可在仓库根目录用
`git log --reverse --first-parent --oneline ee35472..HEAD` 补查。
从[第二轮开发清单](../roadmap2.md)查 B6、HTML 模块拆分、主模式和整页导出，
从[第三轮开发清单](../roadmap3.md)查规范补漏、主模式、形式化验证和 E1 验收，
从[第四轮开发清单](../roadmap4.md)查 E1.5～E4 的渲染配置、主模式打磨与公开事件统一，
从[第五轮开发清单](../roadmap5.md)查核心四模块整理（R0）、`djot-mode` 全区走查加固（RA.1～RA.8）与离线 CI 并行化。
当前进度与下一项见[第六轮开发清单](../roadmap6.md)。
现行实现与限制见[维护者架构指南](../architecture.md)和[复杂度说明](../complexity.md)。

## 目录结构

顶层保存本页、三份历史总览、前三轮专项清单和早期吞吐图表。下列五个目录按研究主题归档，
另三个目录按[质量专项](#五轮质量专项)归档。查测量结果时，请同时核对报告中的版本、输入与编译方式。

### [origins/](origins/) 代码由来

- 从[初版实现拆解](origins/initial.md)和[设计取舍](origins/decisions.md)入手，
  对照[证据复核](origins/evidence.md)与[第一阶段兼容性复核](origins/stage-one.md)。
- [惰性 Pull 独立复现](origins/pull-replay.md)附[回放脚本](../../test/replay/pull.py)、
  [原始数据](origins/pull-replay.csv)和[二轮对照](origins/pull-audit.csv)。
  按[交接走查](origins/handoff.md)从仓库根目录运行 `python -B test/replay/handoff.py`，
  可离线复核第 4、48、84 项。

### [parser/](parser/) 解析器成本

- 块与行内结构覆盖[递归深度](parser/block-depth.md)、[帧布局](parser/block-frames.md)、
  [重复扫描](parser/block-scans.md)、[行内配对](parser/inline-pairs.md)和[解析开销](parser/parser-costs.md)。
- 普通文档性能恢复依次查[历史基线](parser/guide-history.md)、[阶段耗时](parser/guide-phases.md)、
  [优化优先级](parser/guide-isolation.md)、[逐项复测](parser/guide-recovery.md)
  与[验收](parser/guide-acceptance.md)。
- 分配与执行环境见[缓存占用](parser/cache-space.md)、[事件分配与 GC](parser/event-gc.md)、
  [原生编译对照](parser/native-comp.md)和[编译选项与类型声明](parser/native-study.md)。

### [editing/](editing/) 增量编辑

- 基础测量包括[大文档重建](editing/buffer-edit.md)、[顶层表格](editing/table-edit.md)、
  [整数偏移](editing/integer-offsets.md)、[源码位置索引](editing/ranges.md)与[编辑分配](editing/source-allocation.md)。
- E0–E3 从[架构原型](editing/incremental-architecture.md)推进至[定义列表局部编辑](editing/definition-edits.md)、
  [字符串复制](editing/string-copies.md)与[生成段落事件时记录源码区间](editing/shared-reads.md)。
- E4–E6 涵盖[段落重绘](editing/paragraph-repaint.md)、[首次查询](editing/first-query.md)
  与[段落拆合和代码块](editing/structural-edits.md)。随后有[缓存维护性审查](editing/cache-review.md)。
- E7–E12 从[编辑命令](editing/edit-commands.md)依次检查[段尾](editing/paragraph-tails.md)、
  [修改通知](editing/change-notifications.md)、[跨段替换](editing/prose-spans.md)、
  [容器局部更新](editing/container-edits.md)与[全局依赖](editing/dependencies.md)。

### [query/](query/) 结构查询

Q0–Q3 的报告分别讨论[源码索引](query/query-index.md)、[节点遍历](query/query-nodes.md)、
[查询语义](query/query-semantics.md)与[执行成本](query/query-execution.md)。
两项应用实验见 [Q4 Imenu 对照](../../test/corpus/README.md#q4-imenu-对照)
和 [Q5 声明式高亮](query/query-font-lock.md)。Q6 的取舍见[结构查询的边界](../architecture.md#结构查询的边界)。

### [emacs-gc/](emacs-gc/) GC 与 Windows 分配器

本节的 M、W 编号沿用[第一轮开发清单](../roadmap.md)。

- M0–M3 包括[同源码 GC 对照](emacs-gc/gc-study.md)、[统计接口校验](emacs-gc/gc-probe.md)、
  [图形界面延迟](emacs-gc/gc-gui.md)与[空闲步进](emacs-gc/gc-idle.md)。
  M0 另存[常驻缓存对照](emacs-gc/gc-study/live-control.csv)、[长测对照](emacs-gc/gc-study/long-control.csv)
  和[长测中位数](emacs-gc/gc-study/long-medians.csv)。
- M4–M7 包括[内存与释放](emacs-gc/gc-space.md)、[分配与晋升](emacs-gc/gc-gen.md)、
  [mimalloc](emacs-gc/gc-allocator.md)、[固定槽位](emacs-gc/gc-arena.md)、
  [原生编译](emacs-gc/gc-native.md)和[长时间回放](emacs-gc/gc-soak.md)。
- Windows 专题有 [W0 混合分配器](emacs-gc/w32heap-hybrid.md)、[W0a C 层画像](emacs-gc/w0a-profile.md)
  和 [W6 长时编辑](emacs-gc/w6-soak.md)。W6 可按[常规操作](emacs-gc/w6-soak/actions.csv)、
  [延长回放操作](emacs-gc/w6-soak/long-actions.csv)与[延长回放轮次](emacs-gc/w6-soak/long-runs.csv)查原始统计。

<a id="四轮质量专项"></a>

## 五轮质量专项

以下区间使用主线提交号。前三轮先在独立分支实验，再精选合入。
原清单和报告中的分支提交号可能只在本地归档引用中可用，详见[第三轮开发清单的 W1 记录](../roadmap3.md#w-文档测试资产与工作区产物整理当前首要任务)。

- **第一轮**（`238751f..fbf6d31`）　[专项清单](roadmap-special-gpt-20261219.md)
  记录解析与渲染修复、冷路径回归和未采纳的实验。[缩放数据](parser/quality-scaling-20261219.csv)存放在 `parser/`。
- **第二轮**（`fbf6d31..d630fe3`）　[专项清单](roadmap-special-gpt-2-20261220.md)
  与 [quality-audit-2/](quality-audit-2/) 记录[定向变异](quality-audit-2/mutations.md)、
  [可达性](quality-audit-2/reachability.md)、[HTML 分批与交接](quality-audit-2/html.md)、
  [29,056 步混合与定向编辑](quality-audit-2/incremental.md)、
  [行内增长](quality-audit-2/inline.md)与[深层容器](quality-audit-2/containers.md)。
- **第三轮**（`d630fe3..51584b7`）　[专项清单](roadmap-special-gpt-3-20261220.md)
  与 [quality-audit-3/](quality-audit-3/) 覆盖[七个有限域的 6,725,600 个词元序列](quality-audit-3/bounded.md)、
  [131,072 次反馈变异与对照](quality-audit-3/feedback.md)、[173,236 条编辑路线](quality-audit-3/histories.md)、
  [增长与深度](quality-audit-3/growth.md)、[嵌套脚注](quality-audit-3/notes.md)
  和[深层隐式引用](quality-audit-3/labels.md)。后续 `51584b7..9bc01d3` 的
  [J7 表格单遍优化与七组编译、GC 对照](quality-audit-3/profiling.md)也归入该目录。
- **第四轮**（`3083d84..38196b0`）　[quality-audit-4/](quality-audit-4/) 直接收录
  [J7 热点复核](quality-audit-4/hotspots.md)、[长标签修正](quality-audit-4/hotspots.md#复核后修正长标签区间)
  及 [F2 增量解析评估](quality-audit-4/rebuild.md)。参见[配对计时](quality-audit-4/hotspots.csv)、
  [标签区间对照](quality-audit-4/reference-ranges.csv)和[重建分解](quality-audit-4/rebuild.csv)。
- **第五轮**（`1a20c9f..9c70a4a`）　[专项清单](../roadmap-special-gpt-5.md)记录编辑命令、增量一致性、
  按需加载和基础模块维护边界。[形式化验证](../formal-verification.md)与[变异复核](../fv-mutations.md)
  同期完成。分支提交号与线性历史中同文件树提交的对照见 `git show -s --format=%B 9c70a4a`。
- **第六轮**（基于 `9c70a4a`）　[规范空白、证明与测试复核](quality-audit-6.md)。

## 早期 60 提交吞吐演化

在 25,518 字节的 Djot 语法指南上，从首个提交到 `5ba42dd`，全量解析吞吐由 **2.38 MiB/s 提升至 19.97 MiB/s**，直接 HTML 片段渲染由 **2.18 MiB/s 提升至 15.02 MiB/s**，且每个版本的 HTML 输出逐字节一致。（第三轮专项后在 Emacs 32.0.50 原生编译下的实测见 [J7 热点与矩阵报告](quality-audit-3/profiling.md)，语法指南全量解析达 **39.6 MiB/s**，203 KiB 中文长文达 **75.0 MiB/s**。）

![前 60 个提交的全量解析与 HTML 渲染吞吐曲线，早期扫描器改进贡献了最大跃升。](throughput.png)

实线表示 `djot-parse`（含构建完整事件列表），虚线表示 `djot-render-html`（字符串到 HTML 片段），每点对应一个提交。[逐提交原始数据](throughput.csv) · [公开接口](../../README.md#公开接口)

### 阶段演进摘要

| 图中提交区间 | 关键改动与效果 |
|---|---|
| 1–4 · Pull 接口 | 初版提供事件流与 HTML 渲染器；随后引入按块拉取的 Pull 游标及缓冲区/区域/文件命令。[初版](https://github.com/include-yy/djot/commit/f73ec0e) · [惰性 Pull 与命令](https://github.com/include-yy/djot/commit/009f1c0) |
| 5–14 · 扫描加速 | 行内扫描跳转标记字符，共享事件字面量、缓存块元数据并缓冲 HTML 输出；第 14 个提交即达 17.14 MiB/s。[改动范围](https://github.com/include-yy/djot/compare/009f1c0...caa53f4) |
| 15–34 · 最坏复杂度 | 用引号栈、闭合位置缓存与行界限消除混合引号、重复定界符、多行属性与深层容器的回退重扫，并建立缩放基准。[改动范围](https://github.com/include-yy/djot/compare/caa53f4...48331e3) · [缩放负载](../../bench/bench-scaling.el) |
| 35–41 · HTML 输出 | 预览与文件命令直接写出缓冲，渲染器按整块批量消费并合并邻近 HTML 转义，常见行内配对走单遍路径。[改动范围](https://github.com/include-yy/djot/compare/48331e3...1d6aacb) |
| 42–50 · 增量与兼容 | 引入可选缓冲区缓存复用未变块；细化引用图片、隐式标签名与尾随属性规则（如缺失定义的 `![alt][missing]` 仍渲染为 `<img>`）。[改动范围](https://github.com/include-yy/djot/compare/1d6aacb...75fc18b) |
| 51–60 · 可读性收拢 | 梳理引号配对、列表收集、引用预扫与围栏代码编辑边界，并将核心 Lisp 文件控制在 80 列以内。[改动范围](https://github.com/include-yy/djot/compare/75fc18b...5ba42dd) |

### 专项负载代表成果

- **混合引号最坏情形**：4,000 次重复 `"a b's` 的未闭合引号压力测试，全量解析从 `094413d` 的 **152.99 ms** 降至 `36db552` 的 **2.68 ms**（7 轮交替中位数、64 MiB 阈值、0 GC）。[提交与回归用例](https://github.com/include-yy/djot/commit/36db552)
- **大文档局部编辑**：41 份语法指南拼接（1,046,320 字节）在 `5ba42dd` 上首次建索引 70.69 ms（全量解析 51.81 ms）；单字符段落编辑后获取完整事件快照仅需 **1.17 ms**（对比全量重解析 **48.99 ms**）。[缓冲区增量解析](../../README.md#缓冲区增量解析)
- **Event-vector 实验分支**：基于 `36db552` 的 `c030d8d`（分支 `codex/event-vector`）尝试用可复用向量暂存块事件再重建列表，实测全量解析 1.53 ms vs 父提交 1.32 ms、HTML 渲染 1.82 ms vs 1.74 ms，因此主线保留列表事件，实验分支保留供对照。[父提交](https://github.com/include-yy/djot/commit/36db552)

## 早期 60 提交吞吐图测量口径

- 覆盖 `f73ec0e` 至 `5ba42dd` 共 60 个主线提交（含 55 份不同 `djot.el` 源码，相同源码共享测量；`event-vector` 分支单独计时）。
- 每份源码在 Windows（AMD Ryzen 5 7640HS）上用 Emacs 32.0.50 独立字节编译，输入固定为[上游语法指南](https://github.com/jgm/djot/blob/d77f8a0cbea6785c42b3e2b03463195b5ca6f7c7/doc/syntax.md)（25,518 字节）。
- 8 轮随机打乱版本顺序，每次在全新 `emacs -Q --batch` 进程中交替先测解析与渲染；预热、GC 后在局部 64 MiB 阈值下连续运行 5 次且全部 0 GC，编译、启动与文件读写均在计时外。
- 吞吐量按输入字节数除以中位耗时计算（1 MiB = 1,048,576 字节），阴影带表示 8 轮的第 25～75 百分位区间。[原始计时与源码摘要](throughput.csv)
