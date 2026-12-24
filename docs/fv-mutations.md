# FV8 变异复核与验证证据交接

本页汇总 `djot.el` 形式化验证专项（FV0～FV8）的可复现变异框架、全阶段变异复核结果、
三个 Lean 4 证明文件的最终审计以及长期维护的验证证据清单。
阶段复现与局部边界见[形式化验证计划](formal-verification.md)，复杂度分析见[复杂度说明](complexity.md)。

## 可复现变异工具

[fv_mutations.py](../test/fv_mutations.py) 在独立临时目录运行，不污染正式工作区或既有字节码。
每次执行先核对未变异基线通过（跳过基线时报告显式标为 `auditable: false`），
将替换严格限定在声明的 `symbol` 定义体内且要求恰为 1 处命中，自动重编依赖源码摘要的测试文件
（`test/djot-fv-inline.el`、`test/djot-fv-cost.el`），并在字节码模式下校验核心 `.elc` 确实发生变化。
混合传入有效与未知过滤项时立即报 `Infrastructure error` 并以退出码 2 退出，绝不静默漏跑。

Elisp 侧通过批处理驱动收集结构化 ERT JSON 诊断（逐测试名称、结果类型、条件符号、数据与回溯帧），
兼容 `ert-test-failed`、`djot-fv-failure` 与测试断言源抛出的 `error`，拒绝把意外运行时异常
（如 `file-missing`、`arith-error`、生产函数或其 `djot-fv-clone--*` 克隆体抛出的裸 `error`）、
探针/框架错误（如 `no-catch`、`void-function`）、跳过项、0 测试或非预期测试失败算作 `Killed`；
混合失败保留逐项证据，不让意外异常被有效失败掩盖。
Lean 侧解析顶层声明行域，区分定义/模型类型错误（如 `def` 内类型不匹配或未用变量警告）、
语法/未知标识符错误、文件/模块导入错误、无诊断退出与纯粹的定理证明义务失败。
对全部通过或声明等价的变异，独立运行源码探针核实运行时触达，分离“是否触达”与“是否经分析等价”。

框架自身由[单元测试与子进程集成测试](../test/test_fv_mutations.py)覆盖（常规离线 CI 无需 Lean；
需要真实 Lean 集成测试时设置 `DJOT_FV8_TEST_LEAN=1`）。

```sh
# 列出全部已登记变异
python -B test/fv_mutations.py --list

# 按阶段、类别或单项运行（默认严格字节码，可换 --mode el 或 both）
python -B test/fv_mutations.py --stage FV7 --mode both
python -B test/fv_mutations.py --category cost --mode el
python -B test/fv_mutations.py --id FV2-02,FV6-EQ1,FV7-EQ1 --mode both

# 运行全量 Elisp 严格字节码 + Lean 4 变异并导出可审计 JSON（含工具版本、源码摘要、逐项诊断与复现命令）
python -B test/fv_mutations.py --include-lean --mode elc --json scratch/fv8.json

# 仅运行 Lean 4 证明变异
python -B test/fv_mutations.py --lean-only

# 运行包含真实 Lean 子进程对照（7 -> "oops" vs 7 -> 8）的框架自测
DJOT_FV8_TEST_LEAN=1 python -B -m unittest discover -s test -p "test_fv_mutations.py" -v
```

### 结果分类规则

工具严格区分七类状态，退出码口径为：全部为 `Killed`/`Equivalent` 返回 0；含 `Survived`/`Unreached`/`Invalid`/`Timeout` 返回 1；
含 `Infrastructure error`、基线失败、工具缺失或过滤项无效返回 2。

