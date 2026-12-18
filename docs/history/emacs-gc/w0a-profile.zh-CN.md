# Windows Emacs C 层分配画像（W0a）

**日常 Djot 批处理编辑几乎不触发 C 层堆分配，GUI 重显示 6～7 ms 耗时的大头也不在 C 层 `xmalloc`；本次画像意外定位到一个真实高频浪费：`igc_on_idle` 每次空闲轮询无条件调用 `shrink_regexp_cache`，导致 GUI 编辑时每秒产生约 9,000 次无意义 `xrealloc`（占 GUI C 层堆操作次数的 96% 以上）。**
在编码转换与文件写入场景下，C 层堆分配的绝对大头则集中在 `coding_alloc_by_realloc` 与 `encode_coding_object`。

## 插桩口径、边界与观测开销

基于 [W0 混合分配器分支](w32heap-hybrid.zh-CN.md)（`feature/w32heap-hybrid` `cf7c31e186b`）切出独立分支 `feature/w0a-alloc-profile`（`1e4d7e6707e` + `fe0e83b568e`），使用相同配置（MPS + AOT + `--enable-gcc-warnings=no`）构建。

- **三层无重复计数路径**：
  1. `heap`：`src/alloc.c` 的 `xmalloc`、`xzalloc`、`xcalloc`、`xrealloc`、`xfree`，并在 `xnmalloc`、`xnrealloc`、`xpalloc`、`xstrdup`、`xlispstrdup`、`record_xmalloc`、`igc_xzalloc_ambig`、`igc_realloc_ambig`、`igc_xpalloc_*` 透传真实调用点；
  2. `buf_heap` / `buf_va`：`src/w32heap.c` 的 `mmap_alloc`、`mmap_realloc`、`mmap_free`（不经 `xmalloc`，零重复计数），在 `src/buffer.c` 透传调用点，单独记录 `VirtualAlloc` 预留/提交/撤销/迁移次数与字节数；
  3. `mps_vm`：`mps/code/vmw3.c` 的 `VMInit`/`VMFinish`/`VMMap`/`VMUnmap` 直接统计 MPS 的系统虚拟内存操作，与 C 堆分开报告。
- **三类释放途径区分**：
  - `explicit`（主动释放）；
  - `unwind`（`src/eval.c:do_one_unbind` 的 `SPECPDL_UNWIND*` 栈展开清理）；
  - `gc_finalize`（`src/igc.c:finalize` 触发的终结清理）。
- **未覆盖路径（已知边界）**：
  - 第三方 DLL 内部堆分配（HarfBuzz、FreeType、Uniscribe/DirectWrite、GDI、libgccjit、libxml2、librsvg、GnuTLS、SQLite 等）；
  - 极少数绕过 `xmalloc` 直接调用 CRT `malloc` 的 C 代码（如 `w32fns.c` 7 处、`w32xfns.c` 4 处、`w32notify.c` 3 处、`w32.c` 2 处、`pdumper.c` 5 处）及 Gnulib 内部 `malloc`；
  - `SAFE_ALLOCA` 小于 16 KiB 时走 C 栈 `alloca`。
- **隐私与最小化**：统计模块自身哈希表全部通过 `VirtualAlloc` 独立分配，不调用 `malloc`、不自递归；落盘仅保留相对代码偏移（RVA，离线经 `objdump` + `addr2line` 还原为 `函数 (文件:行号)`）和汇总计数，不记录任何缓冲区正文和原始堆地址。

### 开关插桩开销标定（三轮轮换中位数）

对比未插桩基线（`base`）、插桩关闭（`prof_off`）和插桩开启（`prof_on`），原始数据见 [overhead.csv](w0a-profile/overhead.csv)。

