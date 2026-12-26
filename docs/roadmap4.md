# djot.el 第四轮开发清单（Roadmap 4）

**已完成 [E1.5　复用 HTML 渲染配置](#e15-复用-html-渲染配置)（2026-12-26 本地验收，下一项由[候选方向](#候选方向)按实际需要另行选定）。** 本轮从 `991d67b` 开始，先解决日常写作和导出时重复传参的问题。

[第三轮](roadmap3.md)已于 2026-12-25 归档。E1 提供[五种按次传入的回调](../README.md#自定义-html-输出)，
保留按需查看 HTML 片段和整页导出。原 E2～E4 的[实时排版预览](roadmap-pesudo.md)已搁置。

本页维护当前进度。每次推进一项，验收后勾选并记录日期、验证结果和未验证范围，更新“下一项”。
有阻塞时写下复现方法和剩余工作。候选方向按实际需要另行选定。

## E1.5 复用 HTML 渲染配置

- [x] **让交互命令和程序调用复用同一组全局渲染选项**（2026-12-26，基于 `e8e8663`）

现在，调用方可以用 `:url-handler` 把 `guide.dj` 改为 `guide.html`，也能用 `:symbol-handler`
替换 `:smile:`。但直接按 `C-c C-v` 查看 HTML 或按 `C-c C-e` 导出时，用户仍需自己包装命令来传入这些函数。
目标是通过一个全局默认选项变量 `djot-html-options` 让所有 HTML 入口共享常用配置，并允许单次调用只覆盖其中一项；
按项目或单篇文档切换配置时，交由用户用 `let` 动态绑定或自定义包装命令传入 `options`，不引入缓冲区局部三层合并或 `.dir-locals.el` 专门机制。

### 设计与行为边界

公开接口约定见 [README](../README.md#公开接口)。

| 来源（优先级从高到低） | 适用范围 |
|---|---|
| 调用方显式传入的 `options` | 仅本次调用。逐项覆盖，显式 `nil` 可以关闭继承的回调或选项 |
| 全局渲染配置 `djot-html-options` | 供片段、预览、文件与整页导出入口复用。默认 `nil`，可用 `let` 临时重绑 |
| 现有默认行为 | 未设置的键沿用 E1。独立页面继续使用 `djot-export-*` 定制项和原有标题回退规则 |

- 逐键合并，区分缺键和显式 `nil`。不要原地修改调用者或全局的属性列表。
  例如全局设置符号和链接回调，单次调用传 `(:symbol-handler nil)`，
  则该次保留原符号并使用全局的链接回调；下一次仍使用全局的符号回调。
- 独立页面专用键（`:lang`、`:viewport`、`:head`、`:preamble`、`:postamble`）按
  `显式 options → djot-html-options → djot-export-* 定制项` 依次取值。
  保留片段与整页的区别，页面专用键不改变片段；`:title` 与 `:default-title` 继续区分
  显式标题与自动选取失败后的备选标题。
- 在进入 `*djot-html*` 或临时写盘缓冲区前读取并校验有效选项，保证外部 `let` 包装命令在切换缓冲区后行为一致，
  且无效配置不会推进外部 Pull 游标或破坏已有预览与输出文件。
- 可执行回调来自可信的 Elisp 配置，不将 `djot-html-options` 标成安全局部变量。
  本项不新增文内指令、语法扫描或解析器状态。

### 验收条件

| 检查 | 预期 |
|---|---|
| 默认兼容 | `djot-html-options` 为 `nil` 时，完整事件列表、Pull 及中途交接、HTML 片段与整页导出保持 E1 行为。与实现前版本对照默认输出、耗时和分配 |
| 配置合并 | 验证缺键、显式 `nil`、部分覆盖、与五个 `djot-export-*` 定制项的回退顺序、标题回退和重复调用 |
| 动态包装与加载 | 用 `let` 绑定 `djot-html-options` 包装交互/程序调用；验证在首次按需加载 `djot-html` 前后通过全局配置调用 `C-c C-v` 和 `C-c C-e` 均生效 |
| 交互与文件 | 验证 `djot-render-buffer`、`djot-render-region`、`djot-render-file`、`djot-export`、`djot-export-file` 在缩窄、未保存编辑、只读源、选区和预览缓冲区切换下均复用配置 |
| 隔离与失败恢复 | 回调参数、共享事件和增量快照不受污染。无效配置不推进外部 Pull 游标，回调报错保留上次预览和原输出文件 |
| 工程验证 | 补齐 [ERT](../test/djot-tests.el) 和[源码及安装检查](../test/djot-package.el)，更新公开说明，按[协作指南](../AGENTS.md#按改动选择验证)完成双轨、冻结语料、默认输出对照及完整离线 CI |

**验收记录（2026-12-26，本地 Emacs 32.0.50 MPS GC）**：

- 新增全局定制项 `djot-html-options`（默认 `nil`，不标为安全局部变量）与内联快路径解析 `djot--resolve-html-options` / `djot--merge-html-options` / `djot--resolve-export-options`，按 `显式 options → 全局 djot-html-options → 现有默认 / 五项 djot-export-*` 逐键覆盖，不原地修改任一 plist，并在接管 Pull 游标、建立预览或读写文件前完成 plist、回调与整页字符串选项校验。
- 补齐 3 项 ERT（`djot-test-html-options-merge-and-defaults`、`djot-test-html-options-interactive-and-files`、`djot-test-html-options-isolation-and-errors`）以及 [djot-package.el](../test/djot-package.el) 的首次按需加载前预置 `djot-html-options` 检查。
- **离线验证全通过**：`python -B test/ci.py`（含核心 `checkdoc` 零警告、全仓 80 列、规范快照与索引、52 + 39 项 Python 单测、源码与打包安装验证、源码/严格字节码各 571/571 项 ERT、14,500 例冻结语料、源码路径/Font Lock/深度/编辑压测及 261 文件 LF 检查）；`python -B test/corpus/compare_rev.py e8e8663` 确认 11,573 份输入事件流与 HTML 片段与 `e8e8663` 逐字节一致。
- **默认路径性能对照（工作区 vs `e8e8663`，7 轮交替中位数，64 MiB GC 阈值，全窗口 0 GC）**：短文档 2000 次 `render`/`events`/`export` 为 `1.045x` / `1.050x` / `1.006x`，`syntax.md` 20 次 `render`/`events`/`export` 为 `0.907x` / `0.975x` / `1.001x`，均在噪声带内。当前 `feature/igc3` MPS 构建下 `memory-use-counts` 校验失效（返回 0），分配数标为不可测。
- **未验证范围**：尚未运行远程 GitHub Actions CI（Emacs 30.1 / 30.2 / 31.1）以及 Classic GC 下的 `memory-use-counts` 分配实测。

## 并行开发边界

两条线可以从同一提交分别推进。具体依赖见[模块加载与交叉调用](architecture.md#模块加载与交叉调用)。

| 方向 | 主要改动范围 | 合起来要核对的行为 |
|---|---|---|
| HTML 与导出 | `djot-html.el`、渲染及导出测试 | 命令签名与按需加载保持兼容，回调不修改共享事件或快照 |
| 增量缓存与编辑 | `djot-incremental.el`、`djot-mode.el`、编辑回放及主模式测试 | `djot-buffer-events` 与冷解析结果一致，预览和导出不取走 Font Lock 的重绘范围 |

共同基线是 `djot.el` 的事件顺序、元数据和 Pull 状态。若要改这些约定，先让两条线对照同一份回归样例。
合流时检查两种加载顺序，在启用缓存、关闭缓存、缩窄三种情况下比较预览与导出。
合并共享的测试、文档和清单后，再统一核对源码行号、测试总数和完整离线 CI。

## 候选方向

以下两项已登记，尚未排期。复选框记录完成情况，不代表执行顺序。
根据实际文章与项目需要选定下一项，再更新页首。

- [ ] **离线公式（`math2ml`）**　将纯 Elisp 公式转换器作为可选模块接入 `:math-handler`。
  从实际文章选取行内和展示公式，验证 MathML、属性传递、未知命令与失败回退。
  未安装模块时保留默认渲染。详见[第三轮设想的范围](roadmap3.md#f-远期候选承接自-roadmap-2)。
- [ ] **博客与批量发布**　先用现有文件导出入口、`djot-html-options`（或 `let` 包装与单次 `options`）和 `:url-handler`
  试做一个含子目录的静态站点。核对文章间的相对链接、图片路径、输出目录与同名文件冲突，
  用同一篇文章比较交互导出和批量生成的结果，再评估是否需要独立发布工具。

**暂缓与不内置项**：
- `djot-html.el` 保持单趟流式 HTML5 渲染，不内置目录（TOC）、事件流过滤器或页面模板引擎；DOM 级组装与后加工交给前端 JS 或下游 HTML 工具处理。
- 文内元数据（`=meta`）与文内导出选项（`=options`）暂不做，避免为预读原始块或文内覆盖破坏单趟流式契约；日后若确有单文件自包含需求再单独评估声明式原始块（不从正文执行 Lisp，不引入 Org 的 `#+KEYWORD` 语法）。
- [增量复用评估 F2](history/quality-audit-4/rebuild.md)已经完成。保留现有策略，有可复现的编辑瓶颈时再评估。
  [解析器与缓存的维护边界](architecture.md#基础模块的维护边界)继续适用。

## 第六轮规范裁决

2026-12-25 完成 [PR #1](../spec/clarifications.md#待裁决事项) 提出的四项裁决，随后再更新两条并行分支。

- [x] **脚注内的链接定义（[REF-03](../spec/clarifications.md#ref-03-脚注定义内的链接定义全局生效)）**　在 `djot.el` 放开脚注隔离，含未引用与嵌套脚注内的 `[r]: /u` 按文档顺序全局登记。
- [x] **行内 raw 格式名（[INLINE-11](../spec/clarifications.md#inline-11-行内-raw-的格式名字符集)）**　在 `djot.el` 放宽至可打印 ASCII，排除 `=`、反引号、`{`、`}` 与空白。
- [x] **图片描述与纯文本（[INLINE-07](../spec/clarifications.md#inline-07-符号的字符集与边界)）**　仅在 `djot-html.el` 的图片 `alt` 提取中保留符号原文与 `U+00A0`，标题自动 ID 与省略引用名保持不变。
- [x] **孤立题注提示（[TABLE-03](../spec/clarifications.md#table-03-孤立表格题注与多份题注取最后一份)）**　解析器与指南第 66 例不变，在 `djot-mode.el` 的 `djot-lint` 中报告孤立题注。

## 查阅记录

- [第一轮](roadmap.md) · [第二轮](roadmap2.md) · [第三轮](roadmap3.md) · [暂缓的实时排版预览](roadmap-pesudo.md)
- [五轮质量专项](history/README.md#五轮质量专项) · [形式化验证](formal-verification.md) · [变异复核](fv-mutations.md)
- [架构指南](architecture.md) · [复杂度](complexity.md) · [测试总览](../test/README.md) · [基准索引](../bench/README.md)
