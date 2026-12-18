# Emacs 32.0.50 原生编译对照

2026-12-13，Windows x86-64。同一个 Emacs 加载 `fdf6ce2` 的字节码和原生代码，
三份指南的全量解析与直接 HTML 在 32 轮中均为原生版更快。无 GC 时每项节省
52.7%～59.5%。按默认 GC 设置反复渲染整篇指南，节省 23.5%～42.4%。

## 构建和验证范围

- GNU Emacs 32.0.50，build 5，`x86_64-w64-mingw32`，Emacs 提交
  `a7bf774ebf3790d8f36e26b749c6ac2e35d53eff`。构建选项为 `--without-pop`、
  `--without-compress-install`、`--with-native-compilation=aot` 和本机安装前缀。
  `native-comp-available-p` 返回 `t`，libgccjit 16.2.0，`native-comp-speed` 为 2，
  `native-comp-compiler-options` 和 `native-comp-driver-options` 均为 `nil`。
- 关闭本次批处理进程的 JIT，重定向用户级编译缓存，显式加载指定文件。测试和基准驱动
  在两组中都用相同的字节码。编译和进程启动在计时外。对照只切换项目代码，Emacs 自带库相同。
- 用 `symbol-file` 和 `native-comp-function-p` 核对入口及内部函数。原生组中
  `djot.el` 的 115 个普通函数和 `djot-incremental.el` 的 26 个函数均为原生代码。
  核心另有 72 个函数对象仍是字节码，名字恰好对应全部 `defsubst` 定义。
  仅检查函数对象无法推断每个调用点是否内联。六个宏单列，不计入函数数目。
  字节码组中两模块分别有 187、26 个字节码函数。
- 严格字节编译通过。源码、字节码与原生运行时各通过 ERT 213/213，启用指南严格模式和
  固定版本 djot.js 的实时对照。两种编译方式均通过 30 个深度检查、336 步随机编辑、
  4,000 次分批修改及 3,255 次表格编辑。
