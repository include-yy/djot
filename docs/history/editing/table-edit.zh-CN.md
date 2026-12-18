# 顶层表格编辑

2026-12-13，Windows，Emacs 32.0.50，字节码。用同一个[编辑基准](../../../bench/bench-edit.el)
分别加载 `f7a7f92` 和本次工作区的编辑模块。核心解析器相同。复用[大文档基准](buffer-edit.zh-CN.md)
的三档输入，在中间一份指南的 `| Marker` 后插入 `x`，计时至 `djot-buffer-events` 返回完整快照。
这里只建立编辑范围索引。局部 GC 阈值 64 MiB，计时期间没有 GC。

| 输入字节 | 原耗时 ms | 局部更新 ms | cons | 字符串字符 | 向量槽位 |
|---:|---:|---:|---:|---:|---:|
| 25,520 | 2.5034 | 0.1207 | 10,343 → 2,832 | 77,893 → 4,114 | 18,386 → 56 |
| 255,200 | 23.0987 | 0.3227 | 102,557 → 24,207 | 779,065 → 4,114 | 182,717 → 56 |
| 1,046,320 | 99.2506 | 1.1935 | 420,183 → 97,832 | 3,195,453 → 4,114 | 748,746 → 56 |

[原始数据](table-edit.csv)中的 `before` 和 `after` 分别为两版结果，保留五次计时及中位数，
分配量在计时外另测一次。表格编辑的 `new_context` 从 `t` 变为 `nil`。首次建立索引时，
最大样本需要额外的 1,230 个 cons 和 1,722 个向量槽位来登记 246 张表格。

每档都只重读同一大小的表格，所以重读时的字符串和向量分配稳定。返回快照仍需重新串联
整篇文档的事件，cons 数随文档增长。**局部更新仍需读取整张表**，这里的加速比不能外推到
只有一张超大表格的文档，也不包括生成 HTML 预览。

## 验证边界

- `djot-test-incremental-table-cells` 和 `djot-test-incremental-table-context`
  覆盖多处编辑、表格属性、带属性的题注、CRLF、缺失末行 LF、转义和代码中的竖线。
  核对表外事件共享、块位置、前向引用和原快照。
- `djot-test-incremental-table-rebuild` 检查跨块删除、列数、缩进、对齐行、题注、
  脚注和引用变化。`djot-test-incremental-table-batch-fallback` 检查后一次验证失败时，
  已准备好的另一张表也没有被写回旧事件组。
- 原有 336 步随机回放中，局部更新从 168 次增至 179 次。编辑起点位于表格的 21 步中，
  11 步复用索引，10 步重建。其他块类型的两条路径计数均未变化。
- `djot-bench-edit-tables` 在六份小文档的每个字符位置及末尾独立尝试 14 种插入和一次
  最多两个字符的删除，包含末尾的空删除。3,255 组中 642 组复用索引，2,613 组重建。
  样本包含表格周围的正文。逐组核对全量事件、HTML、原快照及修改位置和文末的块边界。

## 复现

按[验证修改](../../architecture.zh-CN.md#验证修改)编译，在新进程运行以下命令。
比较旧版时，将第一条命令中的编辑模块换为从 `f7a7f92` 单独提取并编译的 `djot-incremental.elc`。
结果表使用 `first-events` 和 `table` 两组记录。

```sh
emacs -Q --batch -L . -l ./djot.elc -l ./djot-incremental.elc \
  -l bench/bench-scaling.elc -l bench/bench-edit.elc -f djot-bench-edit
emacs -Q --batch -L . -l ./djot.elc -l ./djot-incremental.elc \
  -l bench/bench-edit.elc -f djot-bench-edit-check -f djot-bench-edit-tables
```
