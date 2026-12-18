# 首版设计决策与后续取舍

**最早能确认的目标是提供 Pull 接口。** 维护者在 2026-12-13 回忆，大致要求 Gemini
参考 jotdown 实现 Pull 解析器，并利用 jotdown 的测试。现有记录不足以把特定的解析算法、
内存表示或测试通过数也归为原始要求。

本文以 [`f73ec0e` 的 14 个功能单元](initial.zh-CN.md#功能单元)为起点，追到
[第 97 项 `7cae97c`](../provenance.zh-CN.md)。下文的「首版」指当时的代码、注释和测试，
「后续」指能找到的提交、实验或本次复测。「判断」给出今天走查时的取舍。
后来的修复可以证明旧实现的局限，无法倒推出首版作者当时考虑过哪些方案。

## 关于 jotdown 的两条线索

### Pull 约定与解析算法

[首版文件头](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L32-L42)提到 jotdown 和 Djot 规范，
[首版测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L11-L20)要求逐条取完的事件与全量列表相同。
测试没有约束返回第一条事件之前能做多少工作。把这两件事分开看，三种实现就容易比较。

| 对照 | 创建时做什么 | 消费事件时做什么 |
|---|---|---|
| djot.el `f73ec0e` | 切行、预扫描、生成正文和脚注的全部事件 | [第 1820 行](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1818-L1826)取队首并推进指针 |
| jotdown `13f17f6` | [`Parser::new`](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/lib.rs#L2370-L2383)先生成块事件，再执行预扫描，[标题会用到行内解析](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/lib.rs#L2239-L2279) | [`next_span`](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/lib.rs#L2814-L2829)从行内解析器或块读取器继续取事件 |
| djot.el `009f1c0` | 保留全文预扫描，推迟正文块的事件生成 | 队列耗尽才补块。三段普通文字取首事件时，行内解析调用从 3 次降至 1 次，见[父子版本回放](../provenance.zh-CN.md#实例第-4-项究竟延迟了什么) |

**递归用在哪里？** 固定版本的 jotdown 也有块递归。`parse_block`
[调用 `parse_container`](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/block.rs#L462-L469)，它又
[调用 `parse_block`](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/block.rs#L641-L646)。行内层则有
[候选开头栈、等宽内容和属性状态](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/src/inline.rs#L214-L238)。
首版 Elisp 在[普通强调内部](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1640-L1663)递归解析子串，
[配对引号](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1736-L1774)已经使用显式栈。

**判断。** Pull 约束调用方怎样取得事件，容器边界和未完成的行内配对才决定需要保存哪些状态。
同一种语言里就能实现多种组合。现有资料能说明后续为什么要限制调用深度，
没有证据说明 Gemini 曾因 Elisp 与 Rust 的差别而排除状态机。这里用的 jotdown 提交是后来固定的对照版本。

预扫描说明了两种不同的工程取舍。jotdown 在上面链接的标题注释里写明，为解决前向引用，
会把标题解析两次，避免缓存标题。首版 Elisp [先由标题原文登记 ID](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L569-L574)，
[读取正文时解析行内格式](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L730-L751)，顶层标题可直接沿用预扫描给出的 ID。
指南第 43 例中，首版保留了 `_two_` 两侧的下划线。两边都做预扫描，处理格式标记的时机却不同。

### 测试究竟来自哪里

[首版 README](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/README.md#L3-L10)写的是 djot.js 311 例。
[首版 ERT](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el)只有 7 项，实际向解析器提交了 12 份不同的输入。
按原始字符串逐字比较，保留末尾换行，找到两处输入和期望 HTML 都相同的例子。

| 首版测试 | 对照样本 | 匹配内容 |
|---|---|---|
| [属性测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L27-L32) | [jotdown `attributes.test` 第 1 例](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/tests/html-ut/ut/attributes.test#L1-L7) | `word{.a #a class=b #b .c}`，类名合并为 `a b c`，最后一个 ID 为 `b` |
| [列表测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L34-L41) | [djot.js `lists.test`](../../../spec/djot.js/test/lists.test#L486-L498) | `i. one\nii. two`，输出 `<ol type="i">` |

两套测试在工具上也有联系。jotdown 的 [`test_html_ut` 目标](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/Makefile#L34-L42)
会把 djot.js 子模块的测试链接进来。该版本[子模块指针](https://github.com/hellux/jotdown/tree/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/modules)为
[`c7760b9`](https://github.com/jgm/djot.js/tree/c7760b9f6cf28b2d944855ee14948a4125dfe542/test)，
与本项目[锁定的 `f39060e`](../../../spec/versions.json)不同。
这里的 52 例仅指 [jotdown 自己目录](https://github.com/hellux/jotdown/tree/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/tests/html-ut/ut)在 Git 中保存的 13 个 `.test` 文件中的 HTML 样例。
没有把子模块、运行时生成的文件或其他 Rust 测试并入这个数字。
两处逐字重合支持维护者的回忆，但不能证明复制路径或当时跑过完整套件。

## 跨版本复测

2026-12-13，在 Windows Emacs 32.0.50 上逐个加载首版至 `7cae97c` 的 69 个核心源码版本。
另从只含主线历史的 `7cae97c` 检出加入对照脚本，在 Emacs 30.1 上复测，得到相同的差异编号变化。
每版按同一顺序读取 437 例，比较直接渲染与事件列表渲染，再和各套件各自的 HTML 逐字比较。
表中列出首版、差异编号发生变化的提交，以及最后一次修改核心代码的版本。
同一编号在两版都不匹配时，表格不区分其实际输出是否变化。
另用 [Rust 对照工具](../../../test/corpus/compat.py) 编译 `13f17f6`，其自身 52 例全部通过。

| 提交 | djot.js，匹配 / 311 | jotdown，匹配 / 52 | 语法指南，匹配 / 74 | 本次变化 |
|---|---:|---:|---:|---|
| `f73ec0e` | 311 | 51 | 70 | jotdown 表格第 2 例及指南 43、49、66、71 不同 |
| `469f5e0` | 311 | 50 | 70 | 图片描述改用标签文字，jotdown 图片第 3 例开始不同 |
| `1fab2fd` | 311 | 50 | 72 | 指南 43 标题 ID、49 列表第二段匹配 |
| `bebc000` | 311 | 50 | 73 | 指南 71 脚注惰性续行匹配 |
| `9114caf` | 311 | 50 | 74 | 指南 66 孤立题注匹配 |
| `3c405f9` | 311 | 50 | 74 | 与 `7cae97c` 的 `djot.el` 相同 |

这里有一个具体的规范取舍。[jotdown 图片第 3 例](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/tests/html-ut/ut/images.test#L17-L23)
要求 `![some "alt" text](img.png)` 保留成对的弯引号。首版确实输出 `some “alt” text`。
[第 48 项的测试](https://github.com/include-yy/djot/blob/469f5e06b830e1217a38beedf66e173ff799cd5d/djot-tests.el#L506-L519)明确要求图片描述和隐式引用名按同样方式取文字，
此后输出 `some alt text`，与 djot.js 一致。另一处差异
[表格第 2 例](https://github.com/hellux/jotdown/blob/13f17f6db0b259c274781ce6b1b1c20d2a5000a3/tests/html-ut/ut/tables.test#L18-L32)从首版就存在，涉及分隔行冒号外的空格。
[兼容性记录](../../compatibility.zh-CN.md#块结构复核)说明两项都予以保留。

**判断。** 311 例验证了特定 HTML 输入，无法约束全部语法、事件顺序或按需读取时机。
在今天固定的 311 例上重现首版的数字，也不能证明最初使用的测试版本。
复核图片或表格时应对照具体例子，单看 51 变成 50 会漏掉有意选择的语义。

## 逐项核对首版的 14 个功能单元

编号与[首版拆解](initial.zh-CN.md#功能单元)一致。中列标明可在历史中找到的替代实现。
右列是复核建议，其中的问题和假设备选方案不代表作者当时考虑过它们。
提交编号对应[主线索引](../provenance.zh-CN.md)，可按编号查出补丁和当时的测试。
耗时和分配量均引用已有实验，未在本轮重新计时。下表的 `\n` 表示换行。

### 接口、输入和块读取

| 单元与首版证据 | 后续实现和可观察差别 | 判断与证据边界 |
|---|---|---|
| 01 Pull。[`djot-parser-create`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1779-L1825)先建完整队列，测试约束事件次序 | 第 4 项改为按需读取，第 36 项为 HTML 批量取块。[块帧对照](../parser/block-frames.zh-CN.md#首块与完整读取)中 2,048 个独立段落的首批只有 3 条事件，同样的段落放进一个 div 则有 6,146 条 | 分开验收逐条交付、首事件延迟和整块缓冲量。维护者记得提出 Pull，尚不能确认当时是否要求创建阶段延迟正文解析 |
| 02 切行。[`split-lines`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L261-L269)统一 CRLF，删去末尾一个空项 | 第 77 项保留物理行尾信息。分别输入字节 `78 5c 20` 和 `78 5c 20 0a`，首版都输出 `&nbsp;`，后来第二份改为 `<br>` 加换行。见[段尾转义](../../architecture.zh-CN.md#段落末尾的转义) | 只保存行内文字会丢失语义。后续重写要同时传递最后一行是否终止，不能只比较行向量 |
| 03 属性。[原注释](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L94-L119)指定合并类名、同键取最后值、保留首次键序 | 第 20 项保留小表并为大表建索引，跨行延续引号、转义和注释状态。[历史测量](../commit-history.zh-CN.md)中 120 行不同键样本从 6.97 降至 0.148 ms | 顺序和覆盖规则有直接证据。只用哈希表还需另存键序，只有线性表则要排查大组重复扫描 |
| 04 预扫描。[前向引用测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L22-L26)要求先出现的链接能指向后来标题。[第 588 行](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L576-L590)只在缺键时写入 | 第 77 项使同名显式定义从首条生效变成末条生效。`[r][]` 后依次定义 `/a`、`/b` 可分辨两版 | 先建定义表让首次交付的事件已有目标。另一方案是延迟解析引用，会改变无后文时的交付约定。首版没有说明为何让首条定义获胜 |
| 05 标题与章节。[原测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L22-L26)要求重名标题得到不同 ID，前向链接指向第一个 | 第 63 项调整标点分隔，`# A/B` 从 `AB` 改为 `A-B`。指南 43 也在这次匹配。见[生成 ID 的说明](../../../README.md#generated-ids-and-links) | 分别检查唯一性、引用归属和拼写。三者可以独立变化，已有外部链接时还要考虑显式 ID |
| 06 围栏与引用。[原注释](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L791-L841)明确要求代码中的 `:::` 不能关闭 div | 第 29 项在共享行向量上保存结束边界。第 79 项将其余容器的定义扫描和事件生成各自改成显式栈。[深度复测](../parser/block-depth.zh-CN.md#改为显式栈后的复测)中旧失败点与 256 层样本通过 | 结束边界与调用深度是两个问题。仅提高求值深度上限不能解决层层复制，也没有理由把两类栈混成一套 |
| 07 列表。[消歧函数](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L917-L945)举例说明单字母 `i.` 可以有两种解释 | 首版及截止版均把 `i. a\nj. b` 判为字母序、起点 9，把 `i. a\nii. b` 判为罗马数字。第 32、90 项通过共享前缀减少重复剥离，仍保留[普通读取路径](../parser/parser-costs.zh-CN.md#共享列表前缀) | 只看首行会丢失消歧信息。共同前缀的优化需要能退回普通读取器，复核时增加同级项与不同缩进 |
| 08 表格。[原实现](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1061-L1113)先收集行，再把题注置于表头之前 | 第 39 项复用首行。第 76 项改变孤立题注的处理，指南 66 从输出普通文字变为无输出。jotdown 的空格分隔行仍有差异 | 若逐行直接写 HTML，看到最后的题注时还得回填或缓冲。表格内题注顺序、孤立题注和分隔行应使用三个独立例子 |

### 行内、脚注与输出

| 单元与首版证据 | 后续实现和可观察差别 | 判断与证据边界 |
|---|---|---|
| 09 行内文字。[`buf` 与 `flush`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1366-L1410)逐字符积累，特殊标记前合并输出 | 第 2 项跨过普通文本，第 7 项改用宏合并片段。第 49 项限制[属性归属](../../compatibility.zh-CN.md#属性--18)。`a\*` 补到原测试未调用的标点函数 | 批量扫描保留普通文字的连续性，转义与注释处仍需记录片段边界。比较 HTML 之外也要比较 `str` 事件 |
| 10 反引号。[原注释](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1411-L1467)规定未闭合时延伸到块末，原始 HTML 直接通过 | 第 72 项将复杂配对集中建表。400 个未闭合图片开头和一个反引号的样本中，寻找闭合反引号从 401 次降至 2 次，见[配对实验](../parser/inline-pairs.zh-CN.md#如何解释这些变化) | 在不同子区间复用查找失败可能漏掉后面的闭合符。该样本还改变了输出，不能把计时当作纯重构收益 |
| 11 链接和图片。[首版图片分支](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1482-L1518)递归读取描述，[渲染器](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L2083-L2096)在图片结束时拼接文字 | 第 46 项区分「引用后缀完整」和「有目标定义」，第 48 项统一标签文字提取。`![x][missing]` 和上面的带引号图片分别检验两次变化 | 保留图片身份与决定 alt 如何取字是两个决策。不能用其中一个测试代替另一个 |
| 12 定界符和引号。[闭合扫描](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1239-L1319)跳过代码、属性并检查括号层次，随后[局部配对引号](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1736-L1774) | 第 16 项分开维护两类引号开头。第 63 项显式保存行内帧，第 72 项统一开头竞争。`"a *b" c*` 在首版生成 strong，截止版先闭合引号，两个星号保持字面 | 避免 Lisp 深层递归与防止交叉配对需要不同的验证。统一索引仍有[普通输入开销](../parser/inline-pairs.zh-CN.md)，简单路径要能排除竞争 |
| 13 脚注。[首版注释和队列](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1787-L1818)明确按首次引用排序，扫描正文时还会发现新引用 | 第 15 项记住队尾，第 44 项核对图片描述与编号，第 75 项修正惰性续行。`[^a]\n\n[^a]: [^b]\n[^b]: x` 检查嵌套发现顺序 | 按定义出现顺序输出会改变编号。若要分批取正文，队列和已见集合都要跨批保留。按引用排序有直接说明，首版为何用 `nconc` 逐次追加未见记录 |
| 14 HTML。[原实现](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1840-L1857)收集字符串片段，最后反转、拼接和清理换行 | 第 5 项让渲染器消费解析器，第 6 项直接写缓冲区，第 35 项复用写出器，第 92 项恢复部分 Pull 的关闭信息，第 94 项扩大[失败回滚范围](../../architecture.zh-CN.md#预览和文件输出的失败处理) | 只测完整字符串会漏掉中途交接、撤销和失败恢复。直接写入要将回链等修改限制在新输出内 |

### 有实物或数据的另外三项选择

- **事件用列表还是向量。** 第 16 项之后的本地 `c030d8d` 确有向量原型。提交正文说明，流式 HTML
  分配更少，但收集公开列表成本更高。[同一份语法指南复测](../commit-history.zh-CN.md)
  中，64 MiB GC 阈值下全量解析吞吐下降 13.6%，HTML 吞吐下降 4.3%。
  这能解释当时没有合并的理由。它不能解释第 1 项选列表的动机，也不能排除其他向量布局。
  原型不在主线，缺少对象时只能核对记录。
- **编辑位置用 marker 还是整数。** 第 43、63 项建立的两类索引都曾使用 marker。
  第 83 项把清理成本单列，第 84 项改用整数与延迟偏移。41 份指南、两类索引共 29,848 个 marker，
  清理耗时从约 10.77 秒降至约 0.003 毫秒，后一数字包含测量开销。完整重建仍需约 163 毫秒。
  [原始测量与局限](../editing/integer-offsets.zh-CN.md)同时保留小样本的反向结果。这是编辑缓存的局部选择。
- **原生编译是否强制提级。** 第 90 项的[隔离实验](../parser/native-study.zh-CN.md#优化等级能改变调用行为)
  发现全模块 `speed 3` 会绕过部分 advice，使故障注入与调用计数失效。类型提示对真实负载的收益也不稳定。
  保留调用方默认设置有实测依据。最低 Emacs 版本的调整另见[维护者要求](../../roadmap.zh-CN.md#版本与编译方式)。

## 仍待维护者或原始记录确认

| 尚不能确定的事 | 已有线索 | 能补足什么 |
|---|---|---|
| 原始 Pull 要求是否包含取首事件前的工作量限制 | 维护者确认接口方向，首版只验证迭代结果 | 当时关于提前停止、按块或流式读取的原话 |
| 首版究竟读取和运行过哪些测试 | 两份逐字重合的样例、首版 README 和本次复测 | 当时的仓库提交号、导入脚本或测试日志。仅有命中数量无法锁定版本 |
| 纯 Elisp、无外部依赖和最低版本是谁提出的 | 首版文件头及 README 已写出这些约束 | 原始任务说明或更早的草稿 |
| 是否比较过递归、状态机、事件表示等实现 | 首版只有完成态。后续有深度实验和向量分支 | 首版之前的候选代码、讨论或对照数据。没有这些材料时保留未知 |

## 复现

从包含完整 Git 历史的仓库根目录运行。先核对快照，再用[对照脚本](../../../test/corpus/origins.py)
比较两个端点。默认只用仓库内的 djot.js 和语法指南固定输入。
要重做上表，需要本地 jotdown 仓库含 `13f17f6` 对象，工作树当前版本不限。

```sh
python3 -B spec/snapshot.py
python3 -B test/corpus/origins.py
python3 -B test/corpus/origins.py --history --jotdown ../jotdown
```

脚本在独立的 Emacs 进程中运行历史版本。它记录首版 ERT 的输入并列出与样例完全相同的原文。
`--history` 只在不匹配编号列表改变时以及最后一个核心版本打印差异。
`--jotdown` 复用 [`jotdown_cases`](../../../test/corpus/block_stress.py) 从 Git 读取期望 HTML，无需编译 Rust。
这些历史差异属于观察结果，不会让命令失败。要核对当前代码是否出现回退，仍用[持续集成流程](../../../test/corpus/README.md#持续集成)。
