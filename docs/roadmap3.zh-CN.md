# djot.el 第三轮开发清单（Roadmap 3）

本清单承接已归档的[第一轮开发清单](roadmap.zh-CN.md)与[第二轮开发清单](roadmap2.zh-CN.md)。
前两轮已完成单遍开放容器栈解析器、显式 `oclosure` 观察者、不可变分片增量缓存、
独立 HTML5 渲染与页面导出、`djot-mode` 写作辅助与 `xref` 后端，以及无 Oracle 不变量测试套件
（`test/djot-invariants.el`）。

本轮将**给 Djot 标准补漏并建立自维护的高信噪比一致性规范（Djot Clarified Profile）**列为首要主线：
以 Djot 上游规范为基底，不主动与上游拉扯提交，而是通过多实现差分（`djot.el` + 最新 `djot.js` +
`jotdown`）与正交组合矩阵系统定位规范模糊区与实现缺陷，把灰色地带沉淀为显式裁决文档与可执行 `.test`
测试套件；随后继续推进承接自第二轮的渲染扩展性与实时预览。

**当前下一项是 [S1 搭建三方差分与正交组合工作台](#s-djot-标准补漏与多实现一致性体系)。**

## 本轮原则

1. **标准补漏先于被动兼容**：区分三类差异——三方共识下的 `djot.el` 实现缺陷直接修复；上游单一实现
   （如旧版 `djot.js 0.3.2`）自身怪癖不盲目模仿；上游规范未定义且多实现分歧的边界，经清晰原则
   （正交性、线性复杂度、合法 HTML、局部可判定性）裁决后写入自维护补漏规范并用可执行 `.test` 锁死。
2. **高信噪比系统测试**：优先以多实现投票、正交特性组合矩阵和分支覆盖缺口驱动缺陷发现，避免在单实现
   噪声上低效人工筛选；纯重构与语义/输出变更仍分开验证。
3. **守住核心约束**：纯 Elisp、Emacs 30.1+、无外部运行时依赖（允许内置 `cl-lib` 与分层 `oclosure`）、
   `byte-compile-warnings t` 零警告、核心模块 `checkdoc` 零警告、Lisp 控制在 80 列内且使用 UTF-8/LF。

## S. Djot 标准补漏与多实现一致性体系（本轮首要任务）

把“系统高效地发现 bug”和“给 Djot 标准补漏”合为同一条流水线，沉淀长期可复用的自维护规范与测试资产。

- [ ] **S1 搭建三方差分与正交组合工作台**
  - **问题**：当前差分仅对照 `djot.js 0.3.2` 单一旧版，随机 fuzz 输出中约 83% 为该版本自身缺陷或已锁定
    版本差异，人工淘真 bug 信噪比低；且随机拼接难以系统覆盖块容器与行内语法的正交组合。
  - **任务**：
    1. 在本地工作台（`scratch/` 或独立可复现脚本）接入最新 `djot.js`、Rust `jotdown` 与 `djot.el`
       三方对照运行器；
    2. 编写确定性**正交组合矩阵生成器**，系统覆盖块容器嵌套（`>`、`-`、`1.`、`:`、`:::`、`[^n]:`、`{.a}`
       的同行嵌套、缩进/Tab 对齐、懒延续、空行打断）、属性块与行内属性回退、表格转义/空白/题注、
       脚注作用域与标题 ID 去重、行内定界符/链接目标边界；
    3. 复用自动最小化缩减器（`test/corpus/reduce.py`），将差异自动分流并导出为两份清晰清单：
       - **Bucket 1（`djot.js == jotdown != djot.el`）**：高置信度 `djot.el` 缺陷候选；
       - **Bucket 2（`djot.js != jotdown`）**：上游 Djot 规范模糊区与分歧候选。
  - **验收**：一键可复现三方对照与自动分流报告；记录所用 `djot.js` 与 `jotdown` 版本号、输入规模及两桶
    去重最小反例数量。

- [ ] **S2 清算高置信度实现缺陷（Bucket 1）**
  - **问题**：此前长尾扫描已初步识别出若干候选实现缺陷（如同行嵌套列表缩进基线、表格分隔符单元格内空白、
    标题含行内 `{#H}` 时的 ID 去重、容器嵌套标题的前向隐式引用等），S1 三方投票后将产出完整高置信度清单。
  - **任务**：按 S1 的 Bucket 1 清单逐项核对 `syntax.dj`、现有 ERT 与 `djot.el` 实现，修复所有确认的真实
    缺陷（按块层/行内/HTML/增量分批独立验证），并补充针对性 ERT 回归用例。
  - **验收**：Bucket 1 清零（或极少数刻意保留差异转入 S3 显式裁决）；严格字节编译零警告，源码/字节码
    全量 ERT、规范/指南测试、`djot-invariants`、增量编辑回放与 `test/corpus/report.py` 全部通过且无意外回退。

- [ ] **S3 建立自维护补漏规范文档与可执行测试套件（Djot Clarified Profile）**
  - **问题**：目前已有分歧散落在 [compatibility.zh-CN.md](compatibility.zh-CN.md)、
    [triage.zh-CN.md](triage.zh-CN.md) 与零散 ERT 测试中，缺少按主题编号、可机检、能直接作为实现依据的
    统一规范补漏文档。
  - **任务**：
    1. 在 [spec/](../spec/README.md) 下建立自维护补漏规范文档（如 `spec/clarifications.zh-CN.md`），按语法
       主题编号（`LIST`、`DEF`、`ATTR`、`TABLE`、`FOOTNOTE`、`INLINE`、`HTML` 等），每条固定记录：
       模糊点与最小反例、上游 `syntax.dj` / `djot.js` / `jotdown` 对照、本标准裁决与理由、锁定测试条目；
    2. 建立配套可执行 `.test` 套件（如 `spec/clarifications/*.test`，沿用上游三反引号 + `.` 格式），接入
       [djot-spec.el](../test/djot-spec.el) 与 `test/ci.py` 自动校验；
    3. 迁入/收口现有已分诊差异与 S1 Bucket 2 第一批高频规范漏洞（属性回退、重复 ID、EOF 换行、空 `[^]`
       标签、非 ASCII 属性标识符、围栏 div 语法边界、表格空白/反斜杠等）。
  - **验收**：`spec/clarifications.zh-CN.md` 与 `spec/clarifications/*.test` 双向索引一致，`test/ci.py`
    离线全套通过，规范文档与 [compatibility.zh-CN.md](compatibility.zh-CN.md) 分工清晰无冲突。

- [ ] **S4 分主题系统化补漏与分支覆盖率收口**
  - **任务**：
    1. 按主题完成 S1 Bucket 2 剩余规范模糊区的逐批裁决与 `.test` 锁定（必要时对 `djot.el`/`djot-html.el`
       同步收口到本标准裁决）；
    2. 对 [djot.el](../djot.el) 与 [djot-incremental.el](../djot-incremental.el) 运行冷分支/低覆盖路径扫描，
       识别现有全套测试从未触达的 `cond`/`if`/`pcase` 分支，补齐边界用例或清理确认不可达的死分支；
    3. 更新 [architecture.zh-CN.md](architecture.zh-CN.md) 与 [conformance.zh-CN.md](../spec/conformance.zh-CN.md)。
  - **验收**：Bucket 2 清单全部有明确归属（已裁决入规范或归为明确不覆盖的畸形输入）；冷分支扫描报告与
    收口结果落盘；全套离线 CI（含双轨 ERT、`djot-invariants`、语料报告与 `checkdoc`）全绿。

## E. 渲染扩展性与实时预览（承接自 Roadmap 2）

标准补漏地基收口后，为渲染器补出清晰扩展边界，并承接第一、二轮遗留的实时预览主线。

- [ ] **E1 渲染器扩展接口与公共事件消费抽象**
  - **问题**：[djot--render-html-string](../djot-html.el#L454-L555) 将所有 HTML 标签、`:symbol:`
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

## F. 远期候选（承接自 Roadmap 2）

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

- [第一轮开发清单（已归档）](roadmap.zh-CN.md) · [第二轮开发清单（已归档）](roadmap2.zh-CN.md)
- [公开 API 与测试命令](../README.md#running-tests)
- [维护者架构指南](architecture.zh-CN.md) · [时间与空间复杂度](complexity.zh-CN.md)
- [兼容策略](compatibility.zh-CN.md) · [差异分诊](triage.zh-CN.md)
- [规范快照](../spec/README.md) · [章节对应表](../spec/conformance.zh-CN.md)
