# Windows 内存管理职责整理与混合缓冲区分配器

**清理 `w32heap.c` 历史私有堆后，通用分配直接回归系统 UCRT，缓冲区正文按 64 KiB 阈值分流（小块走 UCRT、大块走增量 `VirtualAlloc`）即可用净减 278 行代码同时覆盖小缓冲区与大缓冲区场景。**
无第三方依赖、无全局链表、无固定虚拟地址槽位；日常 Djot 编辑与 GUI 输入延迟与原版持平，大缓冲区追加比原版快 25%～27%（跨 1 GiB 最高快 20 倍），销毁后物理内存立即归还系统。

## 职责梳理与问题定位（W0）

对照原版 `0ce5e0dbec2244d9c499e969a9ba0c5b3c2cabcd`、[M5a 的 mimalloc 分支](gc-allocator.zh-CN.md)与 [M5b 的 64 MiB 固定槽位原型](gc-arena.zh-CN.md)，原版 `src/w32heap.c`（554 行）混杂了三类职责：

1. **通用堆包装（约 260 行）**：通过 `nt/inc/ms-w32.h` 宏劫持 `malloc/realloc/free/calloc` 到函数指针 `the_*_fn`，在 `init_heap` 中 `HeapCreate` 私有 Win32 堆。实际仍走 Win32 LFH，性能与 UCRT 无显著差异，却遗留了 `unexec` 时代的 `FREEABLE_P`、Win9x 对齐包装、无锁更新的伪 `sbrk(0)` 水位线、未检查溢出的 `sys_calloc`，以及与第三方 DLL/UCRT 的双堆割裂隐患。
2. **缓冲区正文 `mmap_*` 路径（约 165 行）**：仅被 `src/buffer.c` 的 `alloc_buffer_text`、`enlarge_buffer_text`、`free_buffer_text` 调用（均已受 `block_input` 与 `pdumper_object_p` 保护），同时决定 `src/insdel.c` 的 `make_gap_smaller` 开关。它是全平台唯一仍启用 `USE_MMAP_FOR_BUFFERS` 的路径——Linux 靠 glibc + `mremap`，FreeBSD 靠 `jemalloc`，而 Windows 缺乏 `mremap` 且 UCRT 大块 `realloc` 不做指数预留。原版路径的真实缺点在于：
   - 1 KiB 小缓冲区也执行 `VirtualAlloc(RESERVE)` + `MEM_COMMIT` + `MEM_RELEASE`；
   - 每次 `mmap_realloc` 需调用 1～2 次 `VirtualQuery`；
   - 增量扩容调用 `VirtualAlloc(*var, nbytes, MEM_COMMIT, ...)` 从第 0 字节重扫整段已提交页表，单步 P99 随正文大小线性上升；
   - `MEM_COMMIT` 失败时遗漏 `VirtualFree(MEM_RELEASE)`，泄漏预留区；
   - `MAX_BUFFER_SIZE` 写死 512 MiB（32 位遗留），Win64 跨过 512 MiB 后的下一次扩容退化为无倍增预留的频繁整块拷贝。
3. **系统兼容函数（约 80 行）**：`getpagesize`、`getrlimit`、`setrlimit` 与堆分配无关，迁入 `src/w32.c`；`w32heap.h` 中残留的 `file_data` 与 `open_input_file` 辅助移回唯一调用者 `src/w32proc.c`。

Lisp 对象继续由 `src/alloc.c`（普通 GC）或 `src/igc.c` + `mps/code/vmw3.c`（MPS）独立管理。

## 混合分配器设计（`feature/w32heap-hybrid`）

基于 `feature/igc3`（`0ce5e0dbec2`）在独立分支 `feature/w32heap-hybrid`（提交 `cf7c31e186b`）修改 10 个文件，**+296 / -574 行（净减 278 行）**：

