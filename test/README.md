# 测试入口与可复现性

先从仓库根目录选择检查。以下命令使用 Emacs 30.1+、Python 3.10+ 标准库和 Git。
Python 脚本的 [Emacs 查找顺序](corpus/README.md#选择-emacs)也适用于 Windows。
命令中的 `emacs` 表示选定的可执行文件。GC 研究的附加工具见[基准索引](../bench/README.md)。

| 要回答的问题 | 命令 | 预期 |
|---|---|---|
| 本次改动符合主线约束吗？ | `python -B test/ci.py` | 末行 `All checks passed.`，退出码 0 |
| 文档链接与资产清单正确吗？ | `python -B test/check_docs.py` 和 `python -B -m unittest discover -s test -p "test_*.py"` | 无断链，文档与清单测试通过 |
| 固定语料出现回退了吗？ | `python -B test/corpus/report.py --previous 86b0e07 --fail-on-regression --output scratch/verify` | 使用新目录，14,500 例中回退数为 0 |
| 纯重构是否改变公开输出？ | `python -B test/corpus/compare_rev.py HEAD` | 工作区对照当前提交，11,573 份事件和 HTML 一致。加 `--enum` 扩至约 53 万份 |
| 真实文档编辑仍然正确吗？ | `python -B test/corpus/matklad.py` | [准备固定语料](corpus/README.md#matklad-真实文档)后核对 211 篇，不需要设置 `EMACSLOADPATH` |
| 哪条路径影响性能？ | [J7 与 F2](../bench/README.md#第四轮代表性负载) | 合成输入无需下载，实测时间与分配随构建和机器变化 |

## 何时跑什么

按改动触发，不按日历触发。代码、输入和 Emacs 都没变时，重跑不会得到新信息。

| 时机 | 要跑的检查 | 要求 |
|---|---|---|
| 每个 PR | `python -B test/ci.py --full`，即离线 CI 加各 FV 套件的扩展检查。远端由 Emacs 31.1 作业带 `--full`，其余版本只跑常规项 | 全部通过 |
| 改了解析器或渲染器 | `python -B test/corpus/compare_rev.py REVISION --enum`，对照改动前的版本，约 53 万份输入 | 纯重构须为零差异。其他改动逐类说明每种差异，并各补一条最小用例 |
| 有意改变行为，或准备发布 | `python -B test/corpus/tri_diff.py --with-spec --compiled --enum`，见[三方枚举](corpus/tri_diff.md#穷举短输入) | 新出现的 B1（仅 djot.el 不同）逐类归因，有歧义的交维护者裁决 |

Lean 证明和 FV8 变异目录只在其所涉函数或证明改动时重跑。

**停止规则**　不设夜间模糊测试，也不用现有生成器反复换种子。2026-12-25 的实测如下。

- 用新种子经 `djot-inv--generate-fuzz` 和编辑会话生成 15,000 份文档、700 段会话，零失败。
  另一轮 36,000 份文档、1,680 段会话同样零失败。
- 这个零**不能当作安全信号**。把同一生成器放到缺陷 `f2d4fc7` 修复之前的版本上，
  24,000 份文档、1,120 段会话也是零失败。它生成不出触发该缺陷的编辑，
  干净的结果只说明生成器已经用尽。
- 历史上的缺陷来自新的独立判据或新的输入分布，例如三方差分、独立配对表、长编辑历史。
  要继续找缺陷，先扩充字母表、种子文档或判据，并确认它能在旧版本上重新发现一个已知缺陷。

每个找到的缺陷只留一条最小的永久用例。

## 清单和分级

[语料清单](corpus/README.md#文件清单)登记 `test/corpus/`，[基准索引](../bench/README.md)
登记 `bench/`。其余测试文件见下表。每份文件按主要职责登记一次，配套文件共用同一行的
复现等级和命令。用 `[相对路径](相对路径)` 登记文件，第一列可列多项。CI 中的清单测试核对
三个索引的文件列，能发现漏登、重复登记和失效路径。
仅被编译或被某项单测导入的按需工具，仍按主要用途分类。

- **完整可复现**　有对应版本的驱动和输入，可重跑指定检查。外部仓库须先按固定版本取得。
- **部分可复现**　只能验证已保留的样本、阶段或中间结果。缺口要注明。
- **仅保留研究结论**　只剩报告或统计，无法重新执行原实验。相同种子不一定能还原原输入。

### CI 核心验证

使用带完整主线历史的新克隆。基线来自 Git 对象 `1fab2fd` 和 `86b0e07`，仅下载源码包会缺失。
无需预置 `scratch/`、本地 `refs/archive/`、博客原文或外部 JS、Rust 实现。
CI 在子进程中隔离测试环境，生成的字节码留在源码旁，日志与报告默认写入新的 `scratch/ci-*` 目录。

当前规模（随测试增删同步更新）：CI 发现 97 项 Python 单元测试（`test/` 顶层 58 项、`test/corpus/` 39 项），
默认运行 94 项，另三项按需启用[真实 Lean 对照](../docs/fv-mutations.md#可复现变异工具)。
源码和严格编译后的字节码各运行 697 项 ERT，含 52 项[形式化验证配套测试](../docs/formal-verification.md)（核心 380、主模式 238、不变量 27、形式化验证 52）。
另核对 14,500 份冻结语料无新增回退，并检查全仓 Markdown 链接与锚点、测试资产清单、规范快照与索引、临时包安装及 LF 行尾。

| 文件 | 级别 | 输入、入口及预期 |
|---|---|---|
| [README.md](README.md) | 完整可复现 | 本索引。按上表重跑链接和清单测试。 |
| [ci.py](ci.py)、[test_ci.py](test_ci.py) | 完整可复现 | 全套离线入口及其分片/范围单测，串联核心模块 `checkdoc`、Lisp 80 列、快照、包安装、Python 单测、差分、ERT、编辑回放和 LF 检查。`--full` 另跑各 FV 套件的 `*-check-full`。先严格编译，再将 ERT（5 片）、FV 变异集成（3 片）、`bench-edit`（3 项）与其他独立检查按 `--jobs`（默认 CPU 逻辑核数）并行，日志按固定顺序记录各项耗时；`--jobs 1` 串行。本地可按需传 `--scope {all,docs,mode}` 或 `--changed [REF]` 做粗粒度范围选跑（默认及远端 CI 始终运行全量 `all`）。 |
| [check_docs.py](check_docs.py)、[test_check_docs.py](test_check_docs.py)、[test_inventory.py](test_inventory.py) | 完整可复现 | 自维护 Markdown、临时样本及 Git 文件清单。文档单测不需要 Emacs。 |
| [release.py](release.py)、[djot-package.el](djot-package.el) | 完整可复现 | CI 在临时目录先核对源码直载与主模式快捷键，再打包安装，检查生成的自动加载入口及带渲染回调的首次调用。单独运行 `python -B test/release.py --output scratch/release-check` 需使用新输出路径。 |
| [djot-tests.el](djot-tests.el)、[djot-mode-tests.el](djot-mode-tests.el)、[djot-mode-font-lock-tests.el](djot-mode-font-lock-tests.el)、[djot-mode-outline-tests.el](djot-mode-outline-tests.el)、[djot-mode-nav-tests.el](djot-mode-nav-tests.el)、[djot-mode-edit-tests.el](djot-mode-edit-tests.el)、[djot-mode-blocks-tests.el](djot-mode-blocks-tests.el) | 完整可复现 | 缓冲区与渲染断言、五种回调的参数隔离与失败恢复、路径编辑、主模式六分层测试与反向着色。用[架构指南中的命令](../docs/architecture.md#验证修改)分别验证源码及字节码。 |
| [djot-invariants.el](djot-invariants.el) | 完整可复现 | 同一套 ERT 检查 IR、事件与坐标、快慢路径、旧快照、编辑历史和深度边界。 |
| [djot-fv.el](djot-fv.el) | 完整可复现 | FV0 的独立种子流、重放、按失败类别缩减及自测。通过 `djot-fv-fail` 区分性质失败与运行时异常。 |
| [djot-fv-prefix.el](djot-fv-prefix.el) | 完整可复现 | FV1 逐帧与压缩前缀对照。扩展运行 `djot-fv-prefix-check-full`。 |
| [djot-fv-attrs.el](djot-fv-attrs.el) | 完整可复现 | FV1 续行历史穷举、启用与禁用失败缓存的差分。扩展运行 `djot-fv-attr-check-full`。 |
| [djot-fv-stack.el](djot-fv-stack.el) | 完整可复现 | FV2 前驱恢复、方括号降级和连续定界符的独立配对表枚举。扩展运行 `djot-fv-stack-check-full`。 |
| [djot-fv-inline.el](djot-fv-inline.el) | 完整可复现 | FV2 提前建表、重搜、切片与实际分派对照。从本检出读取行内主循环，核心改动后重新编译此测试。扩展运行 `djot-fv-inline-check-full`。 |
| [djot-fv-text.el](djot-fv-text.el) | 完整可复现 | FV3 多字节字符切片、行连接、引用名规范化、源码切片映射、实际编码与表格词表枚举。扩展运行 `djot-fv-text-check-full`。 |
| [djot-fv-index.el](djot-fv-index.el) | 完整可复现 | FV4 延迟偏移区间代数、全槽快照、额外展开检查、覆盖与重分段对照。扩展运行 `djot-fv-index-check-full`。 |
| [djot-fv-edits.el](djot-fv-edits.el) | 完整可复现 | FV5 编辑序列冷启动差分、按规则统计局部范围发布、旧快照保护、连续撤销重做、缩窄、中断恢复与结构化缩减。扩展运行 `djot-fv-edits-check-full`。 |
| [djot-fv-events.el](djot-fv-events.el) | 完整可复现 | FV6 短流全部交接点，检查共享游标的容器快照、紧列表栈及剩余事件，五种回调返回 `nil` 时的片段和整页，另核对手写 HTML、长流刷新、标题和共享状态隔离。扩展运行 `djot-fv-events-check-full`。 |
| [djot-fv-cost.el](djot-fv-cost.el) | 完整可复现 | FV7 源码级插桩成本与资源测试：块属性缓存真实循环/写入/路径峰值与双阶梯、行内真实栈/搜索距离/未闭合反引号与双否定缓存、增量索引 8 函数读写复制与高阶扫描、脚注真实表项访问、图片描述单遍消费及未解析命名图片省略 `alt` 时零文字提取、真实物理帧峰值与固定槽位。任一核心模块改动后重编此测试。扩展运行 `djot-fv-cost-check-full`。 |
| [djot-fv-model.el](djot-fv-model.el)、[fixtures/lean-vectors.json](fixtures/lean-vectors.json) | 完整可复现 | 重放由 Lean 定义算出的 400 个容器栈和 96 步索引更新，不需要 Lean。失败表示模型与代码不再对应，先复查证明再更新向量。另以朴素模型核对属性合并、标题 ID 分配、标题改名和脚注编号。扩展运行 `djot-fv-model-check-full`。 |
| [djot-guide.el](djot-guide.el)、[fixtures/guide-differences.json](fixtures/guide-differences.json) | 完整可复现 | [内置指南](../spec/djot/doc/syntax.html)的 74 个示例。CI 设置 `DJOT_GUIDE_STRICT=1`，要求全部匹配。 |
| [djot-spec.el](djot-spec.el)、[fixtures/inline-boundaries.json](fixtures/inline-boundaries.json) | 完整可复现 | [内置上游测试](../spec/djot.js/test/)、[补漏规则](../spec/clarifications/)和固定边界输入，分别核对 311、250、194 例，另核对七份整篇文档摘要。 |

### 按需差分与压测工具

| 文件 | 级别 | 输入、入口及预期 |
|---|---|---|
| [lean/Inline.lean](lean/Inline.lean) | 完整可复现 | FV2 可选证明，覆盖游标复用、扫描位置数上界、头槽降级、退栈和重新挂回。见[证明与复现](../docs/formal-verification.md#fv2-的复现与证明边界)。 |
| [lean/IntervalIndex.lean](lean/IntervalIndex.lean) | 完整可复现 | FV4/FV7 可选证明，覆盖隐式二分树延迟偏移展开、任意步更新等价、统一结果与步数递归（`locateLoopTraced`、`expandOffsetsTraced`、外叶深度精确等式与对数上界）、按槽/按位置查找、单独调整末端、同数覆盖与重分段。见[证明与复现](../docs/formal-verification.md#fv4-的复现与证明边界)。 |
| [lean/AttrCache.lean](lean/AttrCache.lean)、[lean/lean-toolchain](lean/lean-toolchain) | 完整可复现 | FV1 的可选 Lean 4 证明和版本。见[模型前提与复现](../docs/formal-verification.md#lean-模型的前提与复现)。常规离线 CI 无需 Lean。 |
| [lean/Vectors.lean](lean/Vectors.lean)、[test_fv_vectors.py](test_fv_vectors.py) | 完整可复现 | 前者导入两份 Lean 定义并打印向量。`python -B test/test_fv_vectors.py --write` 重新生成，需要 Lean 4.22.0。常规单测只核对定义摘要，定义改动后未重新生成即失败。 |
| [fv_audit.py](fv_audit.py)、[fv-scan.el](fv-scan.el)、[fv-trace.el](fv-trace.el) | 完整可复现 | `python -B test/fv_audit.py --trace --history --output scratch/fv-review`。从原生 Lisp 读取器取得定义、字段和调用线索，逐项记录离线 ERT 实际命中的入口，匹配历史变异。输出目录须为新路径。见[审计报告与口径](../docs/fv-candidates.md)。 |
| [test_fv_audit.py](test_fv_audit.py) | 完整可复现 | 随 Python 单测检查审计口径、调用图、继承字段、证据分层与缺失追踪数据。 |
| [fv_mutations.py](fv_mutations.py)、[test_fv_mutations.py](test_fv_mutations.py) | 完整可复现 | FV8 可复现变异验证框架与 Python 单测/子进程集成测试。在隔离临时副本中对 FV1～FV7（源码/严格字节码）与 Lean 4 证明执行符号作用域限定变异，采集结构化 ERT 诊断、声明级 Lean 诊断与运行时触达，严格区分七类状态。常规 CI 无需 Lean；真实 Lean 集成可设 `DJOT_FV8_TEST_LEAN=1`。见[变异复核与证据清单](../docs/fv-mutations.md)。 |
| [fv_elisp_scope.py](fv_elisp_scope.py)、[test_fv_elisp_scope.py](test_fv_elisp_scope.py) | 完整可复现 | FV8 目录所用的 Elisp 词法子集与作用域检查。拒绝跨定义、注释或文档字符串内的伪锚点。 |
| [test_fv_lean.py](test_fv_lean.py) | 完整可复现 | FV8 的 Lean 声明边界和诊断分类对照，真实子进程检查由 `DJOT_FV8_TEST_LEAN=1` 启用。 |
| [fv-examples.el](fv-examples.el) | 完整可复现 | 显式加载核心三模块、`djot-mode.el` 及此文件，调用 `djot-fv-examples-run`。单独校准标题树、HTML 属性与行内代码往返的前提，不计入 ERT 触达统计。 |
| [coverage.el](coverage.el) | 完整可复现 | `emacs -Q --batch -l test/coverage.el -f djot-cov-run` 从源码插桩，要求 ERT 无意外失败。见[覆盖口径](corpus/tri_diff.md#源码覆盖率)。 |
| [differential.cjs](differential.cjs) | 完整可复现 | 由 `djot-spec-differential` 调用 Node.js 生成 HTML 对照，输入由脚本和边界样本构造。常规 CI 排除此项。 |

实时 JS 对照要求 `DJOT_JS` 指向 [djot.js 0.3.2 的本地 CommonJS 入口](corpus/README.md#重新生成参考输出)。
以下为 Bash 示例，路径可替换。该命令会逐项比较输出并报告首个差异。

```sh
DJOT_JS=scratch/djot-ref/node_modules/@djot/djot \
  emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit 'djot-spec-differential)"
```

在 `18050a3` 上对照 djot.js 0.3.2 时，此项会以非零状态退出。首个差异为
`[o ![x]([a][]) z](v)`，Elisp 在图片前保留了 `o `，JS 输出中没有这段文字。
此入口检查逐例完全一致。离线 CI 则按冻结基线检查是否新增回退。

### 历史研究原型与阶段回放

| 文件 | 级别 | 输入、入口及预期 |
|---|---|---|
| [initial.el](initial.el) | 完整可复现 | `emacs -Q --batch -l test/initial.el -f djot-initial-check` 单独读取 `f73ec0e` 的两个旧文件。7 项 ERT 触达 45/46 个函数，补例后为 46/46。 |
| [replay/handoff.py](replay/handoff.py)、[replay/handoff.el](replay/handoff.el) | 完整可复现 | `python -B test/replay/handoff.py` 要求截至 `d81e236` 的 100 个第一父提交。核对第 4、48、84 项。仅报告本地 event-vector 对象是否可用，单分支克隆缺少它也能完成主线回放。 |
| [replay/pull.py](replay/pull.py)、[replay/pull.el](replay/pull.el)、[replay/pull.patch](replay/pull.patch) | 完整可复现 | `python -B test/replay/pull.py` 在临时目录比较 `b56a149`、应用补丁后的副本和 `009f1c0`。默认每版源码核对 599 份，字节码 15,099 份。加 `--full-source` 扩至全部源码样本。 |

### 哪些历史数字还能验证

| 实验 | 等级 | 证据与限制 |
|---|---|---|
| [第三轮 J3 状态反馈变异](../docs/history/quality-audit-3/feedback.md) | 部分可复现 | [保留样本的重放](corpus/tri_diff.md)可核对 13 对例子、57 份词条输入及当前三方输出。主线 `194f65d` 与原分支 `ed9a199` 的 `djot.el` 相同，可和 `d630fe3` 比较。 |
| J3 原始反馈组与对照组的完整增长轨迹 | 仅保留研究结论 | 原生成器及逐轮选择顺序未入库，无法从种子和摘要恢复全部 131,072 次变异的状态序列。 |
| [第四轮 J7](../docs/history/quality-audit-4/hotspots.md)和 [F2](../docs/history/quality-audit-4/rebuild.md) 原测量 | 部分可复现 | 报告和 CSV 可核对汇总值。合成构造和分阶段方法已进入基准。原计时驱动与逐轮日志未入库，133 篇 Org 转换稿仅本机保留。新测量不能恢复原批次。 |
| [第一轮暂缓实验](../docs/history/roadmap-special-gpt-20261219.md) | 部分可复现 | 正式回归在主线。原始实验工具如 `3c80ba5:test/audit/mutate.py` 需要本机归档对象，普通克隆不含该分支。 |

历史文件保留原入口。查询原型依赖旧缓存字段，阶段计时依赖旧解析器布局。
离线快照、实时三方渲染、历史回放各自检查不同契约。保留其独立入口，避免合并后失去旧版本的对照。
