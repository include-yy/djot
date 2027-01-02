# djot.el 第三轮开发清单（Roadmap 3 · 已归档）

> [!NOTE]
> 2026-12-25 以 [E1](#e1-渲染器扩展与事件消费)（`991d67b`）收尾。当前进度和下一项见
> [第六轮开发清单](roadmap6.md)（[第四轮](roadmap4.md)与[第五轮](roadmap5.md)已归档）。实时排版预览 E2～E4 已移至[暂缓方案](roadmap-pesudo.md)。
> 以下日期、检查计数和分支名称记录各阶段验收时的状态。

本清单承接已归档的[第一轮开发清单](roadmap.md)与[第二轮开发清单](roadmap2.md)。
前两轮已完成单遍开放容器栈解析器、显式 `oclosure` 观察者、不可变分片增量缓存、
独立 HTML5 渲染与页面导出、`djot-mode` 写作辅助与 `xref` 后端，以及无 Oracle 不变量测试套件
（`test/djot-invariants.el`）。

本轮已完成**Djot 标准补漏与自维护一致性规范（Djot Clarified Profile）**（S1～S4）及四轮独立质量审查与热点研究。
**W 阶段**已完成工作区清理、文档同步、测试资产审计与全仓库体检。
**M 阶段**已完成 `djot-mode` 编辑体验补完。[第五轮质量专项](roadmap-special-gpt-5.md)与下列形式化验证均已验收。
**E1** 已完成渲染器扩展接口与公共事件消费抽象。

## 形式化验证进度

**已完成 10 / 10**　[专项计划与证明边界](formal-verification.md)　[变异复核与证据交接](fv-mutations.md)
专项以 `b2acc6e` 为基线，FV0 至 FV2 在 `codex/quality-audit-5-neon` 上完成，
FV3 至 FV6 由 `codex/quality-audit-5-carbon` 推进并合入，FV7 与 FV8 由 Neon 完成。

- [x] [FV0　基线与反例复现](formal-verification.md#fv0基线与反例复现)
- [x] [FV0.5　形式化候选审计](formal-verification.md#fv05形式化候选审计)　[审计报告](fv-candidates.md)
- [x] [FV1　多行块属性的失败缓存](formal-verification.md#fv1多行块属性的失败缓存)
- [x] [FV2　行内配对与游标](formal-verification.md#fv2行内配对与游标)
- [x] [FV3　多字节文本与源码映射](formal-verification.md#fv3多字节文本与源码映射)
- [x] [FV4　增量索引的区间代数](formal-verification.md#fv4增量索引的区间代数)
- [x] [FV5　编辑序列与快照](formal-verification.md#fv5编辑序列与快照)
- [x] [FV6　事件消费契约](formal-verification.md#fv6事件消费契约)
- [x] [FV7　复杂度与资源](formal-verification.md#fv7复杂度与资源)
- [x] [FV8　变异复核与交接](formal-verification.md#fv8变异复核与交接)

### 形式化验证验收记录

- **FV0 基线与反例复现（2026-12-23）**　[测试工具](../test/djot-fv.el)支持种子、序号重放与同类反例缩减。
  在内存中把失败键的状态统一改为 `nil`，序号 0 的样本从 35 个字符缩到 11 个。
  命中时丢弃待回填路径，序号 4 的样本从 74 个字符缩到 26 个。两例均以种子 832701 重放，
  缩减后仍能检出原类错误，逐个试删任一字符均不能保留该类错误。变异未写入解析器。
- **FV0.5 形式化候选审计（2026-12-23）**　[报告与复现](fv-candidates.md)。四模块共 737 个定义。
  30.1 与 32.0.50 逐项追踪 491 项离线 ERT，各触达 710 / 712 个可插桩入口及 2,239 / 2,424 个显式分支。
  95 / 163 处历史变异可定位。有限校准覆盖 3,280 个标题序列、13,706 组 HTML 属性和 3,279 个行内代码输入。
  后者 687 例只满足边界空格规范化后的往返。优先证明延迟偏移、下次命中复用及同类前驱恢复，执行顺序仍从 FV2 开始。
  30.1 本地离线 CI 通过，17 项文档与工具单测，严格字节码及源码各 491 项 ERT，14,500 份语料零新增回退。
- **FV1 多行块属性的失败缓存（2026-12-23）**　[检查与复现](formal-verification.md#fv0-与-fv1-的复现)。
  两版 Emacs（30.1、32.0.50）分别在源码和严格字节码上通过全部 6 项新增 ERT 及扩展检查。
  各次扩展覆盖 2,801 种栈、11,204 次围栏判定、739,464 次续行和 67,860 次历史试读。
  4,096 份文档启停缓存对照零差异，实际命中 4,160 次，其中属性之间 195 次、注释内 3,679 次、
  引号内 286 次。含 1,278 次围栏条件收紧及 512 次命中前已有路径，两者分别计数。
  [Lean 4.22.0 证明](formal-verification.md#lean-模型的前提与复现)严格检查通过。
  证明覆盖抽象试读、序列等价与表项上界，词法分析与模型的对应由有限测试核对。
  Emacs 30.1 本地离线 CI 通过，源码、严格字节码和额外源码插桩各 488 项 ERT。
  14,500 份冻结语料仍匹配 14,021 份，零新增回退。核心模块保持基线内容。

- **FV1 复核与模型细化（2026-12-23，基于 `f29ecaa`）**　[Lean 模型与接口前提](formal-verification.md#lean-模型的前提与复现)。
  Lean 4.22.0 严格检查通过。容器栈模型覆盖引用与脚注屏障、最宽候选和等宽早退。
  `derived_aligned` 从确定性单行接口推出轨迹约束，`runDynamic_equiv` 与 `runDynamic_size`
  覆盖从未建表状态开始的动态候选序列。另证命中保留、失败后可复用与多步键数上界。
  字符级词法器是否满足接口仍由 Elisp 检查，未形式化整套 Djot 语法。
  [实表检查](formal-verification.md#试读与缓存表的对应)逐项比较试读前后的键值、对象身份和内容。
  两版 Emacs 源码和严格字节码均通过 9 项 FV 测试与扩展检查，每次 787,081 次续行、
  206,528 次历史试读和 4,096 份整篇文档差分均一致。4,160 次真实命中。整篇样本未触发的
  阈值放宽、前缀冲突与覆写由直接调用单测覆盖。
  30.1 临时字节码副本中的 12 个定向变异均被检出。含空格后接 Tab 的闭合围栏漏识别、
  记录被挡住的行、命中后覆写旧值、写入未访问的键。Lean 的定向变异另检出死缓存、错误激活与动态结果丢失。
  30.1 完整本地离线 CI 通过，源码、严格字节码和额外源码插桩各 491 项 ERT，
  14,500 份冻结语料零新增回退。未改变核心模块。

- **FV1 验证收尾（2026-12-23，基于 `42d21aa`）**　Lean 4.22.0 严格检查通过，所有 21 项公理检查仅依赖标准公理。
  独立定义首次停止前准入的完整路径，约束失败后的全路径记忆、命中后的单次逻辑访问和表不变。
  参考路径改用未压缩前缀。临时变异验证能检出只记首键、命中仍遍历和命中后额外计步。
  两版 Emacs 的源码与严格字节码均通过 9 项短检查与扩展检查。每次扩展包含 324,544 次历史试读、
  787,081 次前缀检查及 4,096 份文档，非空表后成功 604 次，短检查也有 16 次。
  试读探针冻结新上下文、检查全部活动帧，检出原先漏掉的成功清表、最后写回前原地改值及未匹配帧污染。
  [对应关系及限制](formal-verification.md#从容器栈到实际试读)。正式解析器未改动。

- **FV2 行内配对与游标（2026-12-23）**　[运行方法、模型对应与反例](formal-verification.md#fv2-的复现与证明边界)。
  Emacs 30.1 和 32.0.50 的源码、严格字节码均通过五项短检查和扩展检查。
  每轮 27,993 个短串样本、36 个定向输入和 4,096 个生成输入，五路事件与回调一致，另查两份切片配对表也一致。
  插桩副本记录 105,002 次分派搜索、82 次复用命中、7 次复用串尾、3,347 次入栈和退栈及 50 次转入闭合符间隙。
  另查 5,460 种混合开头栈、30,948 次退栈。修复旧距离测试在字节码下计数为零的盲点，
  三组深层输入在两版源码和字节码中分别记录 65、65、64 次分派搜索。
  Lean 4.22.0 严格检查通过。证明单调查询的命中等价与扫描位置上界、普通槽的前驱恢复。
  30.1 临时严格字节码副本的 22 个变异均被检出，包括重复搜索、片尾差一、失效缓存与错误父帧。
  三个 Lean 变异分别破坏搜索成本上界或退栈等价。另用 30.1 严格字节码、种子 239549 追加 65,536 个输入，未发现差异。
  Emacs 30.1 本地离线 CI 通过，源码、严格字节码与额外源码插桩各 496 项 ERT。
  14,500 份冻结语料仍匹配 14,021 份，零新增回退。四个核心模块保持不变。

- **FV2 方括号降级与退栈复核（2026-12-24，基于 `323ca49`）**　[反例、独立枚举与证明边界](formal-verification.md#为什么退栈要先检查头槽)。
  修复 `[[*[]]*]()` 等输入中外层标签被错误截短的问题。退栈时只恢复仍是该槽当前头的帧。
  用当前测试的 `djot-fv--bracket-counts` 分别核对旧版与修复版，逐例比较末尾链接的开头，失败后继续计数。
  短枚举 5,461 例中错误由 4 降到 0，扩展 87,381 例由 208 降到 0。这批输入的其余配对均一致。
  两版 Emacs 的源码和严格字节码均通过八项 FV2 短检查与扩展检查。每次扩展另测 27,993 个短串样本、
  41 个定向输入、25 个片尾组合、4,096 个生成输入，其中 3,780 次加上非空定义表重跑五路对照。
  30.1 字节码以种子 239549 追加 65,536 个输入，未发现差异。28 个定向变异全部被短测检出，
  包括移除待定目标的跨层保护和逐个读取未配对星号。两版均能拒绝对应旧解析器源码的测试字节码。
  Lean 4.22.0 严格检查通过，五项公理检查只用标准公理。新增资格降级与重新挂回证明，
  去掉身份判断、降级清空、错误回挂三种变异均被检出。语法如何选择这些操作仍由 Elisp 核对。
  Emacs 30.1 本地离线 CI 通过，源码、严格字节码和额外插桩各 500 项 ERT。
  14,500 份冻结语料零新增回退。`compare_rev.py 323ca49` 的 11,573 份输入事件与 HTML 一致，
  上述新反例不在这两套旧输入中。

- **FV2 独立复核补测（2026-12-24，基于 `d01fa4a`）**　[手写配对表与有限步证明](formal-verification.md#elisp-检查了哪些前提)。
  新增四条完整配对表，检查失格帧不影响其他槽（EM5）、部分闭合保留同类前驱（EM6）、
  确认链接目标后恢复字面括号栈（EM7），以及拒绝目标内未解除的裸方括号（EM11）。
  在 Emacs 30.1 临时副本上，四个变异原先均通过八项 FV2 短检查，补测后源码与严格字节码均能检出。
  30.1 和 32.0.50 两条加载路径均通过 24 项相关 ERT 与栈扩展检查。30.1 源码和严格字节码各通过 500 项离线 ERT。
  Lean 4.22.0 严格检查通过，`multi_step_spec` 从空栈归纳四种操作的任意有限组合。
  分别改错四种操作的状态更新，证明均失败。正式解析器未改动，原生编译的插桩仍未验证。

- **FV3 多字节文本与源码映射（2026-12-24，基于 `270f758`）**　[测试与检查边界](formal-verification.md#fv3-的复现与检查边界)。
  Emacs 30.1 与 32.0.50 的源码及严格字节码均通过 5 项短检查与扩展检查。
  扩展核对 8,599 串、143,646 个半开切片区间、6,264 次行连接、23,710 次引用名规范化、
  1,625 张切片/表格映射表（27,582 次位置查找、2,397 处零间隙共边界）及 8,192 份 FV0 种子样本
  （原版两组各抽取 4,096 份，按实际表示为 4,364 份单字节和 3,828 份多字节）。
  临时严格字节码副本中 16 / 16 项定向变异全部检出，
  涵盖字节偏移误用、原始八位退化、快慢路径跳过、共边界左右互换及 `djot--slice-map-end` 裁空白。
  四个核心模块未改动。

- **FV4 增量索引的区间代数（2026-12-24，基于 `270f758`）**　[测试与 Lean 证明边界](formal-verification.md#fv4-的复现与证明边界)。
  Lean 4.22.0 严格检查通过 [IntervalIndex.lean](../test/lean/IntervalIndex.lean)，13 项公理检查零 `sorry`、
  仅依赖标准公理，涵盖展开等价、任意步延迟平移等价、抵消与可交换、`⌊log₂ n⌋ + 1` 步数上界、
  按槽/按位置二分查找、`djot--edit-containing`、同数 `localize+overwrite`、`resize` 与跨操作组合不变式。
  测试发现并登记了内部函数 `djot--edit-resize` 循环 `0..n-1` 隐含 `slot < n` 的前提边界（当前调用方均满足）。
  两版 Emacs 源码与字节码通过 5 项短检查及扩展检查（900 次布局平移、最大单步改槽 9 ≤ `log₂ 256 + 1`、
  57 次覆盖与重分段、1,024 条随机混合历史）。30.1 临时字节码 11 / 11 项 Elisp 变异（含输出等价的 `O(n)`
  全量展开退化）及 6 / 6 项 Lean 变异全部检出。四个核心模块未改动。

- **FV5 编辑序列与快照（2026-12-24，基于 `270f758`）**　[复现与边界](formal-verification.md#fv5-与-fv6-的复现与检查边界)。
  两版 Emacs 源码与字节码通过 4 项短检查及扩展检查（256 条混合历史、2,453 次操作尝试、
  4 次 `quit` 中断恢复与原子性核对、13 份全历史旧快照零修改、多步撤销/重做及缩窄/放宽验证、
  结构化序列缩减器自测）。
  原统计用操作次数减去含初次建表的重建次数，差值 843 不能作为局部命中数。
  30.1 临时字节码 7 / 7 项定向变异全部检出（含共享事件原地修改、三处缩窄守卫、
  跳脏刷新、退化全量重建及中断前提前写块）。四个核心模块未改动。

- **FV6 事件消费契约（2026-12-24，基于 `270f758`）**　[复现与边界](formal-verification.md#fv5-与-fv6-的复现与检查边界)。
  两版 Emacs 源码与字节码通过 4 项短检查及扩展检查（短测 16 篇 280 个交接点、扩展 18 篇 505 个交接点
  全量精确尾部输出及游标耗尽核对；观察者 4 类回调 `140/60/16/22` 零干扰；双缓冲与旧版本隔离及预览不消费
  Font Lock 重绘范围；`djot--html-ends-newline-p` 1,296 次比较，实际为 961 种互异组合）。
  30.1 临时字节码 7 / 7 项定向变异全部检出（含恢复栈缺失、跳过图片吞吐、返回空串及漏看 `flushed`）。
  四个核心模块未改动。本地 Emacs 30.1 离线 CI 通过，源码与严格字节码各 518 项 ERT，14,500 份语料零回退。

- **FV3～FV6 独立复核补测（2026-12-24，基于 Carbon 原稿 `beaf678`）**　四个核心模块均未改动。
  Emacs 30.1 和 32.0.50 的源码与严格字节码通过 24 项专项短检查及扩展检查。
  30.1 本地完整离线 CI 通过，源码、严格字节码与额外插桩各 524 项 ERT。
  14,500 份冻结语料匹配 14,021 份，零新增回退。以下定向变异均仅在临时副本中测试。
  - [FV3](formal-verification.md#fv3-的复现与检查边界) 逐例检查两组各 4,096 个样本的实际编码。
    扩展检查含 143,646 个半开区间、6,270 次行连接、23,760 次规范化、1,627 张映射表和 27,626 次查找。
    另枚举 1,555 行表格，逐字检查 2,540 个单元格中的 7,135 个保留字符，核对真实的 7、8、9 段边界。
    裁剪后的源码探针实测长多字节直接复用 7 次、回退 32 次。8 个定向变异全部被检出。
  - [FV4](formal-verification.md#fv4-的复现与证明边界) 旧范围分块号原地污染与丢弃只读展开结果两种变异均被检出。
    900 次布局平移、57 次覆盖及重分段、1,024 条历史通过。工作量样本最多净改写 9 槽。
    `IntervalIndex.lean` 保留 Carbon 原稿 `beaf678` 的 26 条公开定理签名，补入末端单独调整与负槽反例后共有 30 条公开定理、3 条私有引理。
    十处重复的归纳步骤共用一个私有引理，复核前后文件均为 1,263 行。
    Lean 4.22.0 严格检查通过，17 项公理检查仅用标准公理，4 个定向变异被检出。
  - [FV5](formal-verification.md#fv5-编辑与快照) 256 条历史逐步查询共 2,028 次文本改变、425 次文本未变、
    256 次初建、1,353 次后续重建、630 个已发布范围。十条定向历史覆盖八类规则及回退，五处中断后恢复。
    7 个定向变异均被检出，包括全部清缓存和标题改名后未释放旧 ID。
  - [FV6](formal-verification.md#fv6-事件交接与渲染边界) 短测 333、扩展 558 个交接点，另查 18 个整页标题交接点。
    1,026 事件脚注保留段内回链。4,100 事件长文实测 4 次刷新与 4 次带预算读取。
    7 个定向变异均被检出，含属性折叠、嵌套图片、标题丢失、禁用刷新和错误读取预算。

- **FV7 复杂度与资源（2026-12-24，首轮 `776cdda` 基于 `7b4a418`）**　[复现、分层审计与插桩边界](formal-verification.md#fv7-与-fv8-的复现与检查边界)。
  首轮新增 [djot-fv-cost.el](../test/djot-fv-cost.el)（5 项短测与扩展入口），覆盖块属性缓存、行内游标与标签、
  增量索引 8 函数源码插桩、脚注/Pull/HTML 边界与 256 层栈峰值；[IntervalIndex.lean](../test/lean/IntervalIndex.lean)
  增补独立的 `editLocateSteps_log` 与 `expandOffsetsSteps_eq`。
- **FV8 变异复核与交接（2026-12-24，首轮 `776cdda` 基于 `7b4a418`）**　[变异报告与证据矩阵](fv-mutations.md)。
  首轮新增 [fv_mutations.py](../test/fv_mutations.py) 与 6 项 [Python 单测](../test/test_fv_mutations.py)，登记 53 项变异并补测
  `FV5-08`（标题后缀占位）与 `FV6-07`（派生类大写属性合并），首轮报告 52 `Killed`、1 `Equivalent`（`FV6-EQ1`）。
- **FV7 与 FV8 第二轮修订（2026-12-24，`6b0f568`）**　针对首轮独立对抗审查暴露的分类误报、探针自扰、
  未观测内部循环及 Lean 成本递推脱节进行根因重构，四个核心模块继续保持零改动：
  - **FV8 判定重构**：改用结构化 ERT JSON 诊断、符号作用域限定替换、声明行域级 Lean 诊断与独立源码触达探测，
    分离“是否触达”与“是否经分析等价”，拒绝将 `file-missing`/`arith-error`/克隆体裸 `error`/`no-catch`/Lean `def` 类型错/无诊断退出算作 `Killed`，
    统一处理工具缺失、基线失败/超时、编译超时与未知混合 ID。修复 [djot-fv-inline.el](../test/djot-fv-inline.el) `FV2-02` 的 `no-catch`，
    在 [djot-fv-events.el](../test/djot-fv-events.el) 增加无属性 `###### H6` 正例（手写片段增至 5 篇 72 点）。
    [test_fv_mutations.py](../test/test_fv_mutations.py) 扩至 17 项单测与真实 Emacs 子进程集成测试（设 `DJOT_FV8_TEST_LEAN=1` 时加跑真实 Lean 对照）。
  - **FV7 真实内部工作量探针**：[djot-fv-cost.el](../test/djot-fv-cost.el) 统一为三模块 SHA-256 守卫的 `djot-fv-clone--*` 源码插桩：
    FV7.1 直接记录真实前缀循环（`quote-shared-32` 精确 90 步、30 键共享 1 非空前缀）、真实 `puthash` 写入/同值零重写、
    成功路径峰值 16/写回 0、阈值放宽异值覆写，并区分早拒绝（2/2 步）与完整续行阶梯（深度 8/16 为 32/64 步，6 续行为 96 步）；
    FV7.2 直接观测压栈/弹栈/降级/重挂回及精确 `parent-reads == pops + pop-through-calls`、真实目标与反引号搜索距离（含 16 次真实未命中）与双否定缓存 `]`/`}`；
    FV7.3 扩展至 8 槽计数（覆盖 `aref`/`elt`/`seq-elt`、字段读写、`copy-sequence`、`mapc`/`seq-doseq`/`cl-count-if` 间接扫描、正/负/抵消/零增量、
    `n=16` 精确 `5/4` 步见证、查询边界与清洁前缀 `eq` 复用）；
    FV7.4 分离脚注 `maphash` 项访/转移/回调（精确 `F - 1`）、多深度（4/16/48）图片单遍消费（精确 `3d - 1` 步且 0 额外链表遍历）及深层 `cons`/`string` `eq` 身份；
    FV7.5 直接观测行内物理帧峰值（区分花括号嵌套 `D` 与连串 `1`）与固定索引槽位 `6R / 5B`（总 `7R + 6B`，注明不含可变载荷）。
  - **Lean 成本对应补强**：[IntervalIndex.lean](../test/lean/IntervalIndex.lean) 将定位与展开的步数统一进单递归双返回模型
    `locateLoopTraced` 与 `expandOffsetsTraced`（相对 `7b4a418` 保持 30 条原公开定理签名不变，新增 9 条公开定理，共 39 公开 + 3 私有、24 项公理检查全为标准公理、零 `sorry`），
    证明结果投影等价、对数上界、非空下界、`n=16` 左右分支精确 `5/4` 步见证及精确 `hi - lo` 节点数。
  - **本轮实测验收**：65 项全量变异（Emacs 30.1 `.elc` + Lean 4.22.0）结果 63 `Killed`、2 `Equivalent`（`FV6-EQ1`、`FV7-EQ1`，均实测触达）、
    0 `Survived`、0 `Unreached`、0 `Invalid`；21 项 `cost` 类源码 `.el` 变异 20 `Killed`、1 `Equivalent`。
    Emacs 30.1 本地完整离线 CI（源码/严格字节码/源码覆盖各 529/529 ERT；14,500 份语料零回退）及 Emacs 32.0.50 源码与严格字节码交叉检查均通过。原生编译探针仍未验证。
- **FV7 与 FV8 第三轮复核（2026-12-25，基于 `6b0f568`）**　[变异证据和复现方式](fv-mutations.md)。
  - 将八个漏检的性能退化、一个图片等价对照、一个 Lean 按位置少计变异加入目录。校准缓存的读写关系，
    恢复逐目标解码次数检查，补齐两种重分段的循环和向量读数约束，覆盖条件、函数引用回调与图片游标访问。
  - 测试用专用条件报告性质失败。三阶段共用 ERT 结构检查，探针异常时丢弃局部计数。
    区分函数入口和目标分支，校验补丁范围、预期失败名单、Lean 诊断文件、声明和证明正文。
  - [区间证明](../test/lean/IntervalIndex.lean)补充 `editLocateSteps_eq_depth`，按位置和按槽查找的代价都等于返回槽的外叶深度。
    Lean 4.22.0 严格检查通过，三份文件共 92 条公开定理和 5 条私有引理，53 项公理检查仅见标准公理。
  - Emacs 30.1 字节码加 Lean 变异 75 项，72 项检出，3 项等价。源码另跑 66 项，63 项检出，3 项等价。
    两版 Emacs（30.1、32.0.50）的源码及严格字节码各通过 46 项 FV 测试、FV2 行内及 FV6、FV7 扩展。
    30.1 本地离线 CI 通过，源码和严格字节码各 529/529，14,500 份语料零新增回退。
    四个核心模块保持原样。原生编译直接调用未验证。

- **第五轮父分支合并验收（2026-12-25，`40bfb34` 与 `9975e90`）**　保留 K6～K11 和 FV 全部阶段。
  解析器沿用 Neon 的 `d01fa4a` 修复。Emacs 30.1 严格字节码对照 87,381 个方括号样本，
  链接起点错误从 208 例降到 0。旧语料没有覆盖这组反例，`compare_rev.py 40bfb34` 的 11,573 份输出一致。
  - Windows x64、Emacs 30.1 与 32.0.50 完整离线 CI 均通过。每版源码和严格字节码各 543 项 ERT，
    含 46 项 FV 测试，另跑全部九个扩展入口。14,500 份语料零新增回退。四模块 `checkdoc`、80 列和 LF 检查通过。
  - 30.1 额外源码插桩 543 项通过，解析器和增量模块覆盖 1,195 / 1,214 个显式分支。
    `fv_audit.py --trace --history` 单独追踪四个模块，触达 711 / 712 个入口、2,260 / 2,421 个显式分支。
    [FV0.5](fv-candidates.md)保留原快照数据。
  - Lean 4.22.0 严格检查三份证明，53 项公理输出及临时补查的其余 44 项仅依赖标准公理。
    FV8 字节码与 Lean 共检出 72 项、等价 3 项，源码检出 63 项、等价 3 项。66 项 Elisp 的失败测试名单逐项一致。
  - 32.0.50 另做[原生调用对照](formal-verification.md#原生编译下的搜索计数)。
    未运行远程 CI、Linux 或 macOS。专项结束后转入 [E1](#e1-渲染器扩展与事件消费)。

## 前期质量审查记录

- [x] **规范空白、证明与测试复核（2026-12-25，基于 `9c70a4a`）**　[结论与数据](history/quality-audit-6.md)。
  修复四处输出：`c. d. e.` 列表被拆开、连续表格分隔行对齐不一致、自动链接语法过窄、
  含标记的标题不能在前面引用。
  [补漏规范](../spec/clarifications.md)由 34 条增至 51 条，另列[四项待裁决](../spec/clarifications.md#待裁决事项)。
  合入 `matchingDiv_closes` 证明和[模型向量](formal-verification.md#模型向量与代码漂移)，变异目录为 78 项。
  新增[短输入穷举](../test/corpus/tri_diff.md#穷举短输入)与[何时跑什么](../test/README.md#何时跑什么)。
  该 PR 基于 `9c70a4a`，合入主线时一并保留 E1 收口。当前进度见[第六轮开发清单](roadmap6.md)。

- [x] **J7 二次深挖（2026-12-20）**　[热点、对照和限制](history/quality-audit-4/hotspots.md)。
  修复多字节定义名的重复定位，并在按需查询表格路径时共用本次行内展开。未更改公开接口。
  独立复核后修正长英文定义和脚注的区间扫描退化，[补测四类长标签及混排输入](history/quality-audit-4/hotspots.md#复核后修正长标签区间)。

- [x] **解析器可读性复核（2026-12-23，独立分支 `codex/quality-audit-5-neon`）**
  在 `fd8397f` 上把整页标题提取和局部编辑判定表移到各自的消费模块，补全配对索引说明。
  [自动链接配对](../djot.el#L3780)在当前 `>` 处停止查找 `]`，避免同一标签内反复扫到段尾。
  Emacs 30.1 本地离线 CI 通过，源码和严格字节码各 454 项 ERT，14,500 份语料零新增回退。
  30.1 与 32.0.50 的 `compare_rev.py fd8397f` 均通过，11,573 份输入的事件、Pull 和 HTML 一致。
  [`label-autolinks`](../bench/bench-scaling.el) 每个标签放 8,192 个 `<s:a>` 时，
  30.1 字节码解析耗时中位数由 14.58 降至 9.18 ms。交替 8 轮，每轮预热后取 5 个窗口的中位数，
  局部 64 MiB 阈值，计时窗口零 GC。`syntax.md` 的变化在测量波动范围内。

- [x] **迁出七个专用辅助函数（2026-12-23，`codex/quality-audit-5-neon`）**
  [主模式](../djot-mode.el#L734)接收表格着色和[标题编辑](../djot-mode.el#L1905)的两个辅助函数。
  行拆分、切片检查、区间映射和行内读取移入[解析测试](../test/djot-tests.el#L297)，
  水平空白裁剪移入[复制基准](../bench/bench-copies.el#L237)。各套件可独立加载。
  `djot.el` 从 4,722 行减至 4,662 行。移除七个定义后，其余 290 个顶层表达式与迁移前相同。
  Emacs 30.1 完整离线 CI 通过，源码和字节码各 454 项 ERT，迁移前后 11,573 份输入输出一致。
  30.1 和 32.0.50 分别核对源码与字节码下的独立加载、阅读示例、三档切片基准及 38 项定向 ERT。

- [x] **标题匹配与游标上下文（2026-12-23，`codex/quality-audit-5-neon`）**
  [`djot--heading-match`](../djot-incremental.el#L1110) 移入增量模块，主模式升降级只查询
  [标题边界](../djot.el#L657)。游标调用方直接用 `djot-parser--ctx`，移除 `djot--parser-ctx`。
  核心保留观察者构造和切片末端映射。相对 `8d35d71`，`djot.el` 从 4,662 行减至 4,648 行。
  Emacs 30.1 本地离线 CI 通过，源码和字节码各 454 项 ERT，14,500 份语料零新增回退。
  30.1 和 32.0.50 均通过 54 项定向 ERT、6,272 组标题判定和 11,573 份输入的版本对照。
  另用 30.1 字节码测 `djot--heading-prefix-edits`。128 行均以 `## ` 开头，接 256 个 `x` 和 LF，
  升一级的编辑计划相同，每次调用分配的字符串字符从 65,920 降至 33,152。
  两版交替 4 轮，每轮预热后各测 5 次，已校准计数器，局部 64 MiB 阈值，测量期间零 GC。

- [x] **行内扫描边界复核（2026-12-23，`codex/quality-audit-5-neon`）**
  退栈后复用下一处行内标记，复杂目标只扫描到已确认的闭括号。自动链接直接发出事件，
  缺少 `}` 的剩余文字跳过属性组试读。见[输入构造与搜索距离](complexity.md#嵌套切片与链接目标)。
  相对 `c488356`，Emacs 30.1 字节码下的 `nested-deletes`（2,048 层）由 119.93 降至 3.04 ms，
  `nested-links`、`nested-urls`（各 4,096 层）分别由 21.66 降至 8.19 ms、25.45 降至 11.81 ms。
  每版交替测 6 轮，各轮预热后取 5 个窗口的中位数，再取各轮中位数。局部 64 MiB，计时窗口零 GC。
  `syntax.md` 和 `target-parens` 的耗时变化在波动范围内。
  32.0.50 字节码下，8,192 层嵌套删除（49,153 字节）由 1,776.73 降至 23.46 ms。
  该组交替测 4 轮，每轮预热后测 3 个窗口，GC 条件相同。
  Emacs 30.1 本地离线 CI 通过，源码和字节码各 458 项 ERT，14,500 份语料零新增回退。
  30.1 和 32.0.50 分别对照 `c488356`，11,573 份输入的事件、Pull 和 HTML 一致。
  另在 30.1 上用 15,356 组定向输入核对有界切片、事件和观察者回调，未见差异。

- [x] **跨行属性试读与多字节定位（2026-12-23，`codex/quality-audit-5-neon`）**
  [失败试读](complexity.md#多行块属性的失败试读)只在第一次跨行失败后记录后续路径，按容器前缀、行首和状态区分。
  128 行 ` {%}{%` 接在标题后，`djot--next-attr-line` 的非空游标调用从 8,255 次降至 380 次。
  自动链接在匹配时识别冒号。块属性、词尾属性、引用键和带转义竖线的表格在原串上定界。
  相对 `2b5c053`，本地 Emacs 30.1 字节码下[增长基准](../bench/bench-scaling.el)的解析耗时如下。
  使用本次基准源码，按表中规模调用 `djot-bench--input` 和 `djot-bench--measure`。
  交替 6 轮，每轮预热后取 5 个窗口的中位数，再取各轮中位数。局部 64 MiB，计时窗口零 GC。

  | 输入族 | 重复次数 | 改前 ms | 改后 ms |
  |---|---:|---:|---:|
  | `attr-lookahead` | 256 | 26.70 | 1.25 |
  | `lazy-attrs` | 256 | 26.94 | 0.94 |
  | `unicode-urls` | 4,096 | 46.93 | 2.88 |
  | `unicode-attrs` | 4,096 | 66.90 | 12.48 |
  | `unicode-words` | 4,096 | 23.56 | 4.90 |
  | `unicode-refs` | 4,096 | 43.54 | 6.29 |
  | `unicode-pipes` | 4,096 | 17.30 | 3.65 |

  32.0.50 字节码下另交替 4 轮，8,192 个中文自动链接由 156.62 降至 6.28 ms。
  两版 `syntax.md` 的变化均在波动范围内。未对跨行引号值或格式化隐式引用承诺线性耗时。
  30.1 本地离线 CI 通过，源码、严格字节码及额外源码插桩各 462 项 ERT，14,500 份语料零新增回退。
  32.0.50 源码和字节码各通过 125 项定向 ERT。两版对照 `2b5c053` 的 11,573 份公开输出一致。
  30.1 另用临时探针对照 42,427 份输入的 IR、事件、HTML、观察者与表格映射，复测 540 次逐字编辑。
  长期回归见 `djot-invariants-block-attribute-lookahead`、`djot-test-attribute-lookahead-context`、
  `djot-test-multibyte-inline-boundaries` 和 `djot-test-escaped-pipe-trim-offsets`。

- [x] **嵌套容器与多字节复核（2026-12-23，`codex/quality-audit-5-neon`）**
  [块属性失败缓存](complexity.md#多行块属性的失败试读)按前缀后的绝对偏移和状态登记，
  复用时比较物理前缀与最小可见围栏宽度。每个空格最多对应三项。对 `div-attrs` 的 256 组输入，
  续行调用由 98,944 降至 1,789，表项由 97,920 降至 765。逐行查栈的代价仍在。
  [跨行值、目标及格式化引用](complexity.md#混合引号和多字节定位)按需用临时字符向量，
  简单行内元素复用缺失右花括号的判断。整理行内游标传参和增量标题匹配。
  相对 `8493063`，本地 Emacs 30.1 字节码用本次[增长基准](../bench/bench-scaling.el)
  的 `djot-bench--input` 构造输入，交替 6 轮，每轮预热后取 5 个窗口的中位数，再取各轮中位数。
  计时调用 `djot-parse`，局部 64 MiB 阈值，计时窗口零 GC。

  | 输入族 | 重复次数 | 改前 ms | 改后 ms |
  |---|---:|---:|---:|
  | `div-attrs` | 256 | 326.58 | 10.20 |
  | `unicode-inline` | 4,096 | 49.72 | 9.08 |
  | `unicode-block` | 4,096 | 68.69 | 16.19 |
  | `unicode-target` | 4,096 | 35.86 | 12.07 |
  | `unicode-label` | 4,096 | 42.60 | 18.42 |
  | `unicode-nested` | 2,048 | 31.22 | 20.31 |

  `syntax.md` 耗时变化在波动范围内。另在 `{.a\n` 与 ` .z}\np\n` 之间插入 8,192 行 ` .c\n`，
  新版前置 `# P\n {%\n x\n\n` 启用路径记录时为 5.13 ms，前置 `# P\n {%}{%\n\n` 未启用时为 4.78 ms。
  [上下文测试](../test/djot-tests.el#L6511)覆盖冷启动、非空表和三种状态。
  [围栏与前缀不变量](../test/djot-invariants.el#L1570)还覆盖条件放宽、递减围栏和命中后的路径登记。
  临时枚举 0～6 层栈，每层从列表、列表项、引用、脚注定义以及宽 3、4、6 的 `div` 中选一项。
  对宽 3～8 的闭合围栏，823,542 次判定均与 `djot--cstack-matching-div` 能否找到帧一致。
  在内存中逐一引入合并状态、忽略前缀、错误阈值、丢弃路径等 12 种错误，测试均检出。
  Emacs 30.1 本地离线 CI 通过，源码、严格字节码及额外源码插桩各 468 项 ERT，14,500 份语料零新增回退。
  32.0.50 源码和字节码各通过 144 项定向 ERT。两版均对照 `8493063` 的 11,573 份输入，事件、Pull 和 HTML 一致。
  另在两版各用 25,921 份文档对照旧版、新版及禁用失败缓存的新版，块 IR、定义表、事件、HTML、观察者回调均一致。
  每版实测 11,374 次缓存命中，包括 103 次阈值变窄与 360 次命中前已有待登记路径。

## 本轮原则

1. **标准补漏先于被动兼容**：区分三类差异——三方共识下的 `djot.el` 实现缺陷直接修复；上游单一实现
   （如旧版 `djot.js 0.3.2`）自身怪癖不盲目模仿；上游规范未定义且多实现分歧的边界，经清晰原则
   （正交性、线性复杂度、合法 HTML、局部可判定性）裁决后写入自维护补漏规范并用可执行 `.test` 锁死。
2. **高信噪比系统测试**：优先以多实现投票、正交特性组合矩阵和分支覆盖缺口驱动缺陷发现，避免在单实现
   噪声上低效人工筛选；纯重构与语义/输出变更仍分开验证。
3. **守住核心约束**：纯 Elisp、Emacs 30.1+、无外部运行时依赖（允许内置 `cl-lib` 与分层 `oclosure`）、
   `byte-compile-warnings t` 零警告、核心模块 `checkdoc` 零警告、Lisp 控制在 80 列内且使用 UTF-8/LF。

## S. Djot 标准补漏与多实现一致性体系（已完成）

把“系统高效地发现 bug”和“给 Djot 标准补漏”合为同一条流水线，沉淀长期可复用的自维护规范与测试资产。

- [x] **S1 搭建三方差分与正交组合工作台**（2026-12-19 完成）
  - **问题**：当前差分仅对照 `djot.js 0.3.2` 单一旧版，随机 fuzz 输出中约 83% 为该版本自身缺陷或已锁定
    版本差异，人工淘真 bug 信噪比低；且随机拼接难以系统覆盖块容器与行内语法的正交组合。
  - **实现与复现**：
    - 参考实现固定为 `djot.js e495774` 和 Rust `jotdown 0.10.0`（`13f17f6`，启用 `html,deterministic`）。
      [复现说明](../test/corpus/tri_diff.md)涵盖构建、M1～M8 确定性组合矩阵（2,358 份去重输入）和批量缩减。
    - 用 `python -B test/corpus/tri_diff.py --with-spec --legacy-filters --max-shrink-b2 400`
      复现首轮输入。历史冒烟扫描包含 311 条 HTML 用例和 2 条按普通文本读取的 Lua 过滤器用例。
      其中 280 条全一致，**0 条 Bucket 1**，33 条 Bucket 2 均为 `djot.el == djot.js != jotdown`。
  - **首轮扫描结果**（`djot.el` `ee22bab` / `djot.js` `e495774` / `jotdown` `13f17f6`，0 崩溃）：
    - **正交矩阵 + 上游 Spec（2,664 份，18.74s）**：`EQ=1,684`、`Bucket 1 (js==jd!=el)=251`（缩减为
      **152 个去重最小反例**）、`Bucket 2 (js!=jd)=729`（`2a=502`、`2b=169`、`2c=58`，抽样 400 例缩减为
      **100 个去重最小反例**）；
    - **补充随机语料（+1,500 份共 4,124 份，19.16s）**：`EQ=2,400`、`Bucket 1=279`（174 个去重最小反例，
      相对正交矩阵仅新增 1 个根因 `{}{}`）、`Bucket 2=1,445`。
  - **Bucket 1 根因清单（供 S2 逐项清算，共 11 组）**：
    1. **同行嵌套列表缩进基线**（`- *\n  *`、`1. 2.\n  2.`、`: :\n  :`、`- : \`\`\`\n    `）；
    2. **空子块（空子列表/空脚注定义）后空行误标外层为 loose**（`- -\n\n b`、`1. 2.\n\n b`、`- [^m]:\n\n x`）；
    3. **容器内标题与顶层标题自动 ID 去重顺序反转**（`> # H\n# H`）；
    4. **容器内标题缺失前向隐式引用**（`[Introduction][]\n\n> # Introduction`、`- # ...`、`[^n]: # ...`）；
    5. **fenced div 闭合围栏冒号数 >= 外层时连带关闭内层 div**（`::::\n:::\n::::\nb`、`:::\n:::x\n:::\n#`）；
    6. **表格分隔行单元格尾部空白**（`|- |`）；
    7. **有序列表 `0.` 的 `start` 属性**（`0.` 两家输出 `<ol>` 无 `start="0"`，待核规范）；
    8. **显式 `{start=5}\n3.` 属性去重**（两家输出非法重复 `<ol start="3" start="5">`，`djot.el` 合法去重为
       `<ol start="5">`——候选转入 S3 补漏规范保留）；
    9. **未闭合单反引号行内数学**（`` $` `` 两家输出空 inline math）；
    10. **行内裸 `_`/`-` 键名与连续空属性 `{}{}`**（`a{_=v}`/`a{-=v}` 两家按定界符回退；`{}{}` 两家输出 `<p></p>`）；
    11. **行尾孤立 `\r` 剥离与极简邮箱自动链接 `<a@>`**（`a\r` → `<p>a</p>`；`<a@>` → `mailto:a@`）。
  - **Bucket 2 规范漏洞主题清单（供 S3/S4 逐批裁决，初步归为 11 类）**：
    空文档/纯定义尾换行、tight list 内引用/div 段落 `<p>` 抑制、定义列表空行后首块归 `<dt>` 或 `<dd>`、
    定义列表内未缩进围栏代码续行、空属性 `{.}`/`{#}` 与多行引号属性与引用内孤立属性泄漏（`> {.c}\nx`）、
    列表内分隔线优先级（`* **`/`- --`）、表格分隔行前导空格（`| -|`）与反斜杠奇偶性（`|\\||`）、
    div 类名含冒号（`:::m:`）、Tab 列表标记（`-\t`）、脚注自引用与 `[^]{#x}` 重复 `id` 属性、
    行内裸 `\r` 与 EOF 尾部 `\\ `。

- [x] **S2 清算高置信度实现缺陷（Bucket 1）**（2026-12-19 完成）
  - **实现与修复**：
    1. **同行嵌套列表缩进基线**（[djot.el](../djot.el) `djot--pass1-open-list`）：同行嵌套列表纳入
       `list-item` 的 `same-line-base` 计算，修复 `- *\n  *`、`1. 2.\n  2.`、`: :\n  :` 及
       `- : \`\`\`\n    k` 等相对缩进偏移；同步修正 4 处依赖旧每层 1 格缩进假设的 ERT 用例；
    2. **列表紧密度与嵌套 HTML 渲染栈**（[djot.el](../djot.el) `djot--pass1-handle-blank` +
       [djot-html.el](../djot-html.el) `djot--render-html-string` / `djot--html-resume`）：空行仅标记
       当前栈顶 `list-item` 的 `blank-seen`（不再误标祖先列表项，修复 `- -\n\n b` / `- [^m]:\n\n x`）；
       HTML 渲染器以布尔栈 `tight-stack` 取代整数计数 `tight-item-depth`，修复外层 tight 列表包裹
       内层 loose 列表（`- - \n\n   b`）时误吞 `<p>` 及错减外层计数的问题；
    3. **文档序标题自动 ID 与容器内标题前向隐式引用**（[djot.el](../djot.el) `djot--pass1-close-leaf`）：
       所有标题（含 `blockquote`/`list`/`footnote-def` 内）统一进入 Pass 1 `headings` 列表按出现顺序
       分配自动 ID 与前向隐式链接，修复 `> # H\n# H` 及 `[Introduction][]\n\n> # Introduction`；
    4. **fenced div 更宽围栏向上闭合**（[djot.el](../djot.el) `djot--div-closer-colons` /
       `djot--cstack-matching-div`）：保留同宽度每次仅闭合最内层 div 的合理语义（保持
       `djot-test-retained-boundaries` 与 `djot-test-deep-divs`），同时允许更宽闭合围栏向上闭合更宽外层
       div（修复 `::::\n:::\n::::\nb`）；
    5. **表格分隔行单元格尾部空白**（[djot.el](../djot.el) `djot--table-separator-alignments`）：分隔行每个
       单元格在判 `:---:` 前剥离尾部水平空白，修复 `|- |` / `|-: |`；
    6. **未闭合反引号数学**（[djot.el](../djot.el) `djot--read-math`）：与普通 verbatim 对称，未闭合的
       `` $` `` / `` $$`x `` 延伸至当前行内切片末尾并产出数学节点；
    7. **行内 `{_` / `{-` 裁决对齐两家（4A）**（[djot.el](../djot.el) `djot--parse-consecutive-attrs` /
       `djot--pair-open-brace` / `djot--pair-close-bracket`）：行内 `{_` / `{-` 一律视作大括号定界符、
       不再回退为行内属性（需要 `_`/`-` 前缀键名时用 `{ _k=v}`，块级 `{_k=v}` 不受影响），同时消除
       `djot--explicit-group-p` 与 `read-verbatim`/`read-math`/`read-delimiter` 中多余的 `new-pairs` 回传；
    8. **新增回归测试**：在 [djot-tests.el](../test/djot-tests.el) 新增 `djot-test-s2-tri-diff-regressions`
       锁定全部修复，并同步更新 [architecture.md](architecture.md) 与
       [conformance.md](../spec/conformance.md)。
  - **明确保留转入 S3 补漏规范的 6 组 Bucket 1 差异**（全部确认非缺陷）：
    `0.` 输出合法 `<ol start="0">`（两家踩 JS falsy 坑）；`{start=5}\n3.` 合法去重 `<ol start="5">`（两家吐
    非法重复属性）；`<a@>` 拒绝无域名邮箱自动链接；`:::\n:::x\n:::\n#` 同宽度单层闭合；孤立 `\r` 字面保留；
    同一行堆叠块属性 `{}{}` / `{.a}{.b}`。
  - **验证**（本地 GNU Emacs 32.0.50；未跑远程 CI）：
    - 严格字节编译 9 文件（0 警告），4 个核心模块 `checkdoc` 全部 0 警告，80 列/LF/`git diff --check` 通过；
    - 源码与字节码双轨 ERT（`DJOT_GUIDE_STRICT=1`，含 `djot-invariants`）：**374/374 通过**（1 skipped）；
    - `python -B test/corpus/report.py --previous 86b0e07 --fail-on-regression`：**14,021/14,500、0 回退**；
    - 4,124 份三方差分复核：`EQ` 2,400 → **2,655（+255）**，`B1_EL_ONLY` 279 → **24**（19 个最小反例，
      100% 落入上述 6 组已确认保留项，**真缺陷清零**）；`spec/snapshot.py`、`spec/links.py` 通过。

- [x] **S3 建立自维护补漏规范文档与可执行测试套件（Djot Clarified Profile）**（2026-12-19 完成）
  - **交付与实现**：
    1. 新建自维护补漏规范文档 [clarifications.md](../spec/clarifications.md)，明确 Djot
       Clarified Profile 的四项裁决原则、参考基准（`jgm/djot d77f8a0`、`djot.js e495774`、
       `jotdown 13f17f6`）及与 [compatibility.md](compatibility.md) 的分工边界；首批按 8
       大语法主题编号收口 **25 条规范规则**（`LIST-01..04`、`DEF-01..02`、`DIV-01`、`ATTR-01..06`、
       `TABLE-01..03`、`FOOTNOTE-01..03`、`INLINE-01..04`、`HTML-01..02`），涵盖 S2 确认保留的 6 组
       Bucket 1 差异、4A 裁决、`compatibility.md` 已分诊结论及 S1 第一批高频 Bucket 2 漏洞，
       并在文末建立 8 项“待裁决追踪表（留待 S4）”；
    2. 新建可执行测试套件 [spec/clarifications/](../spec/clarifications/)（`list.test`、`def.test`、
       `div.test`、`attr.test`、`table.test`、`footnote.test`、`inline.test`、`html.test`，共 **67
       条用例**），沿用上游三反引号 + `.` 格式，并支持 `no-eol` / `cr` 两个轻量测试标志以在纯 LF
       文本文件中精确覆盖 EOF 与裸 `\r` 边界；
    3. 在 [djot-spec.el](../test/djot-spec.el) 新增 `djot-spec-clarifications` ERT（逐例校验直接渲染、
       事件列表渲染与 Pull 解析一致性）；在 [links.py](../spec/links.py) 新增 `check_clarifications()`
       强制机检规范总览表、GFM 锚点、正文规则节与 `clarifications/*.test` 的双向索引一致性；在
       [ci.py](../test/ci.py) 将 `spec/*.md` 与 `spec/clarifications/*.test` 纳入纯 LF 检查；
    4. 同步更新 [compatibility.md](compatibility.md)、[spec/README.md](../spec/README.md)
       与 [conformance.md](../spec/conformance.md)；顺带修复 [bench-depth.el](../bench/bench-depth.el)
       中 `list-code` 仍按 S2 前每层 1 格缩进的问题（同步为 `(* 2 n)`，与 `scan-lists` 一致）。
  - **验证**（本地 GNU Emacs 32.0.50；未跑远程 CI）：
    - `python -B test/ci.py` 全套离线 CI 一次全绿（exit 0）：`snapshot.py`、`links.py`（25 条规范规则 /
      8 文件 / 67 用例双向索引全过）、`release.py` 打包安装、29 项 Python 单元测试、历史基线与工作区
      14,021/14,500（0 回退）、源码与字节码双轨 ERT **375/375**（含 `djot-spec-clarifications` 67 例与
      `DJOT_GUIDE_STRICT=1` 74/74）、严格字节编译 0 警告、source paths、Font Lock、`depth`、`edits`、
      纯 LF 检查全部通过；
    - 4 个核心模块 `checkdoc` 0 警告，80 列与 `git diff --check` 通过。

- [x] **S4 分主题系统化补漏与分支覆盖率收口**（2026-12-19 完成）
  - **裁决与实现**：
    1. **紧列表不穿透 `<blockquote>` / `<div>` 的 `<p>`**（[djot-html.el](../djot-html.el)
       `djot--render-html-string` / `djot--html-resume`）：进入与退出 `blockquote`/`div` 时对
       `tight-stack` 压入/弹出 `nil`，使 `- > a`、`- :::\n  x\n  :::` 保留内部段落 `<p>`（对齐
       `djot.js`），并同步 Pull 断点恢复逻辑；
    2. **清空 S1 全部 8 项 Bucket 2 待裁决项并写入规范**：在 [clarifications.md](../spec/clarifications.md)
       与 [spec/clarifications/](../spec/clarifications/) 新增 `LIST-05`、`LIST-06`、`DEF-03`、`DIV-02`、
       `ATTR-07`、`ATTR-08`、`FOOTNOTE-04`、`INLINE-05` 共 8 条规则（累计 **33 条规则 / 96 条可执行用例**，
       待裁决追踪表清零），同步关闭 [compatibility.md](compatibility.md) 761 号待定项；
    3. **冷分支覆盖率扫描与边界收口**：使用[离线插桩脚本](../test/coverage.el)扫描 [djot.el](../djot.el) 与
       [djot-incremental.el](../djot-incremental.el)，加载与 ERT 合计命中 **294/294 个函数**。
       在 [djot-tests.el](../test/djot-tests.el) 新增 `djot-test-s4-cold-branch-coverage`（覆盖
       `djot--slice-map-pos` `n > 8` 二分查找、`djot--cstack-matching-div` 跨 `blockquote`/`footnote-def`
       边界、`djot--events-plain-text` 整页 `<title>` 提取、大写罗马/字母消歧、空词条定义项直开块、
       `djot--html-resume` 紧列表+引用/div 恢复、自动链接与块内脚注导航回退、空代码块/CRLF 列表/嵌套定义列表
       增量编辑等），插桩分支命中率从 **94.4%（72 未命中）** 提升至 **97.0%（39 未命中）**。
    4. 同步更新 [architecture.md](architecture.md) 与 [conformance.md](../spec/conformance.md)。
  - **验证**（本地 GNU Emacs 32.0.50；未跑远程 CI）：
    - `python -B test/ci.py` 全套离线 CI 全绿（exit 0）：`snapshot.py`、`links.py`（33 条规范规则 /
      8 文件 / 96 用例双向索引通过）、`release.py` 打包安装、29 项 Python 单测、14,021/14,500 语料
      （0 回退）、源码与字节码双轨 ERT **376/376**、严格字节编译 0 警告、source paths、Font Lock、
      `depth`、`edits`、纯 LF 全部通过；
    - 4 个核心模块 `checkdoc` 0 警告，80 列与 `git diff --check` 通过；2,664 份正交矩阵+上游 Spec 三方差分
      复核 `B2C` 58 → **25**，`B1` 保持 0 真缺陷。

- [x] **S4 复现工具入库**（2026-12-19，基于 `51f9408`）
  - [三方差分与覆盖率复现](../test/corpus/tri_diff.md)记录依赖、命令和统计范围。
    仅含仓库文件和新工具的目录中，Emacs 30.1 源码与字节码对 2,662 份输入的分类、
    原始差异和缩减结果一致。历史 2,664 份输入复现 S4 各组计数，另复测 S1 补充组共 4,124 份。
    用 `ee22bab` 重放首轮扫描，分组计数和 252 条缩减结果（含三方输出）与原报告逐项一致。
  - Emacs 30.1、32.0.50 插桩运行各通过 376 项 ERT，命中 293 个函数，
    另有 `djot--make-char-table` 只在加载期命中。两个版本均命中 1,248/1,287 个分支，
    39 个未命中项与原脚本逐项一致，修正原记载的 38 项。未逐项判定可达性。
  - 本地 Emacs 30.1 离线 CI 通过，含 34 项 Python 测试、严格编译、双轨 ERT 各 376 项、
    14,500 份历史语料零回退。未运行远程 CI。

<a id="w-文档测试资产与工作区产物整理当前首要任务"></a>

## W. 文档、测试资产与工作区产物整理（已完成）

四轮质量专项结束后，先整理本机环境、300 余份历史记录以及 `test/corpus/` 下的脚本与样本，方便后续维护和复现。

- [x] **W1 分支、worktree 与本地临时产物清理（2026-12-20）**
  - **分支与工作区**　核对前三轮精选合入的代码、测试及研究归档，确认第四轮已快进至
    `38196b0`。移除四个专项工作区与本地分支，执行 `git worktree prune`。
    本地仅保留 `master` 和 `codex/event-vector` 及其工作区。
    [第一轮暂缓合入的实验](history/roadmap-special-gpt-20261219.md)与后两轮报告引用的原始基线
    由本地 `refs/archive/quality-audit`、`refs/archive/quality-audit-2`、`refs/archive/quality-audit-3` 保留。
  - **本机产物**　`scratch/` 顶层从 134 项减至 13 项。保留参考实现、语料、交接记录、W2 锚点脚本、
    上游历史缓存及 Windows 实验复现资料。系统临时目录清理 24 项，含 UCRT 对照构建。
    若重跑本机 `scratch/w32heap-hybrid/extra_tests.py`，需[重建 UCRT 对照](history/emacs-gc/gc-allocator.md#复现)并更新脚本路径。
  - **仍保留的临时构建**　`%LOCALAPPDATA%\Temp\djot-gc-0ce5e0d` 下的 `classic` 和
    `mps-build` 是同源码的 Emacs 32.0.50 build 1，合计约 2.25 GiB。用途与脚本见该目录的
    `README.djot.md`，另有[双构建复现步骤](history/emacs-gc/gc-study.md#复现)。
    常规 CI 不依赖它们。更换对照版本或停止 GC 实验时，核对本机脚本引用和进程占用后可整组清理。
  - **本地验证**　`djot.emacs` 定位正常。Windows x64、Emacs 32.0.50 下
    `python -B test/ci.py` 通过，源码和字节码各 420 项 ERT，14,500 份冻结语料零回退。
    离线三方差分 4,124 份无执行错误。已清理本次验证产物。未运行远程 CI。
  - **W3 复核线索**　清理前后 `matklad.py` 均能读取 211 篇文章。隔离编译清单漏带
    `djot-html.el`，本机验证时仅为该进程将仓库根目录加入 `EMACSLOADPATH`，两次均匹配 211/211。

- [x] **W2 `docs/` 内部梳理与文档链接机检（2026-12-20）**
  - **技术文档**　对照 `38196b0` 的源码核对[架构指南](architecture.md)与[复杂度说明](complexity.md)。
    补齐嵌套脚注合并、隐式标签与多字节定位、表格拆格与路径共读、主模式行为和剩余复杂度限制。
    核对架构指南中 41 个源码行号链接，区分现行验证命令与历史复测条件。
  - **历史资料**　[历史索引](history/README.md)说明四份总览的适用场景和提交区间，
    补齐第四轮及其数据入口。沿本地链接可达全部 317 份历史文件。
    修复旧段落共读锚点，校正错位源码链接。历史实现已变更的链接按对应提交核验。
  - **机检**　`python -B test/check_docs.py` 检查全仓自维护 Markdown，已与 11 项单测一起接入
    `test/ci.py`。原型误报的 `url` 位于双反引号代码跨度内，保留原例。已移除两个本机过渡脚本。
  - **本地验收**　95 份 Markdown 的本地路径与锚点零错误。`spec/snapshot.py`、`spec/links.py`
    和 `git diff --check` 通过。Windows x64、Emacs 32.0.50 完整离线 CI 通过，
    源码和字节码各 420 项 ERT，14,500 份语料零回退。未运行远程 CI。

- [x] **W3 测试工具职责分层、文档对齐与测试资产可复现性审计（2026-12-20）**
  - [x] **文件职责**　按 [测试总览](../test/README.md)、[语料清单](../test/corpus/README.md#文件清单)
    和[基准索引](../bench/README.md)核对 124 个文件。CI 核心验证 35 个、按需工具 29 个、
    历史研究与回放 60 个。补入清单一致性测试，修正五处测试入口行号。保留依赖旧接口的历史驱动。
  - [x] **复现边界**　119 个文件所列检查可完整复现，5 个只能部分复现。
    [第三轮反馈变异](../test/corpus/tri_diff.md#历史口径)保留的 83 份文本与 S1 合并后实跑
    4,203 份，无执行错误。原始状态增长轨迹仅保留研究结论。
    [第四轮拆测](history/quality-audit-4/rebuild.md)可复测方法，原驱动、逐轮日志与本机转换稿未入库。
    在 `ed53e29` 隔离检出复跑 `guide_history.py` 及 `--phases`，确认旧单文件布局的执行方式。
  - [x] **长期基准**　[运行方式与测量记录](../bench/README.md#第四轮代表性负载)。
    Windows x64、Emacs 30.1 经典 GC 字节码，20 组标签输入、384 列表格及三组重建均通过。
    宽表编辑后查路径的单步中位数为共用 7.46 ms、独立 12.92 ms，合成混合文档重建 6.09 ms。
    另测官方指南与本机中文稿。局部 64 MiB 阈值，计时窗口内均为 0 GC。
  - [x] **博客隔离验证**　补齐 [matklad.py](../test/corpus/matklad.py) 的 `djot-html.el`，
    用内置样文覆盖隔离编译与渲染。不设置 `EMACSLOADPATH` 实跑 211/211，核对 211 次编辑。
  - **本地验收**　从 `18050a3` 建立仅含完整主线历史的干净克隆，覆盖本次 9 份测试、基准及索引文件。
    无预置 `scratch/` 或本地归档引用。Emacs 32.0.50 下 `python -B test/ci.py` 通过，
    47 项 Python 测试、源码和严格字节码各 420 项 ERT 全绿，14,500 份冻结语料零回退。
    规范快照、索引、全仓 Markdown 和 `git diff --check` 通过。未运行远程 CI。

- [x] **W4 顶层入口收口与全仓库体检（2026-12-20）**
  - **入口**　同步 [README.md](../README.md)、[AGENTS.md](../AGENTS.md)、
    [CHANGELOG.md](../CHANGELOG.md) 和 [spec/README.md](../spec/README.md) 的测试计数、命令与索引入口。
    保留 README 全部中文标题。统一忽略 Python 缓存，Git 检出与 CI 均对自维护 Markdown 要求 LF，上游原件保持原样。
  - **本地验收**　Windows x64、Emacs 30.1。四个核心模块严格字节编译与 checkdoc 均无警告，最大显示宽度 80 列。
    规范快照、章节索引及全仓 Markdown 链接检查通过。离线 CI 通过 47 项 Python 单测、
    源码与字节码各 420 项 ERT，14,500 份冻结语料零回退。222 个文件通过 LF 检查，含 97 份自维护 Markdown。
    远程工作流入口和报告路径已核对，未运行远程 CI。

## M. `djot-mode` 编辑体验补完与边界收口

M1～M10 补齐了 `djot-mode` 的日常写作、导航、补全与诊断能力，并统一了快捷键与模块边界。

- [x] **M1 导航与上下文提示补齐（`xref` 引用反查、章节面包屑、Eldoc）（2026-12-21）**
  - **`xref` 引用反查（`M-?`）**：在 [djot-incremental.el](../djot-incremental.el) 新增
    `djot--definition-at-point` 与 `djot--xref-references`，在 [djot-mode.el](../djot-mode.el)
    扩展 `xref-backend-identifier-at-point`（支持从链接定义、脚注定义标记、标题及折叠格式化引用处提取权威标识，正文不误触）并实现 `xref-backend-references`（覆盖参考链接/图片、脚注含未引用脚注、文档锚点及未被覆写的隐式标题引用、未定义引用与直接 URL）。
  - **章节面包屑**：新增 `djot--current-heading-path` 复用 `djot--headings`，缓冲局部挂载到
    `add-log-current-defun-function` 与 `which-func-functions`，服从缩窄并在切换/关闭时清理。
  - **Eldoc 上下文提示**（承接第一轮 4.5）：新增 `djot--eldoc-at-point` 与 `djot--eldoc-function`
    （兼容 `eldoc-documentation-default` 与 `eldoc-documentation-compose` 回调契约）；普通正文/标题/代码块零全文解析，行内链接走单块快路径，参考式链接/锚点/脚注展示单行摘要或温和的未定义提示。
  - **裁剪记录**：放弃接入 Flymake（原第一轮 4.6）。文档写作场景不适合高频实时波浪线，且 `djot--lint-collect`
    为同步全文扫描，引用完整性检查继续由按需 `M-x djot-lint` 独家承担。
  - **本地验收**：新增 4 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L2076)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 424 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 严格编译零警告，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M2 补全与代码块语言联动（CAPF 与 `major-mode-remap`）（2026-12-21）**
  - **CAPF 补全**（[djot--completion-at-point](../djot-mode.el#L3003)）：在 `djot-mode` 局部注册
    `completion-at-point-functions`（`:exclusive 'no`，切换/关闭时清理），借助 `djot-source-path-at-point`
    跳过原始块、代码块正文、行内代码、数学与注释；在围栏开启行补全 `djot-code-block-mode-alist` 语言名（附重映射后模式名），
    在 `][`、`[^`、`](#` 处复用 `djot--xref-definitions-table` 补全链接定义/标题别名、脚注名与文内锚点 ID（附目标摘要，缩窄下自动放宽读取全文定义）。
  - **代码块语言联动**（[djot--code-block-modes](../djot-mode.el#L795)）：接入 `major-mode-remap`
    （`major-mode-remap-alist` / `major-mode-remap-defaults`）自动支持 `*-ts-mode`，并在 `-ts-mode` 缺少
    Tree-sitter grammar（无 `treesit-parser-list` 且无 `font-lock-defaults`）或初始化异常时首次着色即安全回退原基础模式。
  - **本地验收**：新增 2 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L2479)），同步
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 426 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 双轨主模式测试与严格编译全绿，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M3 行内/块级编辑辅助与结构化缩进（2026-12-21）**
  - **格式包裹与模板插入**：在 [djot-mode.el](../djot-mode.el#L3267) 新增 `djot-style-map`（`C-c C-s`）与
    `C-c C-l`，复用 `djot-source-path-at-point` 与 `atomic-change-group` 提供 `*strong*`、`_emph_`、`` `code` ``
    （自动选择安全反引号长度并按规范加/去边界空格）、`{=mark=}`、`{-del-}`、`{+ins+}` 与 `[text](url)` 的一键包裹/切换；
    新增 `djot-insert-link`、`djot-insert-footnote`（自动最小编号、按需追加文末定义并压入 `xref` 返回栈）与
    `djot-insert-code-block`（保留引用前缀、自动防反引号冲突）。
  - **结构化移动与智能缩进**：新增 `djot-list-indent-width`（默认 `2`）、`djot-indent-item` / `djot-dedent-item`
    （`C-c <right>` / `C-c <left>`，紧邻兄项自动补空行以符合 Djot 子列表规则，保留引用前缀）、
    `djot-move-subtree-up` / `down`（连同前置属性与子章节一起移动并在可能合并相邻同级标题时补空行）、
    `djot-move-item-up` / `down`、上下文分派的 `djot-move-up` / `down`（`M-<up>` / `M-<down>`，不覆盖 `M-<left>/<right>` 词移动），
    以及缓冲局部 `indent-line-function`（[djot--indent-line](../djot-mode.el#L4398)）对齐列表与引用续行并保护代码块、表格与标题。
  - **本地验收**：新增 5 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L2644)），覆盖选区、单步撤销、缩窄、
    只读与边界守卫；同步更新 [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 431 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 双轨主模式测试与严格编译全绿，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M4 管道表格编辑辅助（2026-12-21）**
  - **列宽自动对齐**：在 [djot-mode.el](../djot-mode.el#L4678) 复用 `djot-source-path-at-point`、`djot--table-code-end`、
    `djot--table-separator-alignments` 与 `djot--slice-table-cell` 解析管道表格行，新增 `djot-table-map`（`C-c C-t`）与
    `djot-table-align`（`C-c C-t a`），按 `string-width` 对齐 ASCII/CJK 宽字符列与无前导空格的合法 Djot 分隔行（支持
    `default`/`left`/`right`/`center`），保护 `\|`、行内代码竖线、尾转义空格、前置属性、尾题注与引用/列表前缀。
  - **单元格跳转与行列增删**：通过条件 `:filter` 将 `TAB` / `<backtab>` 仅在管道表格行上绑定到 `djot-table-next-cell` /
    `djot-table-previous-cell`（不破坏非表格行的 `indent-for-tab-command` 与 `outline-minor-mode-cycle`），自动对齐、跳过分隔行、
    末格自动追加新行，只读缓冲下仍支持导航；新增 `djot-table-insert-row`（`C-c C-t r`，`C-u` 插上方）、`djot-table-delete-row`
    （`C-c C-t R`）、`djot-table-insert-column`（`C-c C-t c`，`C-u` 插左侧）与 `djot-table-delete-column`（`C-c C-t C`），
    单步 `atomic-change-group` 撤销并拒绝删除最后一行/最后一列。
  - **本地验收**：新增 3 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L3115)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 434 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 双轨主模式测试与严格编译全绿，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M5 代码块专用编辑缓冲（`C-c '`）（2026-12-21）**
  - **独立语言编辑缓冲**：在 [djot-mode.el](../djot-mode.el#L5240) 新增 `djot-edit-code-block`（`C-c '`）与
    `djot-src-edit-mode`（`C-c '` / `C-c C-c` 写回并关闭、`C-x C-s` 写回并继续编辑、`C-c C-k` 放弃退出）。
    复用 `djot-source-path-at-point` 与 `djot--code-block-modes` 识别围栏代码块及 `=html` 等原始块，支持 `major-mode-remap`
    与 `-ts-mode` 缺失 grammar 回退，同一块重复进入复用已有缓冲并保持相对光标位置。
  - **容器还原与安全写回**：剥离并按原样还原外层 `>` 引用与围栏缩进（引用内空行写出无尾空格的 `>`），支持空代码块与文末未闭合围栏；
    正文出现更长围栏符时自动原子加宽外层围栏；通过源修改计数拦截并发修改避免覆盖并保留编辑缓冲，切换主模式或关闭缓冲时自动清理覆盖层与标记。
  - **本地验收**：新增 2 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L3379)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 436 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 双轨主模式测试与严格编译全绿，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M6 原生折叠引擎与 Org 风格快捷键补齐（2026-12-21）**
  - **原生块与章节折叠**：在 [djot-mode.el](../djot-mode.el#L1757) 实现不依赖 `outline-minor-mode` 的原生折叠
    （专属 `djot-fold` overlay + `(djot-fold . t)` 不可见规格 + `isearch-open-invisible` 临时/永久展开与模式退出清理），同时保留
    `outline-search-function` / `outline-level` 供外部生态使用：
    - `djot-cycle`（条件 `TAB`，`C-u TAB` 调全局循环）：在标题行执行 `FOLDED → CHILDREN → SUBTREE`
      三态循环（支持跳级子标题并保护下一标题前置属性）；在围栏代码块、原始块、fenced div、引用块、多行列表项（保留项间空行）与多行脚注定义首行切换块折叠；普通正文与单行块经行首正则快筛直接回退缩进；
    - `djot-global-cycle`（[djot-mode.el](../djot-mode.el#L1867)，非表格 `<backtab>` / `S-TAB`）：全局
      `OVERVIEW → CONTENTS → SHOW ALL` 循环（单级标题跳过重复态，无标题文档折叠全部可折顶层多行块）；新增 `djot-fold-show-all`；
    - 链接跳转（`djot-follow-link`）、标题升降级与子树移动自动展开受影响折叠。
  - **Org 风格快捷键补齐（向后兼容）**：
    - `C-c C-c` 升级为 `djot-ctrl-c-ctrl-c`（表格行对齐表格，其余沿用复选框切换）；
    - `M-<left>` / `M-<right>` 通过条件 `:filter` 绑定到 `djot-promote-or-dedent` / `djot-demote-or-indent`
      （标题行升降级、列表项反缩进/缩进，正文/表格/代码块保留 `text-mode` 词移动）；
    - `M-RET` 升级为 `djot-meta-return`（列表项沿用插入新项，标题行插入同级新标题并展开折叠）。
  - **本地验收**：新增 3 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L3784)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 441 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown 零断链、222 文件纯 LF），Emacs 32 双轨主模式测试（82/82）与严格编译全绿，
    四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M7 可选行内标记隐藏与光标自动展开（Markup Hiding / Conceal）（2026-12-21）**
  - **解析器驱动隐藏**：在 [djot-mode.el](../djot-mode.el#L1117) 新增 `djot-hide-markup`（默认 `nil`）、
    `djot-hide-markup-auto-reveal`（默认 `t`）与缓冲区局部开关 [djot-toggle-markup-hiding](../djot-mode.el#L1260)。
    复用源码路径的 `:open` / `:close` 区间，通过 `'invisible 'djot-markup` 文本属性隐藏行内富文本定界符
    （`*strong*`、`_emph_`、`` `code` ``、`` `raw`{=fmt} ``、`{=mark=}`、`{+ins+}`、`{-del-}`、`^sup^`、`~sub~`、
    `[span]{...}` 及附带行内属性如 `` `setf`{.verbatim} ``）与含非空白可见标签的链接/图片起止标记和目标后缀；
    自动保留空标签链接/图片（如 `![](./2.png)`）、标题 `#`、代码块围栏、脚注引用、数学与注释可见，不触碰第三方
    `invisible` 属性，并与基于 overlay 的原生折叠完全正交。
  - **光标自动展开**：通过缓冲区局部 `post-command-hook`（[djot--markup-reveal-update](../djot-mode.el#L1187)）
    与 `djot--font-lock-match` 协同，在普通正文按 `'djot-conceal` 常数时间零解析返回，光标进入可隐藏元素时
    复用 `djot-source-path-at-point` 按嵌套祖先路径差量显露与恢复标记；在展开态编辑时防闪烁，离开或切换主模式/关闭缓冲时彻底清理，
    支持只读缓冲、缩窄且不污染修改状态与撤销栈。
  - **本地验收**：新增 2 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L4077)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 445 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown / 2,593 条链接零错误、222 文件纯 LF），Emacs 32 双轨主模式测试
    （85/85）与严格编译全绿，四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M8 Org 风格章节导航、子树操作与块模板（2026-12-22）**
  - **键位对齐裁决（方案 A）**：缩窄统一迁至 Emacs/Org 标准 `C-x n b`（`djot-narrow-to-block`）与
    `C-x n s`（`djot-narrow-to-subtree`，保留 `C-x n w` 继承 `widen`）；`C-c C-n` / `C-c C-p` 改绑下一/上一可见标题；
    HTML 片段预览（`djot-render-buffer`）迁至 `C-c C-v`（整页导出保持 `C-c C-e`）。
  - **章节导航**：在 [djot-mode.el](../djot-mode.el#L2210) 新增 `djot-next-visible-heading`（`C-c C-n`）、
    `djot-previous-visible-heading`（`C-c C-p`）、`djot-forward-heading-same-level`（`C-c C-f`）、
    `djot-backward-heading-same-level`（`C-c C-b`）、`djot-up-heading`（`C-c C-u`）与交互式面包屑章节跳转
    [djot-goto](../djot-mode.el#L2322)（`C-c C-j`，自动展开折叠并压入 `xref` 返回栈）。
  - **子树操作**：新增 [djot-narrow-to-subtree](../djot-mode.el#L2335)（`C-x n s`）、`djot-mark-subtree`
    （`C-c @`，包含前置属性）、[djot-insert-heading-respect-content](../djot-mode.el#L2353)（`C-<return>`，
    在当前节末尾插入同级新标题并展开必要折叠、支持单步撤销），以及条件 `:filter` 绑定的 `M-S-<left>` / `M-S-<right>`
    （[djot-promote-subtree-or-dedent](../djot-mode.el#L5852) / `djot-demote-subtree-or-indent`，正文不拦截）。
  - **结构块模板**：新增 `djot-structure-template-alist` 与 [djot-insert-structure-template](../djot-mode.el#L3765)
    （`C-c C-,`），支持单键插入或包裹选区为围栏代码块（`s`）、fenced div `:::`（`d`，自动加长防内层冒号冲突）、
    引用块 `>`（`q`，空行写无尾空格 `>`）、原始 HTML 块 `=html`（`h`）、注释块 `{% %}`（`c`）与管道表格骨架（`t`）。
  - **本地验收**：更新方案 A 键位断言并新增 3 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L4415)），
    同步更新 [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 448 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown / 2,609 条链接零错误、222 文件纯 LF），Emacs 32 双轨主模式测试
    （88/88）与严格编译全绿，四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M9 表格方向键、上下文 `C-c C-c` 深化与链接/脚注工作流（2026-12-22）**
  - **表格方向键对齐**：在 [djot-mode.el](../djot-mode.el#L5024) 新增 `djot-table-move-row-up`/`down` 与
    [djot-table-move-column-left](../djot-mode.el#L5057)/`right`（同步移动分隔行对齐冒号并保护分隔行），
    通过条件 `:filter` 将表格行上的 `M-<left>/<right>`、`M-<up>/<down>`、`M-S-<left>/<right>` 与 `M-S-<up>/<down>`
    分别映射到换列、换行、删/左插列与删/插行，非表格行保持原有行为不变。
  - **`C-c C-c`、列表与脚注 DWIM**：
    - [djot-ctrl-c-ctrl-c](../djot-mode.el#L5931)（`C-c C-c`）按“表格对齐 → 脚注引用跳定义 → 任务复选框 → 有序列表重排 →
      脚注定义跳回引用”分派（只读缓冲仍可跳转脚注）；
    - 新增 [djot-renumber-list](../djot-mode.el#L4539)（保留首项起始编号，支持数字与单字母，前缀可重置）、
      [djot-insert-todo-item](../djot-mode.el#L4519)（`M-S-<return>` 插入 `- [ ] ` 任务项）、
      [djot-footnote-action](../djot-mode.el#L3624)（`C-c C-x f` 正文插入/双向跳转/`C-u` 按序重排）与
      [djot-renumber-footnotes](../djot-mode.el#L3586)（解析器驱动重排纯数字脚注，保留命名脚注与代码字面量，单步撤销）。
  - **链接与行内格式增强**：[djot-insert-link](../djot-mode.el#L3390)（`C-c C-l`）升级为支持 `#id` 与 `[ref]`
    补全及剪贴板 HTTP(S) URL 默认值；`djot-style-map`（`C-c C-s`）补齐 `^`（`^sup^`）、`~`（`~sub~`）与 `s`（`[span]{}`）。
  - **本地验收**：新增 3 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L4621)），同步更新
    [README.md](../README.md)、[architecture.md](architecture.md) 与 [CHANGELOG.md](../CHANGELOG.md)。
    Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各 451 项 ERT、
    14,500 份冻结语料零回退、97 份 Markdown / 2,625 条链接零错误、222 文件纯 LF），Emacs 32 双轨主模式测试
    （91/91）与严格编译全绿，四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

- [x] **M10 本地图片内联预览与 `C-c C-x` 视图前缀**（2026-12-22 完成）
  - **本地图片内联预览**：在 [djot-mode.el](../djot-mode.el#L5757) 新增 `djot-toggle-inline-images`（`C-c C-x C-v`，
    正前缀 `C-u` 强制刷新重载磁盘图片）、`djot-inline-image-max-width`（默认 `nil` 按窗口像素宽度自适应缩小，
    支持正整数与 `'original`）及 `djot-startup-with-inline-images`（默认 `nil`）。复用 `djot--edit-refresh` 与
    `djot--map-source-blocks`（不消费 Font Lock 专用 `djot--edit-take-damage`）定位真实 `image` 节点（跳过代码块、
    原始块、行内代码、注释、远程 URL 与缺失文件），单行行内/显式引用图片走局部提取与惰性 Pass 1 链接表，
    隐式引用与跨行图片按需经 [djot--image-doc-targets](../djot-mode.el#L5487) 读取解析器 `on-ref` 最终 `:src`；
    通过内置 `create-image` 与专属 `djot-image` overlay 原地显示本地相对/绝对/百分号编码路径图片（含 `![](./2.png)`
    空标签），刷新时原地复用未变 overlay，编辑通过局部 `after-change-functions`（[djot--image-after-change](../djot-mode.el#L5715)）
    合并至短缓冲局部 idle timer 局部刷新；支持只读与缩窄缓冲、非图形环境优雅降级，离开模式或关闭缓冲时由
    `djot--mode-cleanup` 彻底清理。
  - **视图前缀统一**：将 `djot-toggle-markup-hiding` 绑定至 `C-c C-x C-m`，与 `C-c C-x C-v`、`C-c C-x f` 共同构成
    Org 风格的 `C-c C-x` 扩展前缀，同步更新 `djot-mode` 帮助说明。
  - **本地验收**：新增 2 组主模式测试（[djot-mode-tests.el](../test/djot-mode-tests.el#L4885)、
    [图片生命周期测试](../test/djot-mode-tests.el#L5037)），同步更新 [README.md](../README.md)、[architecture.md](architecture.md)
    与 [CHANGELOG.md](../CHANGELOG.md)。Windows x64、Emacs 30.1 完整离线 CI 全绿（47 项 Python 单测、源码与严格字节码各
    453 项 ERT、14,500 份冻结语料零回退、97 份 Markdown 本地链接零错误、222 文件纯 LF），Emacs 32 双轨主模式测试
    （93/93）与严格编译全绿，四个核心模块 `checkdoc` 零警告且 ≤ 80 列。未运行远程 CI。

<a id="e-渲染扩展性与实时预览后移承接自-roadmap-2"></a>

## E1 渲染器扩展与事件消费

- [x] **E1 渲染器扩展接口与公共事件消费抽象**（2026-12-25，`991d67b`）
  - 将 Carbon 的 `f4b2121` 移植到 `9c70a4a`。片段、预览、写盘与整页导出支持
    [符号、数学、代码、原始内容和 URL 回调](../README.md#自定义-html-输出)。
    [渲染循环](https://github.com/include-yy/djot/blob/991d67b921e99aa5aba42c0e1e08d82a3a93d907/djot-html.el#L823-L985)在接手 Pull 前校验回调，返回 `nil` 时按原规则输出。
    隔离回调参数，恢复当前缓冲区，去除返回字符串的文本属性。显式小写地址仍按 HTML-02 优先。
  - 共享消费游标放在渲染端，保留解析器和增量缓存的加载边界。
    支持跨批次章节与脚注区恢复，步进时自动登记脚注，已经进入的图片跳过剩余描述。
    HTML 仅恢复闭合标签必需的状态，未解析命名图片跳过描述而不生成替代文字。
  - Windows x64、Emacs 30.1 与 32.0.50 完整离线 CI 均通过。每版源码和严格字节码各 552 项 ERT，
    含 9 项新增测试。另核对四模块 `checkdoc` 和 80 列。11,573 份事件、Pull 与 HTML 对照
    和 `9c70a4a` 一致，14,500 份冻结语料无新增回退。另在两版上核对 254,074 个事件、
    五回调全部回退的片段及每份输入一个交接点的整页输出。
  - [FV6](formal-verification.md#fv6-事件交接与渲染边界) 扩展检查覆盖 23 篇、577 个交接点。
    FV7 对有来源和未解析图片均核对单遍消费。30.1 下 FV6、FV7 的 32 个变异在源码与字节码
    两轨各检出 29 个，另 3 个为预期等价对照。
  - 30.1 严格字节码与 `9c70a4a` 交替对照两组，每组 32 轮，局部 64 MiB GC 阈值，计时窗口 0 GC。
    `syntax.md` 全文转 HTML 耗时中位数变化 −0.3% 和 −3.0%。从已有事件渲染 256 张未解析
    命名图片（每张 4,096 字符描述）变化 +4.3% 和 −4.9%，读过 1,024 个强调片段再交接的耗时
    变化 +2.9% 和 −2.6%。校准后测得交接分配不变，图片样本少分配 256 个 cons，无额外字符串。
    另两组密集样本中，单独渲染 1,024 个链接的已有事件耗时中位数增加 5.2% 和 4.6%，
    1,024 张有来源图片增加 4.0% 和 2.8%。两者全文渲染均未见同方向变化，分配计数不变。
    未运行远程 CI，未评估 GUI 排版。

E2～E4 尚未实施。原定的排版对照、局部更新和交互刷新统一保存在[实时排版预览暂缓方案](roadmap-pesudo.md)。

## F. 远期候选（承接自 Roadmap 2）

以下保留原始设想及 F2 的评估依据。`math2ml` 已转入[第四轮候选方向](roadmap4.md#候选方向)，尚未排期。

- **纯 Elisp LaTeX → MathML Core 可选模块（`math2ml`）**　依托 E1 的 `:math-handler` 扩展点，
  以独立可选模块提供零外部依赖的离线公式渲染，使静态 HTML 导出无需依赖 MathJax / KaTeX。
  - **范围与实现**：词法器 + 递归下降解析器 + MathML Core 序列化器 + 脚本生成的符号与 Unicode
    数学字母样式表（严格面向 MathML Core，不使用已废弃的 `<mfenced>` 与多数 `mathvariant` 属性）；
    覆盖常见公式语法（分式、根式、上下标与 `\limits`/`\nolimits`、重音、`\left`/`\right`、`\text`
    及可选 `\over`/`\choose`）与常用环境（`matrix`/`pmatrix`/`bmatrix`/`vmatrix`/`cases`/
    `aligned`/`gathered` 统一落到 `<mtable>`），对未知命令与未闭合结构做确定性降级；预留可选文档级
    上下文以支持两趟 `\tag`/`\label`/`\ref`/`\eqref` 编号与简单宏表。
  - **边界与验证**：不追求完整 TeX 宏引擎或自绘 SVG/字体度量；借助 `math-core` / `Temml` 的测试样本
    做差分回归，并保持核心 `djot.el` 与默认 HTML 快速路径零额外开销。
- [x] **F2 增量解析深化评估（2026-12-20）**　[先导拆测与决策](history/quality-audit-4/rebuild.md)。
  暂缓通用事件复用与局部扩展。混合长文的 Pass 2 占重建耗时约 37%～40%，保留当前策略。
  后续若观察到连续容器正文编辑卡顿，先测显式闭合 div 的直接段落。
  [djot-incremental.el](../djot-incremental.el) 对不满足[局部更新条件](architecture.md#单行顶层标题的局部更新)的标题编辑、
  2 层及以上嵌套容器、`:::` fenced div 与容器结构变更继续回退全量重建。
  - **候选方向**：
    1. **两阶段增量（主候选）**：发生结构或嵌套编辑时仅重跑轻量的 Pass 1 块扫描（或单顶层容器块扫描）
       得到精确的新 `ir-blocks` 与定义表，随后对源码切片、外层属性及依赖的链接/脚注状态均未变化的叶子块
       （段落、标题、表格单元格）直接复用上次 Pass 2 的不可变事件分片，从根源规避 tight/loose、缩进继承
       与围栏闭合等脆弱守门；
    2. **局部补丁（备选）**：仅在现有守门框架下补齐规则简单、收益相对明确的 `:::` fenced div 内部段落切分
       与混合列表按项切分；
    3. **暂不采用路线**：Red-Green Tree + Salsa 细粒度依赖图在 Elisp 中对象图与 GC 管理开销过高，除非
       基准证明 Pass 1 本身成为瓶颈，否则不予考虑。
  - **重启条件**　仅当实际编辑轨迹中 Pass 2 占比显著，计入依赖校验和索引维护后仍有明确净收益时，
    再立项做通用复用。实现须通过 `test/djot-invariants.el` 全部增量不变量校验。

## 常用入口

- [第六轮开发清单](roadmap6.md) · [第五轮开发清单](roadmap5.md) · [第四轮开发清单](roadmap4.md) · [暂缓方案](roadmap-pesudo.md)
- [第一轮开发清单（已归档）](roadmap.md) · [第二轮开发清单（已归档）](roadmap2.md)
- [公开 API 与测试命令](../README.md#运行测试与基准)
- [维护者架构指南](architecture.md) · [时间与空间复杂度](complexity.md)
- [兼容策略](compatibility.md) · [差异分诊](triage.md)
- [规范快照](../spec/README.md) · [章节对应表](../spec/conformance.md) · [自维护补漏规范](../spec/clarifications.md)
