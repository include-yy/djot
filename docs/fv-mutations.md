# FV8 变异复核与验证证据交接

本页汇总 `djot.el` 形式化验证专项（FV0～FV8）的可复现变异框架、全阶段变异复核结果、
三个 Lean 4 证明文件的最终审计以及长期维护的验证证据清单。
阶段复现与局部边界见[形式化验证计划](formal-verification.md)，复杂度分析见[复杂度说明](complexity.md)。

## 可复现变异工具

[fv_mutations.py](../test/fv_mutations.py) 在临时目录隔离运行，不修改正式工作区或既有字节码。
每次执行先核对未变异基线通过，再对每条变异校验上下文唯一匹配（必须恰为 1 处），
自动重编依赖源码摘要的测试文件（`test/djot-fv-inline.el`、`test/djot-fv-cost.el`），
并在字节码模式下核对核心 `.elc` 确实发生变化。框架自身由[单元测试](../test/test_fv_mutations.py)覆盖。

```sh
# 列出全部已登记变异
python -B test/fv_mutations.py --list

# 按阶段、类别或单项运行（默认严格字节码，可换 --mode el 或 both）
python -B test/fv_mutations.py --stage FV7 --mode both
python -B test/fv_mutations.py --category cost --mode el
python -B test/fv_mutations.py --id FV4-07,FV5-08,FV6-07 --mode both

# 运行全量 Elisp 严格字节码 + Lean 4 变异并导出机器可读 JSON
python -B test/fv_mutations.py --include-lean --mode elc --json scratch/fv8.json

# 仅运行 Lean 4 证明变异
python -B test/fv_mutations.py --lean-only
```

### 结果分类规则

工具严格区分以下七类结果，禁止将编译失败、语法损坏、加载错误或 0 测试误计为检出。

| 分类 | 判定条件 |
|---|---|
| `Killed` | 补丁唯一命中、严格编译通过、核心 `.elc` 有变化、ERT 报告 `Ran N tests`（`N > 0`）且 `unexpected > 0`；Lean 下为非语法错误引起的类型或证明失败 |
| `Survived` | 有效变异编译运行正常，但目标测试全部通过（`unexpected = 0`）或 Lean 仍严格通过 |
| `Equivalent` | 经独立分析在目标契约下与原实现等价（代码中显式登记 `rationale`），且测试通过 |
| `Unreached` | 目标路径未实际执行（保留给未触达分支分析，须显式标注） |
| `Invalid` | 补丁 0 匹配或多处匹配、Elisp 严格字节编译报错、字节码未变化、加载失败无 ERT 摘要，或 Lean 报语法/未知标识符错误 |
| `Timeout` | 单项子进程超出 `--timeout`（默认 60 秒） |
| `Infrastructure error` | 基线未通过、选择器命中 0 测试、或未找到 Emacs / Lean 可执行文件 |

## 阶段性变异复核汇总

本轮精选 **53 项**有代表性的高信噪比变异（47 项 Elisp + 6 项 Lean），覆盖 FV1～FV7 的正确性、
内部状态、性能/资源上界以及三个 Lean 证明文件，涵盖历史真实缺陷（如 `FV2-03` 方括号双重降级误恢复）
与低侵入源码插桩考验（如 `FV4-07`、`FV7-05` 的手写只读 `O(n)` 扫描）。

### 实测统计（Emacs 30.1 + Lean 4.22.0）

| 运行批次 | 范围 | 总计 | Killed | Equivalent | Survived | Invalid | Timeout |
|---|---|---:|---:|---:|---:|---:|---:|
| 首轮全量（补测前，52 项） | FV1～FV7（`.elc`）+ Lean | 52 | 49 | 0 | 2 | 1 | 0 |
| 终轮全量（补测后，53 项） | FV1～FV7（`.elc`）+ Lean | 53 | 52 | 1 | 0 | 0 | 0 |
| 性能退化源码交叉（12 项） | 全部 `cost` 类（`.el`） | 12 | 12 | 0 | 0 | 0 | 0 |

**首轮暴露的三处问题与处理：**

1. **`FV1-05`（首轮 `Invalid`）**：测试补丁手写遗漏一处 `progn` 闭合括号，触发 `End of file during parsing`。
   分类器准确判为 `Invalid` 而未误计为 `Killed`；补齐括号后在 `.el` / `.elc` 双轨均由 `djot-fv-attribute-cache` 检出。
