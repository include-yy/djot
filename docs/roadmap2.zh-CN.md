# djot.el 第二轮开发清单（Roadmap 2 · 已归档）

> [!NOTE]
> 本清单已于 2026-12-19 归档，作为第二轮开发的完整历史记录保留原路径与锚点。
> 本轮已完成阶段 A（先手缺陷止血）、阶段 B（单遍开放容器栈架构升级、显式 `oclosure`
> 观察者、不可变分片增量缓存与编译产物热点精修）、阶段 C（`djot-mode` 写作体验与
> `xref` 后端）、阶段 D1（独立 HTML 页面导出），并在收尾阶段补齐 R1/R2/R3 边缘修复、
> 无 Oracle 不变量测试套件（`test/djot-invariants.el`，含随机增量编辑验证）与核心模块
> `checkdoc` 清零（至提交 `30618da`）。
> 未完成项（原 E1～E4 及远期候选）均已承接至 **[第三轮开发清单（Roadmap 3）](roadmap3.zh-CN.md)**。

本清单承接已归档的[第一轮开发清单](roadmap.zh-CN.md)（核心语法兼容、显式栈、
基础性能恢复、编辑缓存初版、MPS 与 Windows 内存管理研究均已结项）。

第一轮后期为了追逐局部微优化，代码在裸下标向量、同槽多态、超长状态机和重复扫描上
累积了不少可读性与维护债务。本轮以**恢复代码清晰度与验证真实性能**为首要主线，
把地基整理干净后再推进写作体验与实时预览。

**本轮已归档，当前下一项见 [roadmap3.zh-CN.md](roadmap3.zh-CN.md)。**

## 本轮原则

1. **可读性与性能并重**：先用清晰的架构与数据流替代零散的微优化补丁；每步重构都在
   字节码和原生编译下对照三份指南基线，确保架构升级与可读性提升不以性能退化为代价。
2. **纯重构与行为变更分开提交、分开验证**：每步结束保持全部测试全绿，纯重构前后逐例
   核对事件、HTML 与差分语料。
3. **守住核心约束（允许 `cl-lib` 与分层 `oclosure`）**：纯 Elisp、Emacs 30.1+、
   无外部运行时依赖、`byte-compile-warnings t` 零警告。核心允许使用 Emacs 内置
   `cl-lib`；数据结构采用分层策略——**热路径纯数据**用零开销内联访问器或
   `cl-defstruct`，**冷对象与带行为对象**（如 `djot-parser`、观察者、渲染扩展器）
   采用 `oclosure`。编辑器与预览增强留在可选模块中。

## A. 先手缺陷止血

先清掉已经复现的明确缺陷和边界歧义，避免带着隐患做大规模重构。

