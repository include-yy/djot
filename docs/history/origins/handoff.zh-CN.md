# 无聊天上下文的交接走查

**三道题都定位到了改变行为的提交，也都在相邻版本上复现了差别。**
接手者还识别出一项缺少 Git 对象、无法重跑的实验。这个结果支持从仓库开始共同走查，
不能保证每次修改的原始动机都能找回。

## 这次交给了接手者什么

2026-12-13，一名未继承原会话的 agent 使用 Windows、Emacs 32.0.50 和 Python 3.14.8。
起点是 [`d81e236`](https://github.com/include-yy/djot/commit/d81e2368286c9578d1ebf6259d064f001ee7dc44)
的本地完整克隆，只取 `master`，禁用本地对象复用，不取标签。第一父链有 100 个提交。
开始时没有未提交文件、旧字节码和 `scratch/`。只在本地 Git 配置指定了可用的 Emacs。

接手者收到路径、以下题面和离线操作要求。允许阅读整个检出及其历史，包括已写好的
[提交索引](../provenance.zh-CN.md)、[首版拆解](initial.zh-CN.md)和[证据审核](evidence.zh-CN.md)。
没有给目标提交号、预期答案或历史聊天。约束由任务指令和独立目录提供，双方共用同一台机器，
未使用独立虚拟机。走查期间没有给出解题提示。

1. 首版拿到第一条事件前做了多少解析？最早在哪次修改后发生变化？
2. `![some "alt" text](img.png)` 中的引号如何处理？什么时候变化，能确定原因吗？
3. 一次编辑后清理旧位置索引为什么可能很贵？哪次修改采用了替代方案？观测能否说明总编辑成本？
4. 另找一项档案中有记录、而本检出不能独立复跑的实验，查清缺什么。

每题都要求给出来源、父子版本、实测和结论边界。只复述文档不算复现。
接手者自行写了临时探针，在独立的 `emacs -Q --batch` 进程中显式加载历史源码。
关键信息返回后，才把探针整理成下文的仓库命令。

## 实际找到的证据

### 早期：创建解析器和取第一条事件

输入 `First para.\n\nSecond para.\n\nThird para.\n`。观察创建时的预扫描次数、
私有队列长度和 `djot--parse-inlines` 累计调用次数。

| 版本 | 预扫描 | 初始队列长度 | 创建 / 首事件 / EOF 的行内调用 |
|---|---:|---:|---|
| 第 1–3 项 `f73ec0e`、`470e893`、`b56a149` | 1 | 9 | 3 / 3 / 3 |
| 第 4 项 `009f1c0` | 1 | 0 | 0 / 1 / 3 |

四版的 9 条事件顺序和 HTML 一致。父版在创建时完成正文，子版在队列为空时才补块。
这份样本只能证明三个普通段落的行内处理被推迟。子版仍有全局扫描，大容器仍可能一次读完。
首事件耗时见[另一次测量](pull-replay.zh-CN.md#读取成本)，本题没有计时。

### 中期：图片引号与正文的不同规则

第 47 项 `c075229` 的图片描述为 `some “alt” text`。第 48 项 `469f5e0` 的
[标签文字提取](https://github.com/include-yy/djot/blob/469f5e06b830e1217a38beedf66e173ff799cd5d/djot.el#L2041-L2064)
把左右引号事件标为 `paired`，保留事件，提取描述时省略定界符，结果为 `some alt text`。

- 正文对照 `some "alt" text` 在两版都保留弯引号。未配对的 `!["open](img.png)`
  则从 `“open` 变成 HTML 属性中的 `&quot;open`，不能推断图片里的所有引号都被删除。
- 第 48 项已有[输出测试](https://github.com/include-yy/djot/blob/469f5e06b830e1217a38beedf66e173ff799cd5d/djot-tests.el#L506-L519)。
  第 50 项 `75fc18b` 已有新行为，第 51 项 `56a582e`
  [补充了事件级断言](https://github.com/include-yy/djot/blob/56a582ee3af20193fb5a24dc9ba594be99775ee0/djot-tests.el#L520-L533)。
  按提交标题搜索容易把补测试的时间当成行为变化的时间。
- 接手者测了首版、第 47、48、50、51 项和走查起点。另一次核验遍历主线中 69 个核心源码版本，
  目标图片的 HTML 只在第 48 项变化。可确认当时的测试要求共享标签取文规则，
  还不能确定当时用了哪份上游输入或为了对齐哪个实现。上游取舍见[现有记录](decisions.zh-CN.md#跨版本复测)。

### 晚期：重建时还持有多少旧 marker

用一份语法指南加两个 LF。启用增量模式，在 `- Backslash before` 之后先查块、取快照，
保留两套索引和旧快照的副本，插入 `x`，再取一次快照。两版都得到 109 条范围和 255 条块记录。

| 版本 | 编辑前附着的索引 marker | 重建后确认已解绑的旧 marker | 新索引 marker | 清理调用 |
|---|---:|---:|---:|---:|
| 第 83 项 `d218af4` | 728 | 728 | 728 | 1 |
| 第 84 项 `f7a7f92` | 0 | 0 | 0 | 1 |

两版的双索引都发生替换，新事件等于全量解析，旧快照保持不变。
父版在新条目已经建好后[逐一解除旧边界](https://github.com/include-yy/djot/blob/d218af42a2b665ed06bb63ed0ac16744b550696d/djot-incremental.el#L34-L46)。
子版改用整数和[延迟偏移](https://github.com/include-yy/djot/blob/f7a7f92d68aace6b8232bcede48d735270dffa8e/djot-incremental.el#L180-L213)，清理时释放索引引用。

**复测时要统一计数方法。** 父版[按记录数乘二](https://github.com/include-yy/djot/blob/d218af42a2b665ed06bb63ed0ac16744b550696d/bench/bench-edit.el#L259-L260)。
这个算法套到整数版本仍会报 728。两版都使用[子版计数器](https://github.com/include-yy/djot/blob/f7a7f92d68aace6b8232bcede48d735270dffa8e/bench/bench-edit.el#L234-L243)，并通过 `marker-buffer` 检查旧对象的归属。
[旧报告](../editing/buffer-edit.zh-CN.md)使用 `10705d2`，与 `d218af4` 的两个运行时文件逐字节相同。

本题验证了哪些对象被解绑。关于 Emacs 如何查找 marker、41 份指南的清理时间和分配量，
接手者引用了[历史实验](../editing/integer-offsets.zh-CN.md)，没有独立计时或验证对应的 Emacs C 源码。
整数索引仍须解析全文、生成事件和建立新条目，不能把清理成本的下降当成整个编辑操作的提速倍数。

### 缺少对象：向量实验

[吞吐表](../throughput.csv)中 `series=codex/event-vector` 一行保留了实验提交和源码 blob 的完整 ID。
先查分叉点，再查两个对象。只看分支列表不足以断言对象缺失。

```sh
git cat-file -t 36db552
git cat-file -t c030d8d47b9ea640ae1f9bb9f535f2f7cd9bd57e
git cat-file -t ef969c21104240159238da0bea7b75c2f3ca29bc
```

本次主线克隆只找到分叉点。维护者原检出能分别读到 `commit` 和 `blob`。
主线检出仍能阅读实验结论，缺失对象时无法靠 CSV 还原补丁。若结果不同，先核实本机对象库。

## 在新检出复查

从仓库根目录运行，需要含上述历史的 Git 检出、Python 3 和 Emacs。按[本机配置方法](../../../test/corpus/README.md#选择-emacs)
选择 Emacs。无需联网、Node.js、Rust 或另行检出 jotdown。

```sh
python3 -B test/replay/handoff.py
```

[驱动程序](../../../test/replay/handoff.py)从固定提交取文件到临时目录，核心和增量模块始终配套，
编辑题统一使用第 84 项的基准辅助函数和指南。每版单独加载源码。
[断言](../../../test/replay/handoff.el)在 Emacs 内比较 Unicode 字符串，打印时转义弯引号，
避免把 Windows 控制台编码当成 UTF-8。前三题不符会报错，向量对象只报告本地可用性。

本轮仅验证一名接手者能否利用已经整理过的仓库复核三个指定行为。
没有验证其能否独立写出同样的算法、找回未提交的方案，或解释每个提交的作者动机。
下次要检验接手能力，应另选未在这里写出答案的样例。可重复使用“定位相邻版本、在两版运行同一输入、
区分实测与引用、列明无法核对的材料”这四项要求。
