# Windows 上的 MPS 和 mimalloc 对照

**这台机器上，日常 Djot 编辑没有显示出换用 mimalloc 的稳定速度优势。**
两个安装版普通输入 6,000 步的累计操作时间都约 517 ms。
差别最明显的是缓冲区正文的分配方式。MI 安装版频繁创建和销毁小缓冲区更快，
从空缓冲区分块追加 64 MiB 则更慢。单独更换通用分配器无法消除 MPS 对旧索引的保留。

## 两套安装版

下表为[每轮操作时间之和](gc-allocator/runs.csv)的四轮中位数，单位 ms。
不含进程启动、预热和步骤之间的主动等待。最后一列是两列中位数之比减一，
负值表示 MI 版用时较短。下方的图另外展示每轮配对差异，避免少数波动主导结论。

| 工作 | 每轮规模 | 原 MPS | MPS + MI | 耗时变化 |
|---|---:|---:|---:|---:|
| 普通输入 | 6,000 步 | 517.67 | 517.33 | −0.1% |
| 拆合段落 | 640 步 | 492.74 | 441.44 | −10.4% |
| 改标题 | 480 步 | 485.73 | 511.44 | +5.3% |
| 生成 HTML 预览 | 1,200 步 | 264.10 | 273.37 | +3.5% |
| 整篇解析与渲染 | 480 次 | 353.26 | 350.06 | −0.9% |
| 建索引后立即关闭 | 1,000 篇次 | 1,730.10 | 1,681.77 | −2.8% |
| 轮换保留 50 篇 | 1,000 篇次 | 2,358.30 | 2,431.86 | +3.1% |
| 创建与销毁小缓冲区 | 3,000 次 | 25.62 | 13.21 | −48.4% |
| 分块追加 64 MiB | 1,024 次 | 65.68 | 100.09 | +52.4% |

![两套安装版的四轮配对耗时变化](gc-allocator/comparison.png)

普通输入、预览、整篇渲染和两类索引工作流中，四轮都出现过快慢次序变化。
拆合段落四轮都是 MI 版较快，改标题四轮都是原安装版较快。
两套安装版的高亮路径也有差别。用同样启用原生 JIT Lock 的未安装原版再测，
拆合段落的中位数为 437.20 ms，与 MI 版的 441.44 ms 接近。仅凭安装版的差距，
无法把拆合加速归功于 mimalloc。

### 把缓冲区路径和分配器分开看

| 工作，四轮中位数 ms | 原安装版 | 原源码树 | 改造后 UCRT | 改造后 MI 安装版 |
|---|---:|---:|---:|---:|
| 创建与销毁小缓冲区 | 25.62 | 25.71 | 7.90 | 13.21 |
| 分块追加 64 MiB | 65.68 | 67.30 | 579.58 | 100.09 |
| 建索引后立即关闭 | 1,730.10 | 1,651.89 | 1,709.32 | 1,681.77 |
| 轮换保留 50 篇 | 2,358.30 | 2,500.72 | 2,413.76 | 2,431.86 |

改用通用堆分配正文后，UCRT 也能快速处理小缓冲区。这个负载下 UCRT 四轮都比 MI 快。
真正体现 mimalloc 相对 UCRT 优势的是反复扩容，四轮用时减少 81%～85%。
如果保留原版的 VirtualAlloc 正文路径，它在本次大缓冲区追加中仍然最快。
这里没有单独交叉测试私有堆、正文路径和间隙收缩的所有组合。

### 主动归还内存

- 分块追加后销毁大缓冲区，原版私有提交量中位数为 40.5 MiB，MI 版为 270.8 MiB。
  MI 立即调用一次 `mimalloc-collect` 后降至 55.3 MiB，调用耗时中位数 10.52 ms。
  这是整个分配器可归还的页面，可能包含此前扩容时释放的块，不能将差额视为正文大小。
- 轮换索引结束时还有 50 篇打开。原版私有提交量为 185.5 MiB，MI 版从
  201.9 降至 201.6 MiB，调用耗时中位数 0.019 ms。两套安装版各 4,000 步中，
  超过 16 ms 的操作均为 113 次，P99 的轮间中位数分别为 24.60 和 26.43 ms。
  每轮 MPS 的 epoch 增量均为 28，未看到 [M5](gc-gen.zh-CN.md) 的索引存活问题因切换堆而消失。
- 这些是独立进程内的采样，不能由私有提交量直接推断常驻工作集或仍可达的 Lisp 对象。
  逐轮内存与分位数见[批处理记录](gc-allocator/runs.csv)，另保留[超过 8 ms 的步骤](gc-allocator/slow.csv)。

## 图形窗口里的编辑体验