| 负载 | `base` ms | `prof_off` ms | `off/base` | `prof_on` ms | `on/base` | `base` 私有内存 | `off` 私有内存 | `on` 私有内存 | 内存增量 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `temp` | 19.79 | 17.64 | −10.9% | 20.89 | +5.6% | 60.9 MiB | 61.1 MiB | 78.7 MiB | +17.8 MiB |
| `pool` | 56.27 | 58.12 | +3.3% | 56.82 | +1.0% | 59.3 MiB | 59.6 MiB | 77.1 MiB | +17.8 MiB |
| `grow` | 48.12 | 49.13 | +2.1% | 48.81 | +1.4% | 59.5 MiB | 59.7 MiB | 77.2 MiB | +17.8 MiB |
| `regex` | 117.49 | 118.67 | +1.0% | 117.01 | −0.4% | 59.5 MiB | 59.7 MiB | 77.2 MiB | +17.8 MiB |
| `coding` | 116.66 | 116.70 | +0.0% | 116.84 | +0.2% | 62.0 MiB | 61.8 MiB | 79.7 MiB | +17.7 MiB |
| `fileio` | 626.41 | 639.36 | +2.1% | 613.51 | −2.1% | 92.5 MiB | 92.8 MiB | 110.3 MiB | +17.8 MiB |
| `edit` | 60.23 | 61.06 | +1.4% | 59.14 | −1.8% | 61.5 MiB | 61.8 MiB | 79.3 MiB | +17.8 MiB |
| `split` | 144.07 | 137.17 | −4.8% | 137.88 | −4.3% | 62.4 MiB | 62.6 MiB | 80.2 MiB | +17.8 MiB |
| `heading` | 206.37 | 191.92 | −7.0% | 195.55 | −5.2% | 61.9 MiB | 62.1 MiB | 79.6 MiB | +17.8 MiB |

关闭插桩时时间开销在噪声带内、内存增量约 **+0.2 MiB**（表延迟初始化）；开启插桩时时间开销在常规负载下 **< 2%**（极端小缓冲高频循环 `temp` 约 +5.6%），固定占用约 **+17.8 MiB** 私有内存用于追踪表。

## 14 项负载分层总览

完整汇总见 [categories.csv](w0a-profile/categories.csv)、[subsystems.csv](w0a-profile/subsystems.csv)、[sites.csv](w0a-profile/sites.csv) 和 [histograms.csv](w0a-profile/histograms.csv)。

| 负载 | `heap` 次数 | `heap` 累计 MiB | `heap` 峰值 MiB | `buf_heap` 次数 | `buf_va` 次数 | `buf_va` 累计 MiB | MPS 提交 MiB | 释放（主动/展开/GC） |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `gui-edit` (200 步) | 52,113 | 6.15 | 0.01 | 0 | 0 | 0.00 | 2.29 | 1,951 / 0 / 0 |
| `gui-heading` (120 步) | 31,486 | 2.69 | 0.01 | 0 | 0 | 0.00 | 0.62 | 726 / 0 / 0 |
| `djot-edit` (6,000 步) | 22 | 0.00 | 0.00 | 0 | 0 | 0.00 | 2.42 | 0 / 0 / 0 |
| `djot-split` (640 步) | 21 | 0.00 | 0.00 | 0 | 0 | 0.00 | 0.35 | 0 / 0 / 0 |
| `djot-heading` (480 步) | 22 | 0.00 | 0.00 | 0 | 0 | 0.00 | 0.69 | 0 / 0 / 0 |
| `djot-render` (480 次) | 23 | 0.00 | 0.00 | 0 | 0 | 0.00 | 0.31 | 0 / 0 / 0 |
| `djot-rolling` (1,000 篇) | 1,893 | 0.63 | 0.03 | 2,000 | 0 | 0.00 | 70.91 | 2,855 / 0 / 0 |
| `regex` | 5,443 | 1.20 | 0.00 | 27 | 137 | 70.75 | 0.00 | 2,443 / 2,940 / 0 |
| `coding` | 9,891 | 75.58 | 0.75 | 8 | 61 | 21.34 | 2.70 | 2,439 / 26 / 0 |
| `fileio` | 484 | 144.87 | 8.07 | 2 | 2 | 16.25 | 33.53 | 306 / 2 / 0 |
| `temp` (3,000 次) | 23 | 0.00 | 0.00 | 6,000 | 0 | 0.00 | 1.47 | 0 / 3,000 / 0 |
| `pool` (2,048 并发) | 23 | 0.00 | 0.00 | 4,096 | 0 | 0.00 | 0.03 | 2,048 / 0 / 0 |
| `grow` (64 MiB) | 23 | 0.00 | 0.00 | 1 | 242 | 4,053.49 | 0.00 | 1 / 0 / 0 |
| `ramp` (128 MiB) | 23 | 0.00 | 0.00 | 1 | 287 | 8,293.46 | 0.00 | 1 / 0 / 0 |

GUI 画像同步测得 `gui-edit` 单步 P50 **6.42 ms**（重显示 **6.07 ms**）、`gui-heading` P50 **7.89 ms**（重显示 **7.49 ms**）。

