# 基准与历史实验复跑索引

从仓库根目录运行。先按用途选入口。当前算法的成本见[复杂度说明](../docs/complexity.md)，
旧版的输入、原始数据与结论见[历史索引](../docs/history/README.md)。

## 使用约定

- **完整可复现**表示脚本、输入及预期检查都能由指定检出和公开的固定版本还原。
  **部分可复现**表示缺少原构建、私有资料或部分输入，仍能复测部分负载。
  **仅保留研究结论**表示原有实验过程无法独立执行。表中同一行的驱动与配套文件共用标注。
  本页按源码和提交核对历史入口，未重新运行每项历史实验。
  这些等级评价步骤与数据来源，机器间的耗时、峰值和 GC 次数会有差异。
- **环境**　Emacs 30.1+、完整 Git 历史、Python 3 标准库。建议 Python 3.11+，
  `guide_history.py` 等用到 3.10 的 `zip(strict=True)`，`gc_allocator.py` 还用到 3.11 的 `hashlib.file_digest`。
  示例使用 Bash，命令中的 `emacs` 可换成[本机程序路径](../test/corpus/README.md#选择-emacs)。
  `--output` 指向尚不存在的文件或目录，每次复测另取新名。
- **输入**　合成数据由各驱动生成，三份指南使用[仓库快照](../spec/djot/doc/)。
  表中“博客”指 [matklad 的 211 篇固定文章](../test/corpus/README.md#matklad-真实文档)。
  在主线用 `python -B test/corpus/matklad.py --fetch` 准备一次，之后可以离线读取。
  原文另取，仓库只含[提交号和摘要](../test/corpus/matklad.json)。
- **计时**　普通受控计时用经典 GC，在窗口内局部设 64 MiB，核对回收次数为零。
  分配计数单独读取，计数器无效时不能把零解释为没有分配。
  GC 实验另有自然回收和诊断轮次，不能与受控短测混算。
- **渲染依赖**　当前检出需要 `djot-html.el` 才能渲染。兼跑历史单文件版本的驱动用
  `(require 'djot-html nil t)`，旧版由 `djot.el` 本身提供渲染函数。对比时只把被测版本放入
  `load-path`，不要混用主线的渲染器。

## CI 核心验证

`python -B test/ci.py` 在当前检出严格编译全部 `bench/*.el`，直接执行下列两份文件中的回归入口。
其他文件按主要职责归类。能通过编译并不保证旧插桩能在新实现上运行。

| 文件 | 级别 | CI 运行内容与预期 |
|---|---|---|
| [bench-depth.el](bench-depth.el) | 完整可复现 | 源码驱动 `djot-bench-depth-check`，检查合成深层容器与脚注，输出各族通过记录。 |
| [bench-edit.el](bench-edit.el) | 完整可复现 | 字节码运行 `djot-bench-edit-check`、`djot-bench-edit-bursts`、`djot-bench-edit-tables`，核对固定种子、批量和逐位置表格编辑。 |

## 按需差分与压测工具

| 文件 | 级别 | 复跑入口与预期 |
|---|---|---|
| [README.md](README.md) | 完整可复现 | 本索引。用 `git ls-files -- bench/` 对照清单，运行 `python -B test/check_docs.py` 检查链接。 |
| [bench-scaling.el](bench-scaling.el) | 完整可复现 | `djot-bench-scaling` 按三档规模打印耗时、倍增率、分配和调用次数。换用 `djot-bench-documents` 得三份指南的解析与 HTML 各一行，`djot-bench-output-sizes` 核对事件数及输出增长。 |
| [bench-memory.el](bench-memory.el) | 完整可复现 | 主线用 `djot-bench-memory-allocations` 核对插桩前后的事件并输出三份指南的向量分配。弱引用与峰值探针按下文回放。 |
| [bench-research.el](bench-research.el) | 完整可复现 | [第四轮代表性负载](#第四轮代表性负载)在当前实现上复测长标签、宽表和分阶段重建，支持可选的真实文件。 |

以下主线命令使用已严格编译的文件。可先运行本地 CI 生成字节码。
单独编译时参照[架构指南](../docs/architecture.md#验证修改)显式加载相同版本的模块。

```bash
emacs -Q --batch -L . -l ./djot.elc -l ./djot-html.elc -l ./bench/bench-scaling.elc -f djot-bench-scaling
emacs -Q --batch -L . -l ./djot.elc -l ./djot-incremental.elc -l ./bench/bench-memory.elc -f djot-bench-memory-allocations
```

### 第四轮代表性负载

在当前检出中，计时只加载核心三模块（解析器、HTML 和增量缓存）。驱动沿用
`bench-scaling.el` 的计时与计数工具。以下 Bash 命令先严格编译，再明确加载字节码。
建议用经典 GC 的 Emacs 30.1 取得分配数据。

```bash
emacs -Q --batch -L . \
  --eval '(setq byte-compile-warnings t byte-compile-error-on-warn t)' \
  -f batch-byte-compile djot.el djot-html.el djot-incremental.el \
  bench/bench-scaling.el bench/bench-research.el
run_djot_research() {
  emacs -Q --batch -L . -l ./djot.elc -l ./djot-html.elc \
    -l ./djot-incremental.elc -l ./bench/bench-scaling.elc \
    -l ./bench/bench-research.elc -f djot-bench-research "$@"
}
run_djot_research
run_djot_research --input spec/djot/doc/syntax.md --table-at 13505
```

默认输出 34 行制表符分隔数据，输入全部由脚本生成。列依次为场景、原始 UTF-8 字节数、
毫秒中位数、占完整刷新时间的百分比（无关项为 `-`）、cons、字符串计数和向量槽。
计时前主动回收，局部阈值为 64 MiB。窗口内发生回收会中止，正常结束打印 `Timed GCs: 0`。
计时外单独测一次分配。计数器未通过已知分配探针时显示 `NA`。
MPS 下计数器和回收统计可能不反映后台工作，不能据此推断没有分配或回收。

1. **[长标签](../docs/history/quality-audit-4/hotspots.md#复核后修正长标签区间)**
   每份输入计时六次全量解析，另做预热和分配探针。链接定义、脚注定义、脚注引用、隐式链接分别对应
   `def`、`fndef`、`fnref`、`implicit`。每种有五组输入。
   `en`、`zh` 使用 1,411 字符标签，重复 64 次。`mixed` 在英文组前加中文，让英文标签位于
   多字节源串中。`short-zh` 与 `fold-zh` 各重复 2,048 次，分别使用 `中文abc` 与 `中文   abc`。
2. **[表格定位](../docs/history/quality-audit-4/hotspots.md#同次表格编辑与定位)**
   在 384 列、四个数据行的热缓存中插入 `x` 后立即查路径，删除后再查。
   `fused` 直接查，`separate` 先做无路径请求的缓存刷新，再独立定位。
   六轮交替顺序，每个窗口含一对插删，时间和分配均折算为单步。计时外断言两次编辑
   分别触发两次或四次表格展开，并核对局部命中、冷路径、全文事件及旧快照。
3. **[重建分解](../docs/history/quality-audit-4/rebuild.md)**
   用同一宽表、2,048 个短段落和 48 节带深层列表、div、引用、脚注及 128 列表格的混合文档。
   在文首加控制标题并交替插删，钩子在计时外。每次确认真实刷新换了缓存并消费重绘区间。
   分别取 12 次测量的中位数。`p1` 含缓冲区复制、脚注前缀检测与建解析器。
   `p2` 在计时外重新准备未消费的解析器，按顶层块展开，记录首次引用并合并尾批。
   计时外把探针结果和缓存事件逐项对照全量解析。
   `index-est` 为 `refresh - p1 - p2`，含索引、分片、失效处理与测量误差，可能为负。
   分配同样按差额估计。时间取六次插入和六次删除的中位数，分配取首次插入单步。
   字节数包含控制标题，不含编辑时切换标题级别插入的 `#`。

**真实文档**　最后一条命令使用仓库内置的官方指南，首行表头内的位置为 13505。
将参数换为 `--input /path/to/article.dj` 可读任意 UTF-8 文件。脚本只在临时缓冲区
对原文做全量解析，对加了控制标题的副本做重建拆测。若指定 `--table-at POS`，
还会在原文的第 POS 个 Emacs 字符位置做表格对照。选无前置属性的顶层表格普通正文位置，
保持原文件换行，计数从 1 开始。不满足共用条件时验证会失败。
只复跑真实文档时无需构造合成矩阵。

**复现边界**　以上合成组完整可复现。历史 J7 和 F2 的原始测量只能部分复现。
原驱动、逐轮日志及本机中文转换稿未纳入 Git。宽表的对照是在同版切换请求顺序，
不等同于旧版对新版的性能差。F2 原混合文档另含一篇中文长文，
当前合成组只保留可公开生成的结构。旧结果与新测量应分别标明输入、构建与计时边界。

#### W3 本地复跑

2026-12-20，Windows x64，Emacs 30.1 build 2 经典 GC，使用 `18050a3` 的运行时和新编基准字节码。
合成组、官方指南和一份 125,670 字符的本机中文转换稿均报告 `Timed GCs: 0`。
以下选取代表行供核对输入和计数口径，时间不设通过阈值。表格行含插删，重建行不含插删。

| 场景 | 字节 | ms | cons | 字符串计数 | 向量槽 |
|---|---:|---:|---:|---:|---:|
| def/en | 90,816 | 4.0005 | 201 | 90,432 | 1,009 |
| fndef/zh | 238,656 | 4.8145 | 457 | 238,208 | 3,121 |
| fnref/mixed | 90,564 | 0.7285 | 480 | 180,934 | 836 |
| implicit/en | 90,624 | 0.4885 | 971 | 180,990 | 404 |
| table/fused | 24,202 | 7.4590 | 48,499 | 103,697.5 | 70,873.5 |
| table/separate | 24,202 | 12.9187 | 88,862 | 185,890.5 | 109,397.5 |
| mixed/p1 | 16,287 | 2.4035 | 4,414 | 31,857 | 51,168 |
| mixed/p2 | 16,287 | 2.4550 | 20,492 | 14,341 | 17,878 |
| mixed/index-est | 16,287 | 1.2265 | 1,249 | 8,416 | 3,712 |
| mixed/refresh | 16,287 | 6.0850 | 26,155 | 54,614 | 72,758 |

Pass 2 的时间占比在宽表、短段、合成混合文档和中文稿上依次为 84.3%、16.4%、40.3% 和 45.1%。
中文稿原文 207,752 字节，直接解析 7.993 ms，加控制标题后重建 10.743 ms。
官方指南的表格编辑在两条路径分别为 0.313 ms 和 0.399 ms。

## 历史研究原型与阶段回放

表中“检出”指**同时选择该提交的驱动、测试及运行时**。部分脚本还会用 `git show` 读取更早的比较对象。
只向旧脚本传基线参数无法复原当时的检出。建议在单独的完整克隆中运行，避免旧字节码混入主工作区。
例如从当前仓库根目录准备 E0 的隔离环境并复跑合成组。

```bash
export BLOG="$PWD/scratch/matklad.git"
git clone --no-local --no-checkout . ../djot-replay
cd ../djot-replay
git switch --detach 71b0efa
python -B bench/e0.py --synthetic-only --output scratch/e0.csv
```

换组时在干净的隔离副本用 `git switch --detach 提交号` 选择该行检出。用博客的 Python 命令追加
`--repo "$BLOG"`，或在该副本单独准备缓存。各列给出最小入口，报告另列完整轮次、对照组和可选参数。

### 解析器与编译器

| 文件 | 级别 | 检出、命令和预期 |
|---|---|---|
| [guide_history.py](guide_history.py) | 完整可复现 | `ed53e29`，`python -B bench/guide_history.py --cycles 2 --output scratch/guide.csv 1fab2fd 3dc0b1f`。三份指南，核对两条 HTML 路径，保存版本、耗时、分配和输出摘要。 |
| [bench-phases.el](bench-phases.el) | 完整可复现 | 同一检出，`python -B bench/guide_history.py --phases --cycles 2 --output scratch/phases 1fab2fd 3dc0b1f`。核对阶段时间加和，输出 `timings.csv` 和 `counts.csv`。 |
| [bench-isolate.el](bench-isolate.el) | 完整可复现 | `0275f77`，按[隔离步骤](../docs/history/parser/guide-isolation.md#复现)导出 `3dc0b1f` 核心并调用 `djot-bench-isolate-check`、`djot-bench-isolate`。验证替换点和输出，估算省略指定工作时的潜在收益上界。 |
| [native_study.py](native_study.py) | 完整可复现 | `ed53e29`，`python -B bench/native_study.py --cycles 4 --output scratch/native`。按 SHA-256 检查由 `fdf6ce2` 复原的源码，生成[原生变体测量与转储统计](../docs/history/parser/native-study.md#默认-gc输出与复现)。原实验使用 Emacs 32.0.50、libgccjit 16.2.0。 |

`guide_history.py` 默认比较 `1fab2fd` 至 `3dc0b1f` 的八个指定版本。脚本从每版只取 `djot.el`，
不能直接加入自 `720d0ad` 起拆出 `djot-html.el` 的版本。至少选两版。奇数个版本需
`--interleave` 配偶数轮次。阶段探针还依赖旧预扫描和块读取边界，不能直接用于自 `4c9962b`
起的单遍容器栈。隔离替身和原生变体只在独立批处理进程使用，计时外的 ERT 与全语料检查见原报告。

`bench-memory.el` 的 `djot-bench-memory-inline` 和 `djot-bench-memory-indexes` 按旧源码文本插入采样点。
在支持线程的 Emacs 上检出 `a4da5aa`，按[生存期复测](../docs/history/parser/cache-space.md#复现)
运行这两个入口，观察峰值与回收后仍存活的对象。不要把历史槽数套到当前结构。

### 源码范围、增量编辑与查询

| 文件 | 级别 | 检出、输入、命令和预期 |
|---|---|---|
| [ranges.py](ranges.py)、[bench-ranges.el](bench-ranges.el) | 完整可复现 | `daedbaa`，`python -B bench/ranges.py --output scratch/ranges.csv`。在 `111a029` 的行内解析器插桩，比较宽、深合成块与指南的建索引、查点和编辑。 |
| [e0.py](e0.py)、[bench-e0.el](bench-e0.el) | 完整可复现 | `71b0efa`，见上方合成组。去掉 `--synthetic-only` 可加博客。固定 `e7c91dc`，比较整段、事件与按项复用，核对事件和源码。 |
| [bench-definitions.el](bench-definitions.el) | 完整可复现 | `1b448d1`，按[定义列表复测](../docs/history/editing/definition-edits.md#复测)运行 `djot-bench-definitions`。合成 1 KiB 单元，核对首、中、末项重读范围与重绘量。 |
| [copies.py](copies.py)、[bench-copies.el](bench-copies.el) | 完整可复现 | `052ec6d`，`python -B bench/copies.py --output scratch/copies`。对照 `1b448d1`，核对合成容器和博客的输出，分别记录复制、分配和连续编辑。 |
| [e3.py](e3.py)、[bench-e3.el](bench-e3.el)、[e3-prototype.el](e3-prototype.el) | 完整可复现 | `8eb2b14`，`python -B bench/e3.py --output scratch/e3`。加 `--prototype` 在另一输出目录复测旧 advice。对照 `052ec6d`，从博客与合成输入核对读取次数、路径和高亮。 |
| [repaint.py](repaint.py)、[bench-repaint.el](bench-repaint.el) | 完整可复现 | `3de0711`，`python -B bench/repaint.py --output scratch/paint`。对照 `3193095`，用博客和定义列表核对通知、重绘范围与连续编辑。 |
| [first_query.py](first_query.py)、[bench-first-query.el](bench-first-query.el) | 完整可复现 | `a916001`，`python -B bench/first_query.py --output scratch/first`。对照 `3de0711`，核对博客和列表首次预览、首次查点的延迟及块索引状态。 |
| [structure.py](structure.py)、[bench-structure.el](bench-structure.el) | 完整可复现 | `7425f04`，`python -B bench/structure.py --output scratch/structure`。对照 `a916001`，核对博客和合成文档的段落拆合、围栏修改与刷新。 |
| [bench-query.el](bench-query.el) | 完整可复现 | `3f0859c`，按 [Q3 查询执行器](../test/corpus/README.md#q3-查询执行器)运行 `djot-bq-run`，先核对捕获再测直接遍历与查询。默认合成，可选博客。 |
| [bench-query-font-lock.el](bench-query-font-lock.el) | 完整可复现 | `3f0859c`，按 [Q5 声明式高亮](../test/corpus/README.md#q5-声明式高亮)设置博客文件和加载顺序，运行 `djot-q5-bench` 比较四种着色方法。 |
| [commands.py](commands.py)、[bench-commands.el](bench-commands.el) | 完整可复现 | 在 `fec4d06` 运行 `python -B bench/commands.py --output scratch/commands`，对照 `84c67d6`。在 `d1e58b4` 加 `--baseline fec4d06`，在 `f94c020` 加 `--baseline d1e58b4`。用博客和合成输入核对编辑命令、选区、跨段替换及撤销，比较批次与分阶段成本。 |
| [containers.py](containers.py)、[bench-containers.el](bench-containers.el) | 完整可复现 | `028ce5b`，`python -B bench/containers.py --output scratch/containers`。对照 `f94c020`，核对列表、引用块编辑和撤销后的正文，记录博客与容器成本。 |
| [dependencies.py](dependencies.py)、[bench-dependencies.el](bench-dependencies.el) | 完整可复现 | `c22c158`，`python -B bench/dependencies.py --output scratch/deps`。对照 `028ce5b`，重放跨块依赖、脚注及实验性反向索引，统计博客中涉及的范围。 |

以上回放需要当时的私有接口。例如定义列表的探针假设 `djot--edit-paragraph` 接受三个参数。
`182a46e` 为新缓存结构更新过一批 Elisp 驱动，但这些 Python 脚本中有些会混用工作区与旧提交的文件，
`copies.LIBS` 仍只带三个运行时模块。请同时匹配实验时的驱动和被测实现。
原型与正式路径的对照需要双方保留，不能仅凭文件名相近合并。

### GC 与平台实验

下表除独立暂停探针外都使用博客。见[同源构建步骤](../docs/history/emacs-gc/gc-study.md#复现)。
原实验为 Windows x64、MSYS2 UCRT64、Emacs 32.0.50（源码 `0ce5e0d`）。
将 `CLASSIC`、`MPS` 替换为同一份源码分别用 `--without-mps`、`--with-mps` 构建的可执行文件。
原生组还需匹配的 libgccjit，`INSTALLED` 表示原版 MPS 安装目录下的 `emacs.exe`。

各历史检出下按需运行。GUI 组须有 Windows 图形会话，会启动独立窗口。
M6、M7 的模块清单和加载校验包含旧 `djot--read-blocks` 等符号，不能直接套用当前模块。

| 文件 | 级别 | 检出、命令和预期 |
|---|---|---|
| [gc_study.py](gc_study.py)、[bench-gc.el](bench-gc.el) | 完整可复现 | `e306339`，`python -B bench/gc_study.py --classic CLASSIC --mps MPS --output scratch/m0`，可加 `--smoke`。核对两种 GC 的 HTML，输出自动回收延迟、分位数及受控短跑。 |
| [gc_probe.py](gc_probe.py)、[bench-gc-probe.el](bench-gc-probe.el) | 完整可复现 | `4ea54b4`，`python -B bench/gc_probe.py --classic CLASSIC --mps MPS --output scratch/m1`。核验已知分配量、代际统计与诊断开销。 |
| [gc_gui.py](gc_gui.py)、[bench-gc-gui.el](bench-gc-gui.el) | 完整可复现 | `69abc43`，`python -B bench/gc_gui.py --classic CLASSIC --mps MPS --output scratch/m2`。记录 GUI 输入、命令与重显示。 |
| [gc_idle.py](gc_idle.py)、[bench-gc-idle.el](bench-gc-idle.el) | 完整可复现 | `8290080`，`python -B bench/gc_idle.py --classic CLASSIC --mps MPS --output scratch/m3`。对比暂停目标、空闲计时器与增量步长。 |
| [gc_space.py](gc_space.py)、[bench-gc-space.el](bench-gc-space.el) | 完整可复现 | `36c5bb5`，`python -B bench/gc_space.py --classic CLASSIC --mps MPS --output scratch/m4`。测量打开、着色、编辑和关闭后的内存。 |
| [gc_gen.py](gc_gen.py)、[bench-gc-gen.el](bench-gc-gen.el) | 完整可复现 | `7d65fbc`，`python -B bench/gc_gen.py --classic CLASSIC --mps MPS --output scratch/m5`。核对分配、存活与晋升，另有 `--chains` 和 `--lifetimes`。 |
| [gc_allocator.py](gc_allocator.py)、[bench-gc-allocator.el](bench-gc-allocator.el) | 部分可复现 | `7d65fbc`，`python -B bench/gc_allocator.py --classic CLASSIC --installed INSTALLED --mi MI --output scratch/m5a`。原装 MPS 与私有 mimalloc 构建的[分配器对照](../docs/history/emacs-gc/gc-allocator.md#复现)另需 `MI` 对应的私有源码 `103f38c`。可核对已归档摘要和数据。 |
| [gc_native.py](gc_native.py) | 完整可复现 | `3ca35be`，`python -B bench/gc_native.py --classic CLASSIC --mps MPS --output scratch/m6`。核对字节码、原生实际加载路径，输出四组运行结果与校验摘要。 |
| [gc_soak.py](gc_soak.py)、[bench-gc-soak.el](bench-gc-soak.el) | 完整可复现 | `3083a70`，`python -B bench/gc_soak.py --classic CLASSIC --mps MPS --output scratch/m7`。需要 GUI，`--smoke` 可缩短回放，检查长时编辑与对象释放。 |
| [gc_pause.py](gc_pause.py)、[bench-mps-pause.el](bench-mps-pause.el) | 完整可复现 | `3083a70`，`python -B bench/gc_pause.py --mps MPS --output scratch/pause`。不加载 Djot，独立对比两种列表存活窗口，输出暂停 CSV。 |

Windows 分配器的 `--arena`、`--ucrt` 选项需要另建对照程序。
[W6 长时实验](../docs/history/emacs-gc/w6-soak.md)的本机驱动和私有补丁也未随仓库分发。
没有这些材料时，只能检查报告和归档 CSV，不能由同名输出推断重跑成功。
