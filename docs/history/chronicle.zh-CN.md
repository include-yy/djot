# djot.el 演进编年与历史还原指南（01–153）

这份文档把仓库从首版 [`f73ec0e`](https://github.com/include-yy/djot/commit/f73ec0ee17233c5bbf27396648a6242bb5618a16)
到当前主线 [`ee35472`](https://github.com/include-yy/djot/commit/ee35472c2a3049495cd21784ff6b194ed8c8c082)
的全部 **153 个主线提交**（2026-12-10 至 2026-12-19）整理成一条可追溯、可复现的演进脉络，
专门服务于日后**从 Git 历史还原关键节点、核对数据与撰写技术博客**。

- 第 **01–97 项**的逐提交索引见 [provenance.zh-CN.md](provenance.zh-CN.md)（固定于 `7cae97c`）与
  [commit-history.zh-CN.md](commit-history.zh-CN.md)（前 61 项逐提交吞吐）。
- 第 **98–153 项**（`7cae97c..ee35472`，共 56 个主线提交）在本文件完整补齐。
- 专题研究报告与原始 CSV/图表按主题归档在 5 个子目录中：`origins/`（起源与证据复核）、`parser/`（解析器性能/深度/原生编译）、`editing/`（增量编辑缓存 E0–E12）、`query/`（结构化查询 Q0–Q6）、`emacs-gc/`（Emacs 32 MPS 与 Windows 内存分配器研究）。
- 全文严格区分**仓库提交里的实测数据**、**今天可直接复现的源码行为**以及**依赖外部 Emacs 源码分支的 C 层研究**。

---

## 一、八幕全貌时间线（01–153）

| 时期 | 主线编号与起止提交 | 核心目标与主要矛盾 | 关键成果与转折点 | 深入资料 |
|---|---|---|---|---|
| **第一幕：起手与吞吐冲刺** | `01–14`<br>`f73ec0e` → `caa53f4` | 落地纯 Elisp Pull 解析器与 HTML5 渲染器，消除普通文档上的基础开销 | 从首版预生成全部事件到第 04 项惰性 Pull；跳过普通字符、共享事件常量、直接写输出缓冲区。25.5 KB 语法指南解析吞吐从 **2.38 → 17.14 MiB/s** | [initial.zh-CN.md](origins/initial.zh-CN.md) · [decisions.zh-CN.md](origins/decisions.zh-CN.md) · [pull-replay.zh-CN.md](origins/pull-replay.zh-CN.md) |
| **第二幕：病态输入、编辑缓存与早期整理** | `15–62`<br>`094413d` → `ea18f35` | 堵住最坏复杂度漏洞，引入可选增量缓存，并压平早期可读性 | 4,000 次未闭合混合引号从 **152.99 → 2.68 ms**（第 16 项）；第 43 项新增 `djot-incremental.el`；1 MiB 文档单字符编辑快照 **1.17 vs 48.99 ms**；指南吞吐达 **19.97 MiB/s**（`5ba42dd`） | [README.md](README.md) · [commit-history.zh-CN.md](commit-history.zh-CN.md) · [throughput.csv](throughput.csv) |
| **第三幕：显式栈、兼容性与发布准备** | `63–97`<br>`1fab2fd` → `7cae97c` | 对齐规范与上游差异，消除 Lisp 递归深度限制，建立离线验证与打包体系 | 第 63/72 项引入显式行内栈与统一开头竞争；锁定 14,500 差分语料、djot.js 311 例与语法指南 74/74；第 79 项块层显式栈通过 256/400 层深度测试；第 84 项以整数偏移取代 marker；最低版本升至 Emacs 30.1 | [provenance.zh-CN.md](provenance.zh-CN.md) · [stage-one.zh-CN.md](origins/stage-one.zh-CN.md) · [block-depth.zh-CN.md](parser/block-depth.zh-CN.md) · [integer-offsets.zh-CN.md](editing/integer-offsets.zh-CN.md) · [native-comp.zh-CN.md](parser/native-comp.zh-CN.md) |
| **第四幕：历史复核、主模式与局部编辑 E1–E6** | `98–115`<br>`f22d3b4` → `e58799b` | 审计早期史料真伪；引入 `djot-mode.el`，从顶层块推进到段落/定义列表局部高亮与拆合 | 第 102 项新增 `djot-mode.el`；按需建源码范围索引并接入 Font Lock/JIT Lock；通过真实文章（matklad 博客）压低编辑分配与重绘范围；第 115 项首次做编辑缓存维护性审查 | [evidence.zh-CN.md](origins/evidence.zh-CN.md) · [handoff.zh-CN.md](origins/handoff.zh-CN.md) · [ranges.zh-CN.md](editing/ranges.zh-CN.md) · [definition-edits.zh-CN.md](editing/definition-edits.zh-CN.md) · [cache-review.zh-CN.md](editing/cache-review.zh-CN.md) |
| **第五幕：结构化查询 Q1–Q6 与写作命令** | `116–128`<br>`890fd8f` → `5b14205` | 探索路径查询原型，决定哪些编辑器能力该用查询引擎、哪些直接遍历 | 结论克制且清晰：Imenu、Outline 与 Font Lock 保留直接遍历，路径查询作为交叉核对基准；补齐跳转链接/锚点/脚注、标题升降级与按需引用检查 | [query-index.zh-CN.md](query/query-index.zh-CN.md) · [query-semantics.zh-CN.md](query/query-semantics.zh-CN.md) · [query-execution.zh-CN.md](query/query-execution.zh-CN.md) · [query-font-lock.zh-CN.md](query/query-font-lock.zh-CN.md) |
| **第六幕：增量编辑深水区 E7–E12** | `129–133`<br>`fec4d06` → `c22c158` | 覆盖真实编辑命令流：段尾编辑、区间复用、跨段替换、列表/引用内复用与脚注依赖 | 建立 44,520 次编辑回放压测体系，覆盖单步、批处理、容器边界、跨段与脚注选择；但也把增量模块推高到 1,734 行、12 个 `defvar-local` 与 195 处裸下标 | [edit-commands.zh-CN.md](editing/edit-commands.zh-CN.md) · [paragraph-tails.zh-CN.md](editing/paragraph-tails.zh-CN.md) · [prose-spans.zh-CN.md](editing/prose-spans.zh-CN.md) · [container-edits.zh-CN.md](editing/container-edits.zh-CN.md) · [dependencies.zh-CN.md](editing/dependencies.zh-CN.md) |
| **第七幕：Emacs 32 MPS GC 与 Windows 内存分配器研究** | `134–143`<br>`e306339` → `02c8578` | 用 Djot 真实编辑负载解剖 Emacs 32.0.50 的 MPS、普通 GC、native-comp 与 `w32heap.c` | MPS + native-comp 显著压低 >16 ms 卡顿，但 120 批延长回放暴露偶发 269.7 ms 完整回收；证伪“全盘换 mimalloc 更快”；设计净减 278 行的混合分配器（W0/W6），C 层画像（W0a）意外挖出上游 `igc_on_idle` → `shrink_regexp_cache` 每秒 9,000 次无效 `xrealloc` | [gc-study.zh-CN.md](emacs-gc/gc-study.zh-CN.md) · [gc-native.zh-CN.md](emacs-gc/gc-native.zh-CN.md) · [gc-soak.zh-CN.md](emacs-gc/gc-soak.zh-CN.md) · [gc-allocator.zh-CN.md](emacs-gc/gc-allocator.zh-CN.md) · [w32heap-hybrid.zh-CN.md](emacs-gc/w32heap-hybrid.zh-CN.md) · [w0a-profile.zh-CN.md](emacs-gc/w0a-profile.zh-CN.md) · [w6-soak.zh-CN.md](emacs-gc/w6-soak.zh-CN.md) |
| **第八幕：第二轮架构重构（Roadmap 2 Phase A & B）** | `144–153`<br>`ff4ac4b` → `ee35472` | 偿还第一轮累积的可读性与结构债务，同时不牺牲（甚至反超）真实性能 | 先修 HTML 工作缓冲毒化与罗马数字边界（A1/A2）；以 `cl-defstruct (:type vector)` + 分层 `oclosure` 清零结构体裸下标（B1）；块层重写为**单原始串 + 整数偏移 + 单遍开放容器栈**并根除 Emacs 多字节 `string_char_to_byte` $O(N^2)$ 陷阱（B2）；拆解行内/HTML 状态机（B3）；删 5 个全局动态钩子、`'djot--origin` 逐字打标与 `setcdr` 脊柱手术，用 B2 解析器替代手写语法白名单并把 `djot--link-at-point` 提速 **126×–200×**（B4/B5） | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) · [architecture.zh-CN.md](../architecture.zh-CN.md#单遍开放容器栈块解析器设计b2a) |

---

## 二、代码体量与结构债务演化（客观度量）

单纯看代码行数容易产生错觉（例如第二轮引入具名 `cl-defstruct` 声明、清晰拆分的短函数与完整注释后，总行数反而略增）。下表直接从 Git 历史各里程碑统计，结合**结构债务指标**反映真实的工程复杂度变化。

> 口径说明：“裸常量下标”统计源码中 `(aref|aset <var> <整数>)` 的出现次数（包含少量合法的字符串首字符或固定二/三元组访问，不包含具名访问器宏/内联函数）；“最长函数”按顶层 `defun`/`defsubst`/`cl-defun` 定义间隔估算。

| 里程碑 | 提交 | `djot.el` 行数 | `djot.el` 裸下标 | `djot.el` 最长函数（行） | `inc.el` 行数 | `inc.el` 裸下标 | `inc.el` `defvar-local` | `inc.el` `setcdr` | `mode.el` 行数 |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|
| 01 首版 | `f73ec0e` | 2,107 | 11 | `djot--parse-inlines` (370) | — | — | — | — | — |
| 04 惰性 Pull | `009f1c0` | 2,265 | 42 | `djot--parse-inlines` (385) | — | — | — | — | — |
| 43 编辑缓存 | `0501205` | 3,621 | — | — | 254 | — | — | — | — |
| 60 早期整理 | `5ba42dd` | 3,866 | 105 | `djot--push-inlines` (556) | 275 | 31 | 8 | 0 | — |
| 97 发布准备 | `7cae97c` | 4,461 | 192 | `djot--push-inlines` (367) | 453 | 41 | 9 | 0 | — |
| 102 主模式诞生 | `111a029` | 4,461 | 192 | `djot--push-inlines` (367) | 453 | 41 | 9 | 0 | 66 |
| 143 一轮结项 | `02c8578` | 4,615 | **200** | `djot--push-inlines` (**394**) | 1,734 | **195** | **12** | **3** | 635 |
| 145 B1 具名访问器 | `162f2d8` | 4,709 | 14 | `djot--push-inlines` (394) | 1,779 | 4 | 12 | 3 | 639 |
| 147 B2b 开放容器栈 | `4c9962b` | 4,913 | 5 | `djot--push-inlines` (399) | 1,775 | 6 | 13 | 3 | 639 |
| 148 B3 行内/HTML 拆解 | `96802d7` | 5,086 | 9 | `djot--pass1-open-blocks` (262) | 1,775 | 6 | 13 | 3 | 639 |
| 150 B4 显式观察者与瘦身 | `dfb4128` | 5,133 | 9 | `djot--pass1-open-blocks` (262) | 1,741 | 4 | **1** | 3 | 640 |
| 153 B5 不可变分片与热点 | `ee35472` | 5,185 | **9** | `djot--push-inlines` (**221**) | 2,008 | **12** | **1** | **0** | 640 |

这张表最直观地解释了为什么必须开启第二轮重构：
- 第 01 → 143 项期间，为了压榨性能并持续叠加局部编辑特例，三个运行时文件的裸下标涨到了接近 **400 处**，多个向量槽位兼任不同类型（同槽多态），`djot-incremental.el` 挂着 12–13 个离散 `defvar-local`，同时靠 `'djot--origin` 逐字打标、平行手写语法白名单和 `setcdr` 链表嫁接来维持增量一致性。
- 第 144 → 153 项通过 B1–B5 把底层范式整个翻新：结构体改用 `cl-defstruct (:type vector)`（热路径位置构造器零 `&key` 运行期开销）、有行为/冷对象改用 `oclosure`（`djot-parser` 可直接 `(funcall parser)`，`djot--observer` 替代 5 个全局动态钩子）、块层改用原生整数偏移单遍开放容器栈、增量层改用不可变事件分片向量 `chunks` + 真实 B2 局部重解析。清理完债务后，字节码与原生编译性能不仅没有退化，反而在大文档、中文文档和热点路径上显著反超。

---

## 三、第 98–153 项主线提交索引（接续 `provenance.zh-CN.md`）

沿用 [provenance.zh-CN.md](provenance.zh-CN.md) 的编号规则（第 97 项为 `7cae97c`）。运行时列标明本次提交修改的模块：`核心`（`djot.el`）、`编辑`（`djot-incremental.el`）、`模式`（`djot-mode.el`）。

### 98–101 历史证据复核与可独立复现走查

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 98 | [`f22d3b4`](https://github.com/include-yy/djot/commit/f22d3b45d81c820252e4a5a81a30698075330edd) | 2026-12-13 | — | 整理前 97 项提交索引，拆解首版 14 个功能单元并回放早期设计决策 | [provenance.zh-CN.md](provenance.zh-CN.md) · [initial.zh-CN.md](origins/initial.zh-CN.md) · [decisions.zh-CN.md](origins/decisions.zh-CN.md) · [initial.el](../../test/initial.el) |
| 99 | [`d6a7106`](https://github.com/include-yy/djot/commit/d6a71068a08accab9b2094a2cf6dc5970d4fec40) | 2026-12-13 | — | 从第 3 项父版独立重实现惰性 Pull，对照事件流与成本 | [pull-replay.zh-CN.md](origins/pull-replay.zh-CN.md) · [pull.py](../../test/replay/pull.py) |
| 100 | [`d81e236`](https://github.com/include-yy/djot/commit/d81e2368286c9578d1ebf6259d064f001ee7dc44) | 2026-12-13 | — | 审计历史证据缺口，复核 Pull 回放的边界与二次测量 | [evidence.zh-CN.md](origins/evidence.zh-CN.md) · [pull-audit.csv](origins/pull-audit.csv) |
| 101 | [`4eeb579`](https://github.com/include-yy/djot/commit/4eeb579e61aacda83a861ccd15c4f67f4e491534) | 2026-12-13 | — | 建立脱离聊天上下文的交接走查脚本，离线复核第 4、48、84 项 | [handoff.zh-CN.md](origins/handoff.zh-CN.md) · [handoff.py](../../test/replay/handoff.py) |

### 102–115 主模式、源码范围索引与局部编辑（E1–E6）

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 102 | [`111a029`](https://github.com/include-yy/djot/commit/111a029f3563194b1b245aa571a356a1b2115e3e) | 2026-12-13 | 模式 | 新增可选 `djot-mode.el` 及顶层块跳转/查看命令 | [djot-mode-tests.el](../../test/djot-mode-tests.el) · [djot-package.el](../../test/djot-package.el) |
| 103 | [`daedbaa`](https://github.com/include-yy/djot/commit/daedbaa68f291f821884adc432ed050f96c78e4e) | 2026-12-13 | — | 对比事件侧表、块内树与带父下标扁平向量三种源码范围索引 | [ranges.zh-CN.md](editing/ranges.zh-CN.md) · [ranges-32.0.50.csv](editing/ranges-32.0.50.csv) |
| 104 | [`e558f6d`](https://github.com/include-yy/djot/commit/e558f6df88c569a048628130ef435f3b46cc3830) | 2026-12-13 | 核心、编辑 | 按需索引嵌套源码范围以支持光标位置查询 | [djot-tests.el](../../test/djot-tests.el) · [djot-mode-tests.el](../../test/djot-mode-tests.el) |
| 105 | [`2ef1358`](https://github.com/include-yy/djot/commit/2ef13585f016e4a4427f7a0dbaf4f955207746af) | 2026-12-13 | 编辑 | 将源码范围失效追踪与解析器刷新解耦 | [architecture.zh-CN.md](../architecture.zh-CN.md) |
| 106 | [`e7c91dc`](https://github.com/include-yy/djot/commit/e7c91dc214d4f726adc18962a84665ac28944f4d) | 2026-12-13 | 编辑、模式 | 基于源码范围接入 Font Lock 着色，并用 matklad 博客语料降低编辑分配 | [source-allocation.zh-CN.md](editing/source-allocation.zh-CN.md) · [matklad.py](../../test/corpus/matklad.py) |
| 107 | [`71b0efa`](https://github.com/include-yy/djot/commit/71b0efaaa934eaf90f7a75e8739141a0baa4097d) | 2026-12-13 | — | 隔离测量 10 KiB–10 MiB 定义列表的段落更新、项内索引与 JIT Lock 失效 | [incremental-architecture.zh-CN.md](editing/incremental-architecture.zh-CN.md) |
| 108 | [`1b448d1`](https://github.com/include-yy/djot/commit/1b448d15683a511c630a79dc896a2d11c09eda98) | 2026-12-13 | 核心、编辑、模式 | 落地定义列表段落局部更新与局部高亮 | [definition-edits.zh-CN.md](editing/definition-edits.zh-CN.md) · [definition-edits-32.0.50.csv](editing/definition-edits-32.0.50.csv) |
| 109 | [`052ec6d`](https://github.com/include-yy/djot/commit/052ec6d41f20931ef9cfe070354506a0210da6b1) | 2026-12-13 | 核心、编辑 | E1：拆分缓冲区抽取、切行、去前缀与表格单元格的临时字符串复制 | [string-copies.zh-CN.md](editing/string-copies.zh-CN.md) |
| 110 | [`8eb2b14`](https://github.com/include-yy/djot/commit/8eb2b14dc38fdfb8fa527d49400a3fe60e80baf7) | 2026-12-13 | 编辑 | E2：让源码位置查询与高亮共享同一次段落读取 | [shared-reads.zh-CN.md](editing/shared-reads.zh-CN.md) |
| 111 | [`3193095`](https://github.com/include-yy/djot/commit/31930951b319e0f6d8fa9e33761d4c2862a842e0) | 2026-12-13 | — | 规划 Imenu 之前的 E4–E6 编辑研究 | [roadmap.zh-CN.md](../roadmap.zh-CN.md) |
| 112 | [`3de0711`](https://github.com/include-yy/djot/commit/3de07116cc8dedceac615cc63ead7bb47604ac65) | 2026-12-13 | 编辑 | E4：把定义列表重绘范围收缩到被改动的单个段落 | [paragraph-repaint.zh-CN.md](editing/paragraph-repaint.zh-CN.md) |
| 113 | [`a916001`](https://github.com/include-yy/djot/commit/a916001e4b2b03f2c1bc6dfe1c3b44747a520130) | 2026-12-13 | 编辑、模式 | E5：在首次缓冲区快照时同步建立块索引，消除首查二次解析 | [first-query.zh-CN.md](editing/first-query.zh-CN.md) |
| 114 | [`7425f04`](https://github.com/include-yy/djot/commit/7425f044bab030bdb3769da03ad90b4a07567648) | 2026-12-13 | 编辑 | E6：局部重解析段落拆分、合并以及带属性代码块正文 | [structural-edits.zh-CN.md](editing/structural-edits.zh-CN.md) |
| 115 | [`e58799b`](https://github.com/include-yy/djot/commit/e58799b32733fb5ad11cfad126d3a392849d6d14) | 2026-12-13 | 编辑、模式 | 首次编辑缓存维护性审查：收窄主模式窥探、分离拆合提交时机 | [cache-review.zh-CN.md](editing/cache-review.zh-CN.md) |

### 116–128 结构化查询研究（Q1–Q6）与写作命令

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 116 | [`890fd8f`](https://github.com/include-yy/djot/commit/890fd8f83dd4744d763be2a89bf08a99986c45d0) | 2026-12-13 | — | Q0：审计源码范围与事件流对结构化查询的覆盖缺口 | [query-index.zh-CN.md](query/query-index.zh-CN.md) · [query-audit.txt](query/query-audit.txt) |
| 117 | [`75bb7a7`](https://github.com/include-yy/djot/commit/75bb7a76ae3220c219bd36087230ba6daaefdb83) | 2026-12-13 | — | Q1：探测查询作用域内的逻辑树节点遍历 | [query-nodes.zh-CN.md](query/query-nodes.zh-CN.md) · [query-nodes.el](../../test/corpus/query-nodes.el) |
| 118 | [`810485d`](https://github.com/include-yy/djot/commit/810485dd416044e1e51e4c4540da13489f7600b9) | 2026-12-13 | — | Q2：定义 Djot 路径查询语义与捕获样本集 | [query-semantics.zh-CN.md](query/query-semantics.zh-CN.md) · [query-semantics.el](../../test/corpus/query-semantics.el) |
| 119 | [`2c080fa`](https://github.com/include-yy/djot/commit/2c080fa298da6331e3c89179e866bcfba5a3535e) | 2026-12-13 | — | Q3：对照路径查询执行器与直接源码扫描的耗时与分配 | [query-execution.zh-CN.md](query/query-execution.zh-CN.md) · [query-execution.csv](query/query-execution.csv) |
| 120 | [`c8812ad`](https://github.com/include-yy/djot/commit/c8812adf358b3edd3c2e1a102600d6aafe1eb311) | 2026-12-13 | 编辑、模式 | Q4：以专用遍历接入 Imenu 章节索引，并用标题查询交叉校验 | [query-imenu.el](../../test/corpus/query-imenu.el) · [djot-mode-tests.el](../../test/djot-mode-tests.el) |
| 121 | [`dd4df2f`](https://github.com/include-yy/djot/commit/dd4df2f9b3d59508f6477c48b66a39e248c5e968) | 2026-12-13 | — | Q5：对照声明式捕获高亮与主线 Font Lock 绘制器（决定保留后者） | [query-font-lock.zh-CN.md](query/query-font-lock.zh-CN.md) · [query-font-lock.csv](query/query-font-lock.csv) |
| 122 | [`36c84b0`](https://github.com/include-yy/djot/commit/36c84b087523201c2114dde85180508d44255387) | 2026-12-13 | — | Q6：记录查询边界，并在 CI 补齐安装态模块加载检查 | [architecture.zh-CN.md](../architecture.zh-CN.md) · [ci.py](../../test/ci.py) |
| 123 | [`3f0859c`](https://github.com/include-yy/djot/commit/3f0859c9b295648430e3375eedd069f93140ee51) | 2026-12-13 | 模式 | 接入 `outline-minor-mode` 章节导航与折叠 | [djot-mode-tests.el](../../test/djot-mode-tests.el) |
| 124 | [`3faaf58`](https://github.com/include-yy/djot/commit/3faaf587fd46f8329ed48127bff5797a5194e830) | 2026-12-13 | — | 调整路线图：优先写作命令，暂缓 Eldoc 与 Flymake | [roadmap.zh-CN.md](../roadmap.zh-CN.md) |
| 125 | [`f8703f2`](https://github.com/include-yy/djot/commit/f8703f204fd6b51524212ba88e6d24052901985b) | 2026-12-13 | 核心、编辑、模式 | 支持跟随链接、引用定义、标题锚点与脚注，并接入 xref 返回栈 | [djot-mode-tests.el](../../test/djot-mode-tests.el) · [cache-review.zh-CN.md](editing/cache-review.zh-CN.md) |
| 126 | [`e36dd28`](https://github.com/include-yy/djot/commit/e36dd2813d5009bef4e20b92b439e568de250fc0) | 2026-12-13 | 编辑、模式 | 实现标题与整棵子树升降级，并防止合并相邻标题 | [djot-mode-tests.el](../../test/djot-mode-tests.el) |
| 127 | [`84c67d6`](https://github.com/include-yy/djot/commit/84c67d618c9ecd0615c8c4533d71a678ba8eee9f) | 2026-12-13 | 核心、模式 | 新增按需检查未解析引用与文档锚点命令 | [djot-mode-tests.el](../../test/djot-mode-tests.el) |
| 128 | [`5b14205`](https://github.com/include-yy/djot/commit/5b1420567345d5e4d0f01843ed61d8812fac32a3) | 2026-12-13 | — | 规划实时预览之前的 E7–E12 编辑研究 | [roadmap.zh-CN.md](../roadmap.zh-CN.md) |

### 129–133 增量编辑深水区（E7–E12）

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 129 | [`fec4d06`](https://github.com/include-yy/djot/commit/fec4d06bb29b98cd84e3928c20618f0913b245b4) | 2026-12-17 | 编辑 | E7/E8：建立编辑命令回放样本，并让段尾插入/删除保持局部更新 | [edit-commands.zh-CN.md](editing/edit-commands.zh-CN.md) · [paragraph-tails.zh-CN.md](editing/paragraph-tails.zh-CN.md) |
| 130 | [`d1e58b4`](https://github.com/include-yy/djot/commit/d1e58b4f54631e3f5d84c8965aba0ba0e4d2b6d3) | 2026-12-17 | 编辑 | E9：复用包含式变更的编辑区间，并区分纯文本属性改动不作废快照 | [change-notifications.zh-CN.md](editing/change-notifications.zh-CN.md) |
| 131 | [`f94c020`](https://github.com/include-yy/djot/commit/f94c0202e2dade868cb1c5eae15b0b853a741e03) | 2026-12-17 | 编辑 | E10：跨连续多段落的替换改为区间局部重解析 | [prose-spans.zh-CN.md](editing/prose-spans.zh-CN.md) |
| 132 | [`028ce5b`](https://github.com/include-yy/djot/commit/028ce5b5f86145fb8fa572056c60cef206002faa) | 2026-12-17 | 编辑 | E11：在普通列表与引用容器内复用未改段落的事件与源码范围 | [container-edits.zh-CN.md](editing/container-edits.zh-CN.md) |
| 133 | [`c22c158`](https://github.com/include-yy/djot/commit/c22c1589a5b8e2565dd13f50081d83190746ec0e) | 2026-12-17 | 编辑 | E12：局部脚注首次引用顺序不变时复用已排队脚注事件 | [dependencies.zh-CN.md](editing/dependencies.zh-CN.md) |

### 134–143 Emacs 32 MPS GC 与 Windows 内存分配器专题（M1–M7、W0/W0a/W6）

> **边界说明**：本节 10 个提交记录了在 Windows Emacs 32.0.50（`feature/igc3`）上以 Djot 作为真实编辑工作负载完成的 GC 与 C 层内存分配研究，仓库中保存全部基准脚本、原始 CSV、图表与结论文档；对应的 Emacs C 层实验分支（`feature/w32heap-hybrid`、`feature/w0a-alloc-profile`）位于本地 Emacs 源码仓而非本仓库。

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 134 | [`e306339`](https://github.com/include-yy/djot/commit/e306339b4eaf102aeb3155459ac1958e8065d977) | 2026-12-17 | — | M1：在 Djot 编辑负载上对照默认 MPS 与多组普通 GC 阈值 | [gc-study.zh-CN.md](emacs-gc/gc-study.zh-CN.md) |
| 135 | [`4ea54b4`](https://github.com/include-yy/djot/commit/4ea54b4aea7cdfb59af859065b5e60c07e01b25c) | 2026-12-17 | — | M1b：标定 MPS 统计口径与 GC 诊断钩子自身开销 | [gc-probe.zh-CN.md](emacs-gc/gc-probe.zh-CN.md) |
| 136 | [`69abc43`](https://github.com/include-yy/djot/commit/69abc43262506db9a510facf2b7b874e4275d948) | 2026-12-17 | — | M2：测量真实 GUI 窗口的按键输入、命令与重显示延迟 | [gc-gui.zh-CN.md](emacs-gc/gc-gui.zh-CN.md) |
| 137 | [`8290080`](https://github.com/include-yy/djot/commit/8290080f575250505959e8bb9f4c60810165936a) | 2026-12-17 | — | M3：对比 MPS 空闲调度与暂停目标在 GUI 编辑中的效果 | [gc-idle.zh-CN.md](emacs-gc/gc-idle.zh-CN.md) |
| 138 | [`36c5bb5`](https://github.com/include-yy/djot/commit/36c5bb5f6e82ebec482d6c40c147451dddcabeb0) | 2026-12-17 | — | M4：追踪反复打开/关闭 Djot 缓冲区周期内的内存与旧快照寿命 | [gc-space.zh-CN.md](emacs-gc/gc-space.zh-CN.md) |
| 139 | [`7d65fbc`](https://github.com/include-yy/djot/commit/7d65fbcbedbb2a92b437ec4a9d38c60594210702) | 2026-12-17 | — | M5/M5a/M5b：测 MPS 晋升、全盘 mimalloc（未见日常提速且大缓冲滞留内存）与 64 MiB 固定槽位原型 | [gc-gen.zh-CN.md](emacs-gc/gc-gen.zh-CN.md) · [gc-allocator.zh-CN.md](emacs-gc/gc-allocator.zh-CN.md) · [gc-arena.zh-CN.md](emacs-gc/gc-arena.zh-CN.md) |
| 140 | [`3ca35be`](https://github.com/include-yy/djot/commit/3ca35be4cf21ef6c325d81ca0b920b2313174d5a) | 2026-12-17 | — | M6：交叉对照字节码/原生编译 × 普通 GC/MPS（确认 MPS+原生编译交互放大至 1.35×–1.78×） | [gc-native.zh-CN.md](emacs-gc/gc-native.zh-CN.md) |
| 141 | [`3083a70`](https://github.com/include-yy/djot/commit/3083a7099c9371ccb96df439999a0aac6ef8965a) | 2026-12-17 | — | M7：24 批与 120 批长程浸泡测试，并用独立脚本复现不加载 Djot 时的 MPS 长停顿 | [gc-soak.zh-CN.md](emacs-gc/gc-soak.zh-CN.md) · [bench-mps-pause.el](../../bench/bench-mps-pause.el) |
| 142 | [`1e97113`](https://github.com/include-yy/djot/commit/1e9711351f469d39da4db58b37992085012f0f4e) | 2026-12-18 | — | W0/W0a：落地净减 278 行混合缓冲区分配器（UCRT + 64 KiB 滞回增量 `VirtualAlloc`）；C 层分配画像定位上游 `igc_on_idle` → `shrink_regexp_cache` 每秒 9,000 次无意义 `xrealloc` | [w32heap-hybrid.zh-CN.md](emacs-gc/w32heap-hybrid.zh-CN.md) · [w0a-profile.zh-CN.md](emacs-gc/w0a-profile.zh-CN.md) |
| 143 | [`02c8578`](https://github.com/include-yy/djot/commit/02c85789d89c785d1c4712643cbf8f35bfca6e3e) | 2026-12-18 | — | W6：339,696 步长时间浸泡与 8 波混合大小缓冲归还实测（非 MPS 私有提交 8 波零漂移），第一轮清单结项 | [w6-soak.zh-CN.md](emacs-gc/w6-soak.zh-CN.md) · [roadmap.zh-CN.md](../roadmap.zh-CN.md) |

### 144–153 第二轮架构重构（Roadmap 2 Phase A & B）

| 编号 | 提交 | 日期 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|---|
| 144 | [`ff4ac4b`](https://github.com/include-yy/djot/commit/ff4ac4b633ac99973d0bc54a633f7120992bf7df) | 2026-12-18 | 核心 | 开启第二轮清单；A1 修复 HTML 工作缓冲区只读毒化与文本属性泄漏；A2 对齐罗马数字从右向左规则并加固边界守卫 | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md#a-先手缺陷止血) · [djot-tests.el](../../test/djot-tests.el) |
| 145 | [`162f2d8`](https://github.com/include-yy/djot/commit/162f2d866bbfbd212acd20031615ccb65ee4aa10) | 2026-12-18 | 核心、编辑、模式 | B1：以零开销内联具名访问器清理三文件 399 处结构体魔术下标与跨文件槽位穿透 | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md#b-架构升级代码可读性与结构整理本轮主线) |
| 146 | [`b75980c`](https://github.com/include-yy/djot/commit/b75980cf9a6ce58b2855eba670cd710667c47134) | 2026-12-18 | — | 确立单遍开放容器栈 + 内置 `cl-lib` 与分层 `oclosure` 策略 | [AGENTS.md](../../AGENTS.md) · [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) |
| 147 | [`4c9962b`](https://github.com/include-yy/djot/commit/4c9962b238ea3c57c99a91f61842ac98f39b22dc) | 2026-12-19 | 核心、编辑 | B2a/B2b：重写块级解析器为单原始串 + 整数偏移 + 单遍开放容器栈；`djot-parser` 升级为可调用 `oclosure`；根除多字节 `string_char_to_byte` 单槽缓存 $O(N^2)$ 陷阱（12.7 万字中文 parse 从 86.00 → 13.17 ms） | [architecture.zh-CN.md](../architecture.zh-CN.md#单遍开放容器栈块解析器设计b2a) · [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) |
| 148 | [`96802d7`](https://github.com/include-yy/djot/commit/96802d76bfb33a42b83b4529695a03eef8cf8f63) | 2026-12-19 | 核心 | B3：拆解 `djot--inline-pairs`、`djot--push-inlines` 与 `djot--insert-html`，新增基于段落切片表的轻量坐标映射 `djot--slice-map-*` | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) · [djot-tests.el](../../test/djot-tests.el) |
| 149 | [`76ec3ab`](https://github.com/include-yy/djot/commit/76ec3ab4f8e90a8e22fd91453de9b0418c9b8ed0) | 2026-12-19 | 核心、编辑 | 以内置 `cl-defstruct (:type vector)` 全面替代自写 `djot--define-slots` 宏 | `djot.el` · `djot-incremental.el` |
| 150 | [`dfb4128`](https://github.com/include-yy/djot/commit/dfb412893f88a61f85d2233a765d66c10825fa3a) | 2026-12-19 | 核心、编辑、模式 | B4：彻底删除 5 个全局动态观察变量与 `'djot--origin` 逐字打标，引入显式可调用 `oclosure` `djot--observer`；13 个 `defvar-local` 收拢为单一 `djot--edit-cache`；`djot--link-at-point` 降耗时 61% | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) · [djot-tests.el](../../test/djot-tests.el) |
| 151 | [`ae6909c`](https://github.com/include-yy/djot/commit/ae6909c175038c592df88cf7894d12dcedff508d) | 2026-12-19 | 核心、编辑 | B5 前打磨：清理多态载荷、辅助函数与宏卫生 | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) |
| 152 | [`2f6b21c`](https://github.com/include-yy/djot/commit/2f6b21ca0ce522e051df2beda87095e54a9ebd8d) | 2026-12-19 | 核心 | 全仓死代码与重复块清理，移除死结构体槽位 | `djot.el` |
| 153 | [`ee35472`](https://github.com/include-yy/djot/commit/ee35472c2a3049495cd21784ff6b194ed8c8c082) | 2026-12-19 | 核心、编辑 | B5：以不可变分片向量 `chunks` + `tail` 取代 `setcdr` 链表嫁接；以真实 B2 `djot--block-parse` 取代手写平行语法白名单；窄化临时损伤并新增 `djot--link-at-point` 当前块快路径（**126× ELC / 200× ELN**）；ELP 定点优化使 Pass 1 `.eln` 降 39.3%、中文解析 `.elc` 降 22.2% | [roadmap2.zh-CN.md](../roadmap2.zh-CN.md) · [djot-mode-tests.el](../../test/djot-mode-tests.el) |

---

## 四、写技术博客可拆分的六条主线（素材地图）

如果准备把这个项目的历程拆成系列博客或长文，以下六条线索各自独立成篇、首尾呼应，且每一条都有现成的提交锚点和 CSV/图表支撑：

### 1. 从 2.38 到 20 MiB/s：用纯 Elisp 写一个工业级标记语言解析器
- **锚点提交**：`f73ec0e`（01）→ `009f1c0`（04）→ `caa53f4`（14）→ `36db552`（16）→ `5ba42dd`（60）→ `0d66a2b`（79）
- **核心看点**：惰性 Pull 解析器的真实取舍；如何把病态输入从 $O(N^2)$ 压回线性（4,000 混合引号 152.99 → 2.68 ms）；怎么用显式栈解决 Emacs Lisp 递归深度上限；14,500 差分语料 + djot.js/jotdown 双上游对照如何驱动兼容性修复。
- **现成素材**：[throughput.png](throughput.png)、[throughput.csv](throughput.csv)、[decisions.zh-CN.md](origins/decisions.zh-CN.md)、[block-depth.zh-CN.md](parser/block-depth.zh-CN.md)。

### 2. 当性能微优化吃掉可读性：一场“推倒块解析器再重来”的第二轮重构
- **锚点提交**：`02c8578`（143）→ `162f2d8`（145）→ `4c9962b`（147）→ `96802d7`（148）→ `76ec3ab`（149）→ `dfb4128`（150）→ `ee35472`（153）
- **核心看点**：
  - 为什么第一轮末尾攒下了 399 处裸下标、同槽多态、3 处重复块边界扫描和 5 个全局动态钩子；
  - 为什么第二轮选择“热路径 `cl-defstruct (:type vector)`（位置构造器避开 `&key` 运行期开销）+ 冷/带行为对象 `oclosure`（可调用解析器与显式观察者）”的分层对象设计；
  - 从“切行 + 剥容器前缀重拼”升级到“单原始串 + 整数偏移 + 单遍开放容器栈”，顺带终结了 `'djot--origin` 逐字打标、`setcdr` 脊柱手术和手写平行语法白名单；
  - **反直觉教训（极佳的博客高潮）**：为什么刚换完“零切行”后，12.7 万字中文文档反而慢到 86 ms？——因为 Emacs 多字节字符串只有一个单槽 `string_char_to_byte` 缓存，随机回跳/跨串交错索引会瞬间把它打回 $O(N^2)$。改成 Pass 1 单调前向切片，并在 `djot--edit-rebuild` 复用 gap-buffer $O(1)$ 游标后，中文文档直接压到 13.17 ms（B5 后进一步降到 8.545 ms）。
- **现成素材**：[roadmap2.zh-CN.md](../roadmap2.zh-CN.md)、[architecture.zh-CN.md](../architecture.zh-CN.md#单遍开放容器栈块解析器设计b2a)、本文第二节结构演化表。

### 3. 在 Emacs 里从零造一套不依赖 tree-sitter 的增量解析与高亮缓存
- **锚点提交**：`0501205`（43）→ `f7a7f92`（84）→ `daedbaa`（103）→ `1b448d1`（108）→ `e58799b`（115）→ `c22c158`（133）→ `dfb4128`（150）→ `ee35472`（153）
- **核心看点**：为什么放弃 marker 改用“整数边界 + 延迟偏移”（第 84 项）；为什么没有采用声明式路径查询来驱动 Font Lock 和 Imenu（Q3/Q5 实测证明直接遍历更快更简单）；如何用 44,520 次编辑回放压测守住局部更新与全量解析零差异；以及 B4/B5 如何把 13 个状态变量和 `setcdr` 链表改造成单一 `djot--cache` + 不可变分片向量 `chunks` + 真实 B2 局部解析（还把光标查链接加速 126×–200×）。
- **现成素材**：[integer-offsets.zh-CN.md](editing/integer-offsets.zh-CN.md)、[ranges.zh-CN.md](editing/ranges.zh-CN.md)、[cache-review.zh-CN.md](editing/cache-review.zh-CN.md)、[query-execution.zh-CN.md](query/query-execution.zh-CN.md)、[query-font-lock.zh-CN.md](query/query-font-lock.zh-CN.md)。

### 4. 用真实编辑器负载实测 Emacs 32 的 MPS 垃圾回收器与 native-comp
- **锚点提交**：`e306339`（134）→ `3083a70`（141）
- **核心看点**：批处理与 GUI 真实重显示延迟的双重视角；为什么 MPS + native-comp 会产生 1.35×–1.78× 的正交叠加增益（普通 GC 的停顿吞掉了部分原生编译提速）；为什么 120 批延长回放里 MPS 会冒出 269.7 ms 的完整回收尖刺，以及怎样写出脱离 Djot 的最小复现 [bench-mps-pause.el](../../bench/bench-mps-pause.el)。
- **现成素材**：[gc-study.zh-CN.md](emacs-gc/gc-study.zh-CN.md)、[gc-gui.zh-CN.md](emacs-gc/gc-gui.zh-CN.md)、[gc-native.zh-CN.md](emacs-gc/gc-native.zh-CN.md)（含 `speed.png`）、[gc-soak.zh-CN.md](emacs-gc/gc-soak.zh-CN.md)（含 `soak.png`）。

### 5. 顺藤摸瓜到 C 层：Windows Emacs `w32heap.c` 改造与意外挖出的上游 bug
- **锚点提交**：`7d65fbc`（139）→ `1e97113`（142）→ `02c8578`（143）
- **核心看点**：
  - 为什么其他平台早已不用 `USE_MMAP_FOR_BUFFERS`，唯独 Windows 还得留着（缺 `mremap` + UCRT 大块 `realloc` 不倍增预留）；
  - 为什么直接全盘换 `mimalloc` 在日常编辑没提速、大缓冲反而慢 52% 且销毁后滞留数百 MiB 内存；
  - 为什么净减 278 行的“UCRT + 64 KiB 滞回增量 `VirtualAlloc` + 32 字节内联块头”同时赢了小缓冲（−63%）和大缓冲（−25%～20×）且 8 波销毁零漂移；
  - **意外收获**：给 C 层堆分配做无侵入画像（W0a）时，竟然撞见 `igc_on_idle` 每次空闲轮询无条件调用 `shrink_regexp_cache`，导致 GUI 空闲/编辑期每秒触发约 9,000 次无意义 `xrealloc`（占 GUI C 层堆操作 >96%）。
- **现成素材**：[gc-allocator.zh-CN.md](emacs-gc/gc-allocator.zh-CN.md)、[gc-arena.zh-CN.md](emacs-gc/gc-arena.zh-CN.md)（含 `slots.png`）、[w32heap-hybrid.zh-CN.md](emacs-gc/w32heap-hybrid.zh-CN.md)、[w0a-profile.zh-CN.md](emacs-gc/w0a-profile.zh-CN.md)、[w6-soak.zh-CN.md](emacs-gc/w6-soak.zh-CN.md)。

### 6. 人机协作的方法论：AI 写高性能代码为什么容易“越写越抽象”，以及如何拉回正轨
- **锚点提交**：`f22d3b4`（98）→ `4eeb579`（101）→ `e58799b`（115）→ `ff4ac4b`（144）→ `ee35472`（153）
- **核心看点**：复核原则（不把提交记录里的推测当事实，用 `handoff.py` 独立回放检验）；局部微优化的棘轮效应如何让代码逐渐退化；以及如何在保留完整回归防线（ERT + 14,500 语料 + 44,520 编辑回放 + 同批 A/B 计时）的前提下，系统性地把整座解析器与增量引擎重新打磨干净。

---

## 五、从 Git 历史精确还原的常用命令

以下示例均在仓库根目录运行，不修改当前工作区。

### 1. 按任意历史节点提取并运行源码（不切换分支）

```powershell
# 查看某个提交相对于父提交的精确变动与统计
git show --stat 4c9962b
git diff 2f6b21c ee35472 --stat

# 追踪某个关键函数或结构体的演化史
git log -L :djot--push-inlines:djot.el
git log --reverse -S 'djot--define-slots' --oneline

# 无损导出任意历史版本的 djot.el 到临时目录并独立测试（避免 PowerShell BOM/CRLF）
python -c "import subprocess, pathlib; pathlib.Path('scratch/old-djot.el').write_bytes(subprocess.check_output(['git', 'show', 'f73ec0e:djot.el']))"
```

### 2. 复现已固化的历史对照与回放脚本

```powershell
# 离线复核早/中/晚三个代表性提交（第 4、48、84 项）
python -B test/replay/handoff.py

# 复核惰性 Pull 的父子版本与独立重实现
python -B test/replay/pull.py

# 校验 14,500 固定差分语料（当前工作区 vs 历史基线 1fab2fd）
python -B test/corpus/check.py
```

### 3. 核查写博客前最容易混淆的边界

- **跨日/跨机器数字不要直接混比**：`throughput.csv`、`roadmap2.zh-CN.md` 中各步骤的绝对毫秒数分别测于不同日期与编译形态（`.elc` vs `.eln`、Emacs 30.1 vs 32.0.50 MPS）。写对比图表时，优先使用**同一批次交替 A/B 对照**的数据，或者用同一台机器重新导出目标提交做同批复测。
- **保留实验分支**：本地实验分支 `codex/event-vector`（`c030d8d`，父提交 `36db552`）记录了“事件向量方案不如事件链表”的反例，未合入主线，写数据结构取舍时可用 `git show c030d8d --stat` 核查。
- **C 层实验在外部 Emacs 仓**：第 134–143 项涉及的 `feature/w32heap-hybrid` 与 `feature/w0a-alloc-profile` 补丁位于本机 Emacs 源码仓；本仓库保存了完整实验设计、脚本口径、CSV 原始数据与文字结论，引用 C 层行号或补丁提交号时应注明来源为 Emacs `feature/igc3` 派生分支。
