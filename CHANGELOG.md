# 更新日志

## 0.3.0（2027-01-02）

本版承接 `0.2.0` 完成第四轮 E2–E4 接口定型、第五轮核心模块整理与 `djot-mode` 全区走查（RA.1～RA.8），以及第六轮主模式 6 文件拆分、全模块契约加固、静态体检与 Emacs 30.1 / Lean 4.22.0 / 远程 CI 全量验收。

### 破坏性变更

- **统一公开事件格式（E4）**：容器开始事件固定为 4 元组 `(start KIND ATTRS PROPS)`（属性 alist 与结构 plist 分槽），脚注引用固定为 3 元组 `(footnote-ref LABEL ATTRS)`（见[公开事件规格](docs/events.md)），并公开孤立块注释与块属性节点文档。
- **统一 HTML 渲染入口（E3）**：`djot-render-html` 改为与 `djot-export-html` 一致的单参数签名 `(source &optional options)`（接受 Djot 字符串、只读事件列表或 Pull 游标，`nil` 返回 `""`），并移除冗余入口 `djot-events-to-html`。
- **入参校验与内部精简**：`djot-parser-create` 与 `djot-parse` 对非字符串入参统一抛出 `(wrong-type-argument stringp ARG)`，`djot-parser-next` 对非游标入参抛出 `(wrong-type-argument djot-parser-p ARG)`；移除内部未使用的 `djot--stream` 层；`djot-incremental-mode` 不再显示 mode-line lighter。
- **主模式与测试模块化拆分（R0）**：[djot-mode.el](README.md#使用-djot-mode-编辑文档) 按严格 5 层无环 DAG 拆分为根目录平铺的 6 份模块（`djot-mode-{base,outline,nav,edit,blocks}.el` 与 `djot-mode.el`），配套测试同步拆为 6 份主题化测试文件；直接从源码加载的用户须保留并同步编译全部 9 份运行时 `.el` 文件。

### 主要变更与修复

- **HTML 渲染与整页导出（`djot-html.el`）**：`djot-export` 通过 `djot--buffer-visited-file` 兼容间接缓冲区关联文件名并用 `format-prompt` 提示默认路径；预览刷新保留 `*djot-html*` 既有局部次模式状态并恢复修改钩子以刷新语法与着色缓存；`djot-render-file` / `djot-export-file` 对非字符串路径与缺失输入优先报错。
- **增量缓存（`djot-incremental.el`）**：短反引号与波浪线开头保持局部重解析并收敛 JIT-lock 重绘扩散；孤立块注释与属性纳入块索引；加固同文多缓冲区共享缓存同步并保护变更钩子 `match-data`；清理过时守卫并共享 `djot--start-with-attrs`。
- **编辑主模式（`djot-mode.el` 及 5 个内部子模块）**：
  - 统一 `outline` / `nav` / `blocks` 生命周期三元组（`setup` / `detach-clone` / `cleanup`）与总控克隆/卸载清理，修复克隆缓冲区与间接缓冲区局部状态串扰及热切换资源残留。
  - **链接、锚点与导航**：`C-c C-l` 支持原地改写与剥离既有链接；非标题显式 `{#id}` 与 `#fn<N>`/`#fnref<N>` 锚点统一接入 `C-c C-o`、`xref`、Eldoc、CAPF 与 `C-c C-l`，并隔离 `[#name]` 引用键与 `#id` 命名空间；修复自动链接失败属性重放误判、缩窄 `xref`/CAPF 越界、大文件跨文件跳转与 `djot-lint` 刷新边界。
  - **大纲、折叠与标题**：Imenu 改用活动 marker 并在编辑期间保留目录；加固 `TAB`/`S-TAB` 原生折叠与 `outline-minor-mode` 共存、带前置属性块的折叠、缩窄折叠与只读回滚保护，修复相邻标题与子树重排边界。
  - **写作辅助、表格与代码专编**：加固行内切换（禁止跨空行与孤立空白选区）、脚注上下文命令与纯数字按序重排、结构模板（`djot-structure-template-alist` 与多行 `{% ... %}` 注释模板）、结构感知折行（`M-q` 跳过硬换行与占位符 sticky 边界）、列表缩进/移动/重排、管道表格编辑（新增独立行列移动命令与题注保护）及 `djot-src-edit-mode`（防围栏截断、并发会话与克隆脱离）。
  - **高亮与内联图片**：链接与图片闭合定界符统一使用 `djot-markup` 面；修复多窗口与共享文本下标记显露光标同步；`djot--fontify-buffers` 缓存失败语言模式并避免阻塞 `C-c '`；加固本地图片内联预览的延迟局部刷新、无图形降级与清理。
- **元数据、打包与工程验收（R1～R4）**：
  - 统一 [LICENSE](LICENSE) 与全部 9 份运行时模块版权年份（`2026-2027`）及 `defgroup djot` `:prefix "djot-"`，补充 6 份 `djot-mode*.el` 模块契约说明；加强 [test/djot-package.el](test/djot-package.el) 对包头元数据与安装态 `autoload` 报错契约的核验。
  - 离线 CI 并行分片（支持 `--scope` / `--changed`）并强制开启 `checkdoc-verb-check-experimental-flag t`；完成 `Emacs 30.1` 传统 GC 基准复测（修复 [bench-research.el](bench/bench-research.el) 控制标题重建触发）、Lean 4.22.0 严格证明复核及全量 78 项 FV8 变异终检（`.el` / `.elc` 双轨 ERT 各 `698` 项，Python 单测发现 `97` 项）。

### 升级注意事项

- **直接加载源码的用户**：`(require 'djot)` 只加载解析器；调用 HTML 渲染或导出函数时须 `(require 'djot-html)`（它会一并加载 `djot`）；`djot-mode` 仅对 `C-c C-v` 与 `C-c C-e` 声明 `autoload`；检出源码时须保证根目录全部 9 份运行时 `.el` 文件同步并一起编译。
- **事件流与 HTML 接口迁移**：消费事件流或渲染接口的外部代码，须按 4 元组 `(start KIND ATTRS PROPS)` 与 3 元组 `(footnote-ref LABEL ATTRS)` 读取事件，并用 `(djot-render-html events)` 替代已移除的 `djot-events-to-html`；传给 `djot-parser-create` / `djot-parse` 的非字符串参数现统一触发 `wrong-type-argument stringp`。
- **通过 `package.el` 升级**：安装新 tar 包前建议先卸载旧版 `djot` 并重启 Emacs，避免新旧 `.elc` 或旧版单文件 `djot-mode` 残留混载。

### 兼容性与已知限制

- 固定上游基线见 [spec/versions.json](spec/versions.json)（Djot 语法指南 `d77f8a0`、djot.js `0.3.2` / `f39060e`）。离线套件校验 311 条上游 HTML 用例、74 条严格指南例、250 条补漏规范例与 194 条边界用例；[14,500 例固定压力语料](test/corpus/README.md#持续集成)保持 14,021 份匹配、479 份差异（主要为残缺输入与已裁决的旧版 djot.js 差异，不代表常见文档兼容率）。
- [公开接口](README.md#公开接口)原样透传原始 HTML；嵌入不可信内容前请自行做安全清洗。
- 在容器内部交接 Pull 游标仍可能产出未配对闭合标签或独立段落中的脚注回链；Pull 游标初始化仍需扫描全文，极端深层容器与多链全命中嵌套引用存在[超线性边界](docs/complexity.md)。
- [实时排版预览](docs/roadmap-pesudo.md)已暂缓；后续归档记录见[第六轮开发清单](docs/roadmap6.md)。

## 0.2.0（2026-12-27）

本版汇总自初版 `0.1.0` 以来的主线演进（打标于 `v0.2.0` / `609f09a`）。

### 主要变更

- **核心解析器与 Pull 事件流**：
  - 首遍开放容器栈扫描建立块级 IR、引用定义与文档序标题自动 ID；Pull 游标（`oclosure`）按块惰性吐出只读事件，支持消费中途交接给 HTML 渲染与整页导出（保留待闭合标签与脚注编号上下文）。
  - 行内与块级嵌套全部改用显式栈，消除深层递归限制；修复定界符竞争、嵌套链接/图片、属性归属、同行嵌套列表基线、列表紧密度渲染栈、fenced div 跨宽闭合、表格分隔行、多行定义词条内部空白及跨层退栈重新启用已失效方括号等问题（见[栈退栈解释](docs/formal-verification.md#为什么退栈要先检查头槽)）。
  - 修复四处与规范或两家参考实现不符的输出：[HEADING-05](spec/clarifications.md#heading-05-标题的隐式引用不分前后)、[LIST-06](spec/clarifications.md#list-06-罗马数字与小写字母列表前瞻消歧)、[TABLE-04](spec/clarifications.md#table-04-连续分隔行以最后一行为准)、[INLINE-01](spec/clarifications.md#inline-01-邮箱自动链接须含合法域名部分)。
  - **性能与复杂度改进**：嵌套脚注作用域改为 Pass 1 末尾一次性合并；非空引用表下的深层嵌套隐式引用按外层组规范化；表格行校验与拆格合并为单遍扫描（宽表提速 19%～27%，分配 +0）。
- **HTML5 渲染与整页导出（`djot-html.el`）**：
  - 新增独立 HTML5 页面导出接口与命令：`djot-export-html`、`djot-export`、`djot-export-file` 及五个 `djot-export-*` 定制项；支持全局 `djot-html-options` 与按次 `options`（[自定义 HTML 输出](README.md#自定义-html-输出)）；同一 HTML 标签内属性名按 ASCII 大小写无关去重；预览失败原子回滚、文件导出目录内暂存并原子替换。
- **增量解析与源码索引（`djot-incremental.el`）**：
  - 基于延迟整型偏移的无 marker 区间索引与不可变分片事件快照；段落、结构稳定表格、单行顶层标题、闭合围栏代码块及简单列表/引用支持局部重解析；提供 `djot-block-at-point`、顶层章节标题缓存与 `djot-source-path-at-point`。
- **编辑主模式（`djot-mode.el`）**：
  - 打开 `.dj` / `.djot` 自动激活并共享增量缓存，提供按需 HTML 预览/导出、解析器驱动 Font Lock 与代码块语言着色、行内标记隐藏与本地图片内联预览、Org 风格章节导航、Imenu/原生折叠、`xref`/Eldoc/CAPF/`djot-lint`、行内与模板插入、列表缩进/移动、管道表格操作与 `C-c '` 代码块专编模式。
- **标准补漏与质量保障**：
  - 建立[补漏规范](spec/clarifications.md)（53 条裁决与 250 个 `.test` 示例）、[不变量测试](test/djot-invariants.el)、[固定版本三方差分](test/corpus/tri_diff.md)与[形式化验证](docs/formal-verification.md)（Lean 4 证明、模型向量、78 项 FV8 目录与 576 项阶段收口 ERT）；新增约 52 万份[短输入穷举](test/corpus/tri_diff.md#穷举短输入)与 [bench-research.el](bench/bench-research.el)。

### 当期升级注意事项（自 0.1.0）

- 最低 Emacs 版本提升至 `30.1`（原为 `29.1`）；直接加载源码时 HTML 函数须 `(require 'djot-html)`。
- 标题自动 ID 现遵循 djot.js 标点与换行折算规则；`djot-render-file` / `djot-export-file` 在 Windows 上替换旧文件要求目标目录写权限。
