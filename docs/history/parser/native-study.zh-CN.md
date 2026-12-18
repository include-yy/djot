# djot.el 的原生编译选项和类型声明

2026-12-13，Windows x86-64，Emacs 32.0.50 build 5，libgccjit 16.2.0。
使用与[字节码和原生代码对照](native-comp.zh-CN.md)相同的构建。本轮只比较原生代码。
源码基于 `fdf6ce2`，仅把包头的最低 Emacs 版本改到 30.1。

**建议保留默认的 `native-comp-speed = 2` 和 `compilation-safety = 1`。**
全模块 `speed 3` 的整篇耗时中位数下降了 3.6%～10.9%，但有四项依赖 advice 的测试失败。
局部提高速度等级的收益接近计时波动。`ftype` 有助于描述返回值，在这三个文档上没有稳定提速。
没有把实验声明加进运行时。

## 优化等级能改变调用行为

[第一组交替计时](native-study/guides.csv)在同一轮依次测量同一个入口的不同版本。
每格是相对默认版的耗时节省百分比，正值表示更快。每格前后两个数分别为全量解析和直接 HTML。
`control` 用另一个进程加载完全相同的默认版文件，估计测量波动。

| 变体 | 改动 | quickstart | cheatsheet | syntax |
|---|---|---:|---:|---:|
| control | 重复默认版 | −0.4 / +2.7 | −2.4 / −0.7 | −2.3 / −0.1 |
| speed3 | 全模块 `native-comp-speed = 3` | +5.8 / +6.0 | +6.2 / +3.6 | +10.9 / +6.4 |
| blocks3 | 仅六个块处理函数声明 `(speed 3)` | +4.0 / +2.7 | +0.9 / +1.8 | +1.9 / +2.6 |
| types | 12 个私有函数声明 `ftype` | +1.7 / +0.2 | −3.2 / −1.0 | −0.3 / +0.9 |
| local0 | 仅五个热点函数声明 `(safety 0)` | +0.7 / +1.3 | −1.5 / −4.9 | −0.5 / +1.7 |
| types0 | local0 加上 types | −1.7 / +2.6 | −2.2 / +1.1 | −1.1 / +1.6 |
| hints0 | types0 再加 55 处局部提示 | −0.8 / −0.4 | −4.0 / −2.0 | −1.0 / −1.0 |

以 25,518 字节的 syntax 为例，默认版解析与 HTML 耗时中位数为 0.751 和 1.034 ms，
全模块 `speed 3` 为 0.673 和 0.953 ms，分别有 25/32 和 27/32 轮更快。
此输入每次解析均分配 6,869 个 cons、51,270 个字符串字符和 5,604 个向量槽。
三份指南每个入口的三项分配计数在各变体间都相同。

**代价出现在调用边界。** [编译器转储统计](native-study/code.csv)中，直接调用位置从
19 个增至 339 个。Emacs 的 `comp--call-optim` 可以把同一编译单元内的调用直接连到被调函数，
后加的 advice 就可能收不到这些调用。实际转储中以下四个被调函数均出现直接调用。

| 失败用例 | 被拦截的函数 | 实际表现 |
|---|---|---|
| `djot-test-inline-index-reuse` | `djot--inline-pairs` | 期望一次建表，计数器收到零次 |
| `djot-test-private-pair-heads` | `djot--pair-code-end` | 测试的重入与非局部退出钩子没有触发 |
| `djot-test-preview-rollback` | `djot--parser-refill` | 模拟预览中断没有触发 |
| `djot-test-render-file` | `djot--insert-html` | 模拟写出错误没有触发 |

这些结果不能证明错误发生后回滚失效。异常没有注入，测试也就没有覆盖回滚路径。
同理，用 advice 统计编译后内部函数的调用次数时，计数为零不能直接当作工作已被消除。
`blocks3` 有 82 个直接调用位置，避开了上述四个函数的直接调用，仍可能影响其他函数的 advice。

## 类型信息在哪一步生效

[实验脚本](../../../bench/native_study.py)的 `SIGNATURES` 列出全部签名。
在 Emacs 30.1 上，含这 12 个声明的副本已通过严格字节编译，能读回 `function-type`。
下面是 32.0.50 上另做的最小实验。仅对保证第一个元素为 cons 的向量调用 `probe-cell`。

```elisp
(defun probe-cell (v)
  (declare (ftype (function (vector) cons)))
  (aref v 0))

(defun probe-use (v)
  (declare (safety 0))
  (car (probe-cell v)))
```

在 `native-comp-debug = 2` 的伪 C 中，调用者的 `CAR` 收到类型已知标志。
去掉返回类型声明或者保留调用者默认安全等级时，标志均为假。反过来，只给
`(defun probe-arg (x) ... (car x))` 声明 `(function (cons) t)`，即使在函数内指定
`(safety 0)`，这次 `CAR` 也没有获得已知标志。参数和返回值的优化效果要分别验证。

对真实解析器，五个热点是定义预扫描、块读取、行内建表、行内输出、HTML 写出。
统计伪 C 中 `CAR`、`CDR`、`add1` 和 `sub1` 的 1,145 个静态调用位置。
其类型已知标志为真的数量见下表。