沿用 [M2 的窗口和事件回放](gc-gui.zh-CN.md#一次操作如何计时)，只比较两套安装版。
3840×2160 桌面，窗口 1394×867 像素，Consolas 11 磅，84 列 24 行。
每轮每版普通输入 200 步、改标题 120 步，先各预热 40 步。四轮交替启动顺序，
后两轮交换负载顺序。时间从投递窗口消息到 Emacs 的 `redisplay` 返回，
包括分派、命令和按需着色，未测物理上屏时间。

| 工作 | 安装版 | 步数 | P50 ms | P99 ms | 最大 ms | >8 ms | >16 ms | 步/秒 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 普通输入 | 原版 | 800 | 6.82 | 10.18 | 11.01 | 165 | 0 | 35.95 |
| 普通输入 | MI | 800 | 7.60 | 10.29 | 17.13 | 283 | 1 | 35.93 |
| 改标题 | 原版 | 480 | 7.57 | 15.96 | 17.41 | 197 | 3 | 45.58 |
| 改标题 | MI | 480 | 8.16 | 15.76 | 23.77 | 267 | 3 | 45.52 |

分位数合并四轮逐步计算，各组不足 1,000 步，P99.9 等于最大值。
每秒步数取各轮中位数，包含人为等待。见[逐轮数据](gc-allocator/gui.csv)
和[超过 8 ms 的样本](gc-allocator/gui-slow.csv)。

普通输入的命令部分中位数为原版 0.064 ms、MI 版 0.063 ms，
重显示部分分别为 6.44 和 7.23 ms。普通输入四轮的单步中位数均为原版较低。
本机这次测到的差别集中在重显示，无法进一步分离字体、原生库、系统调度与分配器各自的影响。

### 为什么 GUI 工作集有时相差一百多 MiB

MI 版 GUI 首轮工作集最高采样约 80 MiB，后面三轮升至约 240 MiB。
为核查这一现象，另起三轮空白图形进程，使用 `-Q --iconic`，未加载 Djot。
启动钩子后等 1 秒，用 `process-attributes` 取工作集和私有提交量，
随即对本次子进程的主模块按 4 KiB 页面调用 `K32QueryWorkingSetEx`，
只统计驻留标记，不读取页面内容。以下为[各列中位数](gc-allocator/images.csv)，单位 MiB。

| 安装版 | 工作集 | 私有提交量 | 主程序驻留映射页 | 工作集减主程序驻留页 |
|---|---:|---:|---:|---:|
| 原版 | 59.77 | 47.73 | 3.42 | 56.36 |
| MI | 225.23 | 67.07 | 163.35 | 61.88 |

这组复测中，大部分工作集差额能由可执行文件映射页解释。两套可执行文件都带有大量调试信息，
但本次没有确认哪些区域被调入以及驻留程度不同的原因。工作集扣除映射页只是一项辅助观察，
剩余部分仍含其他映射和共享页。空窗口数据也不能逐页解释先前回放的每个时间点。

## 测试条件

2026-12-17，Windows x86-64，Ryzen 5 7640HS，MSYS2 UCRT64，GCC 16.2.0。
使用 Djot `36c5bb5` 的运行时代码、[M5](gc-gen.zh-CN.md) 的索引回放和本次基准。
四组均为 Emacs 32.0.50、MPS、`--with-native-compilation=aot`，暂停目标 10 ms，
`igc-step-interval` 为整数 0。没有额外启用 IGC 或 mimalloc 空闲计时器。

| 组名 | 来源 | Windows 通用分配和缓冲区正文 |
|---|---|---|
| `installed` | 原有安装版 build 7 | 私有堆，正文单独走 VirtualAlloc |
| `mi` | 新安装版 build 1 | 静态 mimalloc 3.4.5，正文也用 mimalloc |
| `stock` | [M0](gc-study.zh-CN.md#测试条件) 的未安装 MPS 构建 | 与原有安装版相同 |
| `ucrt` | 本次从 MI 版源码临时构建，省略 `--with-mimalloc` | UCRT，正文也用 UCRT |

原有源码为 `0ce5e0dbec2244d9c499e969a9ba0c5b3c2cabcd`。本机实验分支
`feature/w32-mimalloc` 在相同提交上加入 mimalloc 源码并修改 Windows 堆实现，
版本 `103f38c47171bbd108ab1098777a311944112093`。
新安装版从归档构建，运行时没有 Git 版本号。已比对本机开发目录与安装目录中的
`emacs.exe` 和 pdump，两者各自的 SHA-256 一致。各组可执行文件摘要见[构建记录](gc-allocator/builds.csv)。新编 UCRT 与 MI 构建的
`src/config.h` 中，`HAVE_*`、`USE_*`、`ENABLE_*` 开关只差 `HAVE_MIMALLOC`。
现成的 `development/build-crt` 关闭了 MPS 和原生编译，没有用于本次对照。

- 直接对照两个安装版回答换版本后的体验。原版的 `jit-lock-fontify-now` 是字节码，
  其余三组是原生代码。原版、MI 版加载的 Emacs 自带原生单元数量也有差异。
  两个临时的源码树构建用于交叉检查。所有组的 Djot 核心、缓存、主模式和回放入口都核对为
  同一份字节码，关闭即时原生编译。计时函数 `time-since` 在安装版运行原生代码，源码树对照组加载 Lisp 源码。
  这个实验没有改变 Djot 的编译等级。
- `nt/inc/ms-w32.h` 在启用 mimalloc 时将 Emacs 核心的 malloc、calloc、realloc、
  free 转给对应的 `mi_*` 接口。`src/buffer.c` 中正文扩容走通用分配接口，
  移除 `USE_MMAP_FOR_BUFFERS` 还改变了间隙收缩行为。两版 `src/igc.c` 相同，
  `mps/code/vmw3.c` 仍直接使用 VirtualAlloc 和 VirtualFree 管理 MPS 的虚拟内存。
- 直接启动 `bin/emacs.exe -Q`，子进程不继承 `MIMALLOC_*` 和 `EMACS_IGC_*` 调参。
  安装目录中的两个启动脚本会启用额外的空闲回收，本次没有运行它们。
  [基准入口](../../../bench/bench-gc-allocator.el)只在批处理计时结束后调用一次
  `(mimalloc-collect t)`，记录耗时与回收前后内存。它只请求 mimalloc 归还空闲页。
  这组读数无法说明 GUI 计时器触发时恰好有输入的排队时间。
- 真实输入与 [M0](gc-study.zh-CN.md#测试条件) 相同，固定文章《Why Not Rust?》、
  1,000 段拆合样本和 [M4](gc-space.zh-CN.md#复现与口径) 的 50 篇语料。
  逐步编辑、生成 HTML、全量渲染沿用 M0，两个索引工作流沿用 M5。按步号回放，无随机数。
  每个负载和版本都独立启动进程，四轮轮换起始构建。普通版 GC 仅用于严格编译和
  [64 MiB 短跑校验](gc-allocator/control.csv)。每项 40 步，均无回收。
- 两项缓冲区测试先预热 40 次。小缓冲区每次新建、插入 1 KiB、销毁，共 3,000 次。
  大缓冲区从空开始，每次追加 64 KiB，共 1,024 次。插入块预先构造，计时不含数据生成，
  也不含大缓冲区的最终销毁和主动回收。使用 `time-subtract` 计这两个短操作，
  避免系统库 `time-since` 实现差异干扰。所有负载都在计时前预加载计时函数。

### 复现

使用 [M0 的基准构建与博客语料](gc-study.zh-CN.md#复现)。
本机额外实验源码和构建说明位于 MI 安装目录的 `development/source` 和
`development/build.zh-CN.md`，没有随 Djot 分发。UCRT 对照取同一份实验源码的干净副本，
在 MSYS2 UCRT64 下运行以下命令，不执行安装。

```sh
./autogen.sh
./configure --without-pop --without-compress-install --prefix="$PWD/inst" --with-native-compilation=aot --with-mps
make -j8 src
```

从仓库根目录使用[驱动](../../../bench/gc_allocator.py)。把路径替换为本机对应的
`emacs.exe`，为每次运行选择新输出目录。`--classic` 是 M0 的非 MPS 短跑对照，
仅比较安装版时可省略 `--stock` 与 `--ucrt`。加 `--smoke` 可先检查环境。

```sh
python -B bench/gc_allocator.py --classic /path/to/classic --installed /path/to/original --mi /path/to/mi --stock /path/to/stock --ucrt /path/to/ucrt --output scratch/allocators
python -B bench/gc_allocator.py --classic /path/to/classic --installed /path/to/original --mi /path/to/mi --gui --output scratch/allocators-gui
python -B bench/gc_allocator.py --classic /path/to/classic --installed /path/to/original --mi /path/to/mi --stock /path/to/stock --ucrt /path/to/ucrt --images --output scratch/allocators-images
```

批处理结果单位为 ms，工作集及私有提交量为 KiB。`rss_high_kib` 沿用 M0 的周期采样，
`live_private_kib` 只在专门的缓冲区负载中读取，`private_kib` 在工作流完成后读取，
`after_private_kib` 仅在 MI 主动回收后读取。GUI 分段单位为微秒。
GUI 逐步记录和本机构建元数据在输出目录，仓库保留逐轮汇总和慢样本。
