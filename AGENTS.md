# djot.el 协作指南

## 接手时

1. 先看 `git status --short --branch` 和 `git log -3 --oneline`，区分已有改动与本次工作，保留用户未提交的文件。
2. 读[当前开发清单](docs/roadmap6.md)的“下一项”与验收条件。用户说“继续”时按清单一次推进一项；用户另有指定时按当次要求做。
3. 改公开接口前看 [README](README.md)，初读解析器看[源码阅读指南](docs/reading-djot.md)，改解析器或缓存前看[架构指南](docs/architecture.md)。追查历史时从[历史索引](docs/history/README.md)进入，区分原始记录、实测行为与动机推断。

## 目录约定

- 根目录放核心解析器 [djot.el](djot.el)、HTML 渲染器 [djot-html.el](djot-html.el)、可选增量缓存 [djot-incremental.el](djot-incremental.el)、主模式 [djot-mode.el](djot-mode.el) 及其内部子模块 `djot-mode-{base,outline,nav,edit,blocks}.el`（见[模块分层与依赖图](docs/architecture.md#模块分层与依赖图)），直接用 `-L .` 加载。
- [test/](test/README.md) 与 [bench/](bench/README.md) 分别放测试与性能基准，大规模差分与冻结快照在 [test/corpus/](test/corpus/README.md#文件清单)。增删、改名或移动 `test/`、`bench/` 文件时，同步更新对应清单（每文件在首列用 `[相对路径](相对路径)` 登记一次，由 [test_inventory.py](test/test_inventory.py) 核对）。
- [spec/](spec/README.md) 保存上游语法快照、许可、[补漏规范](spec/clarifications.md)和[章节对应表](spec/conformance.md)。上游原件逐字节保留，不得修改。
- [docs/](docs/) 放架构指南、复杂度说明与开发清单，`docs/history/` 放历史记录与数据。
- `scratch/` 放本地实验、预览和早期记录（如 `scratch/HANDOFF.md`），已被 Git 忽略；新检出可能不含此目录，当前行为以源码和测试为准。

## 开发约定

- 用中文和用户沟通；沿用现有文件语言，Lisp 注释和文档字符串用英文。文件使用 UTF-8、LF；Lisp 按 Emacs 显示宽度不超过 80 列，核心模块 `checkdoc` 零警告。
- 核心支持 Emacs 30.1+，纯 Elisp、无外部运行时依赖，允许内置 `cl-lib` 与分层 `oclosure`（热路径纯数据用内联访问器或 `cl-defstruct`，冷对象或带行为对象用 `oclosure`）。编辑器功能放在可选模块中。
- 保持公开事件列表的顺序和只读约定；共享事件与已返回的缓冲区快照不得原地修改。HTML 入口默认返回片段。
- 行内嵌套使用显式栈；修改定界符、引号或标签时同时检查跨层配对和未闭合输入；修改增量解析时用全量解析核对编辑结果。
- 语法以仓库快照和[补漏规范](spec/clarifications.md)为准。三方差分用于发现问题，已有裁决优先；新歧义先保留最小反例，交维护者裁决后补齐规范与可执行测试。
- 保持按需加载。源码用户用 `(require 'djot)` 解析、`(require 'djot-html)` 渲染。核心不注册 HTML 入口，主模式只为预览和导出键绑定声明 `autoload`。改公开入口时核对模块内的 `;;;###autoload`、[README](README.md) 与[源码及安装测试](test/djot-package.el)。
- [稳定维护边界](docs/architecture.md#基础模块的维护边界)　`djot.el` 与增量索引、失效算法保持稳定。遇到明确的规范变更、可复现缺陷、兼容问题或实测瓶颈时再调整。渲染回调和共享事件消费放在渲染端。
- 优先修复最早违反契约的状态转换。利用已有不变量，避免无依据的防御分支、重复状态和单样例特化；纯重构与输出变化分开验证。

## 编辑器与扩展开发

- 编辑器功能优先复用事件流、增量缓存、源码路径与已有语义查询；新增独立语法扫描或持久索引前先说明必要性。
- 新增命令与默认键绑定须尊重 `text-mode` 和用户习惯，同步文档与[主模式测试](test/djot-mode-tests.el)；编辑操作按需验证撤销、选区、缩窄与只读缓冲区。
- 钩子、缓存与后台任务按缓冲区隔离；异步结果须核对文档版本，切换主模式或关闭缓冲区时释放资源。
- 渲染扩展默认关闭时须保持既有输出与调用契约（含事件列表、Pull 游标、中途交接、HTML 片段与整页导出）。
- 按需查看 HTML、整页导出和本地图片内联预览不得修改共享事件或消费 Font Lock 专用重绘范围。可选后端缺失时，核心解析器和主模式仍须独立可用。[实时排版预览](docs/roadmap-pesudo.md)已暂缓，不随开发清单自动启动。

## 按改动选择验证

- **完整验收**　在含完整 Git 历史的检出中运行 `python -B test/ci.py`（涵盖快照、链接、资产清单、打包安装、Python 单测、冻结语料、双轨 ERT、编辑回放、核心模块 `checkdoc`、80 列与 LF 检查）。加 `--full` 另跑形式化验证的扩展检查，约一分钟。各项检查何时需要，见[何时跑什么](test/README.md#何时跑什么)。
- **Lisp 代码**　按[验证命令](docs/architecture.md#验证修改)分别显式加载 `.el` 和 `.elc` 跑相关 ERT，并开启 `byte-compile-warnings t` 与 `byte-compile-error-on-warn t` 严格编译；避免读到旧字节码。测试环境优先在子进程内隔离，避免污染调用者的全局配置、环境变量与 GC 策略。
- **语法、渲染与重构**　跑相关回归后，用 `python -B test/corpus/check.py` 检查工作区（`--baseline` 测历史版本 `1fab2fd`，不能验证当前改动）；纯重构另用 `python -B test/corpus/compare_rev.py HEAD` 核对输出等价（提交前用 `HEAD`，提交后改指重构前版本）。参考[测试总览](test/README.md)与[语料复现指南](test/corpus/README.md)。
- **性能与复杂度**　增长斜率用 [bench-scaling.el](bench/bench-scaling.el)，长标签、宽表定位与分阶段重建用 [bench-research.el](bench/bench-research.el)（见[基准索引](bench/README.md#第四轮代表性负载)）。受控计时在同构建、同输入下多轮交替对照，局部设 64 MiB GC 阈值且核对计时窗口 0 GC，同时核对目标负载与普通文档；报告分配前先用已知分配校验 `memory-use-counts`，失效时标为不可测。
- **规范与文档**　运行 `python -B spec/snapshot.py`、`python -B spec/links.py`（定义行号变动时 `--refresh` 后手工复核映射）、`python -B test/check_docs.py` 和 `python -B -m unittest discover -s test -p "test_*.py"`。提交前核对 `git diff --check`、命令及源码行号对应符号。

## 定位 Emacs

依次使用用户指定版本、`EMACS` 环境变量、`PATH` 中的 `emacs`、本地 Git 配置 `djot.emacs`；动手前先核实实际版本，机器路径不入库。配置方法与 PowerShell 自动定位示例见[复现指南](test/corpus/README.md#选择-emacs)。

## 收尾与交接

- 只在[当前开发清单](docs/roadmap6.md)维护进度：验收后勾选并记录日期、验证结果或提交号，同步更新“下一项”；阻塞时记录原因与可复现步骤，不把后续所需证据只留在聊天或临时目录。
- 向用户说明改动、验证范围、回退风险与未验证项，明确区分本地测试与远程 CI。仅按用户要求提交或推送，提交与推送分开处理。
- 暂存时逐项核对路径。`scratch/`、本地预览 HTML 和编译产物不随常规改动提交。保留 `codex/event-vector` 实验分支及其关联工作区用于对照。
