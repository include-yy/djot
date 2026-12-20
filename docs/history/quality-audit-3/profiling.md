# J7 字节码与原生编译热点研究

2026-12-20，Windows x64。前置探索基于 `e9c285a`，表格单遍优化对照与正式七组合多轮测量基于 `51584b7` 及合入该优化后的工作区。

## 测量环境与口径

- **四种 Emacs 构建、七种加载组合**：
  - `30`：GNU Emacs 30.1 build 2（经典 GC，仅字节码）。
  - `classic`：GNU Emacs 32.0.50 build 1（`0ce5e0d`，经典 GC，字节码与原生编译）。
  - `mps`：GNU Emacs 32.0.50 build 1（同源码 `0ce5e0d`，MPS，字节码与原生编译）。
  - `installed`：GNU Emacs 32.0.50 build 7（同源码 `0ce5e0d`，MPS，字节码与原生编译）。
- **编译与隔离**：关闭 `native-comp-jit-compilation`，原生编译统一 `native-comp-speed 2`、`compilation-safety 1`、`native-comp-debug 0`。每次运行均校验三个核心模块（`djot.el`、`djot-html.el`、`djot-incremental.el`）入口函数的实际类型与磁盘路径，并确认未加载 `djot-mode.el`。
- **四份负载与四项操作**：
  - `syntax`：官方语法指南 `spec/djot/doc/syntax.md`；
  - `cjk`：中文长文（125,670 字符、207,752 字节、1,662 行的 Djot 文档副本）；
  - `table`：384 列宽表（四行正文，每格 `中 [x](p) *v*`，首行后加左对齐分隔行）；
  - `short`：2,048 个短段落（`alpha\n\n`）。
  - 操作：`parse`（全量解析）、`render`（直接 HTML）、`cold`（清空后首次建缓存并取事件）、`edit`（在文中部交替插删 `x` 后调用 `djot-source-path-at-point`，校验缓存未重建）。
- **统计口径**：
  - 受控短测（`profiling-matrix.csv` `ctrl_*`）：经典 GC 局部设 `64 MiB` 阈值，MPS 保持默认策略；6 轮循环移位并反向交替，每轮每点预热后取 5 个无 GC 样本的中位数（共 3,360 个计时窗口，全部 `gcs = 0`）。
  - 默认 GC 长测（`profiling-matrix.csv` `long_*`）：全部构建保持默认 GC 参数，2 轮反向交替（`edit` 2,400 步，`syntax` 120 步，其余 48 步），记录均值、P50、P95、最慢单步与 GC 统计。
  - 分配计数仅在计时外使用经典 GC 构建（`30`、`classic`）采集；MPS 构建对 10,000 个 cons 探针仍报告 0，不用于分配比较。
  - **同版 A/A 噪声基线**（4 组配对、0 GC）：`30 byte` 16 项配对中位绝对偏差 `0.47%`（最大单项中位 `2.85%`）；`classic native` 为 `1.28%`（最大单项中位 `5.93%`）。

## 表格单遍扫描优化（已合入）

30.1 初步 CPU 剖析与字节码反汇编显示，`table` 负载中 `djot--table-row`、`djot--table-end-visible-p` 和 `djot--split-table-cells` 合计占解析耗时过半：