| 分类 | 判定条件 |
|---|---|
| `Killed` | 符号作用域补丁唯一命中、严格编译通过、核心 `.elc` 变化、结构化 ERT 报告与摘要/退出码一致、无跳过项、无意外运行时或框架异常、至少一条预期保护测试以合法性质失败退出；Lean 下为所有错误均落在 `theorem`/`lemma`/`example` 证明区间且命中预期定理 |
| `Survived` | 有效变异通过全部目标测试且未证实未触达（或无法确认触达），或 Lean 在 `-DwarningAsError=true` 下仍接受变异文件 |
| `Equivalent` | 全部目标测试通过、运行时探针证实目标分支真实触达（`reach_count > 0`），且登记了独立契约等价说明 `rationale` |
| `Unreached` | 全部目标测试通过，但运行时探针实测目标路径命中为 0（即使人工预标为等价也不得记为 `Equivalent`） |
| `Invalid` | 符号缺失或重复、补丁 0/多处匹配、Elisp 严格字节编译报错、字节码未变化、触发意外运行时异常（如 `file-missing`、`arith-error`、生产代码裸 `error`）、失败测试名超出预期范围，或 Lean 报语法/未知标识符/非证明声明（如 `def`）错误 |
| `Timeout` | 单项字节编译、ERT 执行、触达探测或 Lean 校验子进程超出 `--timeout`（默认 60 秒） |
| `Infrastructure error` | 工具缺失或启动失败、基线失败或超时、选择器命中 0 测试、存在跳过项、结构化报告缺失或与退出码矛盾、测试框架异常（如 `no-catch`），或 Lean 无诊断非零退出/文件读取错误 |

## 阶段性变异复核汇总

按基线严格区分两轮结果：

- **首轮基线 `776cdda`（基于 `7b4a418`，53 项）**：初步登记 47 项 Elisp + 6 项 Lean，补测闭环 `FV5-08` 与 `FV6-07`；
  随后 Codex 独立对抗审查发现分类器未拦截 `file-missing` / Lean `def` 类型错 / 无诊断退出、`FV2-02` 混合 `no-catch`、
  `FV6-EQ1` 零触达以及 FV7 多处计数自扰或未观测内部循环（8 项 Elisp 输出等价性能退化与 1 项 Lean 少计 `+ 0` 漏检）。
- **本轮复核修订（基于 `776cdda`，65 项）**：重构 FV8 结构化分类器、符号作用域补丁与运行时触达探测；
  统一 FV7.1～FV7.5 源码级内部探针（克隆前缀 `djot-fv-clone--*` 与测试断言源隔离）；
  在 [IntervalIndex.lean](../test/lean/IntervalIndex.lean) 将定位与展开的步数统一进单递归双返回模型并补齐精确见证；
  登记目录扩至 **65 项**（57 项 Elisp 含 2 项实测触达等价变异 + 8 项 Lean）。

### 实测统计（Emacs 30.1 + Lean 4.22.0）

| 基线 / 批次 | 范围 | 总计 | Killed | Equivalent | Survived | Unreached | Invalid | Timeout |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 首轮基线 `776cdda`（补测后） | FV1～FV7（`.elc`）+ Lean | 53 | 52 | 1 | 0 | 0 | 0 | 0 |
| 本轮修订全量（基于 `776cdda`） | FV1～FV7（`.elc`）+ Lean | 65 | 63 | 2 | 0 | 0 | 0 | 0 |
| 本轮修订性能源码交叉 | 全部 `cost` 类（`.el`） | 21 | 20 | 1 | 0 | 0 | 0 | 0 |

**首轮与本轮闭环的历史与对抗发现：**