2. **`FV5-08`（首轮 `Survived`）**：关闭[后缀占位检查](../djot-incremental.el#L1566) `djot--edit-heading-suffix-used-p` 后，
   对 `# a-1\n\n# a\n\n# a\n` 将首行改为 `# b`，增量缓存会保留错误 `id="a-2"`（冷启动应为 `id="a-1"`）。
   在[编辑定向测试](../test/djot-fv-edits.el#L735)补入该历史后，`.el` / `.elc` 双轨均由 `djot-fv-edits-local-rules` 检出。
3. **`FV6-07`（首轮 `Survived`）**：在[HTML 属性分发](../djot-html.el#L114)中丢弃生成类与大写属性的合并时，
   `` $`x`{CLASS=foo} `` 丢失 `math inline`，带大写属性的任务列表丢失 `task-list`。
   在[手写 HTML 样例](../test/djot-fv-events.el#L285)补入两类结构后，`.el` / `.elc` 双轨均由 `djot-fv-events-literal-fragments` 检出。

**登记的等价变异：**

- **`FV6-EQ1`（`Equivalent`）**：将[标题开头 helper](../djot-html.el#L155) `djot--push-heading-open` 的 `(<= lvl 6)`
  改为 `(<= lvl 5)`，使六级无属性标题走通用 `(format "<h%d" lvl)` 路径。对所有事件与 HTML 输出严格等价，
  仅改变 `<h6>` 的预分配字符串常量复用，因此在功能契约下归类为 `Equivalent`。

### 53 项变异分组索引

| 阶段 | 数量 | 涵盖的代表性破坏 | 主要捕获测试 |
|---|---:|---|---|
| FV1 | 6 | 三态塌缩、围栏方向反转、漏写/仅写首键、成功清表、禁用缓存（`cost`） | `djot-fv-attribute-cache`、`djot-fv-prefix-equivalence`、`djot-fv-cost-attr-cache` |
| FV2 | 8 | `next-hit` `<` 改 `<=`、错误截断片尾、还原方括号双重降级 bug、回挂丢前驱、漏恢复括号栈、删 pending 保护、禁用连串折叠（`cost`）、禁用缺失 `]` 缓存（`cost`） | `djot-fv-inline-dispatch`、`djot-fv-stack-brackets`、`djot-fv-stack-pairs`、`djot-fv-cost-inline-work` |
| FV3 | 5 | 原始八位丢多字节标记、折叠误删孤立 CR、长多字节跳过折叠、二分 `<` 改 `<=`、表格反斜杠步进错 | `djot-fv-text-joins`、`djot-fv-text-refs`、`djot-fv-text-smaps` |
| FV4 | 7 | 后缀漏移起点、覆盖清枢轴偏移、重分段漏增量、原地污染旧 `chunk`、漏迁 `paths`、额外全量展开（`cost`）、手写只读 `O(n)` 扫描（`cost`） | `djot-fv-index-*`、`djot-fv-cost-index-ops` |
| FV5 | 8 | 每次编辑全清缓存（`cost`）、裁尾漏改块末端、标题改名漏写/漏删 `used-ids`、漏设 `stale-links`、忽略内部代码围栏、漏平移子项索引、关后缀占位守卫 | `djot-fv-edits-local-rules`、`djot-fv-edits-interrupt-recovery`、`djot-fv-edits-seeded` |
| FV6 | 8 | 删脚注刷新保护、破坏属性小写优先、破坏嵌套图片 `alt`、禁自动标题、漏恢复 `div` 紧列表、忽略已刷出片段、丢生成类合并，外加 1 项等价变异 `FV6-EQ1` | `djot-fv-events-*` |
| FV7 | 5 | 绕过简单定界符懒建表、自动链接 `>` 停扫失效、脚注重复搬运、HTML 刷新阈值差一、`djot--edit-locate` 额外只读线性扫描 | `djot-fv-cost-*` |
| LEAN | 6 | 反转 `tighter`、恒假 `blocks`、删 `guardedRestore` 守卫、`replay` `<` 改 `<=`、`trimEnd` 改 `shift`、`locateLoopSteps` 步数加倍 | Lean 4.22.0 `-DwarningAsError=true` |

## Lean 证明最终审计

三个 Lean 4 文件均在 Lean 4.22.0 `-DwarningAsError=true` 下零警告通过，仅导入 `Std`，
全文零 `sorry`、零 `admit`、零自定义 `axiom`。所有 `#print axioms` 输出仅包含标准公理
（`propext`、`Quot.sound`、`Classical.choice`）。离线 CI 与常规使用无 Lean 依赖。

| 文件 | 行数 | 定理数 | 公理检查 | 核心证明内容 | 省略的状态转换及 Elisp 接管 |
|---|---:|---:|---:|---|---|
| [AttrCache.lean](../test/lean/AttrCache.lean) | 947 | 42 | 21 | 物理前缀压缩、容器栈围栏最小宽、`derived_aligned` 轨迹约束、惰性建表动态执行等价、单步命中保留与全路径记忆、`3N` 键数上界 | 字符级词法扫描、真实 `fpos`/Tab/CRLF 识别、可变表对象共享由 `djot-fv-prefix.el`、`djot-fv-attrs.el`、`djot-fv-cost.el` 覆盖 |
| [Inline.lean](../test/lean/Inline.lean) | 266 | 10 | 6 | 单调游标复用等价、累计扫描位置上界 `n - beg`、带幽灵资格 `live` 的压栈/降级/守卫退栈/重挂回及任意有限步组合 `multi_step_spec` | 正则匹配本身、圆括号独立槽、字面方括号平衡、暂存链接目标、否定缓存与未闭合构造由 `djot-fv-inline.el`、`djot-fv-stack.el`、`djot-fv-cost.el` 覆盖 |
| [IntervalIndex.lean](../test/lean/IntervalIndex.lean) | 1,333 | 36 | 19 | 隐式二分树展开等价、任意有限步平移/裁尾/同数覆盖/重分段与绝对坐标等价、按槽/按位置查找、包含定位、平移与查找 `⌊log₂ n⌋ + 1` 步数上界、展开精确 `n` 节点数、负槽反例 | `chunk-delta`、旧对象复制 vs 复用、`paths` 哈希表迁移、列表项子索引与实际刷新中断由 `djot-fv-index.el`、`djot-fv-edits.el`、`djot-fv-cost.el` 覆盖 |

## 验证证据清单（最终交接矩阵）

下表区分五类证据强度：**数学证明**（对模型内任意规模成立）、**有界穷举**（对给定有限域无遗漏）、
**随机/种子差分**（给定种子与步数内一致）、**定向变异**（证实对应保护能失败）、
**经验基准**（特定构建与输入下的耗时和分配参考）。

| 性质与契约 | 正式实现 | Lean 定理与前提 | Elisp 测试与独立模型 | 代表性变异 | 工作量已证／已测边界 | 剩余风险与已知限制 |
|---|---|---|---|---|---|---|
| 多行块属性失败缓存等价与空间 | `djot--attr-context`、`djot--next-attr-line`、`djot--try-block-attrs-src` | `derived_aligned`、`runDynamic_equiv`、`runDynamic_size`、`attempt_remembers_all`（前提：确定性行级 `Scanner`） | `djot-fv-prefix.el`（787,081 次续行）、`djot-fv-attrs.el`（324,544 历史 + 4,096 整篇）、`djot-fv-cost.el` | `FV1-01`～`FV1-06`、`LEAN-01`/`02` | 已证键数 `≤ 3N`；实测线性族续行 `≤ 3L`、共享上下文对象身份、惰性建表 | 字符级词法器未在 Lean 建模；混合引用与列表阶梯前缀仍为 `O(D × L)` |
| 行内游标复用与扫描上界 | `djot--push-inlines` | `replay_spec`、`run_spec`（前提：起点无关触发器、单调查询 `Legal`） | `djot-fv-inline.el`（27,993 短串 + 4,096 种子五路对照）、`djot-fv-cost.el` | `FV2-01`/`02`、`FV7-01`/`02`、`LEAN-04` | 已证扫描位置（含命中）`≤ n - beg`；实测零重叠、简单文本 0 次建表、自动链接停在 `>` | 触发正则内部匹配与原生编译内联未形式化；反引号/长多字节底层 C 缓存另看基准 |
| 行内同类前驱与方括号降级 | `djot--pop-through`、`djot--pair-delimiter`、`djot--pair-close-bracket`/`paren` | `push_spec`、`demote_spec`、`pop_spec`、`reattach_spec`、`multi_step_spec`（前提：栈内身份互异） | `djot-fv-stack.el`（5,460 混合栈 + 87,381 方括号全表枚举）、`djot-fv-cost.el` | `FV2-03`～`FV2-08`、`LEAN-03` | 实测混合引号线性帧数、未配对连串 1 次折叠、缺失 `]` 缓存 `≤ 2` 次全文查 | 语法如何触发降级与目标暂存依赖 Elisp 有限枚举；未解析嵌套图片 `:reference` 按规范为二次 |
| 多字节编码、行连接与源码映射 | `djot--text-chars`、`djot--join-lines`、`djot--normalize-ref`、`djot--slice-map-pos`/`end`、`djot--table-row` | 无（字符编码与 Emacs 内部表示不适合纯抽象建模） | `djot-fv-text.el`（143,646 切片、23,760 引用、27,626 查找、1,555 表格行 + 8,192 种子） | `FV3-01`～`FV3-05` | 实测长多字节复用分支命中（7 次复用 / 32 次回退）、7/8/9 段二分边界 | `djot--table-row-p` 块级快检未纳入 FV3 独立枚举（由主测试与语料覆盖） |
| 增量区间索引代数与访问步数 | `djot--edit-locate`/`shift`/`containing`/`expand-offsets`/`localize`/`overwrite`/`resize`/`trim-tail` | `shift_expand_commute`、`trimEnd_spec`、`locateByPos_spec`、`resize_spec`、`multi_step_index_spec`、`editShift_steps_log`、`editLocateSteps_log`、`expandOffsetsSteps_eq`（前提：`slot < n`、`slot ≥ 0`、`ValidIntervals`） | `djot-fv-index.el`（900 次平移 + 1,024 历史全槽快照）、`djot-fv-cost.el`（8 函数源码插桩） | `FV4-01`～`FV4-07`、`FV7-05`、`LEAN-05`/`06` | 已证平移/查找 `≤ ⌊log₂ n⌋ + 1`、展开精确 `n`；实测原始向量读写、字段读写与循环步全部命中紧界 | `djot--edit-resize` 隐含 `slot < n`；插桩覆盖源码与重编字节码，未验证原生编译直接调用 |
| 编辑历史、快照与中断原子性 | `djot--edit-after*`、`djot--edit-refresh-ranges`、`djot--edit-publish-ranges`、`djot--edit-prepare-prose` | 无（涉及缓冲区钩子、撤销列表、缩窄与 `quit` 信号） | `djot-fv-edits.el`（256 种子历史三时序、11 条定向规则、5 处中断、缩减器） | `FV5-01`～`FV5-08` | 实测 8 类局部规则全部真实发布（630 范围）、5 处中断原子恢复、全历史旧快照零改写 | `inhibit-quit` 临界区未强行注入异步信号；借换行更新块末端仅在扩展检查触发 |
| Pull 交接、脚注与 HTML 渲染 | `djot--html-resume`、`djot--render-html-string`、`djot--push-image`、`djot--pass1-merge-notes`、`djot-export-html` | 无（以短流全点枚举和长流阈值实测替代） | `djot-fv-events.el`（571 交接点、18 标题点、1,026 事件脚注、4,100 事件刷新）、`djot-fv-cost.el` | `FV6-01`～`FV6-07`、`FV6-EQ1`、`FV7-03`/`04` | 实测脚注合并转移精确 `F - 1`、重复/成环入队 `O(不同标签)`、独立段 Pull 队列 `≤ 4`、2/4 次真实刷新 | `djot-fv--ev-render-tail` 对部分无状态标签属性仍复用正式序列化（由 4 篇手写 HTML 守卫）；单大 `div` 批峰值仍可达 `E`；共享长网址 HTML 输出按规范为二次 |
| 递归深度、栈峰值与资源基准 | Pass 1 `cstack`、Pass 2 `frames`、索引结构与 `bench/` | 无（运行时求值深度与 GC 依赖实际 Emacs 构建） | `djot-fv-cost.el`（`max-lisp-eval-depth = 400` 跑 256 层）、`bench/bench-depth.el`、`bench/bench-scaling.el` | 结构与深度回归 | 实测 `cstack` 峰值精确 `D + 1` 并回落至 1、索引槽位 `6R / 5B`、30.1 校准分配与 32.0.50 MPS 不可测自动降级 | 不存在对任意 Djot 输入的全局线性时间或内存峰值证明；耗时与 GC 仅在同构建受控基准下可比 |