- [x] **A1 修复 HTML 工作缓冲区毒化与文本属性泄漏**
  - **问题**：[djot--with-html-buffer](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot.el#L4031-L4044) 复用全局隐藏缓冲区
    ` *djot-html-work*` 时未绑定 `inhibit-read-only`，且入口未剥离输入字符串的文本属性。
    传入带 `read-only` 文本属性的字符串给 `djot-render-html` / `djot-events-to-html` 时，
    [djot--insert-escaped-html](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot.el#L3985-L4000) 抛出 `(text-read-only)`，且脏文本
    滞留在工作缓冲区内，导致同一会话中后续所有正常 HTML 渲染在 `(erase-buffer)` 处永久失败；
    普通文本属性也会沿 `substring` 透传进事件列表与 HTML 返回值。此外，渲染超大文档后
    隐藏工作缓冲区只做 `erase-buffer` 而不重置，可能长期占用大块内存。
  - **任务**：在 `djot--with-html-buffer` 内绑定 `(inhibit-read-only t)` 并确保异常退出
    不留毒化状态；在解析/渲染边界对含文本属性的输入做零开销快路径剥离（纯无属性字符串不额外复制）；
    对超过阈值的大工作缓冲区在返回前重建或释放。
  - **验收**：补 ERT 覆盖 `read-only` 属性、普通属性、异常后恢复及大缓冲区回收；
    三份指南无属性输入的耗时与分配量无回归。
  - **2026-12-18 完成**：在 [djot.el](../djot.el) 新增 `djot--plain-string` 于 `djot-parser-create`
    入口零复制快路径剥离文本属性；`djot--with-html-buffer` 绑定 `inhibit-read-only` 并用
    `unwind-protect` 清空或释放超过 256 KiB 的工作缓冲区；`djot-events-to-html` 改为
    `buffer-substring-no-properties`。新增 `djot-test-propertized-and-read-only-input` 覆盖全部路径。

- [x] **A2 核对罗马数字列表规则与隐式边界守卫**
  - **问题**：[djot--roman-to-int](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot.el#L687-L701) 当前接受 `il.`（49）、`vx.`（5）、
    `iiii.`（4）等非常规组合；此外如 [djot--hardbreak-end](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot.el#L3129-L3139) 与
    [djot--push-inlines](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot.el#L3499-L3521) 之间存在依赖隐式不变量防越界的写法。
  - **任务**：对照[语法规范](../spec/djot/doc/syntax.md)、djot.js 与 jotdown 核实罗马数字
    匹配规则（与上游一致时补注释与测试锁定，不一致则修正并复跑差分）；排查并加固高风险隐式索引假设。
  - **验收**：离线规范测试、严格指南测试与 14,500 差分语料核对无意外回退。
  - **2026-12-18 完成**：核实 djot.js（`f39060e` `src/block.ts`、`src/parse.ts`）与 jotdown
    （`13f17f6` `src/block.rs`、`src/lib.rs`）均对 `[ivxlcdm]+` 宽松匹配并采用**从右向左**减法转换。
    将 `djot--roman-to-int` 改为一致的从右向左算法（修平 `ivx.` 14→4 差异）；在
    `djot--table-separator-alignments` 与 `djot--push-inlines` 的 `?\\` 分支补显式边界守卫，
    新增 `djot-test-roman-numeral-lists`。
  - **联合验证（A1+A2）**：Emacs 32.0.50 严格字节编译 0 警告，源码与字节码 ERT 各 255/255，
    规范 3/3（311 上游 HTML + 194 边界），指南 74/74，`spec/snapshot.py`、`spec/links.py` 通过
    （同步刷新 `spec/conformance.zh-CN.md` 3 处行号），14,500 差分语料保持 14,021 一致 / 479 差异。

## B. 架构升级、代码可读性与结构整理（本轮主线）

从根因理顺块级解析与源码坐标模型（**方案 2'：单原始字符串 + 整数偏移 + 开放容器栈**），
在不牺牲核心性能的前提下，把三个运行时模块的架构与可读性拉回一流水准。

- [x] **B1 用零开销具名访问器消除魔术下标与同槽多态**
  - **问题**：三个运行时文件合计 **878 处**裸 `aref`/`aset`（`djot.el` 532、
    `djot-incremental.el` 334、`djot-mode.el` 12）；十余种内部向量（`parser`、`frame`、
    `range`、`block`、`row`、`damage`、`span` 等）靠数字下标读写，且跨模块直接穿透私有结构
    （如 [djot-mode.el:503](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot-mode.el#L503) 的 `(aref parser 4)` 与
    [djot-mode.el:164](https://github.com/include-yy/djot/blob/02c85789d89c785d1c4712643cbf8f35bfca6e3e/djot-mode.el#L164) 解构 6 槽 `row`）；同时存在 `pre-vec`、
    `heading[4]`、`item-task`、`range[5]` 等同槽多态复用。
  - **任务**：使用纯 Elisp 轻量宏（生成内联 `defsubst` 读写访问器，展开等价于直接 `aref`/`aset`）
    为所有内部数据结构建立具名字段与构造器；收拢或拆分同槽多态字段；为
    `djot-incremental.el` / `djot-mode.el` 建立明确的内部契约函数，消除跨文件裸下标。
  - **验收**：纯重构。严格编译 0 警告，源码/字节码/原生编译 ERT 与 57,325 差分输入零差异，
    三份指南计时与分配计数无退化。
  - **2026-12-18 完成**：在 [djot.el](../djot.el) 新增 14 行纯 Elisp 宏 `djot--define-slots`，
    生成内联 `defsubst` 读写访问器（直接展开为 `aref`/`aset`，源码与字节码均验证 `cl-lib=nil`）。
    覆盖 `djot.el` 15 个与 `djot-incremental.el` 10 个内部向量结构，并新增 `djot--frame-tag`
    与 `djot--block-has-items-p`。三文件结构体裸数字下标由 **399 处降至 0 处**，跨文件私有槽穿透
    全部清除，所有行宽保持在 80 列内。
  - **验证**（Emacs 32.0.50）：严格字节编译 10 文件 0 警告；源码与字节码 ERT 各 255/255、
    规范 3/3、指南 74/74、深度检查（limit=400）12/12 全部通过；`spec/snapshot.py`、
    `spec/links.py` 通过（同步刷新 `spec/conformance.zh-CN.md`）；14,500 差分语料保持
    14,021 一致 / 479 差异（0 回退）；三份指南 3 轮字节码计时与重构前处于同一噪声带。

- [x] **B2a 设计单遍开放容器栈块解析器与分层对象模型**
  - **问题**：当前块层采用“`split-string` 切行 + 遇到引用/列表/脚注剥前缀重拼子 `lines`”
    模型，不仅把块边界识别复制到 `djot--scan-definitions`、`djot--scan-div`、
    `djot--read-blocks` 三处、被迫编写 `djot--peel-container-chain` / `djot--strip-common-quotes`
    等特化剥皮层，还导致子块丢失原始字符坐标，间接催生了 `djot-incremental.el` 的双轨坐标映射。
  - **任务**：确定新块层架构并在 [architecture.zh-CN.md](architecture.zh-CN.md) 落盘设计：
    1. **单原始字符串 + 整数 `[beg, end)` 偏移游标**：取消整篇 `split-string`，按 `(line-beg . line-end)`
       与列偏移推进，保留热路径零切行分配优势；
    2. **单遍开放容器栈与块 IR（对齐 `jotdown` 两阶段思路）**：Pass 1 一次性扫完所有块、
       收集链接/脚注定义与标题 ID 消歧，产出带精确原始偏移与段落行切片表的轻量块事件流；
       Pass 2（`djot-parser-next`）按块懒执行行内解析；
    3. **分层对象边界**：热路径容器帧/块节点使用 `cl-defstruct`（或内联向量访问器），
       `djot-parser` 采用可调用 `oclosure`（支持 `(funcall parser)` 且完全兼容现有
       `djot-parser-next` 等公开 API）；
    4. **过渡期兼容**：规划 B2b 期间如何用原生 `[beg, end)` 直接桥接现有增量层测试，
       确保每个提交全部测试保持全绿。
  - **验收**：设计文档评审确认，涵盖容器嵌套、懒延续、紧/松列表、div/quote/list/table/footnote
    边界、源码偏移换算与过渡兼容方案。
  - **2026-12-18 完成**：在 [architecture.zh-CN.md](architecture.zh-CN.md#单遍开放容器栈块解析器设计b2a)
    完成并确认完整架构设计（单原始串 + 整数偏移游标、两阶段扁平块 IR、`oclosure` 可调用 `djot-parser`、
    `cl-defstruct` 热路径帧、关键规范边界对照与 B2b 过渡兼容方案）。

- [x] **B2b 实现单遍开放容器栈块解析器并完成全量语料验证**
  - **任务**：按 B2a 设计重写 [djot.el](../djot.el) 块级引擎（替代 `djot--scan-definitions`、
    `djot--scan-div`、`djot--read-blocks`、`djot--parse-list`、`djot--peel-container-chain`、
    `djot--strip-common-quotes` 及多态 `pre-vec`），同时保持行内解析与 HTML 渲染接口稳定，
    并通过原生偏移桥接现有 `djot-incremental.el` 行为。
  - **验收**：纯内部架构升级（公开事件流与 HTML 输出不变）。严格编译 0 警告，源码/字节码 ERT
    全通过、规范 3/3、指南 74/74、深度检查（limit=400）12/12、57,325 差分语料零回退；
    刷新 `spec/conformance.zh-CN.md`；三份指南字节码与原生编译耗时及分配量对照记录清楚。
  - **2026-12-19 完成**：
    - 在 [djot.el](../djot.el) 落地单遍开放容器栈块解析器（`djot--block-parse` /
      `djot--pass1-process-line` / `djot--pass1-open-blocks`），直接以 `(src col line-end)`
      零拷贝推进，取消整篇 `split-string` 与子容器剥前缀重拼；热路径使用 `cl-defstruct (:type vector)`
      （`djot--ir`、`djot--cframe`、`djot--leaf`、`djot--pstate` 等），公开 `djot-parser` 升级为
      可调用 `oclosure`（支持 `(funcall parser)` 与 `(oclosure-type p) => djot-parser`）。
    - 彻底删除 `djot--scan-definitions`、`djot--scan-div`、`djot--read-blocks`、`djot--parse-list`、
      `djot--peel-container-chain`、`djot--strip-common-quotes`、`djot--register-note-body` 与
      `pre-vec`/`fpos-vec`/`ctx-partial`。
    - 在 [djot-incremental.el](../djot-incremental.el) 用块 IR 原生 `beg`/`end`/`attr-beg`/
      `body-beg`/`close-beg` 桥接顶层块索引、源码路径与定义跳转；更新 [bench/bench-depth.el](../bench/bench-depth.el)、
      [test/djot-tests.el](../test/djot-tests.el) 中白盒访问器断言及 [spec/conformance.zh-CN.md](../spec/conformance.zh-CN.md)。
    - 紧随初版完成后做了一轮热路径与多字节复杂度精修：
      1. 合并相邻 LF 连续切片（`djot--leaf-append-slice`）并在 Pass 2 直切整块文本（`syntax.md` 89.5% 段落免拆拼）；
      2. 在 `djot--block-parse` 加顶层（`cdepth == 1`）空行/新块/段落续行/代码块续行快路径，在
         `djot--pass1-open-blocks` 加 128 字节 ASCII 首字符分派表 `djot--block-starter-table`；
      3. 将 `djot--cframe` 从 27 槽瘦身到 16 槽（`djot--fn-scope` 独立），消除全部 2 处未内联的
         `cl-defstruct` 关键字构造器调用（`0` 处运行时 `&rest` 构造）；
      4. 捕获并根除 **Emacs multibyte `string_char_to_byte` 单槽缓存 $O(N^2)$ 陷阱**：当输入含非 ASCII
         字符（`(> (string-bytes src) (length src))`）时，Pass 1 顺序前向切出各叶子文本（且不在主循环内
         触碰子串，将表格单元格切分移到 Pass 2、标题去脚注推迟到 Pass 1 收尾），确保大中文/UTF-8 文档
         严格线性 $O(N)$（127,000 字中文 `parse` 由 86.00 ms 降至 13.17 ms，反超 B1 的 18.90 ms）。
  - **验证**（本地 Emacs 32.0.50，未跑远程 CI / 原生编译 / 57,325 扩展语料）：
    - 严格字节编译 8 核心/测试文件（`byte-compile-warnings t byte-compile-error-on-warn t`）：**0 警告**；
    - 源码 ERT **255/255**、字节码 ERT **255/255**、规范 ERT **3/3**（311 上游 HTML + 194 边界 + 7 文档）、
      指南 ERT **74/74**、深度检查（limit=400）**12/12** 全部通过；
    - `spec/snapshot.py`、`spec/links.py` 通过；所有修改的 Lisp 文件均 <= 80 列；
    - `python test/corpus/check.py`：14,500 例保持 **14,021 一致 / 479 差异（0 回退）**，双路径 14,500 例一致；
    - 4 轮交替字节码计时中位数对照（64 MiB GC 阈值、0 GC，基线 `162f2d8` → B2b 精修后）：
      `quickstart`（3.1 KB）parse 0.234 → 0.271 ms（+16.0%）/ html 0.330 → 0.343 ms（+3.9%）；
      `cheatsheet`（5.0 KB）parse 0.428 → 0.522 ms（+21.7%）/ html 0.573 → 0.639 ms（+11.6%）；
      `syntax`（25.5 KB）parse 2.308 → 2.372 ms（+2.7%）/ html 2.850 → 3.011 ms（+5.7%）；
      `syntax × 10`（255 KB）parse 30.000 → 27.180 ms（**-9.4%**）/ html 31.514 → 30.978 ms（**-1.7%**）；
      纯中文 127,000 字（287 KB）parse 18.90 → 13.17 ms（**-30.3%**）。

- [x] **B3 拆解行内状态机与 HTML 渲染器，补齐轻量源码行偏移换算**
  - **问题**：[djot--push-inlines](https://github.com/include-yy/djot/blob/b75980cf9a6ce58b2855eba670cd710667c47134/djot.el#L3515-L3908)（394 行）、
    [djot--inline-pairs](https://github.com/include-yy/djot/blob/b75980cf9a6ce58b2855eba670cd710667c47134/djot.el#L3310-L3487)（178 行）、
    [djot--insert-html](https://github.com/include-yy/djot/blob/b75980cf9a6ce58b2855eba670cd710667c47134/djot.el#L4340-L4538)（199 行）体量过重、快路径与状态转移混杂；
    行内节点仍未直接复用 B2 产出的段落切片原偏移表。
  - **任务**：按职责把上述三个大函数拆为语义清晰的短函数（热点保留 `defsubst` 或低开销传递）；
    为行内解析补齐基于段落行切片表的小开销坐标换算接口（替代逐字文本属性追踪）。
  - **验收**：纯重构。严格编译 0 警告，全部 ERT、57,325 差分与深度测试一致，三份指南字节码与
    原生编译耗时及分配量对照无明显退化。
  - **2026-12-19 完成**：
    - 在 [djot.el](../djot.el) 新增基于 `slices` 的轻量源码行偏移换算接口：`djot--ir-slices`、
      `djot--slice-map-create`（单段/连续合并切片直接返回整数偏移零分配，多段返回紧凑有序段表）、
      `djot--slice-map-pos`（<= 8 段线性、> 8 段二分）与 `djot--slice-map-span`，并在
      [test/djot-tests.el](../test/djot-tests.el) 新增 `djot-test-slice-map` 覆盖单段、引用多段、
      CRLF 与 12 段二分查找路径。
    - 拆解 `djot--inline-pairs`（178 → ~55 行 + `djot--pidx` 与 `djot--pair-close-paren` /
      `djot--pair-close-bracket` / `djot--pair-open-brace` / `djot--pair-delimiter`）。
    - 拆解 `djot--push-inlines`（394 → ~170 行 + 复用 `djot--istate` 与 `djot--inline-read-delimiter` /
      `djot--inline-read-label` / `djot--inline-read-brace` / `djot--inline-read-quote` /
      `djot--inline-read-autolink`，以 `defsubst` `djot--inline-unbraced-p`/`djot--inline-pair-at`
      替代可变局部变量宏）。
    - 拆解 `djot--insert-html`（199 → ~125 行声明式分派，保留完整 `Bswitch` 跳转表 + 7 个标签辅助函数
      `djot--insert-section-open`/`heading-open`/`heading-close`/`code-block-open`/`list-item-open`/
      `list-close`/`math-open`），刷新 [spec/conformance.zh-CN.md](../spec/conformance.zh-CN.md)。
  - **验证**（本地 Emacs 32.0.50，未跑远程 CI / 原生编译 / 57,325 扩展语料）：
    - 严格字节编译 8 文件：**0 警告**；源码 ERT **256/256**、字节码 ERT **256/256**、
      规范 ERT **3/3**、指南 ERT **74/74**、深度检查（limit=400）**12/12** 全通过；
    - `python test/corpus/check.py`：14,500 例保持 **14,021 一致 / 479 差异（0 回退）**；
    - `spec/links.py`、`spec/snapshot.py`、`git diff --check`、全部改动 <= 80 列通过；
    - 4 轮交替字节码计时中位数对照（B2b `4c9962b` → B3，64 MiB GC 阈值、0 GC）：
      `quickstart` html 0.323 → 0.332 ms（+2.9%）；`cheatsheet` parse 0.525 → 0.525 ms（0.0%）/
      html 0.607 → 0.644 ms（+6.1%）；`syntax` parse 2.719 → 2.799 ms（+2.9%）/
      html 3.072 → 3.157 ms（+2.8%）；`syntax × 10` html 41.374 → 40.586 ms（-1.9%）。

- [x] **B4 基于原生偏移瘦身 `djot-incremental.el` 并移除全局观察者钩子**
  - **问题**：`djot.el` 仍残留 5 个侵入核心的全局动态观察变量（`djot--source-inline-function`、
    `djot--source-block-function`、`djot--definition-item-function`、`djot--definition-function`、
    `djot--reference-function`）；[djot-incremental.el](../djot-incremental.el)（1,779 行）
    依赖 `'djot--origin` 逐字打标与 `djot--edit-with-path` 双轨坐标映射，并维护 12 个
    buffer-local 变量与多套极窄条件下的局部更新守卫。
  - **任务**：彻底移除上述 5 个全局动态钩子（如需回调采样，改为显式传入的轻量 `oclosure`
    观察者，或直接消费 B2/B3 产出的原生偏移块/行内结果）；删除 `'djot--origin` 文本属性打标
    与 `djot--source-line-map` / `djot--source-splice` 双轨映射；盘点并裁减收益倒挂的窄条件
    局部编辑守卫，大幅精简 `djot-incremental.el` 状态机。
  - **验收**：核心解析器零全局观察者侵入，`djot-incremental.el` 体量与状态变量显著下降；
    全部编辑、源码路径、高亮回放与 ERT 测试通过；真实文章与大文档编辑基准对照记录清楚，
    无明显交互退化。
  - **2026-12-19 完成**：
    - 在 [djot.el](../djot.el) 彻底移除全部 5 个全局动态观察变量及 3 个旧宏，新增显式可调用
      `oclosure` 观察者 `djot--observer` / `djot--make-observer`（通过 `djot--ctx` / `djot--bstate`
      显式传递，普通解析 `observer` 为 `nil` 零分配）；补齐 `djot--slice-map-end` 与表格单元格
      `djot--table-cell-with-map` / `djot--split-table-cells-with-maps`（按需构造 `smap`，无转义
      单元格直接返回整数偏移零分配）；一并清理 B2b 过渡死代码垫片（`djot--push-paragraph`、
      `djot--push-code-block`、`djot--push-multiline-paragraph`、`djot--try-block-attrs`、
      `djot--strip-indent`、`djot--paragraph-last-line` 与 `djot--next-attr-line` 旧向量分支）。
    - 在 [djot-incremental.el](../djot-incremental.el) 彻底删除 `'djot--origin` 逐字文本属性打标
      （`djot--source-tag` / `pos` / `end` / `source-src` / `source-rows`）、`djot--edit-with-path` /
      `djot--source-line-map` / `djot--source-splice` / `djot--source-move-tail` 双轨坐标拼接与
      `djot--edit-lines-cache`（取消重建期全文档二次 `djot--split-lines` 与 `starts` 扫描）；
      将 13 个 `defvar-local` + 2 个 `defvar` 全部收拢为单一 `defvar-local djot--edit-cache`
      （`cl-defstruct djot--cache`），消除 `djot--range-dirty` 同槽多态；`djot--edit-definitions` /
      `djot--edit-container` 改为直接消费 B2 原生偏移 IR，并拆分 `djot--edit-quote-parts` /
      `djot--edit-list-parts`；`djot--source-index`、`djot--link-at-point` 及
      [djot-mode.el](../djot-mode.el) 中 `djot--lint-collect` 全面接入显式 `djot--observer` +
      `djot--slice-map-*`。
    - 同步更新 [test/djot-tests.el](../test/djot-tests.el) 与 [test/djot-mode-tests.el](../test/djot-mode-tests.el)
      缓存读槽断言，新增 `djot-test-explicit-observer-oclosure` 锁定零动态观察者与 `oclosure` 协议，
      并刷新 [spec/conformance.zh-CN.md](../spec/conformance.zh-CN.md)。
  - **验证**（本地 Emacs 32.0.50，未跑远程 CI / 原生编译 / 57,325 扩展语料）：
    - 严格字节编译 8 核心/测试文件：**0 警告**；全部修改文件 <= 80 列；
    - 源码 ERT **257/257**、字节码 ERT+Spec+Guide **334/334**（1 skipped `djot-spec-differential`）、
      深度检查（limit=400）**12/12**；三份官方指南 365 块源码索引校验全部通过；
    - 编辑回放压测：**44,520 次**编辑与重绘区间（容器边界 8,095 + 跨段 12,523 + 脚注 3,200 +
      路径与批处理 20,702）全部 0 差异；
    - `python test/corpus/check.py`：14,500 例保持 **14,021 一致 / 479 差异（0 回退）**；
    - `spec/snapshot.py`、`spec/links.py`、`git diff --check` 全部通过；
    - 3 轮交替字节码计时中位数对照（`76ec3ab` → B4，64 MiB GC 阈值、0 GC）：
      `html-sy` 3.190 → 3.009 ms（**-5.7%**），`rebuild-sy` 4.725 → 4.635 ms（-1.9%），
      `src-idx-sy`（全文源码树）8.197 → 7.106 ms（**-13.3%**），
      `lint-sy` 9.518 → 8.369 ms（**-12.1%**），
      `link-sy`（`djot--link-at-point`）6.791 → 2.646 ms（**-61.0%**），
      `rebuild-sy10`（255 KB）43.213 → 43.415 ms（+0.5%），
      `edit-para-sy10`（255 KB 两次编辑 + 损伤 + 源码路径）0.068 → 0.091 ms（单次编辑 0.045 ms）。

- [x] **B5 清晰架构下的真实性能复核、增量鲁棒性加固与编辑器热点优化**
  - **2026-12-19 完成**（基于 `2f6b21c`）：
    - **B5-1（`djot--link-at-point` 当前块快路径）**：在 [djot-incremental.el](../djot-incremental.el) 新增 `djot--link-at-point-local`，对 `(not fragment)` 且开启 `djot-incremental-mode` 时直接查当前顶层块并用单块 `djot--edit-parser` 解析；对空白行 / 代码块 / 原始块 / 分隔线 / 链接定义零解析返回 `nil`，对内联 URL 与自动链接直接返回（嵌套引用图片/脚注/`#fragment`/脚注定义准确回退全文扫描，保持与全文解析语义完全一致，且不破坏已缓存 `djot-buffer-events` 身份）。新增 `djot-mode-test-link-fast-path`。
    - **B5-2（窄化 `djot--edit-provisional-damage`）**：允许普通多行段落第 2+ 行首词之后的单行编辑返回局部重绘区间，同时对可能开启围栏/div/块属性/链接与脚注定义的行首字符（`` ` ``、`~`、`:`、`{`、`[`）及前导空白编辑保持保守回退。在 `djot-mode-test-provisional-damage` 补充多行段落与围栏行回归用例。
    - **B5-4（增量核心去脆弱化，同时收口 B5-3）**：
      - 新增 `cl-defstruct djot--rule` 取代多态 cons/list 规则元数据（关闭 B5-3）；
      - 以按文档顺序排列的不可变事件槽向量 `chunks` + 独立 `tail`（闭合 section 与脚注体）取代逆序链表 `groups` 与 `setcar`/`setcdr` 脊柱嫁接（全文件清零 `setcdr` 脊柱手术），`djot--range` 仅存整数槽下标 `chunk`；
      - 以 `djot.el` 自身 B2 `djot--block-parse` + `djot--emit-ir-range` 取代手写平行语法白名单（删除 `djot--edit-paragraph-p`、`djot--edit-buf-paragraph-p`、`djot--edit-table-row-p`、`djot--edit-table-lines-p` 及 [djot.el](../djot.el) 中变死代码的 `djot--first-nonblank-char`），表格改用轻量 `djot--edit-table-sig`；`djot--edit-rebuild` 复用缓冲区 O(1) `PT`/`PT_BYTE` 游标避免多字节 `src` 驱逐 `string_char_to_byte` 缓存，同时不再在重建期预扫普通段落与整表行向量；新增 `djot-test-incremental-b2-local-accuracy` 锁定 B2 精确局部复用（如 `*new*` 与段内次行 `[r]: /new`、`# literal`）。
    - **B5-5（按 ELP 剖面做定点热点优化）**：
      - Pass 1：[djot.el](../djot.el) 中 `djot--pass1-try-open-list` 改为 `defsubst` 内联快筛、`djot--pass1-try-list-sibling` 调用点增加栈顶 `'list` 守卫、`djot--make-leaf` 改为位置构造器（消除 `djot.elc` 中唯一未内联的运行期 `&key` 构造器调用）；
      - Pass 2：`djot--inline-read-delimiter` / `label` / `brace` / `quote` 对不可能闭合或无配对字符的触发器直接跳过 `djot--inline-pairs` 哈希表构建；`djot--push-inlines` 改为惰性分配 `djot--istate`；`djot--inline-pairs` 改用 `pcase` 跳转表。
  - **验证**（本地 Emacs 32.0.50 MPS + `NATIVE_COMP`，未跑远程 CI / 57,325 扩展语料）：
    - 严格字节编译 7 核心/测试文件：**0 警告**；全部修改文件 <= 80 列；死代码/重复块扫描零死代码、零 `>= 6` 行重复块；
    - 字节码 ERT+Spec+Guide **336/336**（1 skipped `djot-spec-differential`）、源码 ERT **259/259**、深度检查（limit=400）**12/12**；
    - 编辑回放压测：**44,520 次**编辑与重绘区间（容器 8,095 + 跨段 12,523 + 脚注 3,200 + 路径与批处理 20,702）全部 **0 差异**；
    - `python test/corpus/check.py`：14,500 例保持 **14,021 一致 / 479 差异（0 回退）**；
    - `spec/snapshot.py`、`spec/links.py --refresh`、`spec/links.py`、`git diff --check` 全部通过；
    - 同批 A/B 对照（`2f6b21c` → B5，64 MiB GC 阈值、0 GC、3 轮中位数）：
      - **字节码（`.elc`）**：`parse-sy` 2.996 → **2.735 ms**（-8.7%），`html-sy` 3.569 → **3.096 ms**（-13.2%），`parse-sy10` 37.805 → **35.544 ms**（-6.0%），`html-sy10` 41.809 → **37.623 ms**（-10.0%），`parse-cjk` 10.980 → **8.545 ms**（**-22.2%**），`pass1-sy` 1.888 → **1.357 ms**（-28.1%），`pass2-sy` 1.170 → **0.974 ms**（-16.8%），`rebuild-sy10` 52.387 → **47.907 ms**（-8.6%），`edit-para-sy10` 0.1074 → **0.0879 ms**（-18.2%），`link-sy` 2.990 → **0.0237 ms**（**126x**）；
      - **原生编译（`.eln`）**：`html-sy` 2.122 → **1.710 ms**（-19.4%），`pass1-sy` 0.957 → **0.581 ms**（**-39.3%**），`pass2-sy` 0.577 → **0.493 ms**（-14.6%），`pass1-sy10` 7.889 → **6.114 ms**（**-22.5%**），`pass2-sy10` 9.959 → **7.185 ms**（**-27.9%**），`rebuild-sy` 2.647 → **2.323 ms**（-12.2%），`rebuild-sy10` 36.897 → **32.828 ms**（-11.0%），`edit-para-sy10` 0.0792 → **0.0613 ms**（**-22.6%**），`link-sy` 1.699 → **0.0085 ms**（**200x**）。

- [x] **B6 基于 `.elc`/`.eln` 编译产物剖面的热点与产物精修**
  - **2026-12-19 完成**（基于 `182a46e`）：
    - **B6-1（HTML 列表累积 + 单次 `concat` + 整篇零转义快路径）**：在 [djot.el](../djot.el) 以
      `djot--render-html-string`（逆序字符串列表 + 末尾单次 `(apply #'concat (nreverse out))`）
      取代逐事件 `insert` 与隐藏工作缓冲区 ` *djot-html-work*`（移除 `djot--html-escapes`、
      `djot--escape-html-run`、`djot--html-work-buffer*` 与 `djot--with-html-buffer`）；
      `djot--insert-html` 简化为单次 `(insert (djot--render-html-string events))`，
      `djot-events-to-html` 改为 `(djot--plain-string (djot--render-html-string events))`；
      新增 `djot--strip-trailing-close-p` 与 `djot--html-ends-newline-p` 保持脚注回链与列表项闭合
      逐字节等价；文本转义采用 1 字节 `string-search`（命中 C `memchr` 避免中文 UTF-8 正则逐字解码）
      并对 Pull 解析器补充整篇无 `&`/`<`/`>` 时的 `need-escape` 零转义快路径。同步更新
      [test/djot-tests.el](../test/djot-tests.el) 3 处旧工作缓冲区白盒断言与
      [spec/conformance.zh-CN.md](../spec/conformance.zh-CN.md) 2 处符号名。
    - **B6-2（内联空白判断与热循环 fixnum `eq`）**：删除 `djot--hspace-table` 与
      `djot--ws-table`，将 `djot--hspace-p` 改为 `(or (eq ch ?\s) (eq ch ?\t))`、
      `djot--ws-char-p` 改为 `(and (<= ch ?\s) (or (eq ch ?\s) (eq ch ?\n) (eq ch ?\t) (eq ch ?\r)))`；
      将 `djot--paren-slot` / `djot--bracket-slot` 改为编译期宏常量 `0`/`1`；将
      `djot--block-parse`、`djot--pass1-process-line`、`djot--list-marker-match`、
      `djot--ordered-marker-match`、`djot--heading-bounds`、`djot--paragraph-last-end`、
      `djot--slices-contiguous-last`、`djot--find-matching-backticks`、`djot--push-inlines`
      等热循环字符/偏移 `=`/`/=` 替换为 `eq`（消除 `.eln` 中的 `Feqlsign` 外部 C 调用）。
    - **B6-3（瘦身 `djot--push-inlines` 与收拢 `djot--inline-read-*` 参数面）**：抽出
      `djot--flush-chunks` 冷路径并去除循环内 9 处恒假整串判断（`djot--push-inlines` 字节码
      由 3,272 B 降至 **2,761 B**）；将 `str`/`ctx`/`beg`/`len` 收入 `djot--istate`（改为位置
      构造器），5 个 `djot--inline-read-*` 全部收拢为 `FIXED(5..7)` 参数且免除调用前 `save-state`。
    - **B6-4（`djot--edit-rebuild` 消除重复 `oclosure` 检查与无脚注空扫）**：在
      [djot-incremental.el](../djot-incremental.el) 复用已解包 `pstate` 并以 `djot--edit-record-notes`
      替代 `djot--edit-take-events`（消除每块 `djot-parser-p` 查表），对不含 `"[^"` 的文档直接短路
      逐事件 `'footnote-ref` 扫描。
    - **B6-5（精简 `cl-defstruct` 产物）**：为 [djot.el](../djot.el) 与
      [djot-incremental.el](../djot-incremental.el) 全部 36 个 `cl-defstruct` 补加 `(:copier nil)`
      移除 36 个未使用 copier；经 `macroexpand-1` 实测确认 Emacs 32 对 `:read-only t` 会额外生成
      `gv-define-expander` 错误闭包反而增大 `.elc`（+3.9%），故不启用 `:read-only t`。
    - **已排雷不采纳项**：实测确认重排 `pcase`（`Bswitch` 在 `.eln` 展开的线性 `if` 链）收益可忽略
      （0.596 vs 0.615 ms），文件级开启 `native-comp-speed 3` 仅提速 2.3%–6.5% 且破坏可 advice 性，
      均未采纳。
  - **验证**（本地 Emacs 32.0.50 MPS + `NATIVE_COMP`，未跑远程 CI / 57,325 扩展语料）：
    - 严格字节编译 7 核心/测试文件（`byte-compile-warnings t byte-compile-error-on-warn t`）：**0 警告**；
      修改文件全部 <= 80 列；`git diff --check` 零告警；
    - 字节码 ERT+Spec+Guide **336/336**（1 skipped `djot-spec-differential`）、原生编译 ERT+Spec+Guide
      **336/336**（1.02s）、源码 ERT **259/259**、深度检查 **12/12** 全通过；
    - 增量编辑回放压测：**46,854 次**编辑与重绘区间（容器 8,095 + 跨段 12,523 + 脚注 3,200 +
      路径与批处理 20,702 + 选区 2,334）全部 **0 差异**；
    - `python test/corpus/check.py`：14,500 例保持 **14,021 一致 / 479 差异（0 回退）**，双路径一致；
    - `spec/snapshot.py`、`spec/links.py --refresh`、`spec/links.py` 全部通过；
    - 空闲机器 3×5 轮交替同批 A/B 中位数对照（`182a46e` → B6，256 MiB GC 阈值、0 GC）：
      - **原生编译（`.eln`）**：`pass1-sy` 0.557 → **0.508 ms**（-8.8%），`parse-qs` 0.080 → **0.075 ms**（-5.8%），`html-qs` 0.119 → **0.097 ms**（**-18.1%**），`parse-cs` 0.169 → **0.149 ms**（-11.3%），`html-cs` 0.237 → **0.168 ms**（**-28.9%**），`e2h-cs` 0.049 → **0.034 ms**（**-30.3%**），`html-sy` 1.229 → **1.137 ms**（-7.5%），`parse-sy10` 18.151 → **14.030 ms**（**-22.7%**），`html-sy10` 20.103 → **14.163 ms**（**-29.5%**），`e2h-sy10` 2.747 → **2.386 ms**（-13.1%），`parse-cjk` 18.205 → **9.985 ms**（**-45.2%**），`html-cjk` 20.559 → **13.571 ms**（**-34.0%**），`rebuild-sy10` 40.562 → **27.610 ms**（**-31.9%**），`edit-para-sy10` 0.865 → **0.684 ms**（**-20.9%**）；
      - **字节码（`.elc`）**：`html-qs` 0.347 → **0.332 ms**（-4.3%），`e2h-cs` 0.091 → **0.075 ms**（**-17.0%**），`parse-sy10` 30.887 → **30.108 ms**（-2.5%），`e2h-sy10` 5.427 → **4.805 ms**（**-11.5%**），`parse-cjk` 24.021 → **21.521 ms**（**-10.4%**），`rebuild-sy10` 44.640 → **40.485 ms**（-9.3%），`edit-para-sy10` 1.049 → **0.943 ms**（**-10.1%**）；
      - 产物大小：`djot.elc` 342,003 → 344,268 B（+0.7%），`djot-incremental.elc` 100,967 → 100,618 B（-0.3%），`djot.eln` 967,707 → 994,985 B（+2.8%），`djot-incremental.eln` 351,792 → 353,843 B（+0.6%）。
    - **后续收尾（`4681f87`、`720d0ad`）**：补完 `djot--normalize-ref`/`djot--slugify` 无正则快路径、声明式 HTML 标签表、收拢 `djot--pass1-open-blocks`/`djot--push-inlines`/`djot--render-html-string`，并将 HTML5 渲染与交互命令拆分为独立 [djot-html.el](../djot-html.el)（通过 [djot.el](../djot.el) `autoload` 桥接保持兼容，完整离线 `test/ci.py` 与 `.eln` 337/337 全绿）。

## C. `djot-mode` 日常写作体验补齐

地基理顺后，先收紧增量缓存的最后几处隐式假设，再让 [djot-mode.el](../djot-mode.el) 具备真正顺手的日常写作体验。

- [x] **C0 增量缓存边界加固与隐式耦合清理**（2026-12-19 完成）
  - **问题**：[djot-incremental.el](../djot-incremental.el) 在 B5 后整体 fail-closed 很稳，但仍存在几处隐式假设，可能干扰 C1/C2 的高频编辑（如缩窄后重排与任务项切换）：
    1. 缩窄（narrowing）期间 `before-change-functions` / `after-change-functions` 仍在执行，部分路径（`djot--edit-after`、`djot--edit-trim-tail`）混用缩窄边界与全缓冲坐标；
    2. `djot--edit-body-safe-p` 对 `quote` 的 `(forward-char 2)` 依赖上游语法巧合防越界，且需核查 `djot--edit-read-lines` 的使用情况；
    3. `djot--block` 靠 `(> (length block) 4)` 区分是否有子项索引，多处用裸 `(vector ...)` 构造已声明结构体；`djot--edit-paragraph` 的 `'single` 分支硬编码 `(= (length blocks) 5)` 与 `(aref blocks 2)`。
  - **实现与验证**：
    1. 在 `djot--edit-before`、`djot--edit-after` 与 `djot--edit-trim-tail` 中统一使用 `(save-restriction (widen) ...)`，消除缩窄边界与全缓冲坐标混用；
    2. 为 `djot--edit-body-safe-p` 的 `quote`/`item` 前缀与 `djot--edit-read-lines` 的 `quote` 分支补齐显式边界守卫（核查确认 `djot--edit-read-lines` 仍由 `djot-mode.el` 标题升降级复用，故保留并加固）；
    3. 为 `djot--block`、`djot--damage`、`djot--span`、`djot--srow`、`djot--prose-parts` 补齐位置构造器并替换所有裸 `vector` 构造；`djot--block` 统一固定 5 槽取消长度重载（同步更新测试与基准脚本中残留的 `(> (length key) 4)`）；`djot--edit-paragraph` 的 `'single` 分支改用 `djot--ir-end-idx` 结构化定位单行列表项段落；
    4. 在 [djot-tests.el](../test/djot-tests.el) 新增 `djot-test-narrowed-edits-and-widen`、`djot-test-quote-body-safe-edges`、`djot-test-incremental-local-path-sentinels`（8 类局部编辑哨兵），并更新 [architecture.zh-CN.md](architecture.zh-CN.md) 中 `djot-incremental.el` 行号链接；
    5. 本地 Emacs 32.0.50 验证：40 文件严格编译 0 警告、源码与字节码 ERT **340/340** 全绿、20,702 次源码编辑回放 + 5,520 次 Font Lock 回放 + `bench-edit`（336 随机 + 4,000 批处理 + 3,255 表格编辑）全绿、`spec/snapshot.py` 与 `spec/links.py` 通过。

- [x] **C1 段落重排与注释基础集成**（2026-12-19 完成）
  - **问题**：当前 `djot-mode` 未设置 `comment-start`/`comment-end`、`paragraph-start`/
    `paragraph-separate` 与 `fill-paragraph-function`。在列表、引用、标题、块属性或表格上
    执行 `M-q` 会破坏文档结构，`M-;` 无法插入 Djot 注释。
  - **实现与验证**：
    - 在 [djot-mode.el](https://github.com/include-yy/djot/blob/548d766f948aa91ab5d97870e6f4a6016346291d/djot-mode.el#L611-L844) 新增 `Paragraph filling and comments`：
      - 配置 `comment-start`（`"{% "`）、`comment-end`（`" %}"`）、`comment-start-skip`、`comment-end-skip`、`comment-padding`（`""`）与 `comment-use-syntax`（`nil`），支持 `M-;` / `comment-region` / `uncomment-region`；
      - 配置 Djot 感知的 `paragraph-start` / `paragraph-separate` 支持 `M-{` / `M-}` 段落移动；
      - 实现基于 `djot-source-path-at-point` 的 `djot--fill-paragraph`：自动保护代码/raw 围栏、表格与表注、标题、分隔线、链接定义、定义项 `term` 与块属性行；对顶层带属性段落跳过前导块属性行仅折行正文；按显示宽度派生续行前缀（保留 `>` 引用层，列表/任务/脚注标记转等宽空格）；切分保护行尾奇数个 `\` 的硬换行；借助临时缓冲区调用原生 `fill-region-as-paragraph` 完整支持中英文混排、`fill-column` 与 `kinsoku`，并以最小差量 + `atomic-change-group` 写回支持一步撤销与窄化；
    - 在 [djot-mode-tests.el](https://github.com/include-yy/djot/blob/548d766f948aa91ab5d97870e6f4a6016346291d/test/djot-mode-tests.el#L1268-L1460) 新增 6 组 ERT（普通/中英混排/硬换行与撤销、属性与 div、多级列表/任务/定义/脚注、单/多层与嵌套引用、保护块与窄化、注释与段落移动）；
    - 本地 Emacs 32.0.50 验证：40 文件严格编译 0 警告、源码与字节码 ERT **346/346** 全绿、5,520 次 Font Lock 回放通过、ELPA 包安装验证通过、`spec/snapshot.py` 与 `spec/links.py` 通过。

- [x] **C2 任务列表切换与常用写作辅助**（2026-12-19 完成）
  - **实现与验证**：
    - 在 [djot-mode.el](https://github.com/include-yy/djot/blob/548d766f948aa91ab5d97870e6f4a6016346291d/djot-mode.el#L846-L935) 新增 `List and task helpers`，绑定 `C-c C-c` 到 `djot-toggle-checkbox`、`M-RET` 到 `djot-insert-item`（不劫持普通 `RET`，`syntax-table` 保持继承 `text-mode-syntax-table` 不做侵入式改动）；
    - `djot-toggle-checkbox` 复用 `djot-source-path-at-point` 与 `djot--list-marker-match` 精准定位最内层任务列表项 `:open` 复选框，原地单字符切换 `[ ]` ↔ `[x]`（`[X]` 清为 `[ ]`），自动忽略代码/raw 围栏、行内字面代码与普通列表项，保护只读缓冲区与缩窄边界；
    - `djot-insert-item` 支持无序、任务（续写为未勾选 `[ ]`）、有序数字/单字母递增、定义列表及引用块内列表的同级续写；
    - 在 [djot-mode-tests.el](https://github.com/include-yy/djot/blob/548d766f948aa91ab5d97870e6f4a6016346291d/test/djot-mode-tests.el#L1462-L1602) 新增 3 组 ERT（普通/多行/多级/引用/空任务切换、代码围栏/字面文本/只读/缩窄守卫、各类列表项续写），同步刷新 [architecture.zh-CN.md](architecture.zh-CN.md) 行号链接；
    - 本地 Emacs 32.0.50 验证：40 文件严格编译 0 警告、源码与字节码 ERT **349/349** 全绿、5,520 次 Font Lock 回放通过、`spec/snapshot.py` 与 `spec/links.py` 通过。

- [x] **C3 视觉层级与语法高亮增强**（2026-12-19 完成）
  - **实现与验证**：
    - 在 [djot-mode.el](https://github.com/include-yy/djot/blob/f3cd59aee6ca364c3412991f22c0a88399ed1bcf/djot-mode.el#L106-L714) 新增 `djot-heading-1`～`djot-heading-6`（继承内置 `outline-1`～`outline-6` 与 `djot-heading`，兼顾主题大纲层次与 `djot-heading` 向后兼容，超过 6 级钳位到 `djot-heading-6`，多行标题续行 `#` 同样涂 `djot-markup`）；
    - 新增克制的块级视觉层级 face：`djot-blockquote`（含多行/嵌套引用续行 `>` 标记对齐）、`djot-list-marker`（无序/有序/任务/定义列表标记）、`djot-term`（定义术语）、`djot-table-delimiter`（精确跳过行内代码 `` `a|b` `` 与转义 `\|` 的列分隔符及分隔行）、`djot-table-header`（表头行，含引用块内表格）、`djot-caption`（表注正文）与 `djot-code-block`（启用多语言高亮时的等宽底面，避免普通代码与 `font-lock-string-face` 撞色）；
    - 新增可选围栏代码块多语言高亮：`djot-fontify-code-blocks`（默认 `t`，设为 `nil` 完全回退 `djot-code` 保持向后兼容）、`djot-fontify-code-block-max-size`（默认 8,192 字符单块保护）与 `djot-code-block-mode-alist`；借助 `delay-mode-hooks` 复用按 mode 缓存的隐藏工作缓冲（每次重置 `font-lock-syntactically-fontified` 与 `syntax-ppss` 防跨块污染、跳过 `djot-mode` 防自嵌套、按当前 `buffer-chars-modified-tick` 缓存局部切片重绘结果，并在 `djot--mode-cleanup` 清理），自动剥离外层引用 `>` 与列表缩进前缀；
    - 在 [djot-mode-tests.el](https://github.com/include-yy/djot/blob/f3cd59aee6ca364c3412991f22c0a88399ed1bcf/test/djot-mode-tests.el#L1606-L1764) 新增 3 组 ERT（`djot-mode-test-font-lock-headings`、`djot-mode-test-font-lock-structure`、`djot-mode-test-font-lock-code-blocks`）并同步更新既有 3 处 face 断言，刷新 [architecture.zh-CN.md](architecture.zh-CN.md) 中 `djot-mode.el` 行号链接；
    - 本地 Emacs 32.0.50 验证：39 文件严格字节编译 0 警告、字节码与源码 ERT **352/352**（1 skipped `djot-spec-differential`）全绿、5,520 次既有 + 2,620 次多语言/表格/多行标题 Font Lock 随机编辑回放全部 0 差异、235 KB 含 1,200 代码块大文档字节码基准（0 GC）：普通段落单字符编辑 **0.059 ms**（关闭语言高亮 `0.060 ms`）、`elisp` 代码块内编辑 **0.775 ms**、8.7 KB 超大块安全触发上限回退 `djot-code`（**0.452 ms**）；`spec/snapshot.py`、`spec/links.py`、80 列与 LF 检查全部通过。

- [x] **C4 接入标准 `xref` 后端**（2026-12-19 完成）
  - **实现与验证**：
    - 在 [djot-incremental.el](https://github.com/include-yy/djot/blob/f9687f326b6c7c35ea8b462514d5433a8656c457/djot-incremental.el#L2055-L2099) 新增 `djot--xref-definitions-table`，复用 `djot--edit-parser` 与 `djot--navigation-record` 按解析器生效规则收集链接/图片定义（显式覆盖同名标题、后定义覆盖先定义）、脚注定义（`[^name]`，后定义覆盖）与标题锚点（`#id`，同 ID 取首次出现）；
    - 在 [djot-mode.el](https://github.com/include-yy/djot/blob/f9687f326b6c7c35ea8b462514d5433a8656c457/djot-mode.el#L902-L1051) 实现标准 `xref` 后端 `'djot`（`djot--xref-backend`、`xref-backend-identifier-at-point`、`xref-backend-identifier-completion-table`、`xref-backend-definitions`），并在 `djot-mode` 中局部注册 `xref-backend-functions`、`djot--mode-cleanup` 中显式清理；
    - 光标处标识符提取直接复用 `djot-source-path-at-point`（非链接/代码块零全文扫描），定义跳转复用 B5 优化后的 `djot--link-at-point`（支持缩窄外跳、同名覆盖、前向引用与跨文件 `.dj`/`.djot` 锚点，未打开目标文件仅用临时读取构造 `xref-file-location` 不留冗余缓冲，已打开目标文件实时识别未保存标题）；
    - 在 [djot-mode-tests.el](https://github.com/include-yy/djot/blob/f9687f326b6c7c35ea8b462514d5433a8656c457/test/djot-mode-tests.el#L1766-L1947) 新增 4 组 ERT（`djot-mode-test-xref-definitions-and-return`、`djot-mode-test-xref-completion-and-missing`、`djot-mode-test-xref-cross-file`、`djot-mode-test-xref-cleanup`），刷新 [architecture.zh-CN.md](architecture.zh-CN.md) 对应行号与说明；
    - 本地 Emacs 32.0.50 验证：39 文件严格字节编译 0 警告、字节码与源码全量 ERT **356/356**（1 skipped `djot-spec-differential`，其中 `djot-mode-tests` 61/61）全绿、`spec/snapshot.py`、`spec/links.py`、80 列与 LF 检查全部通过。

## D. 独立页面导出

先补齐独立 HTML 页面导出，把现有 HTML 片段包装为可直接打开的完整页面。

- [x] **D1 独立页面导出 (`djot-export`)**（承接第一轮 4.8，2026-12-19 完成）
  - **实现与验证**：
    - 在 [djot-html.el](https://github.com/include-yy/djot/blob/88fcec5b28f982855b3a5fbd31b517843e0bff39/djot-html.el#L693-L961) 抽出通用原子写盘函数 `djot--write-file-atomically`（与 `djot-render-file` 共用临时目录、权限保留、同文件/硬链接覆盖保护及 Windows 备份回滚恢复）；新增定制选项 `djot-export-language`、`djot-export-head`、`djot-export-preamble`、`djot-export-postamble` 与公开入口 `djot-export-html`、`djot-export`、`djot-export-file`；
    - 完整 HTML5 骨架包含 `<!DOCTYPE html>`、`<meta charset="utf-8">` 与 `<title>`；纯文本标题（优先 `:title` > 首个一级/任意级标题纯文本 > 文件名基名/缓冲名 > 空串）与 `:lang` 属性严格 HTML 转义，`:head` / `:preamble` / `:postamble` 原样插入原始 HTML；`<body>` 正文与 `djot-render-html` / `djot-events-to-html` 逐字节一致；
    - `djot-export` 支持未保存编辑与只读缓冲区，未缩窄开启 `djot-incremental-mode` 时复用 `djot-buffer-events`，缩窄时作为独立文档导出；在 [djot.el](https://github.com/include-yy/djot/blob/88fcec5b28f982855b3a5fbd31b517843e0bff39/djot.el#L4677-L4684) 补充 autoload 桥接并在 [djot-mode.el](https://github.com/include-yy/djot/blob/88fcec5b28f982855b3a5fbd31b517843e0bff39/djot-mode.el#L54) 绑定 `C-c C-e`；同步更新 [README.md](../README.md#公开接口) 与 [architecture.zh-CN.md](architecture.zh-CN.md)；
    - 在 [djot-tests.el](https://github.com/include-yy/djot/blob/88fcec5b28f982855b3a5fbd31b517843e0bff39/test/djot-tests.el#L4809-L4969) 新增 3 组 ERT（`djot-test-export-html-wrapper`、`djot-test-export-buffer-unsaved-and-narrowed`、`djot-test-export-file-and-protection`），同步补充 [djot-mode-tests.el](../test/djot-mode-tests.el#L55) 与 [djot-package.el](https://github.com/include-yy/djot/blob/88fcec5b28f982855b3a5fbd31b517843e0bff39/test/djot-package.el#L70-L87) 校验；
    - 本地 Emacs 32.0.50 验证：39 文件严格字节编译 0 警告、字节码与源码全量 ERT **359/359**（1 skipped `djot-spec-differential`）全绿、`test/release.py` ELPA 打包安装与 autoload 验证通过、`spec/snapshot.py`、`spec/links.py`、80 列与 LF 检查全部通过。

## E. 渲染扩展性与实时预览

为渲染器补出清晰扩展边界，并承接第一轮的 **4.7 实时预览**。

- [ ] **E1 渲染器扩展接口与公共事件消费抽象**
  - **问题**：[djot--render-html-string](https://github.com/include-yy/djot/blob/e415ced6706938e8b495331a9053743c0e6b603d/djot-html.el#L448-L549) 将所有 HTML 标签、`:symbol:`
    （写死输出 `:name:`）、数学公式、raw block 和代码块全部硬编码，无法自定义 emoji、代码高亮、
    链接改写或接入其他输出后端。
  - **任务**：提供向后兼容的可选渲染扩展机制（如可选 options plist：`symbol-handler`、
    `code-highlighter`、`raw-handler` 等，未传时保持原快速路径）；把图片 alt 收集、脚注编号、
    tight list 深度等公共消费逻辑从 HTML 写入中解耦出来，供 HTML 与 Emacs 预览共用。
  - **验收**：默认入口输出与性能不变；新增自定义 `:symbol:`、代码高亮回调与 raw 处理测试。

- [ ] **E2 实时预览：排版对照**（承接第一轮 4.7a）
  - 对同一份 Djot 输入在 GUI Emacs 下比较三种渲染路径：(a) 内置 `shr` 渲染 HTML 片段、
    (b) 直接把事件渲染为带 face 的 Emacs 文本、(c) ETAF 视图（对比 `etaf-doc-markdown-view-block`
    与直接构造 View）。
  - 保留 Djot 标题 ID、链接语义与脚注顺序，核对中文混排、嵌套列表、表格、代码块、图片 alt、
    脚注及宽窄窗口表现。

- [ ] **E3 实时预览：局部更新与基准选型**（承接第一轮 4.7b、4.7c）
  - 验证编辑单段时复用未变块与阅读状态，覆盖插入、删除、拆合、重复段落、位置平移及全局依赖
    变化时的回退；复用增量快照且不消费 Font Lock 专用失效范围。
  - 用真实博客与长列表测首次显示、连续输入、结构变化与窗口改宽的耗时和分配量，选定首版实现与
    降级策略；若采用 ETAF，严格隔离可选依赖，未安装时核心与主模式仍正常可用。

- [ ] **E4 实时预览：交互刷新与一致性清理**（承接第一轮 4.7d、4.7e）
  - 旁窗显示且保持源窗口焦点与分屏布局；合并连续修改并在输入繁忙时让出调度，验证中文输入法、
    未保存缓冲区、多文档并用及预览不可见时的行为；支持按块同步滚动与预览跳回源码。
  - 停止输入后与完整排版逐项一致；渲染出错时保留上次成功内容并可恢复；关闭预览、切换模式或
    关闭源缓冲区时彻底清理计时器、钩子与视图资源。

## F. 远期候选

不自动启动，按实际需求决定是否排入执行。

- [ ] **Eldoc 提示**（承接第一轮 4.5）：复用定位能力，在光标停留在链接、引用和脚注处时展示
  目标或定义摘要。
- [ ] **Flymake 实时诊断**（承接第一轮 4.6）：复用 `djot-lint` 的全文引用与锚点检查，接入
  Flymake 后端并在补全定义后自动消除诊断。
- [ ] **CAPF 补全**（`completion-at-point-functions`）：复用 `djot--xref-definitions-table`，支持
  链接引用 `[text][`、脚注 `[^`、文内标题锚点 `(#` 与代码块语言名补全。
- [ ] **表格编辑辅助**：管道表格列宽自动对齐、`TAB`/`S-TAB` 单元格跳转以及行列增删。
- [ ] **行内与块级格式包裹/插入命令**：选中文本一键包裹或切换 `*strong*`、`_emph_`、`` `code` ``、
  `{=mark=}`、`{-del-}`、`{+ins+}`、`[text](url)`，以及快速插入链接、脚注与代码块模板。
- [ ] **结构化移动与智能缩进**：列表项缩进/反缩进、列表项与章节子树上下移动，以及面向列表与引用
  续行的 `indent-line-function`。
- [ ] **代码块专用编辑缓冲与 `major-mode-remap` 联动**：类似 Org 的 `C-c '` 独立语言缓冲区编辑
  （保存时还原外层 `>` 与缩进）；代码块高亮接入 `major-mode-remap-alist` 以自动支持用户配置的
  `*-ts-mode`。
- [ ] **`xref` 引用反查与章节面包屑**：补齐 `xref-backend-references`（`M-?` 查找定义/标题在全文的
  所有引用处），以及 `add-log-current-defun-function` / `which-function-mode` 章节路径显示。
- [ ] **阅读视觉增强**：可选的标记隐藏（Markup hiding / Conceal，光标进入时显露）与本地图片内联预览
  （`djot-toggle-inline-images`）。

## 常用入口

- [第一轮开发清单（已归档）](roadmap.zh-CN.md)
- [公开 API 与测试命令](../README.md#运行测试与基准)
- [维护者架构指南](architecture.zh-CN.md) · [时间与空间复杂度](complexity.zh-CN.md)
- [规范快照](../spec/README.md) · [章节对应表](../spec/conformance.zh-CN.md)
