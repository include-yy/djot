# 复现 14,500 例 Djot 差分基线

从仓库根目录运行。日常离线复测使用 Python 3.10+ 标准库、Emacs 30.1+ 和 Git。
基线最初使用 CPython 3.14.8 和 Emacs 32.0.50。请使用包含 `1fab2fd`、`86b0e07` 的完整检出。
浅克隆缺少这些提交时，可以先执行 `git fetch --unshallow`。

从[测试总览](../README.md)、[本目录文件清单](#文件清单)及[性能基准](../../bench/README.md)查找入口。
[三方差分与源码覆盖率](tri_diff.md)说明第三轮组合矩阵、S1 补充语料和 S4 插桩扫描。
先用以下命令验证历史基线。要检查本地修改，请再按[两种工作方式](#两种工作方式)核对工作区。

```sh
python3 test/corpus/check.py --baseline
```

### 选择 Emacs

Windows 下可以用 `python` 启动。`check.py` 按以下顺序选择可执行文件。

1. `--emacs` 指定本次运行的版本。
2. `EMACS` 环境变量指定的可执行文件。
3. `PATH` 中的 `emacs`。日常使用和 CI 都可以直接用这一项。
4. 本仓库约定的本地 Git 配置 `djot.emacs`。适合只在这个项目使用的自编译版本。

如果前三项都没有，在 PowerShell 中可以运行一次以下命令。输入可执行文件的完整路径，
不加命令行参数。该设置保存在本地 Git 配置中，不随提交或克隆传递。

```powershell
$emacs = Read-Host 'Emacs 可执行文件路径'
git config --local djot.emacs (Resolve-Path -LiteralPath $emacs).Path
python test/corpus/check.py --baseline
```

可用 `git config --local --get djot.emacs` 查看，或用 `git config --local --unset djot.emacs` 清除。
这个配置由测试脚本读取，直接在终端运行 `emacs` 仍依赖 `PATH`。

在 PowerShell 中也可以按相同优先级自动定位并核实版本，后续将示例命令开头的 `emacs` 替换为 `& $emacs`：

```powershell
$emacs = $env:EMACS
if (-not $emacs) {
    $emacs = Get-Command emacs -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
}
if (-not $emacs) { $emacs = git config --local --get djot.emacs }
if (-not $emacs) { throw '请设置 EMACS 或配置本地 djot.emacs' }
& $emacs -Q --batch --eval '(princ emacs-version)'
```

预期结果如下。Emacs 版本和消息的先后顺序可能不同。

```text
Emacs 32.0.50: both paths agree on 14500 cases
Inputs: 14500 (14494 distinct)
Matches: 11840
Differences: 2660 (2660 distinct)
Verified 1fab2fd HTML and difference IDs.
```

## 文件清单

本目录共 50 个文件，以下按主要用途各登记一次。CI 也会编译部分按需工具，并用小样本或
固定摘要检查其逻辑。完整可复现指能按给定版本和步骤重跑表中明确的检查，外部语料需先准备。
部分可复现指只能核对保留的样本或中间输出。仅保留研究结论指原实验缺少必要输入或驱动。
这三个级别描述可核对的证据，不保证不同机器得出相同耗时。

### CI 核心验证

使用仓库内置快照和主线历史，入口为[离线 CI](#持续集成)。单独运行七个 Python 测试文件用
`python -B -m unittest discover -s test/corpus`，其中隔离编译用例会启动 Emacs，无需博客缓存。

| 文件 | 可复现性 | 运行入口与核对内容 |
|---|---|---|
| [README.md](README.md) | 完整可复现 | 本页记录命令和版本边界，`python -B test/check_docs.py` 核对本地链接 |
| [generate.py](generate.py) | 完整可复现 | [语料与编号](#语料与编号)，固定顺序生成 14,500 份输入并校验摘要 |
| [check.py](check.py)、[render.el](render.el)、[reference.json.gz](reference.json.gz) | 完整可复现 | [基线与工作区](#两种工作方式)，核对两种 HTML 路径及 djot.js 冻结结果 |
| [report.py](report.py)、[report.html](report.html) | 完整可复现 | [逐例差分报告](#逐例差分报告)，CI 以 `86b0e07` 为准检查回退，模板只用于生成报告 |
| [transition.json.gz](transition.json.gz) | 部分可复现 | [历史回退](#重放历史回退)可复原两份未提交的中间输出和分类，无法从 Git 取回两版源码 |
| [test_report.py](test_report.py) | 完整可复现 | 核对回放输出、差异编号与报告文件，含 11 个历史回退 |
| [reduced-1fab2fd.json.gz](reduced-1fab2fd.json.gz)、[test_reduce.py](test_reduce.py) | 完整可复现 | [离线缩减回放](#自动缩减失败样本)，还原 2,660 份原文和最小复现 |
| [controls-1fab2fd.json.gz](controls-1fab2fd.json.gz)、[test_triage.py](test_triage.py) | 完整可复现 | [差异归因](#差异归因)，验证对照输入、见证改写和归因分类 |
| [jotdown-13f17f6.json.gz](jotdown-13f17f6.json.gz)、[test_compat.py](test_compat.py) | 完整可复现 | [三方兼容性对照](#三方兼容性对照)，验证冻结结果和 57 份边界输入 |
| [stage-one.json](stage-one.json)、[test_review.py](test_review.py) | 完整可复现 | [第一阶段复核](#第一阶段复核)，检查七组共 57,314 份输入、编号及摘要 |
| [test_matklad.py](test_matklad.py) | 完整可复现 | [博客入口](#matklad-真实文档)，校验清单、允许差异及临时目录中的单篇编译渲染 |
| [test_tri_diff.py](test_tri_diff.py) | 完整可复现 | 固定矩阵、上游样例、补充变异与短输入枚举的顺序和摘要，检查分类、差异归组、缩减、错误记录和版本差异列表 |

### 按需差分与压测工具

| 文件 | 可复现性 | 运行入口与输入 |
|---|---|---|
| [compare_rev.py](compare_rev.py)、[compare-rev.el](compare-rev.el) | 完整可复现 | [版本等价对照](#版本等价对照)，只用内置数据及拆出 HTML 模块后的 Git 版本 |
| [matklad.py](matklad.py)、[matklad.el](matklad.el)、[matklad.json](matklad.json) | 完整可复现 | [真实文档](#matklad-真实文档)，按内置清单取外部 `7ebf762` 的 211 篇原文 |
| [reference.cjs](reference.cjs) | 完整可复现 | [重新生成参考输出](#重新生成参考输出)，由 Python 驱动 Node.js，亦支持事件和缩减候选 |
| [reduce.py](reduce.py) | 完整可复现 | [缩减](#自动缩减失败样本)可离线回放，实时搜索需 djot.js `f39060e` |
| [triage.py](triage.py)、[causes.py](causes.py)、[probes.py](probes.py) | 完整可复现 | [归因和对照](#差异归因)分别使用归因规则表和局部改写探针，实时模式需 `f39060e` |
| [compat.py](compat.py)、[jotdown.rs](jotdown.rs) | 完整可复现 | [历史三方对照](#三方兼容性对照)，可由归档还原，实时模式使用 NUL 分隔的 Rust 批次 |
| [inline_stress.py](inline_stress.py)、[block_stress.py](block_stress.py)、[drafts.py](drafts.py) | 完整可复现 | [行内](#额外行内压力测试)、[块级](#块结构差分)、[残缺与编辑](#残缺输入与编辑回放)各用独立输入和旧版，需 `f39060e` |
| [review.py](review.py) | 完整可复现 | [第一阶段复核](#第一阶段复核)，用 `86b0e07` 核对已冻结结果，另需两个固定版上游仓库 |
| [tri_diff.md](tri_diff.md)、[tri_diff.py](tri_diff.py) | 完整可复现 | 三方实时比较与缩减，按同名指南准备 djot.js `e495774` 和 jotdown `13f17f6` |
| [tri_matrix.py](tri_matrix.py)、[tri_fuzz.py](tri_fuzz.py) | 完整可复现 | `python -B test/corpus/tri_matrix.py` 输出 2,358 份去重输入的计数，`--s1-fuzz` 由三方入口追加 1,500 份 |
| [tri_enum.py](tri_enum.py) | 完整可复现 | 八组小字母表的短输入穷举，共 518,776 份，由 `tri_diff.py --enum` 和 `compare_rev.py --enum` 使用。见[穷举短输入](tri_diff.md#穷举短输入) |
| [tri_render.py](tri_render.py)、[tri-render.el](tri-render.el)、[tri_render.rs](tri_render.rs) | 完整可复现 | 三方入口在临时目录构建参考实现，核对本地两条渲染路径。Rust 按 UTF-8 字节长度收发，支持 NUL |

### 历史研究原型与阶段回放

| 文件 | 可复现性 | 运行入口与适用范围 |
|---|---|---|
| [origins.py](origins.py) | 完整可复现 | [首版对照](#首版与后续实现的用例对照)，使用 `f73ec0e` 至 `7cae97c` 的主线历史 |
| [query-audit.el](query-audit.el) | 完整可复现 | [Q0](#q0-源码索引审查)，对照手写输入、冻结集与归档索引 |
| [query-nodes.el](query-nodes.el)、[query-semantics.el](query-semantics.el) | 完整可复现 | [Q1](#q1-节点遍历实验) 核对遍历，[Q2](#q2-查询语义) 核对捕获和区间 |
| [query-execute.el](query-execute.el)、[query-imenu.el](query-imenu.el) | 部分可复现 | [Q3](#q3-查询执行器)、[Q4](#q4-imenu-对照) 可重跑 ERT、固定集和博客。原实验的 133 篇本地 Org 转换稿未入库 |
| [query-font-lock.el](query-font-lock.el) | 完整可复现 | [Q5](#q5-声明式高亮) 核对着色回放及博客输入上的四种方法 |

Q0～Q5 在 `3f0859c` 的旧布局中运行。保留这些探针以核验历史结论。
两套 Rust 入口的协议不同，历史归因的固定样本和实时三方矩阵也各有独立编号，不合并。
第三轮反馈变异与 S1 的生成器不同，能复核的输入见[历史口径](tri_diff.md#历史口径)。

## 两种工作方式

| 命令 | 使用的源码 | 怎样判定成功 |
|---|---|---|
| `python3 test/corpus/check.py --baseline` | 用 `git show` 读取 `1fab2fd:djot.el`，工作区保持原样 | 校验语料、参考 HTML、Elisp 全部 HTML 和差异编号的 SHA-256 |
| `python3 test/corpus/check.py` | 工作区的 `djot.el` 和 `djot-html.el`，包括尚未提交的修改 | 校验语料、参考 HTML 以及两条 Elisp 渲染路径，报告当前一致数与差异数 |

两种方式都用 `emacs -Q --batch` 显式加载 `.el`。工作区同时读取解析器与渲染器。
对比历史提交时，`check.git_sources` 从同一提交取两份源码。拆分前的版本只载入其自带的
`djot.el`。报告与缩减工具即使遇到只有渲染器变化的版本，也会分别运行两边的代码。

脚本逐例比较
`(djot-render-html s)` 和 `(djot-render-html (djot-parse s))`（旧版为 `djot-events-to-html`），两条路径不一致时
报告样本编号并以非零状态退出。当前版本允许与 djot.js 有差异，这样可以观察修复后的变化。
历史版本还要通过输出和差异编号的精确校验，只有总数相同也会报错。

### 版本等价对照

纯重构可用 `python -B test/corpus/compare_rev.py HEAD` 比较工作区与当前提交。
对照其他提交时把 `HEAD` 换成可信的版本号。两边都须有 `djot-html.el`（从 `720d0ad` 起）。
脚本分别在临时目录严格编译两版源码。4,124 份 S1 输入与 7,449 份额外输入合计 11,573 份，
逐篇核对 Pull 与事件列表、直接 HTML 与事件渲染，再比较两版完整事件及 HTML。
成功时打印 `Events and HTML match` 与摘要。这里不启动 Node.js 或 Rust。

有差异时退出码为 1。终端给出差异输入的总数和最短的 10 例（`--show N` 调整），
附新旧 HTML，HTML 相同时改列事件。完整列表按长度排序，写入新建的
`scratch/compare-rev-*/changes.jsonl`，每行一例，含输入及新旧事件与 HTML。

改动解析器或渲染器后加 `--enum`，追加[短输入穷举](tri_diff.md#穷举短输入)，
去重后共 526,591 份，本机约 40 秒。默认输入及其摘要不受此选项影响。

## 持续集成

[工作流](../../.github/workflows/ci.yml)在 Emacs 30.1、30.2、31.1 上分别调用同一份
[离线脚本](../ci.py)，其中 31.1 带 `--full`，另跑各 FV 套件的 `*-check-full` 扩展检查。从仓库根目录运行以下命令，按失败作业选择 Emacs，
把 `--expect-version` 换成相应版本。省略该选项也可测试其他本机版本。

```sh
python3 -B test/ci.py --expect-version 30.1
```

脚本会编译工作区中的 Lisp 文件，显式加载源码和字节码分别跑 ERT。
它忽略 `DJOT_TEST_DIR` 和 `DJOT_JS`，从 [versions.json](../../spec/versions.json)
读取锁定的语法和 djot.js 测试版本。上游 HTML 数量和指南示例数量跟随清单，
指南启用严格比较。本地边界样本有独立的数量检查，新增样本时同步更新
`djot-spec-boundaries`。需要 Node.js 的实时差分另按[测试说明](../../README.md#运行测试与基准)运行。

- `Lisp style` 对四个核心模块运行 `checkdoc`，并按 Emacs 显示宽度检查全部 Lisp 文件不超过 80 列。
- `installed package` 在临时目录运行[打包脚本](../release.py)。先在未激活包的独立进程中
  验证 `(require 'djot)` 不注册 HTML 入口。加载主模式后检查两个快捷键，执行预览并核对输出。
  安装后在两个新进程中
  [验证加载顺序](../djot-package.el)。激活包时四个模块均未加载。第一条路径检查 16 个自动加载入口
  及其所属文件，先渲染、读取 Pull，再查块、路径和快照，全程不加载主模式。第二条路径直接访问
  `.dj` 和 `.djot`，检查命令、Imenu、Font Lock、Outline 折叠、标题锚点跳转、标题升降级和引用检查。
  CI 只保留日志中的摘要，临时安装包随测试清理。
  如需保留 tar，单独运行 `python3 -B test/release.py --output scratch/package-check`，选择未使用的目录。
- `check.py --baseline` 核对 `1fab2fd` 的历史输出和差异编号。
- `djot-test-source-batch` 对三份指南和同一批 14,500 份输入开关源码记录，比较事件和 HTML，
  逐块检查区间和父子边界，并核对公开快照和缓冲区没有附带私有文本属性。
  该步骤使用本轮输出目录的 `sources.json`，复现命令见 `ci.log` 的 `source paths` 项。
- `report.py --previous 86b0e07 --fail-on-regression --output scratch/verify` 对比第一阶段验收版本和工作区。
  两边都使用固定的 14,500 份输入和相同的 djot.js 参考输出。原先匹配的 14,021 例中，
  任一例变为不匹配都会导致失败，即使其他例子同时修好。原有 479 项差异本身不阻塞 CI。
  `remaining_changed` 单列两版都与参考不同、但输出有变化的数量。

本地默认输出到新建的 `scratch/ci-…/`，也可以用 `--output` 指定尚不存在的目录。
GitHub 的 `djot-ci-30.1`、`djot-ci-30.2` 和 `djot-ci-31.1` 附件保留 14 天。先看 `ci.log` 的失败步骤、
执行参数和 ERT 回溯。报告生成后，即使有回退也会写出 `report/regressions.jsonl`，
日志列出前 20 个编号。解压后可在 `report/index.html` 按编号核对输入和三份输出。
如果渲染本身中断，报告可能尚未生成，应先看日志中的错误。用同一提交和同一 Emacs 版本复测。

### 源码路径编辑回放

离线 CI 在 `source paths` 步骤还会运行 `djot-test-source-edits`。只复查这部分时，
从仓库根目录显式加载源码即可。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./test/djot-tests.el -f djot-test-source-edits
```

[回放入口](../djot-tests.el)枚举 13 段文本的每个字符边界，插入普通文字、定界符、换行和围栏，
再删除，另逐字符删除和恢复原文，共 3,824 次编辑。第二组用固定种子 1729 生成 8,439 次编辑，
在修改之间穿插事件和源码路径查询。先逐次检查，再重放同一序列，分 2,800 批读取失效范围。

每次检查在独立缓冲区从头建索引，逐字符比较完整路径，包括分隔行和文末位置。
同时把事件与全量解析对照，检查之前保存的快照。对[失效范围](../../docs/architecture.md#编辑后需要重新着色的范围)
外的每个字符，核对原文、所有外层容器及开闭标记位置，后缀仅允许整体平移。局部编辑定义列表项时，
横跨失效区域的列表、列表项和定义保留起点，末尾按长度差移动。若末段尾部空白改变，列表项与定义
止于最后一个非空白字符之后。另将分项查询的结果逐字符与未拆分的原列表对照。
这里验证源码位置，实际显示的 face 由 Font Lock 测试核对。

### 标题升降级

[大纲与折叠测试](../djot-mode-outline-tests.el)检查标题和子树的升降级、相邻标题防合并、一次撤销、
只读位置回滚，以及 Imenu 和 Outline 的更新。可单独运行以下命令。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-mode-outline-tests.el \
  --eval '(ert-run-tests-batch-and-exit "djot-mode-test-heading")'
```

真实文章抽查在临时缓冲区内进行。对每份含标题的原文分别降低首个标题、降低首棵子树，
若有二级或更深的标题，再提升第一棵符合条件的子树。每次按原始级别计算预期范围，逐项检查标题文字、
级别和 Outline 位置。全量解析事件去掉 `section` 边界和 `heading` 的级别后应保持一致。
每次编辑后用一次撤销核对完整原文。输入准备见[博客缓存](#matklad-真实文档)。

### 链接与脚注导航

[导航与 Lint 测试](../djot-mode-nav-tests.el)覆盖同名定义、嵌套脚注、带格式的隐式引用、标题 ID、
围栏和未完成的输入。在独立的 xref 历史中连续跳转，修改前文后逐次返回。相对路径用临时目录里的
Djot 文件验证，测试结束即清理。外部链接由测试函数接收，不启动浏览器。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-mode-nav-tests.el \
  --eval '(ert-run-tests-batch-and-exit "djot-mode-test-link")'
```

另做整批对照时，使用 [Q0](#q0-源码索引审查) 的固定语料和博客输入。按[导航读取顺序](../../docs/architecture.md#链接与脚注导航)
解析一次，在行内回调中对每个链接和图片调用 `djot--navigation-target`。定义位置按登记的坐标
换回链接表中的 URL，保留缺失目标的 `nil`。按原顺序与 `djot-parse` 中的 `:href`、`:src` 逐项比较。
这项检查核对目标值，定义跳转位置由手写用例另行验证。

### 按需检查引用

[引用检查测试](../djot-mode-nav-tests.el#L292)覆盖前向引用、覆盖定义、带格式的隐式标签、空目标、
嵌套和未引用的脚注、标题 ID、属性覆盖与围栏。交互测试从缩窄缓冲区打开报告，跳回原文再返回，
修改正文后拒绝旧坐标，重查后核对位置和问题清除。200 处错误的样例只创建一次私有解析器。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-mode-nav-tests.el \
  --eval '(ert-run-tests-batch-and-exit "djot-mode-test-lint")'
```

整批复核使用 [Q0](#q0-源码索引审查) 的 JSON 输入，逐份插入临时缓冲区，调用 `djot--lint-collect`。
检查结果按起点排序，每个范围非空且起始字符为 `[` 或 `!`。将缺失链接和图片定义的合计数与
`djot-parse` 中 `:href` 或 `:src` 为 `nil` 的对应开始事件数逐篇比较，空字符串不计入。
此计数对照只适用于没有未引用脚注内额外缺失链接的输入，未引用脚注的行为由手写用例检查。

### Q0 源码索引审查

**Q0～Q5 的命令都在 `3f0859c` 的独立检出中运行。** 此版已有 Outline，HTML 仍在 `djot.el` 内。
这些探针访问旧缓存变量 `djot--edit-blocks`、`djot--edit-paths`、`djot--edit-context`
和旧标题读取器 `djot--block-heading`。当前主线已调整这些内部接口，勿混用新旧代码。
原始报告的测量版本各见文中记录。运行时的选择见[结构查询的边界](../../docs/architecture.md#结构查询的边界)。

在主线仓库根目录执行以下一次性准备，目标目录须尚不存在。从 Q0 到 Q5 都使用新检出的根目录。
复测博客时，另在该检出内按[博客缓存](#matklad-真实文档)准备 `scratch/matklad.git`。

[离线探针](query-audit.el)对照顶层块、内部区间、事件和选定位置的公开路径，详见
[结果与反例](../../docs/history/query/query-index.md)。在根目录运行，选择尚未使用的输出目录。

```sh
git clone --no-local --no-tags . ../djot-query-history
cd ../djot-query-history
git checkout --detach 3f0859c
python -B -c "from pathlib import Path; Path('scratch/q0').mkdir(parents=True)"
python -B test/corpus/generate.py scratch/q0/input.json
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/corpus/query-audit.el -f djot-query-audit \
  scratch/q0/input.json scratch/q0/result.txt
git diff --no-index -- docs/history/query-audit.txt scratch/q0/result.txt
```

旧路径的预期输出与主线[归档结果](../../docs/history/query/query-audit.txt)内容相同。
第一个参数是按顺序排列的 JSON 字符串数组，第二个是新输出文件。探针只对内置的手写样例打印全文，
输入文件中的文档只输出汇总。每次先按顶层类型筛选，再展开候选容器，最后与全文定位的标题起点列表比较。
`keys` 为三个阶段的累计块内索引数，`missing` 为没有内部根行的定位单元数。
`blocks` 统计顶层条目，`roots` 和 `descendants` 分别统计定位单元的根行与后代行，
`open` 和 `close` 统计有相应标记的行。事件列按开始事件的类型和独立事件的名字计数，不重复计结束事件。

复核 [matklad 文章](#matklad-真实文档)时，先准备固定版本的博客缓存。
在 Python 中从 `test/corpus` 导入 `matklad`，使用 `matklad.documents` 返回值中按原顺序排列的正文作为输入数组。
这组输入的汇总数字见审查报告，勿将全文加入仓库。

### Q1 节点遍历实验

[节点探针](query-nodes.el)只在实验进程加载，不随包安装。先加载 Q0 的手写样例，再跑 6 个 ERT。
在仓库根目录执行，整批遍历使用[上一步](#q0-源码索引审查)生成的 JSON 输入。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/corpus/query-audit.el -l ./test/corpus/query-nodes.el \
  -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/corpus/query-audit.el -l ./test/corpus/query-nodes.el \
  -f djot-q1-check scratch/q0/input.json
```

复测字节码时先严格编译上面四份文件，把加载参数的 `.el` 换成 `.elc`。
整批入口比较父子、双向兄弟遍历与独立缓冲区的直接枚举，输出文档数和逻辑节点数。
计数去掉虚拟文档根，每个顶层块只计一次。有效期、坐标及限制见[设计记录](../../docs/history/query/query-nodes.md)。

### Q2 查询语义

[实验约定](../../docs/history/query/query-semantics.md)中的查询只用于离线对照。
[测试文件](query-semantics.el)复用 Q0 的原始样例和 Q1 的遍历，另有独立的逐字符路径参照。
在根目录依次加载三个探针。第一条命令执行 Q1 和 Q2 的 ERT，第二条单独枚举所有区间。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/corpus/query-audit.el -l ./test/corpus/query-nodes.el \
  -l ./test/corpus/query-semantics.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . -l ./djot.el -l ./djot-incremental.el \
  -l ./test/corpus/query-audit.el -l ./test/corpus/query-nodes.el \
  -l ./test/corpus/query-semantics.el -f djot-q2-check-ranges
```

复测字节码时先严格编译上述五个文件，再将加载参数的 `.el` 换成 `.elc`。
`djot-q2--cases` 每项含用例名、原文或 Q0 样例键、查询、范围和预期捕获序列。
`djot-q2--invalid` 保存查询错误用例。执行器共用这两张表，无须重写期望结果。

### Q3 查询执行器

[执行器](query-execute.el)与[专用遍历基准](../../bench/bench-query.el)均为离线实验。
先按 [Q0](#q0-源码索引审查) 生成 `scratch/q0/input.json`。以下命令在仓库根目录用 Bash 运行。
要复核源码 ERT，把循环中的 `$file.elc` 改为 `$file.el`。性能数据使用字节码。

```bash
files=(djot djot-incremental test/corpus/query-{audit,nodes,semantics,execute}
       bench/bench-{scaling,query})
emacs -Q --batch -L . --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile "${files[@]/%/.el}"
loads=()
for file in "${files[@]}"; do loads+=(-l "./$file.elc"); done
emacs -Q --batch -L . "${loads[@]}" -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . "${loads[@]}" -f djot-q3-check-ranges \
  -f djot-q3-check scratch/q0/input.json
emacs -Q --batch -L . "${loads[@]}" -f djot-bq-run
```

最后一条默认只测合成输入。复测真实文章时，先准备 [matklad 缓存](#matklad-真实文档)，
再从固定提交取出与编辑基准相同的文章。下列命令还会按清单顺序生成整批查询输入。

```bash
python -B - <<'PY'
import json, sys
from pathlib import Path
sys.path.insert(0, "test/corpus")
import matklad as m
docs = m.documents(m.CACHE, json.loads(m.MANIFEST.read_bytes()))
Path("scratch/q0/blog.json").write_bytes(m.check.compact(list(docs.values())))
article = docs["content/posts/2020-09-20-why-not-rust.dj"]
Path("scratch/q0/why.dj").write_bytes(article.encode())
PY
emacs -Q --batch -L . "${loads[@]}" -f djot-q3-check scratch/q0/blog.json
DJOT_COPY_ARTICLE=scratch/q0/why.dj emacs -Q --batch -L . "${loads[@]}" -f djot-bq-run
```

两种输出都按捕获名、类型和绝对半开坐标核对。基准中 `new_keys` 是本次查询增加的定位单元数，
三种方法和各缓存状态的定义见[结果与限制](../../docs/history/query/query-execution.md)。

### Q4 Imenu 对照

[大纲与折叠测试](../djot-mode-outline-tests.el)随普通 ERT 运行，覆盖父标题、跳级、重名、空标题、
多行属性与续行、关闭自动重扫后的真实跳转、缩窄和关闭增量缓存。
[Outline 用例](../djot-mode-outline-tests.el#L136)另查双向搜索、折叠与展开、围栏编辑以及切换主模式。
[查询对照](query-imenu.el)单独运行。沿用 [Q3](#q3-查询执行器) 准备的 JSON 输入和 Bash 数组。

```bash
emacs -Q --batch -L . --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile djot-mode.el test/corpus/query-imenu.el
q4=("${loads[@]}" -l ./djot-mode.elc -l ./test/corpus/query-imenu.elc)
emacs -Q --batch -L . "${q4[@]}" -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . "${q4[@]}" -f djot-q4-check scratch/q0/input.json
emacs -Q --batch -L . "${q4[@]}" -f djot-q4-check scratch/q0/blog.json
```

专用遍历只读顶层标题。对照组用 `(document heading)` 选块，再取公开路径的 `:open` 检查
级别与跳转位置。两边共用标题续行读取器。把目录中的跳转项按先序展开，用独立全量解析的
`section` 事件检查层级、顺序和数目。再用新缓冲区在原文前加一个普通段落，建目录后在段落内插入
两个汉字，重复核对。两轮都调用 `outline-map-region`，把匹配的标题级别和首个 `#` 的位置与
Imenu 的输入逐项对照。分开缓冲区可避免对照组已打开的标题索引影响惰性检查。

固定语料 14,500 份没有顶层标题，检查空目录。211 篇博客有 772 个顶层标题，
本地 133 份 Org 转换样本有 2,209 个。另有 13 个容器内标题不参与章节分组。
两版字节码分别复核原文和编辑后的全部输入。仅使用 Imenu 时均未打开块内定位单元。

### Q5 声明式高亮

[高亮探针](query-font-lock.el)只在批处理进程中临时替换着色函数。每次在独立缓冲区从头着色时恢复主线画法，
让编辑回放能发现两种画法的差异。以下 Bash 命令从仓库根目录运行，使用同一个 Emacs 编译和加载字节码。

```bash
files=(djot djot-incremental djot-mode test/djot-{tests,mode-tests}
       test/corpus/query-{audit,nodes,semantics,execute,font-lock}
       test/corpus/matklad bench/bench-{scaling,copies,repaint,query-font-lock})
emacs -Q --batch -L . --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile "${files[@]/%/.el}"
q5=(emacs -Q --batch -L . --eval '(setq native-comp-jit-compilation nil)')
for file in "${files[@]}"; do q5+=(-l "./$file.elc"); done
"${q5[@]}" --eval '(ert-run-tests-batch-and-exit "^djot-q5")'
"${q5[@]}" -f djot-q5-replay
```

有[固定博客缓存](#matklad-真实文档)时可复查分区着色、编辑和[局部及全文基准](../../bench/bench-query-font-lock.el)。
以下命令沿用上面的数组。选择空目录保留本次结果。每个版本独立运行。

```bash
export Q5_DIR=scratch/q5-run
python -B - <<'PY'
import json, os, sys
from pathlib import Path
sys.path.insert(0, "test/corpus")
import matklad as m
dest = Path(os.environ["Q5_DIR"])
dest.mkdir(parents=True)
docs = m.documents(m.CACHE, json.loads(m.MANIFEST.read_bytes()))
(dest / "blog.json").write_bytes(m.check.compact(list(docs.items())))
(dest / "why.dj").write_bytes(docs["content/posts/2020-09-20-why-not-rust.dj"].encode())
PY
DJOT_COPY_ARTICLE="$Q5_DIR/why.dj" "${q5[@]}" -f djot-q5-bench > "$Q5_DIR/paint.csv"
for method in direct capture closure table; do
  "${q5[@]}" --eval "(djot-q5--run '$method #'djot-matklad-check)" \
    "$Q5_DIR/blog.json" "$Q5_DIR/$method.json" bench
done
```

`direct` 是主线，`capture` 共享回调，`closure` 为每个候选行创建闭包，`table` 预先查好样式。
博客命令输出 HTML 到本地文件，计时报告写到终端。方法和取舍见[实验记录](../../docs/history/query/query-font-lock.md)。

### Font Lock 着色回放

以下命令回到当前主线仓库根目录。离线 CI 的 `Font Lock` 步骤用字节码运行[主模式回放](../djot-mode-font-lock-tests.el)。
在 12 段输入的每个字符边界插入文字、星号、反引号、换行、空行或围栏，再删除。
普通 Font Lock 和 JIT Lock 各验证 2,760 次修改。每次只对编辑点附近调用
`font-lock-ensure`，然后逐字符比较当前缓冲区和独立缓冲区从头着色的 `face`。
另有 ERT 覆盖从跨行标记中间开始、反向分区、修改围栏后先显示远处标题和切换模式。

```sh
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./djot-incremental.el \
  -l ./djot-mode.el -l ./test/djot-mode-tests.el \
  -l ./test/djot-mode-font-lock-tests.el -f djot-mode-test-font-lock-replay
```

## matklad 真实文档

这组测试覆盖 [matklad 博客的固定提交](https://github.com/matklad/matklad.github.io/tree/7ebf762dee4baa9cffd506495021c998fc29a02b)
中的 207 篇文章和 4 个独立页面。只读取 `content/` 下的 `.dj`，共 1,854,986 字节。
根目录空的 `bugs.dj` 不属于网站正文。作者的[说明](https://github.com/matklad/matklad.github.io/blob/7ebf762dee4baa9cffd506495021c998fc29a02b/content/about.dj#L8)
明确提到代码样例的许可。本仓库只保存[版本与摘要](matklad.json)，不随包分发文章或渲染后的 HTML。

从仓库根目录运行。第一次显式下载到本地忽略目录，之后可离线复测。

```sh
python3 -B test/corpus/matklad.py --fetch
python3 -B test/corpus/matklad.py
python3 -B test/corpus/matklad.py --bench
```

- [驱动脚本](matklad.py)默认读 `scratch/matklad.git`。也可以用 `--repo PATH` 指向已有的普通或裸仓库。
  按提交读取，忽略工作区修改。先检查路径集合，再核对按路径排序的「路径到 UTF-8 原文」对象经
  `check.compact` 编码后的 SHA-256。不运行上游构建脚本。
- `--emacs PATH` 选择 Emacs。脚本在临时目录按 `djot`、`djot-html`、`djot-incremental`、
  `djot-mode` 的顺序严格编译和加载四个模块，再加载测试及基准。无需设置 `EMACSLOADPATH`。
  [Emacs 端](matklad.el)对照全量事件、Pull 和直接渲染，检查记录源码位置前后的输出和块边界，
  每 197 字符从后往前着色，再在每篇正文中点插入一个汉字，比较快照、全量事件和逐字符 face。
- 每篇的参考值为默认 HTML 片段的 UTF-8 字节摘要。`--js PATH` 可用本地 djot.js 0.3.2
  和 Node.js 重新验证全部参考值。博客的[自定义渲染器](https://github.com/matklad/matklad.github.io/blob/7ebf762dee4baa9cffd506495021c998fc29a02b/src/djot.ts)
  会加日期、标题链接和代码着色，因此不直接对照网页。
- `--bench` 额外测量《Why Not Rust?》第 3 行普通段落和第 82 行定义列表中的一次输入。
  分步计数与整次输入独立测量，详见[位置标记与分配量](../../docs/history/editing/source-allocation.md)。
  默认 CI 严格编译测试入口，使用内置样文复核隔离编译和渲染，并检查清单与差异判定。
  只有显式运行本脚本才检查外部文章。

### 已知的列表差异

[Basic Things](https://github.com/matklad/matklad.github.io/blob/7ebf762dee4baa9cffd506495021c998fc29a02b/content/posts/2024-03-22-basic-things.dj#L36-L42)
中两处空行分隔的字母列表曾在 `c)` 前断开。可用以下短例复核。

```djot
b) x

c) y
```

旧版把 `c)` 当成罗马数字 100。当前实现延续字母列表，与 djot.js 0.3.2 和 jotdown
`13f17f6` 一致，见[列表类型的歧义规则](../../spec/djot/doc/syntax.md#list)。
当前预期为 `Matched 211/211 HTML fragments`。清单仍接受该文的旧摘要，若退回此值会报告
210/211 与差异路径。其他差异均以非零状态退出。

## 逐例差分报告

[report.py](report.py) 比较前一版与工作区的解析及渲染结果，两者共用固定的 djot.js
参考输出。脚本分别取各版的 `djot.el` 和当时已存在的 `djot-html.el`，也支持拆分 HTML 前的单文件版本。
在仓库根目录运行，Windows 下可将 `python3` 换成 `python`。
使用新的输出目录，避免覆盖以前的证据。生成的报告放在 Git 忽略的 `scratch/` 中。

```sh
# 比较已提交版本与工作区。省略 --previous 时使用 1fab2fd。
python3 test/corpus/report.py --previous HEAD --output scratch/reports/review

# 上一次工作区没有提交时，直接复用报告里的 actual。
python3 test/corpus/report.py --previous-report scratch/reports/review --output scratch/reports/next
```

`--previous` 接受能解析到提交的分支、标签、提交号或 `HEAD~1` 等表达式。
只选择可信版本，脚本会执行其中的源码。脚本以源码字节为准，保存完整提交号
和源码 SHA-256。两份源码完全一致时只渲染一次。工作区即使有未提交的修改也会被纳入。
`--previous-report` 会校验语料、参考版本、每行的编号与输入、参考 HTML 以及整批当前
输出摘要。它与 `--previous`、`--replay` 互斥。

打开 `index.html` 可离线查看全部样本。按分类筛选，输入编号直接定位（如 `#3131`），
输入其他文字搜索当前分类中的源码和三份 HTML。勾选“只看前后输出有变化的样本”可检查
仍未对齐但行为改变的输入。页面按文本显示 HTML，不执行样本内容。高亮取首个至末个差异，
精确比较仍保留每个字符，包括最后的换行。

每个编号只属于以下一类。这里的“一致”专指 HTML 与冻结参考逐字一致。

| `status` | 前一版 | 当前版 | 独立文件 |
|---|---|---|---|
| `matched` | 一致 | 一致 | 仅在全量文件中 |
| `corrected` | 有差异 | 一致 | `corrected.jsonl` |
| `regressions` | 一致 | 有差异 | `regressions.jsonl` |
| `remaining` | 有差异 | 有差异 | `remaining.jsonl` |

`cases.jsonl` 按原始编号保存全量数据。每行包含 `case`（从 1 开始）、`source`、
`reference`、`before`、`actual`、`status` 和 `changed`。`changed` 只比较前后两版。
空分类对应空文件。`summary.json` 保存版本、校验摘要、分类计数及 `remaining_changed`。
当前与参考有差异的总数等于 `regressions + remaining`，后续缩减时两类都要保留。
例如，查询某次报告的第 3131 例可用以下 PowerShell 命令。

```powershell
Get-Content scratch/reports/review/cases.jsonl -Encoding utf8 -TotalCount 3131 |
    Select-Object -Last 1 | ConvertFrom-Json
```

默认成功生成报告后退出码为 0。加上 `--fail-on-regression` 时，只要有回退就会在
写完报告后退出 2，即使总体一致数增加。不要用净增量替代逐例检查。

### 重放历史回退

```sh
python3 test/corpus/report.py --replay --output scratch/reports/history
python3 test/corpus/report.py --previous-report scratch/reports/history --output scratch/reports/fixes
python3 test/corpus/test_report.py
```

`--replay` 使用两份提交前的中间输出，无需 Emacs 或旧工作区。这两次运行没有独立的
Git 提交。它们各自的源码 SHA-256 和输出摘要随报告保存。`transition.json.gz` 是从两次
运行的原始输出按编号提取的紧凑 JSON，每条为 `[编号, 修改前 HTML, 修改后 HTML]`。
仅保留至少一版不同于参考的 3,516 行，其他 10,984 行两版均取冻结参考值。
测试会校验还原后的完整输出摘要、分类和已保存的 11 份原始输入。

历史回放从 10,995 例一致变为 11,507 例一致。新增一致 523 例，回退 11 例，
两版都不同于参考的有 2,982 例，其中 222 例的输出发生变化。以这次回放的结果为前一版，
再对比 `1fab2fd` 的解析器，可见新增一致 333 例，回退 0 例，仍有差异 2,660 例。
后续工作区的结果可能变化。

## 自动缩减失败样本

[reduce.py](reduce.py) 沿用逐例报告的输入编号和分类。先用下面的命令离线还原已保存的
结果，再打开输出目录中的 `index.html`。这一步只依赖 Python 标准库，不运行解析器。
输出目录要选新路径。

```sh
python3 test/corpus/reduce.py --replay --output scratch/reports/minima
```

页面可以在原始输入和缩减复现之间切换，三份 HTML 会一起切换。输入 `#11358` 可直接
定位一个链接目标回退。搜索 `[]([^])` 可找到缩成这一输入的三个回退样本。
编号始终对应完整语料，结果不会因为缩减后内容相同而合并。

### 重新运行缩减

原始快照只有已知输入的 HTML。每次删字符都会产生新输入，因此实时缩减需要 Node.js
和[固定版本的本地 CommonJS 构建](#重新生成参考输出)。可用 `DJOT_JS` 环境变量代替
`--djot-js`。Emacs 定位顺序与 `check.py` 相同。只指定可信的 Git 提交和本地构建。

```sh
# 在历史版本复验 13 个回退。也可将 --regressions-only 换成 --case 11358 --case 12869。
python3 test/corpus/reduce.py --previous ea18f35 --djot-js ../djot-js-reference/lib \
  --regressions-only --output scratch/reports/regression-minima

# 缩减当前工作区相对 djot.js 的全部差异，用 ea18f35 区分回退与持续差异。
python3 test/corpus/reduce.py --previous ea18f35 --djot-js ../djot-js-reference/lib \
  --output scratch/reports/all-minima
```

省略 `--previous` 时沿用 `1fab2fd`。要复现这次归档，请在 `e169d99` 的独立检出中执行
以上命令，该版已包含缩减脚本，`djot.el` 与 `1fab2fd` 相同。显式选择 `ea18f35` 作为旧版。
命令会在生成任何候选前
用实时 djot.js 渲染 14,500 份原文，校验整批参考输出的摘要。即使指定 `--case`，
也会先验证基线并重新计算原始差异。

### 接受一次删除的条件

1. 当前输出仍与参考不同，且保留**首处可观察差异**的方向和类型。按 HTML 标签和
   文本字符比较，标签相同时区分属性缺失、多出、值不同或格式差异。例如
   `<a> -> '['` 表示参考在此输出链接标签，当前版输出字面左方括号。
2. 回退样本仍须满足旧版与参考一致，持续差异样本则要求旧版仍与参考不同。
   不接受仅靠参考解析器抛错得到的候选。
3. 从约半个输入长度开始尝试按块删除，失败时把块长减半，直至逐字符尝试。
   候选按 Unicode 码点删除，跨样本共享已计算的结果。最终重启独立进程，用 Elisp 源码
   和实时 djot.js 重新渲染每个结果及其所有单字符删除版本，同时核对 Elisp 两条渲染路径。

这里的最小性是指**再删任意一个字符都无法同时满足上述条件**。多字符组合删除仍可能得到
更短的输入。可观察差异相同也不能证明根因相同，归类时要对照原始上下文。

### 输出与历史证据

- `reduced.jsonl` 每行保留原始报告字段、`signature` 和 `minimal`。后者包括缩减后的
  `source`、`reference`、`before`、`actual` 和 `changed`。`regressions.jsonl` 与
  `remaining.jsonl` 分别列出两类样本。
- `reference-errors.jsonl` 单列 djot.js 拒绝的候选和错误消息。`summary.json` 记录
  输入与版本摘要、分类、字符总数、不同复现数、异常候选数。
- `archive.json.gz` 省去能从语料与固定参考恢复的字段。仓库内的
  [reduced-1fab2fd.json.gz](reduced-1fab2fd.json.gz) 来自上述全量命令，`--replay`
  验证摘要后恢复报告。CI 通过单测发现机制执行 `test_reduce.py` 检查算法与归档，
  不在每次提交时重新搜索所有候选。

本次归档覆盖 13 个回退和 2,647 个持续差异。2,660 份原文共 205,796 个字符，
缩减后为 27,664 个字符，共 1,152 份不同复现。搜索中有 10 份候选触发参考实现异常，
最终复现及其单字符复验均未触发这些异常。

## 差异归因

[1.5 分析记录](../../docs/triage.md)列出了 18 类候选机制、代表编号和待查样本。
[triage.py](triage.py) 固定分析 `1fab2fd` 这批缩减结果。离线回放只需 Python 标准库。

```sh
python3 test/corpus/triage.py --output scratch/reports/causes
python3 test/corpus/test_triage.py
```

打开 `index.html`。先按原文归因筛选，再看短例是否也得到同一解释。切换原文和短例时，
“查看对照输入”显示对应的局部改写，以及改写后两边共同保留的输出。
按编号定位 `#92` 并点击“相同短例”，可查看缩成 `[[]][]` 的 105 份原文。
按“回退”查看 13 例，或筛选“尚未解释”检查证据不足及多因竞争的情形。

| 文件 | 用途 |
|---|---|
| `families.json` | 每类原文数、代表例、候选机制、实现入口、原始编号和回退编号 |
| `cases.jsonl` | 逐例保留原文、缩减、三份 HTML、两次归因及对照输入 |
| `clusters.jsonl` | 按短例精确去重，以其 UTF-8 SHA-256 前 16 位标识分组，保留所有原始编号和原文归因分布 |
| `unresolved.jsonl`、`regressions.jsonl` | 证据不足的原文和早期回退的独立视图 |
| `summary.json`、`controls.json.gz` | 统计与版本摘要、可重放的对照实验记录 |

原文和短例独立判断。`analysis.cause` 为归因键，`unresolved` 表示待查。
`witnesses` 中 `edits` 的每项是 `[起点, 终点, 替换文字]`，使用未修改输入的
Unicode 码点位置，从 0 开始，终点不含在内。`preserved` 指向改写后两边共同保留的
HTML 字段。`agreement` 区分同类、异类、仅原文有结论和原文未解释四种状态。
一份短例能出现在多个原文类别中，不能把各组的短例数相加当作总数。

### 复核对照实验

要重新执行对照，需要含 `1fab2fd` 的 Git 历史、Emacs、Node.js 及下文的参考构建。
命令读取指定历史源码，工作区对解析器的修改不会混入本次分析。请使用新的输出目录。

```sh
python3 test/corpus/triage.py --live ../djot-js-reference/lib --output scratch/reports/causes-live
```

程序先核对参考实现对 14,500 例生成的完整 HTML 摘要，然后核对原文和短例。
[probes.py](probes.py) 利用 djot.js 的事件区间提出局部对照，实际渲染结果决定是否接受。
固定语料仅含基本多文种平面字符。实时模式遇到平面外字符会停止，避免把 JS 的 UTF-16
偏移误当作 Python 码点位置。

与离线报告的 `controls_sha256` 比较即可确认实验是否重现。摘要针对解压后的数据。
[归档](controls-1fab2fd.json.gz)绑定 1.4 快照和按字典序排列的输入摘要，
每份输入记录规则、改写区间和比较结论。离线模式校验摘要并重新计算分组。
如果改动规则，先在独立目录比较报告，再审查是否更新归档和测试。

## 三方兼容性对照

[兼容策略](../../docs/compatibility.md)逐类解释判定依据。以下两条命令仅用 Python 标准库，
既可以看一例，也可以导出到新目录。编号沿用原语料，只接受基线有差异的编号。

```sh
python3 test/corpus/compat.py --case 92
python3 test/corpus/compat.py --output scratch/reports/compat
```

`cases.jsonl` 保留归因、旧版、原文及 `minimal` 短例。`actual`、`reference`、`jotdown`
分别是 `1fab2fd`、djot.js 和 jotdown 的完整 HTML。`match` 指 jotdown 与哪一方
逐字相同，`neither` 表示双方都不相同。`boundaries.jsonl` 另列 57 个针对性输入，
包括已有行为的反例，不加入原文统计。`--case` 的 JSON 可从标准输出读取，摘要写入标准错误。

实时复核需 Git、Emacs、下文的 djot.js 构建、rustc 和本机链接器。这里使用 rustc 1.93.0。
如果已有包含该提交的 jotdown 仓库，可以跳过克隆。

```sh
git clone https://github.com/hellux/jotdown.git ../jotdown-reference
python3 test/corpus/compat.py --jotdown ../jotdown-reference --djot-js ../djot-js-reference/lib --output scratch/reports/compat-live
```

[脚本](compat.py)从 Git 读取历史 Elisp 和 jotdown `13f17f6db0b259c274781ce6b1b1c20d2a5000a3`
的 `src/`，在临时目录直接编译启用 `html` 的库和[批处理入口](jotdown.rs)。输入不含 NUL，
用该字符分隔，保留换行与末尾空格。无需切换分支、下载 Cargo 依赖或安装 jotdown 命令。

[归档](jotdown-13f17f6.json.gz)按去重的原文和短例排序，随后追加 `BOUNDARIES` 的输入，
保存输入摘要、jotdown 的完整输出和新增边界例的另两份输出。其余两份历史输出复用缩减归档。
实时模式逐项核对历史输出，并用解压后 JSON 的 SHA-256 验证三方结果，不覆盖存档。
要验证工作区中的修复，请另跑 `check.py` 和逐例差分。

## 额外行内压力测试

[inline_stress.py](inline_stress.py) 使用与前文相同的 Emacs 和 djot.js 构建。
三个集合独立编号，不改变 14,500 份基线输入。输出路径应为新文件。

```sh
python3 test/corpus/inline_stress.py --djot-js ../djot-js-reference/lib --output scratch/reports/inline-extra.jsonl
```

- `mixed` 用种子 1717 组合 12,000 份输入，覆盖残缺属性、注释、标签和引号。
- `runs` 穷举四种普通定界符各 1 至 10 个左右标记、六种中间内容和四种后缀，共 9,600 份。
- `destinations` 用种子 1919 组合 7,000 份链接和图片，覆盖嵌套标签、未完成目标、转义和脚注形片段。
  该组单独校验输入和参考输出，保留前两组原有的摘要和顺序。

脚本校验输入和参考输出摘要，再分别加载历史版本和工作区源码，检查两条渲染路径。
默认历史版本为 `1fab2fd`。在上述命令中增加 `--previous 0aa2630`，即可对照完成 1.7 时的解析器。用 `--previous 158c831` 对照 1.8。
每组统计新增一致和回退。JSONL 只列从与 djot.js 相同变成不同的输入，`case` 从 1 开始，
`reference` 也是旧版本的输出。空文件表示没有新增回退，未必全部相同。

## 块结构差分

[block_stress.py](block_stress.py) 用独立种子 111 将段落、列表、引用、定义、围栏、表格和题注组合为
3,500 份文档。保留重复项和行尾，用 SHA-256 核对输入及 djot.js 输出。默认旧版为 `bebc000`，
可用 `--previous REV` 更换。输出文件必须是新路径。
块级、残缺输入和实时缩减脚本对旧版只取 `djot.el`，遇到拆分版会补用工作区的 `djot-html.el`。
复核这些实验时用各自指定的旧单文件版本。比较两个拆分版请用[逐例差分报告](#逐例差分报告)
或[版本等价对照](#版本等价对照)。

```sh
python3 test/corpus/block_stress.py --djot-js ../djot-js-reference/lib --output scratch/reports/blocks.jsonl
```

报告逐行保留 `case`、`source`、`before`、`actual`、`reference`、`status` 和 `changed`。
状态语义同[逐例差分报告](#逐例差分报告)。出现新增回退时脚本在写出报告后返回非零状态。
本组独立编号，不改变固定语料和额外行内集合。

增加 `--jotdown ../jotdown-reference` 会按[三方对照](#三方兼容性对照)的要求从固定提交提取
`tests/html-ut/ut/*.test`，检查 Rust 实现自身的 52 例，再分别核对 Elisp 与 JS 的差异清单。
这一步需要 rustc 和链接器。解释见[块结构复核](../../docs/compatibility.md#块结构复核)。

## 首版与后续实现的用例对照

[origins.py](origins.py) 只比较历史版本。它记录首版 ERT 实际传入的字符串，
再用仓库锁定的 311 个 djot.js HTML 用例和 74 个指南示例复测。默认比较 `f73ec0e` 和
`7cae97c`，不改变工作区。`--history` 按主线顺序运行期间改动过 `djot.el` 的 69 个版本。
`--jotdown` 从本地仓库提取 `13f17f6` 自带的 52 个 HTML 用例，无需 Rust 编译器。

```sh
python3 -B spec/snapshot.py
python3 -B test/corpus/origins.py
python3 -B test/corpus/origins.py --history --jotdown ../jotdown-reference
```

输出中的 `js/` 使用输入起始行号，`guide#` 使用指南编号，`jotdown/` 使用文件内样例编号。
列出相同的输入只能帮助查找线索，不能确认来源。旧版本与样例的差异不计为 CI 回退。
结果和证据边界见[设计决策记录](../../docs/history/origins/decisions.md#跨版本复测)。

## 残缺输入与编辑回放

[drafts.py](drafts.py) 需要 Git 历史、Emacs 和下文的 djot.js 构建。用新的输出文件运行。

```sh
python3 test/corpus/drafts.py --djot-js ../djot-js-reference/lib --output scratch/reports/drafts.jsonl
```

脚本从 `9114caf` 读取当时的 160 份固定边界输入，加入 3331、13552 原文和 24 份编辑样本。
后续扩充固定用例不会改变这里的输入顺序。`--previous REV` 可以更换作为对照的解析器，默认同样是 `9114caf`。

- `drafts` 按首次出现顺序保留每份输入的全部前缀和逐个删除一个字符后的不同文本，共 8,530 份。
- `endings` 枚举 13 种上下文、1 至 4 个反斜杠、6 种水平空白及 7 种结束方式，共 2,184 份。
  保留重复输入，并与前一组连续编号。两组的输入和参考 HTML 都有摘要校验。
- 脚本另从[缩减归档](reduced-1fab2fd.json.gz)恢复两份争议样本，按[括号归属对照](../../docs/compatibility.md#残缺标签与失效后缀)
  复核原文和短例。编辑回放在 186 个临时缓冲区逐字输入、逐个删除再恢复，最后逐字退格。
  每步对照当前全量事件、Pull、增量快照和 HTML，最后检查旧快照未被改写。

JSONL 的 `family` 区分两组，其他字段沿用[逐例差分](#逐例差分报告)。新增回退会在写完报告后返回非零状态。
`remaining` 可能包括有意保留的差异，特别是[末尾转义空格](../../docs/compatibility.md#文件结束与实际换行)。

## 第一阶段复核

[复核工具](review.py)固定比较 `1fab2fd` 与工作区。需要完整 Git 历史、
上文的 Emacs 和 jotdown 仓库、Rust 编译器与链接器，以及下文的 djot.js 仓库和 CommonJS 构建。
按[阶段清单](stage-one.json)核对结果时，`actual` 是 `86b0e07` 的单文件 `djot.el` 摘要。
从主线另建一份独立检出，在其中运行 `--verify`。目标目录和报告目录须为新路径，
两个上游仓库与新检出位于同一父目录。

```sh
git clone --no-local --no-tags . ../djot-stage-one
git -C ../djot-stage-one checkout --detach 86b0e07
(cd ../djot-stage-one && python3 -B test/corpus/review.py \
  --djot-js ../djot-js-reference/lib --js-repo ../djot-js-reference \
  --jotdown ../jotdown-reference --verify --output scratch/reports/stage-one)
```

工具读取两个外部仓库的固定 Git 对象，不切换分支。7 个集合和整篇文档分别输出 `index.html` 与
`cases.jsonl`，汇总见 `summary.json`，所有相对阶段起点的回退见 `regressions.jsonl`。
`drafts` 使用 1 至 8,530，`endings` 沿用原报告的 8,531 至 10,714。其余集合均从 1 开始。
整篇文档的 JSONL 还包含相对路径和 jotdown 输出。仓库内 Markdown 文件按 Djot 处理，
不能用发布页面的整篇 HTML 代替相同输入的参考渲染。

`signal` 为当前差异的对照信号。以括号为例，`controls.bracket.actual` 和 `controls.bracket.reference` 分别保留对应改写，
表示两端对改写后输入的完整输出都等于原来这一方的 HTML。符号对照在渲染后把占位词还原成
`:x_y:`。多个机制命中计为 `multiple`。`unresolved` 表示这批改写尚未给出证据。
非 BMP 文本跳过基于 JS 事件偏移的对照。块结构和整篇文档采用[逐例核对](../../docs/history/origins/stage-one.md)。

`--verify` 同时比较解析器源码、各组紧凑 UTF-8 JSON 的输入与三份输出摘要、分类计数、
回退编号及回退证据摘要。阶段清单固定不变。在当前主线直接运行上述 Python 命令，
去掉 `--verify` 即可生成候选报告，
与旧清单分别核对。`test_review.py` 检查编号、摘要及对照选择，离线运行只需 Python 和完整 Git 历史。
历史缩减、归因、三方回放及逐字编辑沿用前面的独立命令。

复测整篇文档性能时，分别用 Git 的 `1fab2fd:djot.el` 和已验证的工作区源码生成字节码，
在不同批处理进程显式加载每份 `.elc`，保持工作目录为仓库根目录。两个版本使用同一份基准文件
（`1fab2fd` 尚未拆分 `djot-html.el`，只需加载 `djot.elc`；当前工作区需一并编译并加载 `djot-html.elc`）。

```sh
emacs -Q --batch -L . -l ./djot.elc -l ./djot-html.elc -l ./bench/bench-scaling.elc \
  -f djot-bench-documents
```

## 语料与编号

[generate.py](generate.py) 用种子 `45672` 和同一条随机序列生成两组输入。
第 1 至 8,500 例由文字、嵌套标记和定义组成，第 8,501 至 14,500 例混合了
标点、残缺标签、转义和短片段。编号从 1 开始，等于数组下标加一。
保留原来的顺序和 6 个重复项，便于跨版本定位。这里的匹配比例仅描述这批边界输入。

如需单独查看输入，可将 JSON 导出到指定文件。该命令会覆盖目标文件。

```sh
python3 test/corpus/generate.py docs.json
```

原始 JSON 的 SHA-256 是
`3a467dc1a5397cd9d52702a614812811d958cc65d09caf6f46b1f24534ed0298`。
保留默认的 JSON 空格、ASCII 转义和文件末尾无换行的格式。生成器会在写出前核对摘要。

## 重新生成参考输出

`reference.json.gz` 保存与输入逐项对应的 HTML 字符串数组。
参考实现为 djot.js 0.3.2，源码固定在
[f39060e169cb51c8c7e457504e9299583cdb543f](https://github.com/jgm/djot.js/commit/f39060e169cb51c8c7e457504e9299583cdb543f)。
版本号相同的其他构建也可能有行为差异。

以下步骤仅用于核对或恢复快照，需要 Node.js 和 TypeScript 5.3.3 的 `tsc`。
克隆步骤需要网络。已有这个提交的干净源码时可跳过克隆，直接编译其 `src/index.ts`。

```sh
git clone --no-checkout https://github.com/jgm/djot.js.git ../djot-js-reference
git -C ../djot-js-reference checkout --detach f39060e169cb51c8c7e457504e9299583cdb543f
tsc --target es2020 --module commonjs --strict --skipLibCheck --outDir ../djot-js-reference/lib ../djot-js-reference/src/index.ts
python3 test/corpus/check.py --baseline --rebuild-reference ../djot-js-reference/lib
```

[reference.cjs](reference.cjs) 逐例运行 `renderHTML(parse(source))`。
只有版本号和全部参考输出的摘要都符合预期，脚本才会写入快照。
不同平台的 gzip 压缩结果可能不同，校验针对解压后的 UTF-8 JSON。
历史 HTML 与差异编号采用无额外空格、保留 Unicode 的紧凑 JSON 计算摘要。
更新基线时应保留旧的编号和摘要，另行记录新参考版本及行为变化。