- **通用堆回归 UCRT**：移除 `ms-w32.h` 分配宏、`init_heap`、私有 `HeapCreate`、`sbrk` 与 Win9x 代码；在 `src/alloc.c` 的 `xrealloc` 保留 Windows 零字节转 1 字节保护，避免 UCRT `realloc(ptr, 0)` 释放原块。
- **32 字节内联块头**：在返回给 `b->text->beg` 的指针前放置 16 字节对齐的 `struct w32_buf_hdr { size, committed, reserved, pad }`（Win64 为 32 字节、Win32 为 16 字节）。`mmap_realloc` / `mmap_free` 经一次指针回退即 O(1) 定位，彻底消除 `VirtualQuery`、全局链表和锁。
- **小大阈值分流（带滞回）**：`<= 64 KiB`（对齐 Windows 64 KiB 保留粒度）走 UCRT 堆（`reserved == 0`）；`> 64 KiB` 走 2x `VirtualAlloc` 预留；从大块缩容至 `<= 16 KiB` 时回落到 UCRT 并立即 `MEM_RELEASE` 释放预留区，防止临界震荡。
- **增量页提交与缺陷修复**：扩容仅提交新增尾页 `VirtualAlloc(hdr + committed, need - committed, MEM_COMMIT)`；缩容按精确页边界 `MEM_DECOMMIT`；修复 commit 失败泄漏保留区；Win64 倍增上限放宽至 4 GiB（失败自动回退 1x 预留）。

## 测量结果

以下批处理数据取自 [runs.csv](w32heap-hybrid/runs.csv) 的五轮轮换中位数（`gc_allocator.py` 中 `arena` 列对应本次 `hybrid` 构建）。`stock`、`ucrt` 与 `hybrid` 使用同一基线源码与配置（127 个原生单元，`hybrid` 与 `stock` 的 `config.h` 零宏差异；首轮因 worktree 含 `.git` 自动触发 `GCC_LINT=1` 令 `split`/`heading` 偏慢 2%～3%，显式关闭 `--enable-gcc-warnings=no` 重建后消失）。

### 缓冲区与 Djot 批处理（ms，五轮中位数）

| 负载 | `stock` | `ucrt` | **`hybrid`** | `mi` | `hybrid` vs `stock` |
|---|---:|---:|---:|---:|---:|
| `temp` 3,000 次 1 KiB 新建销毁 | 19.93 | 7.03 | **7.32** | 9.49 | **−63.3%** (5/5) |
| `pool` 2,048 并发 1 KiB 交错销毁 | 65.48 | 53.06 | **54.07** | 52.92 | **−17.4%** (5/5) |
| `grow` 分块追加 64 MiB | 60.09 | 524.43 | **45.22** | 84.57 | **−24.8%** (5/5) |
| `ramp` 分块追加 128 MiB | 121.28 | 1,115.14 | **88.26** | 184.68 | **−27.2%** (5/5) |
| `edit` 普通输入 6,000 步 | 433.17 | 439.87 | 444.51 | 440.74 | +2.6% (1/5) |
| `split` 拆合段落 640 步 | 416.47 | 401.33 | **414.58** | 426.02 | −0.5% (4/5) |
| `heading` 改标题 480 步 | 440.34 | 435.92 | **436.11** | 432.79 | −1.0% (3/5) |

（早先 11 项全量跑中，`preview`、`render`、`immediate`、`rolling` 亦在 `stock` 误差带内。）

### 缓冲区内存与尾延迟（五轮中位数，最大值取五轮最大）