## 优先调查的调用点与依据

1. **`shrink_regexp_cache`（`search.c:150`）← `igc_on_idle`（`igc.c:4901`）——优先级最高（明确可优化缺陷）**
   - **实测数据**：`gui-edit`（200 步，约 5.6 秒）中触发 **50,160 次 `xrealloc`**（占 GUI C 层堆操作 **96.3%**，峰值活跃仅 1.3 KiB）；`gui-heading`（120 步）中触发 **30,760 次**（占 **97.7%**）。
   - **根因**：`igc_on_idle` 每次事件循环空闲轮询都无条件调用 `shrink_regexp_cache()`（200 步期间共 2,508 次），而 `shrink_regexp_cache()` 未判断 `cp->buf.allocated != cp->buf.used`，对全部 20 个已收缩的缓存槽反复执行无意义 `xrealloc`。
   - **建议**：在 `shrink_regexp_cache` 增加 `cp->buf.allocated != cp->buf.used` 守卫（或避免在每次 `igc_on_idle` 轮询调用），即可直接削减 GUI 模式下 >96% 的 C 层堆调用。
2. **`coding_alloc_by_realloc`（`coding.c:1004`）与 `encode_coding_object`（`coding.c:8506`）——编码与写文件绝对大头**
   - **实测数据**：`coding` 中合计 **9,816 次 / 71.0 MiB**（其中 `coding_alloc_by_realloc` 7,404 次 / 67.0 MiB，97% 寿命 `<10 µs`）；`fileio` 中合计 **304 次 / 141.0 MiB**（单块峰值 8.0 MiB，占 `fileio` C 堆总字节的 97%）。
   - **依据**：编码转换与 `write-region` 每次都在 C 堆上重新分配、扩容并立刻销毁临时输出缓冲；若涉及大文件写出或高频编码，这是 C 层堆字节与扩容次数的首要热点。
3. **`bidi_shelve_cache`（`bidi.c:1012`）——重显示路径唯一高频 C 堆分配点**
   - **实测数据**：`gui-edit` 200 步内 719 次（~3.6 次/步，每次 ~4.3 KiB，合计 3.08 MiB，峰值 4.6 KiB，寿命 `<1 ms`，100% 主动释放）；`gui-heading` 120 步内 240 次（2 次/步，1.11 MiB）。
   - **依据**：它是 GUI 重显示路径本身最频繁的 `xmalloc/xfree` 点，虽然总耗时相对 6～7 ms 绘制占比仍小，但结构上适合观察单槽复用收益。
4. **`Freplace_match`（`search.c:2633`）与 `memo_init_failures` / `memo_bits`（`regex-emacs.c:4345, 4350, 4294`）——正则短命分配热点**
   - **实测数据**：`regex` 负载中 `Freplace_match` 2,197 次主动分配（~128 B，`<10 µs`）；`memo_init_failures` + `memo_bits` 2,940 次分配（32 B～1 KiB，`<10 µs`），100% 经栈展开（`unwind`）释放。
5. **缓冲区正文（`make_gap_larger` `insdel.c:492`）——已由 W0 混合分配器覆盖**
   - `djot-rolling` 的 1,000 篇真实文章与 `temp`/`pool` 全部落在 `buf_heap`（`<= 64 KiB`，0 次 `VirtualAlloc`，`temp` 3,000 次 100% 经 `unwind` 释放、99.3% `<10 µs`）；
   - `grow`（64 MiB）与 `ramp`（128 MiB）分别只执行 9 / 10 次 `MEM_RESERVE` 和 242 / 287 次增量 `MEM_COMMIT`；日常 `djot-edit`/`split`/`heading`/`render` 正文分配为 **0 次**。

## 总体判断

1. **批处理与 GUI 日常编辑的瓶颈不在 C 层通用堆或 `w32heap.c`**：批处理 Djot 6,000 步几乎零 C 堆分配，50 篇轮换索引的大头是 MPS（70.91 MiB 提交 vs C 堆 0.63 MiB）；GUI 重显示每帧 6～7 ms 的主要开销在绘制/字体整形与 `xdisp.c` 计算本身，而非 C 堆分配。
2. **真正值得顺手修复的 C 层热点非常集中**：优先级第一是 `shrink_regexp_cache` 在 `igc_on_idle` 下的 96% 无效 `xrealloc` 空转；其次只在编码/写文件密集场景关注 `coding_alloc_by_realloc`。