1. **`FV5-08`（首轮补测）**：关闭[后缀占位检查](../djot-incremental.el#L1566) `djot--edit-heading-suffix-used-p` 后，
   对 `# a-1\n\n# a\n\n# a\n` 将首行改为 `# b` 会保留错误 `id="a-2"`。已由[编辑定向测试](../test/djot-fv-edits.el#L735)锁定。
2. **`FV6-07`（首轮补测）**：[HTML 属性分发](../djot-html.el#L114)丢弃生成类与大写属性合并时，
   `` $`x`{CLASS=foo} `` 丢失 `math inline`，任务列表丢失 `task-list`。已由[手写 HTML 样例](../test/djot-fv-events.el#L285)锁定。
3. **`FV2-02` `no-catch` 消除（本轮）**：[行内边界测试](../test/djot-fv-inline.el#L254)改为经由
   `djot-fv--inline-output-checked` 捕获 `djot-fv-inline` 抛出并转为 `djot-fv-failure`，不再出现未捕获 `no-catch`。
4. **FV7 内部工作量漏检闭环（本轮新增 `FV7-06`～`FV7-14` 及 `LEAN-07`/`08`）**：
   补齐重复 `puthash`、跨层额外遍历 `parent`、`djot--scan-destination` 扫至串尾、禁用缺失 `}` 缓存、
   `mapc` / `seq-doseq` / `cl-count-if` 间接只读扫描、仅负增量线性扫描、清洁前缀多余 `copy-sequence`、
   输出和回调不变的脚注二次只读 `maphash`、图片每子事件额外遍历剩余 `cursor` 链表，以及 Lean 左/右支少计 `+ 0` 与漏访问右子树。
5. **两项实测触达的等价变异**：
   - **`FV6-EQ1`（`Equivalent`，`reach_count > 0`）**：[djot-fv-events.el](../test/djot-fv-events.el#L291)新增无属性 `###### H6\n` 正例。
     将[标题开头 helper](../djot-html.el#L155) `djot--push-heading-open` 的 `(<= lvl 6)` 改为 `(<= lvl 5)` 后，
     六级无属性标题落入第二层 `(<= lvl 6)` 分支，仍从预建向量 `djot--heading-open-tags` 取出 `"<h6"` 再拼 `">"`（并未调用 `format`），
     仅多分配 1 个 cons 单元而输出 HTML 严格等价。
   - **`FV7-EQ1`（`Equivalent`，`reach_count = 189`）**：将[区间定位](../djot-incremental.el#L238)中的 `(aref index mid)`
     替换为等价的 `(elt index mid)`。FV7.3 插桩准确计入向量读取并满足精确等式 `vec-reads == loop-steps`，
     证明工具不会把等价访问写法误报为性能退化。

### 65 项变异分组索引

| 阶段 | 数量 | 涵盖的代表性破坏 | 预期保护测试 / 定理 |
|---|---:|---|---|
| FV1 | 6 | 三态塌缩、围栏方向反转、漏写/仅写首键、成功清表、禁用缓存（`cost`） | `djot-fv-attribute-cache`、`djot-fv-prefix-equivalence`、`djot-fv-cost-attr-cache` |
| FV2 | 8 | `next-hit` `<` 改 `<=`、错误截断片尾、还原方括号双重降级 bug、回挂丢前驱、漏恢复括号栈、删 pending 保护、禁用连串折叠（`cost`）、禁用缺失 `]` 缓存（`cost`） | `djot-fv-inline-dispatch`、`djot-fv-inline-boundaries`、`djot-fv-stack-brackets`、`djot-fv-stack-pairs`、`djot-fv-cost-inline-work` |
| FV3 | 5 | 原始八位丢多字节标记、折叠误删孤立 CR、长多字节跳过折叠、二分 `<=` 改 `<`、表格反斜杠步进错 | `djot-fv-text-slices`、`djot-fv-text-joins`、`djot-fv-text-refs`、`djot-fv-text-smaps` |
| FV4 | 7 | 后缀漏移起点、覆盖清枢轴偏移、重分段漏增量、原地污染旧 `chunk`、漏迁 `paths`、额外全量展开（`cost`）、手写只读 `O(n)` 扫描（`cost`） | `djot-fv-index-*`、`djot-fv-cost-index-ops` |
| FV5 | 8 | 每次编辑全清缓存（`cost`）、裁尾漏改块末端、标题改名漏写/漏删 `used-ids`、漏设 `stale-links`、忽略内部代码围栏、漏平移子项索引、关后缀占位守卫 | `djot-fv-edits-local-rules`、`djot-fv-edits-interrupt-recovery`、`djot-fv-edits-seeded` |
| FV6 | 8 | 删脚注刷新保护、破坏属性小写优先、破坏嵌套图片 `alt`、禁自动标题、漏恢复 `div` 紧列表、忽略已刷出片段、丢生成类合并，外加实测触达的等价变异 `FV6-EQ1` | `djot-fv-events-*` |
| FV7 | 15 | 绕过简单定界符懒建表、自动链接 `>` 停扫失效、脚注重复回调（`state`）与二次只读 `maphash`（`cost`）、HTML 刷新阈值差一、`locate` 线性预扫、重复 `puthash`、`pop-through` 额外遍历 `parent`、`scan-destination` 扫至串尾、禁用缺失 `}` 缓存、`shift` `mapc` 与负增量全扫、`resize` 清洁前缀多余复制、图片每子事件遍历剩余 `cursor`，外加等价 `elt` 变异 `FV7-EQ1` | `djot-fv-cost-*`、`djot-fv-events-flush-boundaries` |
| LEAN | 8 | 反转 `tighter`、恒假 `blocks`、删 `guardedRestore` 守卫、`replay` `<` 改 `<=`、`trimEnd` 改 `shift`、`locateLoopTraced` 仅左支 `+2` 多计与 `+0` 少计、`expandOffsetsTraced` 漏访问右子树 | Lean 4.22.0 声明级证明义务失败 |

## Lean 证明最终审计

三个 Lean 4 文件均在 Lean 4.22.0 `-DwarningAsError=true` 下零警告通过，仅导入 `Std`，
全文零 `sorry`、零 `admit`、零自定义 `axiom`。所有 `#print axioms` 输出仅包含标准公理
（`propext`、`Quot.sound`、`Classical.choice`）。离线 CI 与常规使用无 Lean 依赖。

| 文件 | 行数 | 公开定理 | 私有引理 | 公理检查 | 核心证明内容 | 省略的状态转换及 Elisp 接管 |
|---|---:|---:|---:|---:|---|---|
| [AttrCache.lean](../test/lean/AttrCache.lean) | 947 | 42 | 0 | 21 | 物理前缀压缩、容器栈围栏最小宽、`derived_aligned` 轨迹约束、惰性建表动态执行等价、单步命中保留与全路径记忆、`3N` 键数上界 | 字符级词法扫描、真实 `fpos`/Tab/CRLF 识别、可变表写入与对象共享由 `djot-fv-prefix.el`、`djot-fv-attrs.el`、`djot-fv-cost.el` 覆盖 |
| [Inline.lean](../test/lean/Inline.lean) | 266 | 9 | 1 | 6 | 单调游标复用等价、累计扫描位置上界 `n - beg`、带幽灵资格 `live` 的压栈/降级/守卫退栈/重挂回及任意有限步组合 `multi_step_spec` | 正则匹配本身、圆括号独立槽、字面方括号平衡、暂存链接目标、否定缓存、父链遍历与未闭合构造由 `djot-fv-inline.el`、`djot-fv-stack.el`、`djot-fv-cost.el` 覆盖 |
| [IntervalIndex.lean](../test/lean/IntervalIndex.lean) | 1,423 | 39 | 3 | 24 | 隐式二分树展开等价、任意步平移/裁尾/同数覆盖/重分段与绝对坐标等价、按槽/按位置查找、包含定位、统一结果与步数递归（`shiftLoop`、`locateLoopTraced`、`expandOffsetsTraced`）、结果投影等价（`editLocateTraced_fst`、`expandOffsetsTraced_fst`）、对数上界与精确步数见证（`editLocateSteps_16_0 = 5`、`editLocateSteps_16_15 = 4`、`expandOffsetsTraced_snd = hi - lo`）、负槽反例 | `chunk-delta`、旧对象复制 vs `eq` 复用、`paths` 哈希表迁移、列表项子索引与实际刷新中断由 `djot-fv-index.el`、`djot-fv-edits.el`、`djot-fv-cost.el` 覆盖（相对 `7b4a418` 基线的 30 条公开定理、3 条私有引理保持全部原签名不变，新增 9 条公开定理） |

## 验证证据清单（最终交接矩阵）

下表区分五类证据强度：**数学证明**（对模型内任意规模成立）、**有界穷举**（对给定有限域无遗漏）、
**随机/种子差分**（给定种子与步数内一致）、**定向变异**（证实对应保护能失败）、
**经验基准**（特定构建与输入下的耗时和分配参考）。

| 性质与契约 | 正式实现 | Lean 定理与前提 | Elisp 测试与独立模型 | 代表性变异 | 工作量已证／已测边界 | 剩余风险与已知限制 |
|---|---|---|---|---|---|---|
| 多行块属性失败缓存等价、真实写入与前缀步数 | `djot--attr-context`、`djot--match-prefix-on-line`、`djot--next-attr-line`、`djot--try-block-attrs-src` | `derived_aligned`、`runDynamic_equiv`、`runDynamic_size`、`attempt_remembers_all`（前提：确定性行级 `Scanner`） | `djot-fv-prefix.el`（787,081 续行）、`djot-fv-attrs.el`（324,544 历史 + 4,096 整篇）、`djot-fv-cost.el`（无重查污染的源码插桩） | `FV1-01`～`FV1-06`、`FV7-06`、`LEAN-01`/`02` | 已证键数 `≤ 3N`；实测 `quote-shared-32` 精确 90 步且 30 键共享 1 非空前缀、成功路径峰值 16/写回 0、阈值放宽异值覆写、`puthash-same == 0`、早拒绝阶梯 2/2 步、完整续行阶梯 32/64/96 步 | 字符级词法器未在 Lean 建模；混合引用与列表阶梯前缀仍为 `O(D × L)`；语法插桩仅观察已建模的源码形态 |
| 行内游标复用、扫描距离与否定缓存 | `djot--push-inlines`、`djot--scan-destination`、`djot--find-matching-backticks`、`djot--inline-has-rbracket-p`/`rbrace-p` | `replay_spec`、`run_spec`（前提：起点无关触发器、单调查询 `Legal`） | `djot-fv-inline.el`（27,993 短串 + 4,096 种子五路对照）、`djot-fv-cost.el`（真实搜索起点/命中距离与未命中） | `FV2-01`/`02`/`08`、`FV7-01`/`02`/`08`/`09`、`LEAN-04` | 已证扫描位置（含命中）`≤ n - beg`；实测零重叠、简单文本 0 次建表、目标解码真实搜索距离线性、反引号 128 命中 + 16 真实未命中、缺失 `]` 与 `}` 否定缓存各 1 次查找 | 触发正则内部匹配与原生编译内联未形式化；反引号/长多字节底层 C 缓存另看基准 |
| 行内同类前驱、方括号降级与父链访问 | `djot--pop-through`、`djot--pair-delimiter`、`djot--pair-close-bracket`/`paren` | `push_spec`、`demote_spec`、`pop_spec`、`reattach_spec`、`multi_step_spec`（前提：栈内身份互异） | `djot-fv-stack.el`（5,460 混合栈 + 87,381 方括号全表枚举）、`djot-fv-cost.el`（直接观测压栈/弹栈/降级/重挂回/父链读） | `FV2-03`～`FV2-07`、`FV7-07`、`LEAN-03` | 实测精确等式 `parent-reads == pops + pop-through-calls`、深栈单次关闭 `pops=1/preads=2`、未配对连串 1 次折叠 | 语法如何触发降级与目标暂存依赖 Elisp 有限枚举；未解析嵌套图片 `:reference` 按规范为二次 |
| 多字节编码、行连接与源码映射 | `djot--text-chars`、`djot--join-lines`、`djot--normalize-ref`、`djot--slice-map-pos`/`end`、`djot--table-row` | 无（字符编码与 Emacs 内部表示不适合纯抽象建模） | `djot-fv-text.el`（143,646 切片、23,760 引用、27,626 查找、1,555 表格行 + 8,192 种子） | `FV3-01`～`FV3-05` | 实测长多字节复用分支命中（7 次复用 / 32 次回退）、7/8/9 段二分边界 | `djot--table-row-p` 块级快检未纳入 FV3 独立枚举（由主测试与语料覆盖） |
| 增量区间索引代数、步数与读写复制 | `djot--edit-locate`/`shift`/`containing`/`expand-offsets`/`localize`/`overwrite`/`resize`/`trim-tail` | `shift_expand_commute`、`trimEnd_spec`、`locateByPos_spec`、`resize_spec`、`multi_step_index_spec`、`editShift_steps_log`、`editLocateTraced_fst`、`editLocateSteps_log`/`pos`/`16_0`/`16_15`、`expandOffsetsTraced_fst`/`snd`（前提：`slot < n`、`slot ≥ 0`、`ValidIntervals`） | `djot-fv-index.el`（900 平移 + 1,024 历史全槽快照）、`djot-fv-cost.el`（8 函数 8 槽源码插桩，覆盖正/负/抵消/零增量、边界查询、清洁前缀 `eq` 复用与 `paths` 迁移） | `FV4-01`～`FV4-07`、`FV7-05`/`10`/`11`/`12`、`FV7-EQ1`、`LEAN-05`～`08` | 已证平移/查找 `≤ ⌊log₂ n⌋ + 1`、`n=16` 精确 `5/4` 步、展开精确 `n`；实测 `locate` `vec-reads == loop-steps`（兼容等价 `elt`）、`field-reads`/`copies`/`indirect-scans` 全检、`resize` 清洁前缀 0 复制且逐槽 `eq` 复用 | `djot--edit-resize` 隐含 `slot < n`；有限语法插桩不能保证覆盖任意未知写法的全扫（如外部未登记高阶辅助函数）；未验证原生编译直接调用 |
| 编辑历史、快照与中断原子性 | `djot--edit-after*`、`djot--edit-refresh-ranges`、`djot--edit-publish-ranges`、`djot--edit-prepare-prose` | 无（涉及缓冲区钩子、撤销列表、缩窄与 `quit` 信号） | `djot-fv-edits.el`（256 种子历史三时序、11 条定向规则、5 处中断、缩减器） | `FV5-01`～`FV5-08` | 实测 8 类局部规则全部真实发布（630 范围）、5 处中断原子恢复、全历史旧快照零改写 | `inhibit-quit` 临界区未强行注入异步信号；借换行更新块末端仅在扩展检查触发 |
| Pull 交接、脚注表项与 HTML 渲染 | `djot--html-resume`、`djot--render-html-string`、`djot--push-image`、`djot--pass1-merge-notes`、`djot-export-html` | 无（以短流全点枚举和长流阈值实测替代） | `djot-fv-events.el`（577 交接点含无属性 H6、18 标题点、1,026 事件脚注、4,100 事件刷新）、`djot-fv-cost.el`（脚注 `maphash` 项访、多深度图片链表遍历与深度 cons/string `eq` 身份） | `FV6-01`～`FV6-07`、`FV6-EQ1`、`FV7-03`/`04`/`13`/`14` | 实测脚注 `table-visits == maphash-entries == transfers == obs == F - 1`、多深度（4/16/48）图片消费精确 `3d - 1` 且 0 额外链表遍历、独立段 Pull 队列 `≤ 4`、2/4 次真实刷新、共享事件全部 cons 与 string `eq` 不变 | `djot-fv--ev-render-tail` 对部分无状态标签属性仍复用正式序列化（由 5 篇手写 HTML 守卫）；单大 `div` 批峰值仍可达 `E`；共享长网址 HTML 输出按规范为二次 |
| 递归深度、物理帧峰值与资源基准 | Pass 1 `cstack`、Pass 2 `frames`、索引结构与 `bench/` | 无（运行时求值深度与 GC 依赖实际 Emacs 构建） | `djot-fv-cost.el`（`max-lisp-eval-depth = 400` 跑 256 层直接观测 `frames` 与 `cstack` 峰值）、`bench/bench-depth.el`、`bench/bench-scaling.el` | 结构与深度回归 | 实测花括号嵌套物理帧峰值精确等于逻辑深度 `D` 并归 0、连串 `***` 逻辑深度 16 但物理帧峰值仅 1、`cstack` 峰值精确 `D + 1` 并回落至 1、固定索引槽位 `6R / 5B`（总 `7R + 6B` 向量槽，不含可变载荷）、30.1 校准分配与 32.0.50 MPS 不可测降级 | 不存在对任意 Djot 输入的全局线性时间或内存峰值证明；原生编译直接调用下的探针未验证；耗时与 GC 仅在同构建受控基准下可比 |