1. `djot--table-end-visible-p` 原本用 Elisp 逐字符循环扫描 `\` 与 `` ` ``。改为 C 级 `(string-match-p "[\\`\n]" line pos)`，以物理换行截断搜索范围，避免在整篇文档字符串上跨行向后扫描，同时在遇到普通换行时安全推进。
2. `djot--table-row` 原本先逐字符查找 `\`，有反斜杠时再跑一遍 `djot--table-end-visible-p`，最后才调用 `djot--split-table-cells`。改为在 `djot--split-table-cells` 拆格时直接拒绝被转义的末尾竖线与未闭合代码跨度，移除冗余的 `escaped` 参数与二次验证分支（`djot.el` 净减 12 行）。

### 正确性与分配验证

- 402,353 份穷举行输入（171,902 份合法行，独立行与带前后文整篇切片双轨核对）：`check-errors = 0`，SHA-256 逐字节一致。
- `python -B test/corpus/compare_rev.py 51584b7`：11,573 份输入事件流与 HTML 逐字节一致。
- Emacs 30.1 全部 16 项操作的 `cons`、`chars`、`vector-cells` 变化均为 `+0`。

### 6 轮交替 AB/BA 实测（宽表，详见 [profiling-table-ab.csv](profiling-table-ab.csv)）

| 构建 / 编译 | `table parse` | `table render` | `table cold` | `table edit` |
|---|---:|---:|---:|---:|
| `30 byte` | `4.815 -> 3.779 ms`（`-21.5%`，配对 `-25.6%`） | `7.026 -> 5.277 ms`（`-24.9%`，配对 `-19.3%`） | `5.896 -> 4.304 ms`（`-27.0%`，配对 `-26.7%`） | `13.559 -> 10.679 ms`（`-21.2%`，配对 `-21.3%`） |
| `classic byte` | `4.960 -> 3.713 ms`（`-25.1%`，配对 `-25.9%`） | `6.508 -> 5.244 ms`（`-19.4%`，配对 `-20.2%`） | `5.958 -> 4.397 ms`（`-26.2%`，配对 `-29.0%`） | `14.226 -> 11.197 ms`（`-21.3%`，配对 `-18.5%`） |
| `classic native` | `2.301 -> 1.709 ms`（`-25.7%`，配对 `-20.1%`） | `2.682 -> 2.110 ms`（`-21.3%`，配对 `-13.9%`） | `2.939 -> 2.377 ms`（`-19.1%`，配对 `-21.3%`） | `7.106 -> 5.439 ms`（`-23.5%`，配对 `-18.6%`） |
| `mps native` | `2.768 -> 2.338 ms`（`-15.5%`，配对 `-19.3%`） | `3.403 -> 3.236 ms`（`-4.9%`，配对 `-8.0%`） | `3.494 -> 3.649 ms`（`+4.4%`，配对 `-9.0%`） | `8.692 -> 7.295 ms`（`-16.1%`，配对 `-16.5%`） |

`syntax`、`cjk` 与 `short` 在所有构建上均未出现可重复退化，含表格的 `syntax` 与 `cjk` 还有 2%～7% 的顺带提速。

## 七组合正式矩阵结论（详见 [profiling-matrix.csv](profiling-matrix.csv)）

### 受控短测中位数（ms，6 轮 × 5 样本，全部 0 GC）

| 负载 / 操作 | `30 byte` | `classic byte` | `classic native` | `mps byte` | `mps native` | `installed native` |
|---|---:|---:|---:|---:|---:|---:|
| `syntax parse` | 1.742 | 1.667 | 0.615 | 1.754 | 0.680 | 0.935 |
| `syntax render` | 2.132 | 2.021 | 0.747 | 2.107 | 0.801 | 0.817 |
| `syntax cold` | 2.405 | 2.311 | 0.995 | 2.331 | 1.045 | 1.057 |
| `syntax edit` | 0.0164 | 0.0156 | 0.0088 | 0.0142 | 0.0081 | 0.0092 |
| `cjk parse` | 5.865 | 5.640 | 2.642 | 5.737 | 2.896 | 2.851 |
| `cjk render` | 7.748 | 7.339 | 3.385 | 7.677 | 3.678 | 3.802 |
| `cjk cold` | 8.034 | 8.000 | 4.003 | 7.960 | 4.193 | 4.201 |
| `cjk edit` | 0.0334 | 0.0321 | 0.0162 | 0.0324 | 0.0163 | 0.0170 |
| `table parse` | 3.420 | 3.413 | 1.589 | 3.746 | 1.979 | 1.959 |
| `table render` | 4.957 | 4.832 | 1.972 | 5.451 | 2.649 | 2.524 |
| `table cold` | 4.037 | 3.957 | 1.928 | 4.823 | 2.714 | 2.733 |
| `table edit` | 9.982 | 9.967 | 4.948 | 23.252 | 6.337 | 13.392 |
| `short parse` | 2.459 | 2.568 | 0.691 | 2.605 | 0.836 | 0.832 |
| `short render` | 3.012 | 3.142 | 0.846 | 3.285 | 1.059 | 1.029 |
| `short cold` | 4.679 | 4.735 | 1.922 | 5.108 | 2.340 | 2.322 |
| `short edit` | 0.0123 | 0.0115 | 0.0065 | 0.0112 | 0.0069 | 0.0073 |

### 分维度归因

1. **编译方式（原生编译 vs 字节码）**：同构 `classic native / classic byte` 16 项中位为 `0.46x`（范围 `0.27x..0.57x`，即提速 **1.75x～3.70x**）；`mps native / mps byte` 中位同样为 `0.47x`。纯 Elisp 循环占比最高的 `short parse/render` 受益最大（`0.27x`），`syntax parse/render` 次之（`0.37x`）。
2. **Emacs 版本（32.0.50 classic byte vs 30.1 byte）**：受控无 GC 窗口中位 `0.97x`（`syntax`/`cjk` 快 4%～5%，`short` 慢 3%～6%）；`cons` 与 `chars` 分配量逐个相同，`vector-cells` 仅因 32.0.50 哈希表头槽位多出常数项（`+3` 至 `+126`）。默认 GC 长测中 32.0.50 classic 触发 GC 次数显著少于 30.1（约少一半以上），均值更优。
3. **GC 机制（同源码 `mps` vs `classic`）**：
   - 无 GC 受控窗口中，`mps` 相对 `classic` 约有 4%（字节码）至 11%（原生）的写屏障与后台维护开销；极端高分配单步（`table edit`，单步分配 88,866 cons、185,895 chars、109,401 cells）会在 MPS 默认策略下触发明显增量回收穿插。
   - 默认 GC 长测中，对于 `syntax`、`cjk` 与 `short` 等常规文档及增量编辑，MPS 的均值、P95 与最慢单步普遍优于经典批处理默认 GC（例如原生 `syntax edit` 最慢 `6.69 ms` vs `17.88 ms`，`cjk edit` 最慢 `7.91 ms` vs `15.36 ms`，`short parse` 最慢 `6.55 ms` vs `18.06 ms`）；仅在连续宽表重解析/编辑（`table cold`/`edit`）这类极大瞬时分配负载下，MPS 出现更长的偶发尾延迟（`table edit` 原生最慢 `113–128 ms` vs `classic` `26.5 ms`）。

## 历史短段落冷建差异复核与其余热点结论

- **`5aa314c` vs `f2d4fc7` 短段落冷建缓存**：在 `30` 与 `classic` 字节码上执行 8 轮交替复测（`single`/`word`/`marked` × `1024`/`2048` 段）。未改动的 `parse` 对照组跨进程配对波动已达 `-7.1%..+2.7%`，而 `cache` 组在 `n = 2048` 时的配对中位变化介于 `-1.6%..+3.0%`，完全落在同版测量噪声内；且 `f2d4fc7` 实际每 2,048 段减少 `10,235` 个 `vector-cells` 分配。因此保留现有 `djot--edit-prose-rule`，不做额外复杂化。
- **其余热点核查**：`djot--push-inlines`、`djot--block-parse`、`djot--render-html-string`（已含整篇 `&<>` 快筛与分块拼接）和 `djot--edit-rebuild` 均符合算法与字节码预期，未发现其余能在不引入额外复杂度前提下带来 ≥ 5% 端到端净收益的改动。J7 试验到此结束。