| 编译条件 | 已知 fixnum | 已知 cons | 合计 |
|---|---:|---:|---:|
| base 或 types | 0 | 0 | 0 |
| local0 | 58 | 5 | 63 |
| types0 | 58 | 14 | 72 |
| hints0 | 79 | 15 | 94 |

从 local0 到 types0 增加了 9 个已知 cons 的位置。底层提示又增加了 22 个已知位置。
这些是静态位置，无法从数量推算运行次数。已知 fixnum 也仍可能需要处理算术溢出。
类型声明错误且关闭安全检查时可能产生错误结果甚至导致 Emacs 崩溃，参见
[函数声明](https://www.gnu.org/software/emacs/manual/pdf/elisp.pdf#page=304)和
[原生编译设置](https://www.gnu.org/s/emacs/manual/pdf/elisp.pdf#page=369)。

## cl-the 和底层提示

[第二组交替计时](native-study/hints/guides.csv)固定默认速度和安全等级。
在四个循环中共 54 处索引 `i` 的增减操作前标记 fixnum，在 HTML 分派中取事件头前标记 cons。
`raw` 直接调用 `comp-hint-fixnum` 和 `comp-hint-cons`，`checked` 在同一位置用 `cl-the`。
后者只在实验副本编译时加载 `cl-lib`。计时口径同第一组，使用第二组自己的 base。

| 变体 | quickstart | cheatsheet | syntax |
|---|---:|---:|---:|
| control | +0.7 / −1.0 | −1.4 / −0.8 | −0.5 / −0.8 |
| raw | −1.3 / 0.0 | +2.0 / +1.2 | +4.1 / 0.0 |
| checked | −7.8 / −3.9 | −5.1 / −3.0 | −1.0 / −0.8 |

`checked` 六项中位数都慢于 `raw`。在这个构建中，`cl-the` 对 `fixnum`、`cons`
生成专用提示，默认还保留断言。直接写底层提示不产生相同的断言。
[两者转储](native-study/hints/code.csv)中，上述四类原语的类型已知标志都为假。
单独将 `native-comp-speed` 调到 3 也不能同时取消 CL 宏的断言和原生后端的类型检查。

小函数实验还比较了同一文件内的单槽向量读取。普通 `defun` 的调用者保留了 `funcall`，
`defsubst` 和 `define-inline` 都展开了读取。单独给加一函数标记 `pure`，或给忽略返回值的
谓词标记 `side-effect-free`，本次转储仍保留调用。后者另有未使用返回值的编译警告。
这些观察只覆盖该样例，未据此批量改写项目中的内联函数。

## 默认 GC、输出与复现

[默认 GC](native-study/gc.csv)及[独立复测](native-study/gc-repeat.csv)各八轮，使用
`djot-bench-recovery`。每组按 quickstart、cheatsheet、syntax、密集标记分别调用
256、128、32、4 次，阈值 800,000 字节，比例 1.0。下面是连续渲染整组耗时的节省比例，
各格按两次实验分别列出。`html_ms` 为另测的无 GC 单次对照，`total_ms` 才是默认 GC 的整组时间。

| 变体 | quickstart | cheatsheet | syntax | 密集标记 |
|---|---:|---:|---:|---:|
| speed3 | +9.1 / +1.0 | +1.5 / +6.9 | +1.8 / +1.2 | +0.3 / +2.9 |
| blocks3 | +3.2 / +5.5 | −4.5 / +2.2 | +7.8 / −12.3 | −2.6 / −1.9 |
| hints0 | +1.9 / +1.6 | −0.5 / −4.7 | +5.3 / +0.4 | +4.5 / +1.2 |

`blocks3` 的 syntax 两次分别触发 3、4 次回收，默认版均为 3 次。单次额外回收就能改变结果方向。
不建议为了这些小幅收益改变库的编译选项。

九个不同的核心版本分别加载到独立进程。除全模块 `speed 3` 通过 209/213 外，其他八版均通过
213/213 项 ERT。测试驱动与增量模块使用同一套字节码，启用指南严格模式和实时 djot.js 对照。
另按[事件与语料复核方法](guide-acceptance.zh-CN.md#行为与编辑回归)直接消费事件，避免依赖
advice。每版 57,325 份输入的 HTML 与冻结输出相同，835,571 条事件的序列化摘要和
57,413 条事件流的顺序检查均通过。有限样例不能保证未检查的类型假设对所有调用者都成立。

从仓库根目录用带原生编译的 Emacs 运行以下命令。脚本在临时目录编译，按源码 SHA-256
限制实验范围，避免将关闭检查的变体套在未经审查的新代码上。
默认从 Git 读取 `fdf6ce2` 并复原当时的包头变更。没有该提交的检出可以用
`--source` 指定本次 `djot.el` 的逐字节副本。不要在日常会话加载实验产物。

```sh
python -B bench/native_study.py --cycles 4 --output scratch/native-results
```

命令复测两组指南计时、转储统计和一组默认 GC，输出目录必须尚不存在。
九个变体的 ERT 和全语料核对在计时外单独执行。两组都使用[交替计时](guide-acceptance.zh-CN.md#复现)，
每版各 32 轮，局部阈值 64 MiB，计时内无 GC。quickstart、cheatsheet、syntax 分别为
3,137、5,067、25,518 字节，每轮调用 95、59、11 次。节省比例先在同轮计算
`100 × (1 − 变体耗时 / 默认耗时)`，再取中位数。分配另测，计时不包括编译。