| 负载 | 构建 | 存活私有提交 | 销毁后私有提交 | 单步 P99 | 最大单步 | >16 ms 合计 |
|---|---|---:|---:|---:|---:|---:|
| `pool` (2,048 并发) | `stock` | 67.9 MiB | 59.7 MiB | 0.07 ms | 0.50 ms | 0 |
| `pool` (2,048 并发) | `ucrt` | 65.2 MiB | 59.5 MiB | 0.07 ms | 0.63 ms | 0 |
| `pool` (2,048 并发) | **`hybrid`** | **65.1 MiB** | **59.4 MiB** | **0.07 ms** | **0.14 ms** | **0** |
| `pool` (2,048 并发) | `mi` | 64.6 MiB | 65.0 MiB | 0.06 ms | 0.13 ms | 0 |
| `grow` (64 MiB) | `stock` | 124.4 MiB | 59.7 MiB | 0.32 ms | 6.82 ms | 0 |
| `grow` (64 MiB) | `ucrt` | 124.5 MiB | 58.8 MiB | 6.69 ms | 10.60 ms | 0 |
| `grow` (64 MiB) | **`hybrid`** | **124.2 MiB** | **59.4 MiB** | **0.08 ms** | **4.42 ms** | **0** |
| `grow` (64 MiB) | `mi` | 271.0 MiB | 271.0 MiB | 1.41 ms | 6.66 ms | 0 |
| `ramp` (128 MiB) | `stock` | 189.8 MiB | 59.7 MiB | 0.51 ms | 10.52 ms | 0 |
| `ramp` (128 MiB) | `ucrt` | 189.9 MiB | 58.9 MiB | 11.48 ms | 21.91 ms | 21 |
| `ramp` (128 MiB) | **`hybrid`** | **189.0 MiB** | **58.8 MiB** | **0.07 ms** | **10.06 ms** | **0** |
| `ramp` (128 MiB) | `mi` | 463.5 MiB | 463.6 MiB | 2.20 ms | 10.02 ms | 0 |

增量页提交把 64/128 MiB 追加的单步 P99 从 `stock` 的 0.32 / 0.51 ms 压平到 **0.08 / 0.07 ms**，且销毁后立即归还物理内存，无 `mi` 的 271 / 463 MiB 滞留，也无 M5b 的 64/128 MiB 跨界搬迁尖刺。

### GUI 窗口输入回放（三轮轮换合并步数）

沿用 M2/M5b 窗口设置（3840×2160 桌面，1394×867 像素，Consolas 11 磅）。原始数据见 [gui.csv](w32heap-hybrid/gui.csv) 与 [gui-slow.csv](w32heap-hybrid/gui-slow.csv)。

| 工作 | 构建 | 步数 | P50 ms | P99 ms | 最大 ms | >8 ms | >16 ms | 命令 P50 | 重显示 P50 | RSS 中位数 |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 普通输入 | `stock` | 600 | 6.99 | 11.09 | 21.28 | 147 | 1 | 0.066 | 6.59 | 78.9 MiB |
| 普通输入 | **`hybrid`** | 600 | 7.24 | **10.45** | 23.61 | 185 | 2 | **0.064** | 6.85 | **78.1 MiB** |
| 普通输入 | `mi` | 600 | 7.21 | 10.67 | 12.11 | 207 | 0 | 0.067 | 6.85 | 234.6 MiB |
| 改标题 | `stock` | 360 | 8.13 | 18.04 | 20.24 | 193 | 4 | 0.057 | 7.82 | 79.0 MiB |
| 改标题 | **`hybrid`** | 360 | **7.74** | **16.07** | 19.85 | 159 | 4 | 0.060 | 7.36 | **78.6 MiB** |
| 改标题 | `mi` | 360 | 7.57 | 14.18 | 21.96 | 140 | 3 | 0.060 | 7.21 | 238.9 MiB |

### 专项边界与压力测试

