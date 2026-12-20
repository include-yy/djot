# djot.el 协作指南

## 接手时

1. 先看 `git status --short --branch` 和 `git log -3 --oneline`，区分已有改动和本次工作。保留用户未提交的文件。
2. 读[当前开发清单](docs/roadmap3.zh-CN.md)的“下一项”和对应验收条件（第一、二轮清单已分别归档于[roadmap.zh-CN.md](docs/roadmap.zh-CN.md)和[roadmap2.zh-CN.md](docs/roadmap2.zh-CN.md)）。用户说“继续”时，按清单一次推进一项。用户另有指定时按当次要求做。
3. 改接口前看 [README](README.md)，改解析器或编辑缓存前看[维护者架构指南](docs/architecture.zh-CN.md)相关章节。若本地有 `scratch/HANDOFF.md`，它是早期实验记录，当前行为以源码和测试为准。

追查代码由来时，先看[提交索引](docs/history/provenance.zh-CN.md)和[复核原则](docs/roadmap.zh-CN.md#复核原则)。区分当时的说明、今天复现的行为和对原始动机的推断。

需要复核早、中、晚期代表性改动时，从仓库根目录运行 `python -B test/replay/handoff.py`。参阅[交接走查](docs/history/origins/handoff.zh-CN.md)区分本地实测与历史记录。

## 目录约定

在仓库根目录运行 `git ls-files --cached --others --exclude-standard` 查看当前文件，结合 `git status --short` 区分已跟踪文件和新文件。移动文件时同步核对 CI、脚本和文档链接。

- 根目录放核心解析器 [djot.el](djot.el)、HTML 渲染器 [djot-html.el](djot-html.el)、可选缓存 [djot-incremental.el](djot-incremental.el) 和主模式 [djot-mode.el](djot-mode.el)，直接用 `-L .` 加载。
- [test/](test/README.md) 放 ERT 和差分测试，入口为 [djot-tests.el](test/djot-tests.el)、[djot-mode-tests.el](test/djot-mode-tests.el)、[djot-invariants.el](test/djot-invariants.el)、[djot-spec.el](test/djot-spec.el) 和 [djot-guide.el](test/djot-guide.el)。`test/fixtures/` 放固定样本，[test/corpus/](test/corpus/README.md#文件清单) 放大规模差分工具和快照。
- [spec/](spec/README.md) 保存当前语法快照、许可和[章节对应表](spec/conformance.zh-CN.md)。上游原件逐字节保存，保留行尾空格。语法指南示例与 `.test` 分开验证，已知差异见[指南测试说明](spec/README.md#语法指南示例)。升级时按[升级流程](spec/README.md#升级流程)生成候选快照。
- [bench/](bench/README.md) 放性能基准。[docs/](docs/) 放架构指南与开发清单，`docs/history/` 放历史记录、数据和图表。
- 增删、改名或移动 `test/`、`bench/` 下的文件时，同步更新对应清单。语料目录单列在 `test/corpus/README.md`，其余测试列在 `test/README.md`，基准列在 `bench/README.md`。每个文件在清单首列用 `[相对路径](相对路径)` 登记一次，由 [test/test_inventory.py](test/test_inventory.py) 核对。
- `scratch/` 放本地实验和预览，已被 Git 忽略。新检出可能没有这个目录。

## 开发约定

- 用中文和用户沟通。沿用现有文件的语言，Lisp 注释和文档字符串用英文。文件使用 UTF-8、LF，Lisp 按 Emacs 显示宽度控制在 80 列内。
- 核心支持 Emacs 30.1 起的版本，保持纯 Elisp、无外部运行时依赖，允许使用 Emacs 内置 `cl-lib` 与分层 `oclosure`（热路径纯数据用零开销内联访问器或 `cl-defstruct`，冷对象与带行为对象用 `oclosure`）。编辑器功能放在可选模块中。
- 保持公开事件列表的顺序和只读约定。共享事件和已返回的缓冲区快照不能原地修改。HTML 入口默认返回片段。
- 行内嵌套使用显式栈。修改定界符、引号或标签时，同时检查跨层配对和未闭合输入。修改增量解析时，用全量解析核对编辑后的结果。
- 兼容性问题先保留原始输入和最小复现。对照 Djot 语法文档、djot.js 和 jotdown，记录有意保留的差异。把纯重构和输出变化分开验证。

## 按改动选择验证

- **Lisp 代码**　从仓库根目录按[验证命令](docs/architecture.zh-CN.md#验证修改)分别加载源码和字节码跑 ERT，并严格编译。显式指定 `.el` 或 `.elc`，避免读到旧字节码。
- **语法与渲染**　跑相关回归用例，再用 `python test/corpus/check.py` 检查工作区。`--baseline` 从 Git 读取历史版本 `1fab2fd`，不能验证当前修改。保留固定种子、输入顺序和重复项。参考[语料复现指南](test/corpus/README.md)和[上游测试说明](README.md#运行测试与基准)。
- **性能与复杂度**　使用 [bench-scaling.el](bench/bench-scaling.el) 测量增长。长标签、宽表编辑后查路径和分阶段重建用 [bench-research.el](bench/bench-research.el)，参见[运行方法](bench/README.md#第四轮代表性负载)。可比计时局部设置 64 MiB GC 阈值，核对计时期间没有 GC。不要修改调用者的运行时 GC 策略。报告输入规模、耗时、分配量和对照版本。
- **规范与索引**　运行 `python spec/snapshot.py` 和 `python spec/links.py`。定义行号变动时运行 `python spec/links.py --refresh` 并检查差异。符号改名和规范章节变动需手工审查映射。
- **文档与目录**　运行 `python -B test/check_docs.py` 和 `python -B -m unittest discover -s test -p "test_*.py"`，检查本地链接、锚点和清单。另核对命令及源码行号对应的符号。提交前检查 `git diff --check` 和暂存区。

## 定位 Emacs

优先用用户指定的版本。否则依次检查 `EMACS` 环境变量、`PATH` 中的 `emacs` 和当前检出的本地 Git 配置 `djot.emacs`。路径只放在本机，配置方法见[复现指南](test/corpus/README.md#选择-emacs)。

在 PowerShell 里可用下面的命令定位并核实版本。后续把示例开头的 `emacs` 换成 `& $emacs`。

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

## 收尾与交接

- 只在[当前开发清单](docs/roadmap3.zh-CN.md)维护进度。通过验收后勾选，写下日期、验证结果或提交号，并同步更新“下一项”。未完成时记录阻塞原因和可复现步骤。不要把后续任务需要的证据只留在聊天或临时目录里。
- 向用户说明改动、验证范围、回退和未验证项，区分本地测试与远程 CI。按用户要求提交或推送，提交与推送分开处理。
- 暂存时逐项核对路径。`scratch/HANDOFF.md`、`scratch/`、本地研究或预览 HTML 和编译产物不随常规改动提交。保留 `codex/event-vector` 实验分支及其关联工作区用于对照。
