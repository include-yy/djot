# FV8 变异复核与验证证据交接

本页汇总 `djot.el` 形式化验证专项（FV0～FV8）的可复现变异框架、全阶段变异复核结果、
三个 Lean 4 证明文件的最终审计以及长期维护的验证证据清单。
阶段复现与局部边界见[形式化验证计划](formal-verification.md)，复杂度分析见[复杂度说明](complexity.md)。

## 可复现变异工具

[运行器](../test/fv_mutations.py)把每个变异放在独立临时副本中。每种语言先验证所选基线。
跳过基线的报告明确标为 `auditable: false`。字节码模式重编受影响模块及依赖源码摘要的测试，
并要求目标核心 `.elc` 与基线不同。源码模式直接显式加载 `.el`。

[Elisp 锚点检查](../test/fv_elisp_scope.py)识别目录使用的词法形式，跳过注释、文档字符串及引用数据中的伪代码，
允许替换完整的引用值。Lean 检查区分带属性或缩进的声明、声明头和证明体，匿名例子按文件内出现顺序编号。
两者均要求目标唯一、替换有效且不越过定义边界。支持范围限于本目录使用的语法子集。

**ERT 证据。** 基线、变异和触达探针共用结构校验。批处理摘要、唯一测试名、结果类型、计数和退出码须一致。
变异与基线运行同一组测试。手写断言经 [djot-fv-fail](../test/djot-fv.el#L18) 抛出 `djot-fv-failure`，
也接受 ERT 自身的 `ert-test-failed`。即使 `should` 或生成器重抛异常，普通 `error` 仍不记分。
调用栈仅供排查。目录的 `property` 供审查者核对，自动判定依据是条件和测试名单，无法证明每条断言的语义。

**触达证据。** 目标测试全通过后，在独立源码进程统计函数入口 `entry_count` 和满足参数条件
`reach_expr` 的次数 `reach_count`。后者依赖对条件与目标分支关系的人工核对。
缺少条件时只记录入口，分支触达为未知。探针失败时保留诊断并丢弃局部计数。
检出项的 `reached` 来自性质失败推断，具体来源见 `reach_detail`。

**Lean 证据。** 使用 Lean 4.22.0 的 `--json -DwarningAsError=true`，核对文件、位置、诊断类别和证明义务。
严格模式升级的 linter 警告保留在报告中，单独出现时不算证明失败。资源耗尽、命题本身类型错误、
模型定义错误和证明正文失败分别处理。无法确认来源或类别的诊断不计分。

**复现记录。** 第 3 版 JSON 保存运行器、测试及相关源码摘要，完整变异规格、工具版本、各阶段退出码、
诊断与可重放的 `repro_argv`。选择器错误也写入本次结果。后续工具缺失时保留已完成的批次。
`total` 和 `counts` 只统计实际返回的变异结果，整批失败另看 `status`、`error` 和 `exit_code`。

[框架测试](../test/test_fv_mutations.py)、[作用域测试](../test/test_fv_elisp_scope.py)及
[Lean 诊断测试](../test/test_fv_lean.py)随 Python 测试发现。普通 CI 不依赖 Lean。
启用真实 Lean 对照时可通过 `LEAN` 指定可执行文件。

```sh
# 列出全部已登记变异
python -B test/fv_mutations.py --list

# 按阶段、类别或单项运行（默认严格字节码，可换 --mode el 或 both）
python -B test/fv_mutations.py --stage FV7 --mode both
python -B test/fv_mutations.py --category cost --mode el
python -B test/fv_mutations.py --id FV2-02,FV6-EQ1,FV7-EQ1,FV7-EQ2 --mode both

# 运行全量 Elisp 严格字节码 + Lean 4 变异并导出可审计 JSON（含工具版本、源码摘要、逐项诊断与复现命令）
python -B test/fv_mutations.py --include-lean --mode elc --json scratch/fv8.json
python -B test/fv_mutations.py --mode el --json scratch/fv8-el.json

# 仅运行 Lean 4 证明变异
python -B test/fv_mutations.py --lean-only

# 运行包含真实 Lean 子进程对照（7 -> "oops" vs 7 -> 8）的框架自测
DJOT_FV8_TEST_LEAN=1 python -B -m unittest discover -s test -p "test_fv*.py" -v
```

### 结果分类规则

全部为 `Killed` 或 `Equivalent` 时返回 0。存在存活、未触达、无效或单项超时则返回 1。
基础设施错误、基线失败、工具缺失或过滤项无效优先返回 2。基线超时在对应阶段记录 `Timeout`，整批返回 2。

| 分类 | 判定条件 |
|---|---|
| `Killed` | 至少一条明确的性质或证明义务失败，所有此类失败均在对应的预期名单内，无意外异常、跳过或不一致证据 |
| `Survived` | 有效变异通过全部目标测试且未证实未触达（或无法确认触达），或 Lean 在 `-DwarningAsError=true` 下仍接受变异文件 |
| `Equivalent` | 全部目标测试通过、运行时探针证实目标分支真实触达（`reach_count > 0`），且登记了独立契约等价说明 `rationale` |
| `Unreached` | 全部目标测试通过，但运行时探针实测目标路径命中为 0（即使人工预标为等价也不得记为 `Equivalent`） |
| `Invalid` | 符号缺失或重复、补丁 0/多处匹配、Elisp 严格字节编译报错、字节码未变化、触发意外运行时异常（如 `file-missing`、`arith-error`、生产代码裸 `error`）、失败测试名超出预期范围，或 Lean 报语法/未知标识符/非证明声明（如 `def`）错误 |
| `Timeout` | 单项字节编译、ERT 执行、触达探测或 Lean 校验子进程超出 `--timeout`（默认 60 秒） |
| `Infrastructure error` | 工具缺失或启动失败、基线失败或超时、选择器命中 0 测试、存在跳过项、结构化报告缺失或与退出码矛盾、测试框架异常（如 `no-catch`），或 Lean 无诊断非零退出/文件读取错误 |

## 阶段性变异复核汇总

- `776cdda` 的 53 项包括最初的 FV5、FV6 补测。首轮工具会误收缺文件异常、定义类型错误及无诊断退出。
- `6b0f568` 的 65 项加入结构化诊断、内部操作计数和带返回值的成本模型。
  第二轮复核另发现普通错误重抛、失败探针和 Lean 警告仍可能获分，以及下表的八种性能退化。
- 第三轮目录共 75 项，含 66 项 Elisp 和 9 项 Lean。继续保留早期检出项，并为误报增加反向对照。
- 当前目录共 78 项，含 68 项 Elisp 和 10 项 Lean。新增三项见下表末三行。
- LEAN 变异改的是模型，只说明证明确实依赖被改的定义，不能说明 Elisp 有同样的保护。
  这些样本用于验证具体保护，不能换算为未知缺陷的检出率。

| 新增编号 | 对照及其期望 |
|---|---|
| FV7-15、16 | 续行重复查表、交替写入不同阈值再恢复。检查写入 ≤ 入栈 ≤ 查表 ≤ 续行，并核对放宽例的实际覆写次数 |
| FV7-17、18 | 目标解码两次、在 `cond` 测试中重扫到末尾。分别验证精确调用次数与搜索距离 |
| FV7-19、20 | 带路径合段和清洁前缀拆段逐槽全扫。核对三组样例的向量读取、循环、字段、复制及对象身份 |
| FV7-21、22 | 在函数引用的 lambda 内再次遍历脚注，在每个图片子事件上执行 `nthcdr`。验证表项访问和剩余游标遍历 |
| FV7-EQ2 | 在独立的替代文字片段列表上用 `reverse`。输出和游标读取相同，额外列表分配不属于本项等价契约 |
| LEAN-09 | 只在按位置查找的左分支漏计递归步。由任意规模的深度等式和位置见证共同检出 |
| FV1-07 | 同宽 div 改关外层。FV1.3 现比较确切槽号，此前只有一条手写用例能检出 |
| FV1-08 | 相邻缩进不再合并。公开输出不变，只有[模型向量](formal-verification.md#模型向量与代码漂移)能发现证明已与代码脱节 |
| LEAN-10 | 在模型中作与 FV1-07 相同的改动，`matchingDiv_closes` 所依赖的归纳引理失败 |

### 实测统计（Emacs 30.1 + Lean 4.22.0）

| 基线 / 批次 | 范围 | 总计 | Killed | Equivalent | Survived | Unreached | Invalid | Timeout |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 首轮基线 `776cdda`（补测后） | FV1～FV7（`.elc`）+ Lean | 53 | 52 | 1 | 0 | 0 | 0 | 0 |
| 第二轮 `6b0f568` | FV1～FV7（`.elc`）+ Lean | 65 | 63 | 2 | 0 | 0 | 0 | 0 |
| 第二轮源码交叉 | 全部 `cost` 类（`.el`） | 21 | 20 | 1 | 0 | 0 | 0 | 0 |
| 第三轮（基于 `6b0f568`） | FV1～FV7（`.elc`）+ Lean | 75 | 72 | 3 | 0 | 0 | 0 | 0 |
| 第三轮源码交叉 | 全部 Elisp（`.el`） | 66 | 63 | 3 | 0 | 0 | 0 | 0 |
| 第四轮（基于 `9c70a4a` 加本轮改动，Emacs 31.1） | FV1～FV7（`.elc`）+ Lean | 78 | 75 | 3 | 0 | 0 | 0 | 0 |

第三轮两种加载模式下，66 项 Elisp 的分类和失败测试名单逐项一致。三个等价对照的
「满足条件 / 进入函数」分别为无属性六级标题 8/104、非空索引定位 189/189、带来源图片 2/2。
这些是单独运行源码探针的结果。严格字节码下的行为检查另行执行。

### 历史对照与等价项

1. **`FV5-08`（首轮补测）**：关闭[后缀占位检查](../djot-incremental.el#L1553) `djot--edit-heading-suffix-used-p` 后，
   对 `# a-1\n\n# a\n\n# a\n` 将首行改为 `# b` 会保留错误 `id="a-2"`。已由[编辑定向测试](../test/djot-fv-edits.el#L737)锁定。
2. **`FV6-07`（首轮补测）**：[HTML 属性分发](../djot-html.el#L139)丢弃生成类与大写属性合并时，
   `` $`x`{CLASS=foo} `` 丢失 `math inline`，任务列表丢失 `task-list`。已由[手写 HTML 样例](../test/djot-fv-events.el#L303)锁定。
3. **`FV2-02` `no-catch` 消除（第二轮）**：[行内边界测试](../test/djot-fv-inline.el#L385)改为经由
   `djot-fv--inline-output-checked` 捕获 `djot-fv-inline` 抛出并转为 `djot-fv-failure`，不再出现未捕获 `no-catch`。
4. **FV7 内部工作量对照（第二轮新增 `FV7-06`～`FV7-14` 及 `LEAN-07`/`08`）**：
   补齐重复 `puthash`、跨层额外遍历 `parent`、`djot--scan-destination` 扫至串尾、禁用缺失 `}` 缓存、
   `mapc` / `seq-doseq` / `cl-count-if` 间接只读扫描、仅负增量线性扫描、清洁前缀多余 `copy-sequence`、
   输出和回调不变的脚注二次只读 `maphash`、图片每子事件额外遍历剩余 `cursor` 链表，以及 Lean 左支少计 `+ 0` 与漏访问右子树。
5. **等价变异的适用范围**
   - **`FV6-EQ1`（`Equivalent`，`reach_count > 0`）**：[djot-fv-events.el](../test/djot-fv-events.el#L308)新增无属性 `###### H6\n` 正例。
     将[标题开头 helper](../djot-html.el#L530) `djot--push-heading-open` 的 `(<= lvl 6)` 改为 `(<= lvl 5)` 后，
     六级无属性标题落入第二层 `(<= lvl 6)` 分支，仍从预建向量 `djot--heading-open-tags` 取出 `"<h6"` 再拼 `">"`（并未调用 `format`），
     仅多分配 1 个 cons 单元而输出 HTML 严格等价。
   - **`FV7-EQ1`（非空索引入口）**：将[区间定位](../djot-incremental.el#L242)中的 `(aref index mid)`
     替换为等价的 `(elt index mid)`。FV7.3 插桩准确计入向量读取并满足精确等式 `vec-reads == loop-steps`，
     入口次数与循环体内实际读取次数分开解释。
   - **`FV7-EQ2`** 在[生成图片替代文字](../djot-html.el#L212)时反转独立的片段列表。
     E1 将变异定位到 `djot--consume-image-alt`。触达条件要求保留 `alt`，且描述以文字和嵌套图片开头。
     同样深度的未解析命名图片仅推进游标，不收集文字。

### 78 项变异分组索引

| 阶段 | 数量 | 涵盖的代表性破坏 | 预期保护测试 / 定理 |
|---|---:|---|---|
| FV1 | 8 | 三态塌缩、围栏方向反转、漏写/仅写首键、成功清表、禁用缓存（`cost`）、同宽 div 关错层、拆开相邻缩进 | `djot-fv-attribute-cache`、`djot-fv-prefix-equivalence`、`djot-fv-cost-attr-cache`、`djot-fv-model-lean-vectors` |
| FV2 | 8 | `next-hit` `<` 改 `<=`、错误截断片尾、还原方括号双重降级 bug、回挂丢前驱、漏恢复括号栈、删 pending 保护、禁用连串折叠（`cost`）、禁用缺失 `]` 缓存（`cost`） | `djot-fv-inline-dispatch`、`djot-fv-inline-boundaries`、`djot-fv-stack-brackets`、`djot-fv-stack-pairs`、`djot-fv-cost-inline-work` |
| FV3 | 5 | 原始八位丢多字节标记、折叠误删孤立 CR、长多字节跳过折叠、二分 `<=` 改 `<`、表格反斜杠步进错 | `djot-fv-text-slices`、`djot-fv-text-joins`、`djot-fv-text-refs`、`djot-fv-text-smaps` |
| FV4 | 7 | 后缀漏移起点、覆盖清枢轴偏移、重分段漏增量、原地污染旧 `chunk`、漏迁 `paths`、额外全量展开（`cost`）、手写只读 `O(n)` 扫描（`cost`） | `djot-fv-index-*`、`djot-fv-cost-index-ops` |
| FV5 | 8 | 每次编辑全清缓存（`cost`）、裁尾漏改块末端、标题改名漏写/漏删 `used-ids`、漏设 `stale-links`、忽略内部代码围栏、漏平移子项索引、关后缀占位守卫 | `djot-fv-edits-local-rules`、`djot-fv-edits-interrupt-recovery`、`djot-fv-edits-seeded` |
| FV6 | 8 | 删脚注刷新保护、破坏属性小写优先、破坏嵌套图片 `alt`、禁自动标题、漏恢复 `div` 紧列表、忽略已刷出片段、丢生成类合并，外加实测触达的等价变异 `FV6-EQ1` | `djot-fv-events-*` |
| FV7 | 24 | 绕过简单定界符懒建表、自动链接 `>` 停扫失效、脚注重复回调（`state`）与二次只读 `maphash`（`cost`）、HTML 刷新阈值差一、`locate` 线性预扫、重复 `puthash`、`pop-through` 额外遍历 `parent`、`scan-destination` 扫至串尾、禁用缺失 `}` 缓存、`shift` `mapc` 与负增量全扫、`resize` 清洁前缀多余复制、图片每子事件遍历剩余 `cursor`，另含上表八种退化及 `FV7-EQ1`、`FV7-EQ2` | `djot-fv-cost-*`、`djot-fv-events-flush-boundaries` |
| LEAN | 10 | 反转 `tighter`、恒假 `blocks`、`matchingDiv` 的 `<` 改 `≤`、删 `guardedRestore` 守卫、`replay` `<` 改 `<=`、`trimEnd` 改 `shift`、`locateLoopTraced` 仅左支 `+2` 多计与 `+0` 少计、`expandOffsetsTraced` 漏访问右子树、按位置少计 | Lean 4.22.0 声明级证明义务失败 |

## Lean 证明最终审计

三个 Lean 4 证明文件均在 Lean 4.22.0 `-DwarningAsError=true` 下零警告通过，仅导入 `Std`，
全文零 `sorry`、零 `admit`、零自定义 `axiom`。所有 `#print axioms` 输出仅包含标准公理
（`propext`、`Quot.sound`、`Classical.choice`）。离线 CI 与常规使用无 Lean 依赖。

| 文件 | 行数 | 公开定理 | 私有引理 | 公理检查 | 核心证明内容 | 省略的状态转换及 Elisp 接管 |
|---|---:|---:|---:|---:|---|---|
| [AttrCache.lean](../test/lean/AttrCache.lean) | 1,057 | 43 | 1 | 22 | 物理前缀压缩、容器栈围栏最小宽、围栏关闭的确切帧 `matchingDiv_closes`、`derived_aligned` 轨迹约束、惰性建表动态执行等价、单步命中保留与全路径记忆、`3N` 键数上界 | 字符级词法扫描、真实 `fpos`/Tab/CRLF 识别、可变表写入与对象共享由 `djot-fv-prefix.el`、`djot-fv-attrs.el`、`djot-fv-cost.el` 覆盖 |
| [Inline.lean](../test/lean/Inline.lean) | 280 | 9 | 1 | 6 | 单调游标复用等价、累计扫描位置上界 `n - beg`、带幽灵资格 `live` 的压栈/降级/守卫退栈/重挂回及任意有限步组合 `multi_step_spec` | 正则匹配本身、圆括号独立槽、字面方括号平衡、暂存链接目标、否定缓存、父链遍历与未闭合构造由 `djot-fv-inline.el`、`djot-fv-stack.el`、`djot-fv-cost.el` 覆盖 |
| [IntervalIndex.lean](../test/lean/IntervalIndex.lean) | 1,499 | 41 | 4 | 26 | 隐式二分树展开等价、任意步平移/裁尾/同数覆盖/重分段与绝对坐标等价、按槽/按位置查找、包含定位、统一结果与步数递归（`shiftLoop`、`locateLoopTraced`、`expandOffsetsTraced`）、结果投影等价（`editLocateTraced_fst`、`expandOffsetsTraced_fst`）、对数上界、任意规模的 `editLocateSteps_eq_depth` 与精确步数见证（`editLocateSteps_16_0 = 5`、`editLocateSteps_16_15 = 4`、`expandOffsetsTraced_snd = hi - lo`）、负槽反例 | `chunk-delta`、旧对象复制 vs `eq` 复用、`paths` 哈希表迁移、列表项子索引与实际刷新中断由 `djot-fv-index.el`、`djot-fv-edits.el`、`djot-fv-cost.el` 覆盖（相对 `7b4a418` 基线的 30 条公开定理、3 条私有引理保持全部原签名不变，新增 11 条公开定理与 1 条私有引理） |

## 验证证据清单（最终交接矩阵）

下表区分五类证据强度：**数学证明**（对模型内任意规模成立）、**有界穷举**（对给定有限域无遗漏）、
**随机/种子差分**（给定种子与步数内一致）、**定向变异**（证实对应保护能失败）、
**经验基准**（特定构建与输入下的耗时和分配参考）。

| 性质与契约 | 正式实现 | Lean 定理与前提 | Elisp 测试与独立模型 | 代表性变异 | 工作量已证／已测边界 | 剩余风险与已知限制 |
|---|---|---|---|---|---|---|
| 多行块属性失败缓存等价、真实写入与前缀步数 | `djot--attr-context`、`djot--match-prefix-on-line`、`djot--next-attr-line`、`djot--try-block-attrs-src` | `derived_aligned`、`runDynamic_equiv`、`runDynamic_size`、`attempt_remembers_all`、`matchingDiv_closes`（前提：确定性行级 `Scanner`） | `djot-fv-prefix.el`（787,081 续行、11,204 个围栏槽号）、`djot-fv-model.el`（400 栈）、`djot-fv-attrs.el`（324,544 历史 + 4,096 整篇）、`djot-fv-cost.el`（无重查污染的源码插桩） | `FV1-01`～`FV1-08`、`FV7-06`/`15`/`16`、`LEAN-01`/`02`/`10` | 已证键数 `≤ 3N`；实测 `quote-shared-32` 精确 90 步且 30 键共享 1 非空前缀、成功路径峰值 16/写回 0、阈值放宽异值覆写、`puthash-same == 0`、早拒绝阶梯 2/2 步、完整续行阶梯 32/64/96 步 | 字符级词法器未在 Lean 建模；混合引用与列表阶梯前缀仍为 `O(D × L)`；语法插桩仅观察已建模的源码形态 |
| 行内游标复用、扫描距离与否定缓存 | `djot--push-inlines`、`djot--scan-destination`、`djot--find-matching-backticks`、`djot--inline-has-rbracket-p`/`rbrace-p` | `replay_spec`、`run_spec`（前提：起点无关触发器、单调查询 `Legal`） | `djot-fv-inline.el`（27,993 短串 + 4,096 种子五路对照）、`djot-fv-cost.el`（真实搜索起点/命中距离与未命中） | `FV2-01`/`02`/`08`、`FV7-01`/`02`/`08`/`09`/`17`/`18`、`LEAN-04` | 已证扫描位置（含命中）`≤ n - beg`；实测零重叠、简单文本 0 次建表、目标解码真实搜索距离线性、反引号 128 命中 + 16 真实未命中、缺失 `]` 与 `}` 否定缓存各 1 次查找 | 触发正则内部匹配与原生编译内联未形式化；反引号/长多字节底层 C 缓存另看基准 |
| 行内同类前驱、方括号降级与父链访问 | `djot--pop-through`、`djot--pair-delimiter`、`djot--pair-close-bracket`/`paren` | `push_spec`、`demote_spec`、`pop_spec`、`reattach_spec`、`multi_step_spec`（前提：栈内身份互异） | `djot-fv-stack.el`（5,460 混合栈 + 87,381 方括号全表枚举）、`djot-fv-cost.el`（直接观测压栈/弹栈/降级/重挂回/父链读） | `FV2-03`～`FV2-07`、`FV7-07`、`LEAN-03` | 实测精确等式 `parent-reads == pops + pop-through-calls`、深栈单次关闭 `pops=1/preads=2`、未配对连串 1 次折叠 | 语法如何触发降级与目标暂存依赖 Elisp 有限枚举；未解析嵌套图片 `:reference` 按规范为二次 |
| 多字节编码、行连接与源码映射 | `djot--text-chars`、`djot--join-lines`、`djot--normalize-ref`、`djot--slice-map-pos`/`end`、`djot--table-row` | 无（字符编码与 Emacs 内部表示不适合纯抽象建模） | `djot-fv-text.el`（143,646 切片、23,760 引用、27,626 查找、1,555 表格行 + 8,192 种子） | `FV3-01`～`FV3-05` | 实测长多字节复用分支命中（7 次复用 / 32 次回退）、7/8/9 段二分边界 | `djot--table-row-p` 块级快检未纳入 FV3 独立枚举（由主测试与语料覆盖） |
| 增量区间索引代数、步数与读写复制 | `djot--edit-locate`/`shift`/`containing`/`expand-offsets`/`localize`/`overwrite`/`resize`/`trim-tail` | `shift_expand_commute`、`trimEnd_spec`、`locateByPos_spec`、`resize_spec`、`multi_step_index_spec`、`editShift_steps_log`、`editLocateTraced_fst`、`editLocateSteps_log`/`pos`/`16_0`/`16_15`、`editLocateSteps_eq_depth`、`expandOffsetsTraced_fst`/`snd`（前提：`slot < n`、`slot ≥ 0`、`ValidIntervals`） | `djot-fv-index.el`（900 平移 + 1,024 历史全槽快照）、`djot-fv-model.el`（96 步模型向量）、`djot-fv-cost.el`（8 函数 8 槽源码插桩，覆盖正/负/抵消/零增量、边界查询、清洁前缀 `eq` 复用与 `paths` 迁移） | `FV4-01`～`FV4-07`、`FV7-05`/`10`/`11`/`12`/`19`/`20`、`FV7-EQ1`、`LEAN-05`～`09` | 已证平移/查找 `≤ ⌊log₂ n⌋ + 1`、`n=16` 精确 `5/4` 步、展开精确 `n`；实测 `locate` `vec-reads == loop-steps`（兼容等价 `elt`）、检查字段读取、复制和高阶扫描调用、`resize` 清洁前缀 0 复制且逐槽 `eq` 复用 | `djot--edit-resize` 隐含 `slot < n`；有限语法插桩不能保证覆盖任意未知写法的全扫（如外部未登记高阶辅助函数）；索引操作数来自插桩副本 |
| 编辑历史、快照与中断原子性 | `djot--edit-after*`、`djot--edit-refresh-ranges`、`djot--edit-publish-ranges`、`djot--edit-prepare-prose` | 无（涉及缓冲区钩子、撤销列表、缩窄与 `quit` 信号） | `djot-fv-edits.el`（256 种子历史三时序、11 条定向规则、5 处中断、缩减器） | `FV5-01`～`FV5-08` | 实测 8 类局部规则全部真实发布（630 范围）、5 处中断原子恢复、全历史旧快照零改写 | `inhibit-quit` 临界区未强行注入异步信号；借换行更新块末端仅在扩展检查触发 |
| Pull 交接、脚注表项与 HTML 渲染 | `djot--html-resume`、`djot--render-html-string`、`djot--push-image`、`djot--consume-image-alt`、`djot--pass1-merge-notes`、`djot-export-html` | 无（以短流全点枚举和长流阈值实测替代） | `djot-fv-events.el`（577 交接点含无属性 H6、18 标题点、1,026 事件脚注、4,100 事件刷新）、`djot-fv-cost.el`（脚注 `maphash` 项访、多深度图片链表遍历与深度 cons/string `eq` 身份） | `FV6-01`～`FV6-07`、`FV6-EQ1`、`FV7-03`/`04`/`13`/`14`/`21`/`22`、`FV7-EQ2` | 实测脚注 `table-visits == maphash-entries == transfers == obs == F - 1`、多深度（4/16/48）图片消费精确 `3d - 1` 且 0 额外链表遍历、独立段 Pull 队列 `≤ 4`、2/4 次真实刷新、共享事件全部 cons 与 string `eq` 不变 | `djot-fv--ev-render-tail` 对部分无状态标签属性仍复用正式序列化（由 5 篇手写 HTML 守卫）；单大 `div` 批峰值仍可达 `E`；共享长网址 HTML 输出按规范为二次 |
| 递归深度、物理帧峰值与资源基准 | Pass 1 `cstack`、Pass 2 `frames`、索引结构与 `bench/` | 无（运行时求值深度与 GC 依赖实际 Emacs 构建） | `djot-fv-cost.el`（`max-lisp-eval-depth = 400` 跑 256 层直接观测 `frames` 与 `cstack` 峰值）、`bench/bench-depth.el`、`bench/bench-scaling.el` | 结构与深度回归 | 实测花括号嵌套物理帧峰值精确等于逻辑深度 `D` 并归 0、连串 `***` 逻辑深度 16 但物理帧峰值仅 1、`cstack` 峰值精确 `D + 1` 并回落至 1、固定索引槽位 `6R / 5B`（总 `7R + 6B` 向量槽，不含可变载荷）、30.1 校准分配与 32.0.50 MPS 不可测降级 | 不存在对任意 Djot 输入的全局线性时间或内存峰值证明；[原生调用对照](formal-verification.md#原生编译下的搜索计数)仅核实指定入口；耗时与 GC 仅在同构建受控基准下可比 |