- **跨 512 MiB（512→640 MiB，每次 1 MiB × 128 步，三轮中位数）**：`hybrid` 0→512M 396.0 ms、512→640M **66.1 ms**（单步 P99 0.64 ms / 最大 1.17 ms），对比 `stock` 563.8 / **131.7 ms**（P99 5.92 / 最大 14.24 ms）、`mi` 1,341.3 / **406.1 ms**（P99 29.00 / 最大 31.71 ms，销毁后滞留 1,646.4 MiB）。
- **跨 1 GiB 真实触发原版 512 MiB 倍增上限（1,024→1,056 MiB，1 MiB × 32 步）**：`stock` 0→1G 1,441.6 ms、尾段 **337.3 ms**（最大单步 **166.81 ms**）；`hybrid` 0→1G **789.0 ms**、尾段 **16.7 ms**（快 20 倍，最大单步 **0.69 ms**），销毁后 1,131.9 MiB 立即回到 59.7 MiB。
- **64 KiB / 16 KiB 滞回震荡（50↔80 KiB × 200 次穿插 GC）**：`hybrid` 2.99 ms（`stock` 3.04 / `ucrt` 2.79 / `mi` 2.77 ms），无抖动，私有提交稳定 59.7 MiB。
- **反复清空重写（16 MiB + `erase-buffer` + GC × 10 轮）**：`hybrid` **323.40 ms**（`stock` 349.19 / `ucrt` 356.79 / `mi` 264.77 ms），每次清空后立即回落到 59.7 MiB（`ucrt` 留 75.3 MiB，`mi` 销毁后仍留 132.6 MiB）。
- **16 MiB 头部删 64 KiB → GC → 首键插 4 KiB**：保留 `make_gap_smaller` 后 `hybrid` 中位数 672.9 µs（`stock` 685.2 µs），`ucrt`/`mi` 为 2.0 µs（因关闭 `USE_MMAP_FOR_BUFFERS` 不收缩 64 KiB gap）。
- **120 个混合缓冲区 + 20 个间接缓冲区 + marker + UTF-8 undo 浸泡（256 B～2 MiB，600 步）**：`hybrid` **67.86 ms**（`stock` 71.32 / `ucrt` 70.31 / `mi` 63.27 ms），存活私有提交 **93.3 MiB**（四组最低，`mi` 为 139.0 MiB 且销毁后不回落），内容与 marker 校验全部通过。

## 正确性验证与对后续计划的影响

- 独立 C 单测（`-std=c11 -O2 -Wall -Wextra -Werror`）：13 项边界与故障注入（零字节、64 KiB 晋升、原地扩容、32 KiB 滞回与精确 `MEM_DECOMMIT`、16 KiB 回落、reserve/commit/malloc 失败不泄漏不损数据、溢出拦截、2,048 并发小 buffer 零 VA 预留）全部通过。
- Emacs 核心 ERT（`buffer-tests.el`、`marker-tests.el`、`undo-tests.el` 含图形 `test-line-spacing`）：**435/435 通过**；`arena-check.el` 边界检查：**3/3 通过**；Djot 源码与字节码 ERT：**330/330 通过**（实时差分跳过 1 项）。
- **对 W1～W5 的结论**：原 W1～W5 针对的是 M5b 固定槽位模型的缺陷（小 buffer VA 膨胀、固定槽位跨界尖刺、槽位链表与清零）。混合分配器已用 ~150 行无状态代码一次性覆盖上述目标，因此跳过 W1～W5，W 专项仅保留 **W0a（C 层分配画像）**与 **W6（长时间编辑与最终取舍）**。

## 复现与文件

- 2026-12-17～18，Windows x86-64，Ryzen 5 7640HS，MSYS2 UCRT64 GCC 16.2.0，`-g3 -O2 -gdwarf-2`，Emacs 32.0.50，MPS + AOT，Djot `3083a70`。各构建摘要见 [builds.csv](w32heap-hybrid/builds.csv)，64 MiB 非 MPS 短跑校验见 [control.csv](w32heap-hybrid/control.csv)，里程碑与慢样本见 [edges.csv](w32heap-hybrid/edges.csv)、[slow.csv](w32heap-hybrid/slow.csv)。
- 实验分支位于本机独立仓库 `D:\emacs-build-mi\development\source` 的 `feature/w32heap-hybrid`（`cf7c31e186b`），工作树 `D:\emacs-build-mi\development\worktree-w32heap` 使用 `--without-pop --without-compress-install --with-native-compilation=aot --with-mps --enable-gcc-warnings=no` 构建，未改动现有安装与上游。
