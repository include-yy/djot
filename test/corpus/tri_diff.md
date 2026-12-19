# 三方差分与源码覆盖率复现

从仓库根目录执行。两套工具独立运行，均不改动被测源码。
[离线 CI](../ci.py) 会校验输入顺序、分类、缩减和工具的字节编译。
完整的三方比较与插桩扫描按需单独执行。

## 三方差分

[tri_diff.py](tri_diff.py) 直接比较三份 HTML，保留空白、换行和属性顺序。
每份输入先核对本地 Pull 渲染与完整事件渲染。两条路径不一致时记为错误。
这是对当前工作区的实时比较，与[冻结的 14,500 例基线](README.md)各自独立。

需要 Python 3.10+、[Emacs 30.1+](README.md#选择-emacs)、Git、Node.js、
TypeScript、rustc 和本机链接器。首次准备可以用以下命令，已有相应仓库可跳过克隆。
Windows PowerShell 可将 `npm` 换成 `npm.cmd`。

```sh
git clone --no-checkout https://github.com/jgm/djot.js.git scratch/ref/djot.js
git clone --no-checkout https://github.com/hellux/jotdown.git scratch/ref/jotdown
npm install --prefix scratch/ref --no-save --ignore-scripts --no-audit --no-fund typescript@4.9.4
```

[构建脚本](tri_render.py) 用 `git archive` 从本地提取下列版本的 `src/`，
在临时目录中用 TypeScript 编译库入口，用 `rustc` 启用 `html` 和
`deterministic` 编译 [Rust 批处理入口](tri_render.rs)。只要 Git 对象和编译器齐备，
即可离线运行。参考仓库当前分支、未提交改动和已有构建产物不参与比较。

| 实现 | 固定提交 |
|---|---|
| djot.js | `e495774859f6a6a2e21311ece3cdff03b044b379` |
| jotdown | `13f17f6db0b259c274781ce6b1b1c20d2a5000a3` |

`--djot-js` 和 `--jotdown` 可指定这两个 Git 仓库的路径。
`--tsc` 指向 `typescript/bin/tsc`，由 Node 执行。
默认依次查找 `scratch/ref/node_modules/` 和 djot.js 仓库的 `node_modules/`。
`--emacs` 覆盖本机配置，`--compiled` 在临时目录重新编译本次源码。
本机复测使用 Python 3.14.8、Node.js 26.10.0、TypeScript 4.9.4 和 rustc 1.93.0。

```sh
python -B test/corpus/tri_matrix.py
python -B test/corpus/tri_diff.py --with-spec --no-shrink
python -B test/corpus/tri_diff.py --with-spec --compiled
```

默认使用 [M1～M8 组合矩阵](tri_matrix.py)，按输入首次出现的顺序去重。
`--with-spec` 追加快照中 311 条无标志 HTML 用例，其中 7 条与矩阵重复。
`--with-fuzz FILE` 可再追加 UTF-8 JSON 字符串数组。报告会保留差异原文和渲染结果，
请按输入的隐私要求保管。新增样本的来源归于首次出现的组。

### 历史口径

S1 的 `313` 包含 `filters.test` 中两条带 Lua 脚本的用例。
`--legacy-filters` 将这两条按当初的方式当作普通 Djot 文本比较，不执行 Lua。
`--s1-fuzz` 依次生成 [750 份变异和 750 份语法组合](tri_fuzz.py)，
种子分别为 20261219 和 20261220。变异始终取用当初的 313 条种子池。
[离线单测](test_tri_diff.py) 固定了各组去重后的顺序与 SHA-256。

```sh
python -B test/corpus/tri_diff.py --with-spec --legacy-filters --max-shrink-b2 400
python -B test/corpus/tri_diff.py --with-spec --legacy-filters --s1-fuzz
```

这些参数复现当时的**输入**。输出随工作区代码变化。在 `51f9408` 上实测如下。

| 输入 | 总数 | EQ | B1 | B2a | B2b | B2c | ERR |
|---|---:|---:|---:|---:|---:|---:|---:|
| 矩阵与 HTML | 2,662 | 1,921 | 12 | 584 | 120 | 25 | 0 |
| 加上历史过滤器输入 | 2,664 | 1,923 | 12 | 584 | 120 | 25 | 0 |
| 再加 S1 补充语料 | 4,124 | 2,655 | 24 | 1,106 | 172 | 167 | 0 |

EQ 表示三方一致。B1 表示仅 djot.el 不同，B2a 表示仅 jotdown 不同，
B2b 表示仅 djot.js 不同，B2c 表示三方各异。分类只反映输出关系。
例如 `0.` 在另外两家都丢失了起始值，需结合[补漏规范](../../spec/clarifications.zh-CN.md)
判断。上游期望值由 [ERT](../djot-spec.el) 独立校验。

默认在 `scratch/tri-diff-*/` 写入 `report.json` 和 `summary.md`。
`--out-dir` 可指定新目录。JSON 包含两份本地源码的 SHA-256、参考提交、
输入摘要、各组计数、全部原始差异、缩减结果和错误。ERR 或缩减中出现错误时返回非零。
构建失败、批次超时或协议损坏会直接中止。普通差异留待人工判断。

默认缩减全部 B1，按分组和子类轮流抽取至多 250 个 B2。
`--max-shrink-b2 0` 只缩减 B1，`--no-shrink` 只跑初始比较。
每轮每例最多试 96 个删除候选，至多 12 轮。缩减仅保持分类，
可能改变根因，也不保证全局最小。请先核对原始输入再归因。

## 源码覆盖率

[coverage.el](../coverage.el) 只需 Emacs，必须从未加载 Djot 的批处理进程启动。

```sh
emacs -Q --batch -L . -l ./test/coverage.el -f djot-cov-run
```

脚本在内存中改写 [解析器](../../djot.el) 和 [增量缓存](../../djot-incremental.el)
的顶层 `defun`、`defsubst`。HTML 与模式模块按源码加载，参与测试但不计入分母。
运行与离线 CI 相同的五组 ERT，排除实时 JS 差分。标准输出列出计数与未命中位置，
测试进度写入标准错误。ERT 意外结果使进程返回非零。

- `ERT` 表示测试执行期命中，`LOAD ONLY` 表示只在加载期命中，`MISS` 表示都未命中。
  位置是**所属函数的起始行**，后附分支类型与条件或模式。同一函数可有多处相同条件。
- 统计显式 `if`、`if-let*` 分支、`when`、`unless`、`when-let*`、`and-let*`
  的主体、带主体的 `cond` 子句、`pcase` 子句和 `condition-case` 处理器。
  没有显式 else 的路径、短路求值、宏展开、引用数据及跳过的赋值等特殊语法不单独计数。
  因此比例只描述这些插桩点，不能据此判断所有路径都已覆盖或未命中代码可以删除。
- 在 `51f9408` 上，376 项 ERT 命中 293/294 个函数和 1,248/1,287 个分支。
  `djot--make-char-table` 只在初始化常量时命中。S4 原统计包含加载期，
  两种算法的 39 个未命中分支相同。
