# 演进历史与性能研究索引

本目录保存 `djot.el` 从初版实现至今的架构演进记录、实测数据、专项审查归档与可复现脚本入口。

- [完整演进编年史与复现指南](chronicle.zh-CN.md)：覆盖 `f73ec0e` 至 `ee35472` 共 153 个主线提交（含 `djot-mode`、增量编辑 E1–E12、结构查询 Q1–Q6、Emacs 32 MPS / Windows 分配器研究及 Roadmap 2 重构）。
- [早期提交索引](provenance.zh-CN.md)：覆盖前 97 个主线提交（至 `7cae97c`），串起早期测试、实现演变与惰性 Pull 走查示例。
- [逐提交改进记录](commit-history.zh-CN.md)：记录至 `f93bc6c` 每个主线提交相对父提交的吞吐变化与影响面。

## 目录结构

- **顶层文件**：总览索引（`README.md`、`chronicle.zh-CN.md`、`provenance.zh-CN.md`、`commit-history.zh-CN.md`）、三轮独立质量专项归档清单（[第一轮 2026-12-19](roadmap-special-gpt-20261219.zh-CN.md)、[第二轮 2026-12-20](roadmap-special-gpt-2-20261220.zh-CN.md)、[第三轮 2026-12-20](roadmap-special-gpt-3-20261220.zh-CN.md)），以及早期 60 提交吞吐图（`throughput.png`、`throughput.csv`）。
- **`origins/`**：[初版实现拆解](origins/initial.zh-CN.md)、[设计取舍](origins/decisions.zh-CN.md)、[惰性 Pull 独立复现](origins/pull-replay.zh-CN.md)（含 [replay 脚本](../../test/replay/pull.py)与[原始数据](origins/pull-replay.csv)）、[证据复核](origins/evidence.zh-CN.md)（含[二轮对照](origins/pull-audit.csv)）、[交接走查](origins/handoff.zh-CN.md)（可运行 `python3 -B test/replay/handoff.py` 离线复核）与[第一阶段复核](origins/stage-one.zh-CN.md)。
- **`parser/`**：块深度、块帧布局、扫描与病态输入基准、指南恢复阶段、行内配对、原生编译对照与解析开销分析。
- **`editing/`**：[源码范围方案对照](editing/ranges.zh-CN.md)、[整型偏移索引](editing/integer-offsets.zh-CN.md)、[编辑分配研究](editing/source-allocation.zh-CN.md)、[增量架构原型](editing/incremental-architecture.zh-CN.md)、[定义列表局部编辑](editing/definition-edits.zh-CN.md)、[字符串拷贝拆解](editing/string-copies.zh-CN.md)及 E0–E12 增量缓存全套测量。
- **`query/`**：结构路径查询原型与基准（Q0–Q6）。
- **`emacs-gc/`**：Emacs 32 MPS 与经典 GC 对照研究（M1–M7）、Windows 混合分配器与长时浸泡测试。
- **`quality-audit-2/`**：第二轮质量专项证据（分支覆盖、定向变异、死代码证明、HTML 分批对照、2.9 万步增量编辑压测、行内与深层容器原型）。
- **`quality-audit-3/`**：第三轮质量专项证据（672 万有界穷举 [bounded.zh-CN.md](quality-audit-3/bounded.zh-CN.md)、13 万状态反馈变异与三方差分 [feedback.zh-CN.md](quality-audit-3/feedback.zh-CN.md)、17 万编辑历史等价性 [histories.zh-CN.md](quality-audit-3/histories.zh-CN.md)、全语法增长斜率 [growth.zh-CN.md](quality-audit-3/growth.zh-CN.md)、嵌套脚注一次性合并 [notes.zh-CN.md](quality-audit-3/notes.zh-CN.md)、深层隐式标签区间规范化 [labels.zh-CN.md](quality-audit-3/labels.zh-CN.md)，以及 J7 表格单遍优化与七组合字节码/原生编译矩阵 [profiling.zh-CN.md](quality-audit-3/profiling.zh-CN.md)）。

## 早期 60 提交吞吐演化

在 25,518 字节的 Djot 语法指南上，从首个提交到 `5ba42dd`，全量解析吞吐由 **2.38 MiB/s 提升至 19.97 MiB/s**，直接 HTML 片段渲染由 **2.18 MiB/s 提升至 15.02 MiB/s**，且每个版本的 HTML 输出逐字节一致。（后续最新版本在 Emacs 32.0.50 原生编译下的最新七组合实测见 [J7 热点与矩阵报告](quality-audit-3/profiling.zh-CN.md)，语法指南全量解析达 **39.6 MiB/s**，203 KiB 中文长文达 **75.0 MiB/s**。）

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