- 原生组按[语料清单](../../../test/corpus/stage-one.json)复查 57,314 份样本与 11 份文档，
  两条 HTML 路径均与冻结输出一致。复用[分批验证方法](guide-acceptance.zh-CN.md#行为与编辑回归)，
  57,413 条事件流的顺序检查通过，835,571 条全量事件的序列化摘要与字节码版一致。

## 同一版代码切换编译方式

[32 轮原始数据](native-comp/guides.csv)使用局部 64 MiB GC 阈值，计时内无回收。
时间是单次调用的毫秒数，按版本分别取中位数。倍数与节省比例逐轮计算后取中位数，
分别使用 `字节码 / 原生` 和 `1 − 原生 / 字节码`。每一轮都核对两种渲染路径。
同一提交两种编译方式的输出摘要和各项分配计数相同。

| 指南 | 字节 | 操作 | 字节码 ms | 原生 ms | 倍数 | 节省 | cons / 字符 / 向量槽 |
|---|---:|---|---:|---:|---:|---:|---:|
| quickstart | 3,137 | 解析 | 0.14146 | 0.06542 | 2.21× | 54.7% | 968 / 5,852 / 1,005 |
| quickstart | 3,137 | HTML | 0.19841 | 0.09373 | 2.11× | 52.7% | 994 / 10,120 / 1,041 |
| cheatsheet | 5,067 | 解析 | 0.28779 | 0.11730 | 2.47× | 59.5% | 1,367 / 9,388 / 1,710 |
| cheatsheet | 5,067 | HTML | 0.37746 | 0.17288 | 2.21× | 54.8% | 1,419 / 16,342 / 1,758 |
| syntax | 25,518 | 解析 | 1.47013 | 0.63824 | 2.31× | 56.6% | 6,869 / 51,270 / 5,604 |
| syntax | 25,518 | HTML | 1.87922 | 0.89876 | 2.11× | 52.7% | 7,061 / 82,573 / 5,758 |

## 和第一阶段起点比较

将 `1fab2fd` 也编成两种形式，按相同编译方式配对。下表为 `当前 / 起点 − 1` 的中位数，
正数表示当前版耗时增加。沿用[六项速度目标](../../roadmap.zh-CN.md#p-普通文档性能恢复)。
quickstart 和 cheatsheet 的 HTML 与起点一致，syntax 保留了孤立题注修复。

| 指南 | 操作 | 字节码增幅 | 原生增幅 | 原生增幅不超过 10% 的轮数 |
|---|---|---:|---:|---:|
| quickstart | 解析 | 14.5% | 12.6% | 10/32 |
| quickstart | HTML | 12.5% | 7.6% | 22/32 |
| cheatsheet | 解析 | 23.4% | 18.4% | 4/32 |
| cheatsheet | HTML | 20.2% | 15.3% | 3/32 |
| syntax | 解析 | 21.9% | 19.3% | 1/32 |
| syntax | HTML | 18.8% | 13.8% | 7/32 |

六项的相对差距都缩小，只有 quickstart HTML 的原生增幅中位数落入目标范围。
后续仍需单测预扫描与深层输入，保留字节码对照。历史实验的 Emacs 构建与负载不同，
上表只使用本次同一构建下的计时。

## 默认 GC 下的连续渲染

[12 轮数据](native-comp/gc.csv)每轮每种编译方式均启动新进程，交替先后顺序。
使用 `-Q --batch` 默认阈值 800,000 字节，比例 1.0。每组开始前主动回收一次，
计时涵盖随后自动回收。每格按字节码 → 原生排列，时间为整组中位数，节省为逐轮比例中位数。
`html_ms` 是另一组无 GC 的单次直接 HTML 对照，`total_ms` 是默认设置下的整组时间。

| 输入 | 调用次数 | 自动 GC 次数 | GC 时间 ms | 整组时间 ms | 节省 | 更快轮数 |
|---|---:|---:|---:|---:|---:|---:|
| quickstart | 256 | 5 → 5 | 36.85 → 41.51 | 96.27 → 73.43 | 23.5% | 11/12 |
| cheatsheet | 128 | 4 → 4 | 30.43 → 33.37 | 87.57 → 61.69 | 31.6% | 12/12 |
| syntax | 32 | 4 → 3 | 35.09 → 26.66 | 105.65 → 64.77 | 42.4% | 12/12 |
| 密集标记 65,536 字节 | 4 | 2 → 2 | 22.92 → 23.57 | 145.81 → 94.30 | 34.0% | 12/12 |

两组的首次渲染均未触发 GC。原生代码缩短了计算时间，回收成本仍占用相当一部分整组时间。
连续运行的收益不宜直接当作单次交互预览的延迟改善。

## 复现

在仓库根目录按[本地配置](../../../test/corpus/README.md#选择-emacs)选择带原生编译的构建。
先按[验证命令](../../architecture.zh-CN.md#验证修改)严格编译字节码。以下为 PowerShell，
`$emacs` 指向同一可执行文件。使用新的本地输出目录，避免加载已有产物。

```powershell
$dir = 'scratch/native-test'
New-Item -ItemType Directory -Path $dir | Out-Null
$env:DJOT_NATIVE_DIR = (Resolve-Path $dir).Path
$setup = '(progn (setq native-comp-jit-compilation nil) (startup-redirect-eln-cache (expand-file-name "cache" (getenv "DJOT_NATIVE_DIR"))))'
& $emacs -Q --batch -L . --eval $setup -l ./djot.el --eval '(dolist (name (list "djot" "djot-incremental")) (native-compile (expand-file-name (concat name ".el")) (expand-file-name (concat name ".eln") (getenv "DJOT_NATIVE_DIR"))))'
$env:DJOT_GUIDE_STRICT = '1'
foreach ($ext in 'elc','eln') {
    $base = if ($ext -eq 'eln') { $dir } else { '.' }
    $pred = if ($ext -eq 'eln') { 'native-comp-function-p' } else { 'byte-code-function-p' }
    $verify = "(dolist (s '(djot-parse djot-render-html djot--push-inlines djot-buffer-events)) (unless ($pred (symbol-function s)) (error (symbol-name s))))"
    & $emacs -Q --batch -L . --eval $setup -l "$base/djot.$ext" -l "$base/djot-incremental.$ext" --eval $verify -l test/djot-tests.elc -l test/djot-spec.elc -l test/djot-guide.elc -f ert-run-tests-batch-and-exit
    & $emacs -Q --batch -L . --eval $setup -l "$base/djot.$ext" -l bench/bench-scaling.elc -l bench/bench-isolate.elc -f djot-bench-recovery
}
```

ERT 的实时对照需要[指定 djot.js](../../../README.md#running-tests)。重复末条基准时交替编译方式，
按[基准说明](guide-recovery.zh-CN.md#复现与回退)分别读取无 GC 时间和默认 GC 整组时间。

交替实验复用 [guide_history.py](../../../bench/guide_history.py) 的 `interleaved`。
用 `git show <版本>:djot.el` 导出可信源码字节，起点和当前版分别编译。四个独立进程依次为
起点字节码、起点原生、当前字节码、当前原生。每个进程先执行上述 `$setup`，仅加载对应的
核心模块。交替实验逐项检查 `djot-parse`、`djot-render-html`、`djot-parser-create`、
`djot-parser-next`、`djot--push-inlines` 和 `djot--insert-html` 的来源和类型。
在 `parsers` 中把每个版本与编译方式组合映射到完成这些步骤的加载脚本。
四版共用同一个 `bench-scaling.elc`，完整预热六项后运行八个循环。每组调用次数为
95、59、11，按[交替计时](guide-acceptance.zh-CN.md#复现)轮换顺序。
