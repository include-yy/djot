# Emacs MPS 统计接口校验

2026-12-17，沿用 [M0 的两套构建](gc-study.zh-CN.md#测试条件)。以下结论限于
Emacs 32.0.50 `feature/igc3` 的 `0ce5e0dbec2244d9c499e969a9ba0c5b3c2cabcd`，
内含 MPS 1.118.0。源码位置均相对于这份 Emacs 归档。

**测交互延迟时关掉日志和堆快照。** 要知道回收发生了几次，另跑一次带消息的相同负载。
要知道哪些对象还占空间，在独立进程的固定检查点取快照。保留自然状态和强制回收后的结果。

| 想测什么 | 这版可用的办法 | 限制 |
|---|---|---|
| 操作延迟、吞吐量、工作集 | 两版用同一回放和进程采样 | 可直接比较，单次慢操作包含应用和系统开销 |
| 各类对象累计分配 | 普通版用 `memory-use-counts` | MPS 七项校验均失败，正式数据留空 |
| MPS 累计分配规模 | 诊断输出的 `allocMutatorSize` 差值 | 只适合粗估较大批次，无法分解到类型 |
| 对象占用 | `igc-info`，按名称读数量、字节和最大值 | 自然快照含尚未回收的对象，扫描会干预回收 |
| MPS 回收周期、原因和本轮存活量 | 开启 `garbage-collection-messages`，分别数开始和结束 | 两端可能跨出采样窗口，不能由时间差推算暂停 |
| 追踪耗时 | 调试输出的 `tracedTime` 增量 | 只覆盖部分工作，不能与普通版 `gc-elapsed` 等同 |
| 单次自动回收暂停、各代晋升字节 | 以上接口无法给出 | 如有需要，另用隔离构建插桩并量化开销 |

## 从 igc.el 入手

在 MPS 版求值 `(require 'igc)`，然后运行 `M-x igc-stats`。在 `*igc*` 按
`a s` 取 A，切回文章做一次操作，再回到统计缓冲区按 `b s d` 看 B 减 A。
`n` 切换精确数字，`c` 请求完整回收，之后还需按 `s` 重新采样。
`M-x igc-roots-stats` 看根的数量和范围，无法据此得知它们各自保留了多少对象。

`lisp/emacs-lisp/igc.el` 的 `igc--diff` 只保留两边都有数量且数量变化的行。
这会漏掉 `committed` 等没有数量的行，也会漏掉向量个数相同而字节数不同的情况。
脚本可直接从一次快照选出多个字段，避免重复扫描。

```elisp
(let ((info (igc-info)))
  (mapcar (lambda (name) (assoc name info))
          '("committed" "spare-committed" "reserved" "pause-time"
            "IGC_OBJ_CONS" "IGC_OBJ_STRING" "IGC_OBJ_STRING_DATA"
            "PVEC_NORMAL_VECTOR")))
```

对象行是 `(名称 数量 字节数 最大对象字节数)`。字符串头和数据分开计。
`src/igc.c` 的 `collect_stats` 同时记录 `IGC_OBJ_VECTOR` 总类和 `PVEC_*` 子类，
两者相加会重复。特殊行读第三列，`reserved` 为保留地址空间，`committed` 为已提交字节，
`spare-committed` 是其中可复用的空闲部分。三者都不能代替进程工作集。
`pause-time` 是暂停目标（本次 0.01 秒），不能用它报告实测暂停。

### 定时导出注意事项

**此提交建议避开 CSV 定时导出。** 在 `igc--collect-stats-csv` 中，
`save-buffer` 位于 `with-current-buffer` 之外，定时器可能保存恰巧处于当前状态的其他文件。
实际用临时文件复现，CSV 缓冲区收到了数据，磁盘上没有 CSV，另一个临时文件却被保存。
改用 `M-x igc-start-collecting-stats` 的 SQLite 选项，在这台机器上一次写入 77 行。
完成后用 `M-x igc-stop-collecting-stats` 停止。两种格式只导出时间、类型、数量和值。

以下最小复现只在独立的 `-Q --batch` 进程运行，文件名均指向新建临时目录。
取消定时器后直接执行一次同一回调，排除调度影响。另用真正的定时器也观察到相同结果。

```elisp
(require 'igc)
(let* ((dir (make-temp-file "igc-test-" t))
       (csv (expand-file-name "stats.csv" dir))
       (other (expand-file-name "other.txt" dir)))
  (with-current-buffer (find-file-noselect other)
    (insert "temporary")
    (unwind-protect
        (progn
          (igc-start-collecting-stats 'csv csv 60)
          (cancel-timer igc--collect-timer)
          (igc--collect-stats-csv)
          (prin1 (list (file-exists-p csv) (file-exists-p other)
                       (buffer-modified-p (get-file-buffer csv)))))
      (igc-stop-collecting-stats))))
```

## 已知分配与快照

[校验程序](../../../bench/bench-gc-probe.el)分别创建 0 和 4,096 组对象。两边都保留一个向量，
首槽为列表，其余每组三槽存放带一个字符属性的 8 字符字符串、浮点数和新符号。
设置属性还会分配属性列表和区间。四轮按同轮空组扣除固定开销，结果一致。

| 普通 GC 计数器 | [累计增量](gc-probe/counters.csv) | MPS 快照行 | [保留时多出的对象](gc-probe/objects.csv) | 多出的字节 |
|---|---:|---|---:|---:|
| cons | 12,288 | IGC_OBJ_CONS | 12,288 | 294,912 |
| 浮点数 | 4,096 | IGC_OBJ_FLOAT | 4,096 | 65,536 |
| 向量槽 | 12,288 | PVEC_NORMAL_VECTOR | 0 | 98,304 |
| 符号 | 4,096 | IGC_OBJ_SYMBOL | 4,096 | 229,376 |
| 字符 | 32,768 | IGC_OBJ_STRING_DATA | 4,096 | 98,304 |
| 区间 | 8,192 | IGC_OBJ_INTERVAL | 8,192 | 524,288 |
| 字符串 | 4,096 | IGC_OBJ_STRING | 4,096 | 163,840 |

MPS 的 `memory-use-counts` 原始读数之差全为零。上表右侧来自独立的堆快照。
保留引用并完整回收后（`held`），与刚解除引用时（`dropped`），七行差值相同。
再次完整回收后（`after`），这些差值全部归零。单个进程内直接相减还会混入快照自身创建的对象。

## 回收请求和消息

[请求记录](gc-probe/requests.csv)保留原始 `gcs-done` 和 `gc-elapsed` 增量。
对每个构建、每种对象规模各测四轮。以下按调用汇总，每行八次，时间取中位数。

| 构建及调用 | 调用 ms | 计数增量 | 累计时间增量 ms | 该阶段收到的 MPS 消息 |
|---|---:|---:|---:|---|
| 普通版 `garbage-collect` | 12.88 | 1 | 8.871 | 不适用 |
| MPS 版 `garbage-collect` | 3.92 | 1 | 0.024 | 无 |
| MPS `(igc--collect)`，保留对象 | 44.83 | 0 | 0 | 每次一条开始和一条结束 |
| MPS `(igc--collect)`，解除引用后 | 33.59 | 0 | 0 | 每次一条开始和一条结束 |
| MPS `(igc--collect t)` | 22.82 | 0 | 0 | 每次只有开始 |
| 紧接增量请求的 `(igc-info)` | 10.31 | 0 | 0 | 每次只有结束 |

- `src/alloc.c` 的 `garbage_collect` 在 MPS 下仍执行部分清理并更新传统统计，
  普通标记清扫逻辑被条件编译排除。MPS 的同步完整回收走 `src/igc.c` 的
  `igc_collect`，交互入口为 `M-x igc-collect`。表中调用耗时包含各自的附加操作，
  例如普通接口会生成堆统计。它们不能用来比较两种回收器的速度。
- `igc--collect t` 只请求开始增量完整回收，调用本身也有明显开销。
  `igc-info` 通过 `walk_pool` 在遍历前调用 `mps_arena_park`。
  `mps/code/traceanc.c` 的 `ArenaPark` 会先完成当前回收，随后才允许扫描。
  因此读快照会改变后续延迟分布。无进行中回收时，取快照本身不会主动发起完整回收。
- 对照[消息记录](gc-probe/messages.csv)，在诊断窗口前先关日志并用
  `(igc--process-messages)` 处理积压，再动态绑定 `garbage-collection-messages` 为 `t`，
  结束前再处理一次。每个校验阶段也在操作后处理消息。阶段名表示消息被看到的区间。
  `src/igc.c` 的 `process_one_message` 在处理消息时判断是否输出，并丢弃已处理的消息。
  `igc--process-messages` 还会处理终结等事务，不能当作普通的只读查询。
- 按归档内 `mps/manual/source/topic/collection.rst`，结束消息的 `condemned` 为本轮纳入回收的
  估计字节数，`live` 为其中存活的字节数，`not_condemned` 为相关池中未纳入本轮的估计字节数。
  小回收的 `live` 只覆盖一部分堆。消息时间戳之间还可以运行应用代码。

## 更底层的 arena 统计

`igc-describe-arena` 用 `igc--describe-arena` 取得调试报告。本机没有 `open_memstream`，
C 函数直接向标准错误写出详情，返回字符串只提示输出位置。在独立批处理进程中抓取，
仅保留[数字字段](gc-probe/arena.csv)，原始输出含地址。调试格式可能随构建变化。

`mps/code/global.c` 的 `GlobalsDescribe` 输出累计值。按 `mps/code/mpmst.h` 和
`buffer.c`，`fillMutatorSize` 和 `emptyMutatorSize` 记录分配缓冲区的填充和退回量，
`allocMutatorSize` 在缓冲区脱离时结算，接入时还可能调减。用单次 `make-list` 校验，
每个 cons 在本构建的快照中占 24 字节。四轮各规模差值相同。

| 列表长度 | 预期字节 | `allocMutatorSize` 增量 | 少计 |
|---:|---:|---:|---:|
| 0 | 0 | 0 | 0 |
| 32 | 768 | 0 | 100% |
| 4,096 | 98,304 | 92,392 | 6.01% |
| 65,536 | 1,572,864 | 1,565,512 | 0.47% |

这给 M5 提供了大批量分配的交叉检查办法。误差随缓冲区余量和分配方式变化，
不能把上表作为固定修正系数。尤其不能据此判断某个按键零分配。

`tracedTime` 由 `mps/code/arena.c` 的 `ArenaAccumulateTime` 累加，
调用点在 `global.c` 的轮询和步进，以及 `traceanc.c` 的 `ArenaPark`。
例如启动完整回收的 `TraceStartCollectAll` 在两次 park 之间，计时没有覆盖整个调用。
本组 16 次同步完整回收的调用时间中位数为 47.15 ms，前后 `tracedTime` 差值中位数为
0.041 秒。它不能还原每次暂停，也无法解释全部回收开销。

## 诊断开销

沿用 M0 的单篇编辑回放，默认 MPS，每轮 6,000 步，每组四轮。日志指 MPS 消息，
快照为每 400 步调用一次 `igc-info`，计入当步时间，无文件导出。各组均在窗口前后处理消息。
下表耗时单位为 ms。分位数和吞吐量取[各轮结果](gc-probe/edits.csv)的中位数，
最慢一步和工作集取四轮最大值，超时次数为四轮共 24,000 步的合计。

| 诊断 | P50 | P99 | P99.9 | 最慢一步 | >8 ms | >16 ms | 步/秒 | 工作集 MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 关闭 | 0.071 | 0.218 | 0.598 | 11.17 | 12 | 0 | 12,694 | 71.8 |
| 仅日志 | 0.071 | 0.204 | 0.908 | 12.46 | 15 | 0 | 12,375 | 73.8 |
| 仅快照 | 0.070 | 0.218 | 10.492 | 16.18 | 62 | 1 | 9,570 | 73.3 |
| 日志与快照 | 0.069 | 0.225 | 10.139 | 20.65 | 56 | 1 | 9,977 | 71.8 |

- 两组日志每轮都记录到 5 次第 0 代容量触发的小回收开始和 5 次结束，共 40 对。
  所有回放的 `raw_gcs` 和 `raw_gc_ms` 增量均为零。有效指标列 `gcs`、`gc_ms`、
  `gc_steps` 与三项分配计数留空。未开日志的组也不填开始和结束次数。
- 仅快照时，每轮 15 次采样耗时之和的中位数为 141.18 ms，单次耗时的轮内中位数再取
  四轮中位数为 8.91 ms。相对关闭诊断，同轮操作总耗时增加 98.55～224.26 ms。
  只开日志时同轮差值为 −42.03～142.37 ms，两轮增、两轮减，无法分离稳定的日志成本。
- `total_ms` 是操作时间之和，吞吐量按它计算。`window_ms` 还包括定位、主动等待、
  工作集采样和末尾处理消息，调度波动较大。表中是批处理操作延迟，GUI 输入与重显示留待 M2。

## 复现

使用 [M0 的工具链与博客语料](gc-study.zh-CN.md#复现)，Djot 运行时代码为 `e306339`。
从仓库根目录运行，选择新的输出目录。驱动用普通版严格编译一次，两版均显式加载同一批
`.elc`，关闭按需原生编译。每个条件独立启动 `-Q --batch`，四轮轮换位置，
不使用随机数。普通 GC 使用 64 MiB 阈值校验，40 步短跑 5.551 ms，期间无回收。

```sh
python -B bench/gc_probe.py --classic /path/to/classic/src/emacs.exe --mps /path/to/mps/src/emacs.exe --output scratch/gc-probe
```

[驱动](../../../bench/gc_probe.py)输出六份 CSV 和本机构建信息。每次回放核对原文、
事件和 HTML，各轮 HTML 的 SHA-256 与 M0 相同，为
`64c27872fcc68ed71100625da20e524ab2b66726eb22da3771b90cbbe2840f9b`。
基准只在独立进程中请求回收，未更改 Djot 的运行时或个人配置。
