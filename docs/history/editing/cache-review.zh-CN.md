# E6 后的编辑缓存维护性审查

2026-12-13，基线 `7425f04`。审查意见、CSV 中的行号和等长对照对应这个版本。
文内源码链接指向整理后的对应位置。前两项建议的落实情况见[重构复核](#重构复核)。
入口见[编辑缓存架构](../../architecture.zh-CN.md#编辑缓存)，操作成本见[复杂度说明](../../complexity.zh-CN.md#编辑缓存)。

**建议保留 E1～E6，暂不拆文件。第一步收窄主模式对缓存内部状态的访问，第二步分开段落拆合的校验、准备和提交。**
把位置查询留给缓存模块，Imenu 等新功能只取所需的块类型、层级和当前绝对位置。不要让新调用者自己累计偏移。

## 三个优先处理的问题

### 1. 主模式需要知道脏队列的内部布局

基线的[变更通知](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-mode.el#L185)直接读 `djot--edit-tick`、`djot--edit-damage`、
`djot--edit-dirty` 和 `djot--edit-index`。为了判断能否只标记一个段落，它要知道队列保存序号、
规则在条目第 4 槽、规则的首元素是类型，失效向量的第 1、2 槽是边界。这里和下文均从 0 计数。
同一处还依赖[定义列表行首检查](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L460)已经在变更前后各执行一次。
改动任一约定，都可能使先滚动到远处的用户看到过期高亮。

建议把「已通过校验的单段修改能否给出局部范围」收回编辑缓存，返回一对当前坐标或 `nil`。
主模式只负责判断 JIT Lock 是否启用，无法确定时让它检查全文。保留现有
[`djot--edit-take-damage`](../../../djot-incremental.el#L1606)作为解析后的单独消费入口。
变更钩子内不能调用它，否则会提前解析并消耗尚未重画的范围。

验收时对照 [E4 的通知与实际着色量](paragraph-repaint.zh-CN.md)，并保留
[先预览、先查看远处、反向批量修改](../../../test/djot-mode-tests.el#L397)。
只有外部调用方不再直接读取上述四个变量、变更钩子没有增加解析或重复构造区间，才算完成这一步。

### 2. 拆合段与普通刷新有两种不同的提交时机

基线中，[`djot--edit-refresh`](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L784) 把普通更新收集到 `replacements`，
所有范围通过校验后才写回。拆段则在循环内部调用
`djot--edit-replace-prose`，成功返回时已经写回两个索引、
事件组链、位置缓存和失效状态。合段又从修改计数失效的入口进入同一函数。
拆段之所以能提前提交，依赖外层保证本轮只有一个脏范围。把这个分支直接推广到批量拆段会破坏该保证。

建议把三个动作分开，先确认相邻关系和上下文，再构造替换向量及私有链表节点，最后一次性写回。
保留「拆段长度差已经入账，合段长度差尚未入账」这个区别。把单脏范围约束放在结构更新入口，
让普通批量刷新仍只有一个写回点。不要为普通字符输入引入新的常驻记录。

最有价值的补测是在两次 `djot--edit-resize` 之间模拟中断并重试，另测先修改前文造成延迟偏移，
再拆合和修改后方列表项。验收要比较事件、HTML、旧快照、全部区间、逐字符高亮和重建次数。
见[中断复核](#中断复核)和[等长对照](#等长对照)。

### 3. 同一槽号在不同向量里有不同含义

| 结构 | 布局 | 使用约束 |
|---|---|---|
| 范围索引条目 | `[beg end shift group-cell rule dirty]` | 第 3 槽指向私有事件组节点。定义列表建索引期间曾暂存一对链表边界 |
| 块或列表项条目 | `[beg end shift type items?]` | 块坐标是缓冲区位置，项坐标相对列表。查找后要加沿途偏移 |
| 源码区间 | `[beg end type open-end close-beg parent]` | 第 2 槽为类型。第 5 槽为本向量内的父序号。位置相对块或项 |
| 脏槽中的旧定位结果 | `[key data block-slot delta]` | 第 5 槽还可能是 `nil` 或 `t`。取出后由本次刷新独占 |
| 合段候选 | `[tick beg old-end delta]` | 旧坐标，长度差只在成功合并时计入索引 |
| 着色失效区间 | `[tick beg end shift]` | 新坐标，末槽记录尚未写入旧块索引的长度差 |

优先封装跨边界且容易用错的操作，例如「按槽还原绝对位置」和「判断单段重画资格」。
局部同时读取多个字段时沿用具名解构。已有 162 处字面整数下标访问，包含解析器、文本和临时向量，
不宜按出现次数机械地生成 162 个替换点。核心已有 `djot--ctx-*` 读取器，可先收拢
[`parser` 第 1～4 槽的直接访问](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L350)，明确队列何时反转、移交和置空。

范围、顶层块、列表项可以共享[定位、平移和包含判断](../../../djot-incremental.el#L765)。
`djot--edit-locate` 按结束位置找第一个候选，还支持按槽定位。
[`djot--source-next`](../../../djot-incremental.el#L1791) 按开始位置找第一个严格靠后的条目。
后者还查行映射。合并两种查找很容易混淆「末尾可插入」与「查询半开区间」。

## 规模和依赖

| 版本 | 文件行数 | 函数及 minor mode 定义 | 显式缓冲区局部状态数 |
|---|---:|---:|---:|
| E0 `71b0efa` | 766 | 47 | 11 |
| E1 `1b448d1` | 925 | 51 | 11 |
| E2 `052ec6d` | 951 | 52 | 11 |
| E3 `8eb2b14` | 1,102 | 60 | 11 |
| E4 `3de0711` | 1,100 | 60 | 11 |
| E5 `a916001` | 1,092 | 60 | 11 |
| E6 `7425f04` | 1,241 | 65 | 12 |

E0 至 E6 净增 475 行，E1、E3 和 E6 分别增加 159、151 和 149 行。
65 个定义的长度中位数为 14 行，只有 5 个达到 40 行。22 个定义直接提到至少一个缓冲区局部变量。
最值得走查的函数既要做判断，又要协调多处写入。下表列出[全部统计](cache-review/functions.csv)中的代表项。

| 函数，省略 `djot--edit-` | 行数 | 控制结构 | 最大嵌套 | 直接涉及的局部状态数 | 审查重点 |
|---|---:|---:|---:|---:|---|
| [after](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L513) | 39 | 9 | 3 | 9 | 通知匹配、合段候选、索引平移、失效通知 |
| [replace-prose](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L706) | 53 | 10 | 3 | 7 | 两套坐标、事件组所有权和写回顺序 |
| [rebuild](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L350) | 55 | 6 | 4 | 7 | 全文解析批次、定义列表分组、整套缓存发布 |
| [range](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L137) | 50 | 10 | 4 | 0 | 预扫描记录、属性、末行 LF 与重读规则 |
| [definitions](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L272) | 45 | 10 | 5 | 0 | 切分私有链表，发布前改变第 3 槽的含义 |
| [with-path](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L1120) | 40 | 7 | 2 | 2 | 行内回调、后缀对齐、替换源码区间 |

统计方法为用 Emacs `read` 读取顶层 `defun` 和 `define-minor-mode`，按表达式首尾物理行计长，
含注释和文档字符串。递归访问未宏展开的列表，跳过 `quote`。遇到 `if`、`when`、`unless`、`cond`、
`pcase`、`when-let*`、`if-let*`、`while`、`dolist`、`dotimes`、`catch` 各计一次，按包含关系计深度。
这是一组语法计数，不能推断执行路径数。`and` 和 `or` 单列参数间短路点。
数组操作统计 `aref`、`aset`，写入点统计 `aset`、`setcar`、`setcdr`、`puthash`、`remhash`。
状态数只数直接引用的不同 `defvar-local` 符号，`setq` 列不包含宏展开或通过别名写入。

**文件边界建议。** 主模式加载编辑缓存，编辑缓存加载核心。缓存引用核心的 24 个函数或内联定义、
三个动态回调变量和一张块起始字符表。核心只在启用缓存的预览中通过
[`djot-buffer-events`](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot.el#L4500) 取得快照。反向回调用来记录源码和定义项位置。

[源码定位部分](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L910)在基线中从第 910 行开始，但前半段读行要调用 `djot--source-tag`，
刷新要调用 `djot--edit-with-path`，后者又调用 `djot--edit-reparse` 和 `djot--edit-locate`。
直接按行切开仍有双向依赖。可以先在文件内聚合不读缓冲区状态的定位、平移、偏移展开函数。
等位置算法能只接收参数、返回结果，并且确有第二个独立使用者，再决定是否增加加载和打包单元。

## 状态和所有权

下表省略变量名前缀 `djot--edit-`。12 个变量分属不同生命周期，合并成单个可变大向量会掩盖这些区别。

| 时点 | 状态与不变量 |
|---|---|
| 首次全文查询 | `owner` 与 `tick` 确认缓冲区和版本。`context`、`index`、`blocks`、`groups` 一起发布，空文档也有空向量 |
| 修改前后 | `pending` 只配对一次通知。变更后清空 `result`。局部更新时 `tick` 已匹配新文本，`dirty` 仍可有未重读的序号 |
| 跨段删除 | 不再信任普通刷新路径，`tick` 置空。`join` 单独核对本次修改计数。下一次修改使旧候选失效 |
| 读取位置 | `paths` 以块或项的对象身份为键。旧区间被移出后可由一次刷新独占。公开路径返回新结构 |
| 读取快照 | `groups` 按逆序保存私有组。`result` 拥有独立的列表节点，未变事件可以共享。原始行向量不能当作当前文本 |
| 着色 | `damage` 独立于脏队列。预览或路径查询可以先清空队列，仍须保留待重画范围直至消费 |
| 缩窄、关闭或切换缓冲区 | 缩窄查询独立处理。关闭清空引用。间接缓冲区不能把其他缓冲区建的索引当作自己的 |

局部重读规则的共同出口是 [reparse](../../../djot-incremental.el#L1199) 的脚注标签顺序检查。
普通段落和定义正文还核对链接上下文。定义正文另受行首和缩进限制。表格必须保留行列、缩进和题注边界，
代码正文必须保留原闭围栏。E6 拆合额外排除含脚注引用的段落。适合统一的是失败后的回退和提交顺序，
这些不同的语法条件应继续独立。一个可单独复核的小例子是
[段首的显式 `?^` 排除](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot-incremental.el#L126)和[字符表中的同一字符](https://github.com/include-yy/djot/blob/7425f044bab030bdb3769da03ad90b4a07567648/djot.el#L670)重复。

## 各项优化是否值得保留

| 项目 | 已验证的收益或代价 | 判断 |
|---|---|---|
| [E0](incremental-architecture.zh-CN.md) | 隔离原型，未增加运行时逻辑 | 保留为对照 |
| [E1](definition-edits.zh-CN.md) | 真实文章第 82 行字符串计数从 129,145 降至 11,634 | 保留，隔离建索引期间的链表操作 |
| [E2](string-copies.zh-CN.md) | 同处降至 7,365，单次编辑约多 8 微秒 | 保留，继续区分分配与延迟 |
| [E3](shared-reads.zh-CN.md#正式实现) | 已着色时降至 2,154，仅刷新事件没有同样收益 | 保留，优先保证旧区间独占和失败重试 |
| [E4](paragraph-repaint.zh-CN.md) | 长项重画从 120,009 缩至 40 个字符 | 保留，把通知判定收回缓存 |
| [E5](first-query.zh-CN.md) | 消除重复全文读取，千个短段只预览时多留 5,000 个向量槽 | 保留单一建索引路径 |
| [E6](structural-edits.zh-CN.md) | 带属性代码正文和普通段落拆合都能局部处理，拆合仍需遍历索引 | 保留，先缩小提交逻辑的作用范围 |

### 等长对照

为判断是否值得删除 E6 的五个拆合函数，固定 `7425f04` 其余代码，在独立进程中仅将
`djot--edit-try-split` 和 `djot--edit-try-join` 绑定为 `ignore` 强制回退。
因此两组都保留围栏优化、变更钩子和候选记录开销。结果只回答成功复用前后文的价值。

固定总长度 24,000 个 ASCII 字符，每段是等长的 `a` 加两个 LF。在中间段正文中点插入两个 LF，
合段样本从已插入两个 LF 的 24,002 字符开始。以下是 32.0.50 字节码关闭 → 开启拆合更新，
含局部着色。各版本两轮按相反顺序测，每轮 7 次取中位数，表中为两轮均值。局部 64 MiB，
计时期间无 GC。分配列只列拆段，两种操作的数据和读取区间见[原始记录](cache-review/split-join.csv)。

| 段数 | 拆段 ms | 合段 ms | cons | 字符串计数 | 向量槽 |
|---:|---:|---:|---:|---:|---:|
| 1 | 0.465 → 0.397 | 0.369 → 0.296 | 105 → 104 | 71,994 → 71,994 | 438 → 366 |
| 10 | 0.253 → 0.141 | 0.240 → 0.125 | 205 → 104 | 28,776 → 7,194 | 627 → 442 |
| 100 | 0.463 → 0.156 | 0.443 → 0.140 | 1,195 → 104 | 24,276 → 714 | 2,517 → 1,252 |
| 1,000 | 2.770 → 0.509 | 2.694 → 0.468 | 11,095 → 104 | 22,044 → 66 | 21,417 → 9,352 |

30.1 千段拆分从 2.824 降至 0.518 ms。只有一段时不节省字符串复制。开启后从百段到千段，
尽管重读的正文更短，向量分配仍明显增加。这是保留局部更新、暂缓更换数据结构的依据。

复测可在根目录按[验证命令](../../architecture.zh-CN.md#验证修改)编译后，将以下代码另存为
`scratch/review.el`。每组使用新进程，分别将最后一个参数换成 `off` 和 `on`，第二轮反序。

```sh
emacs -Q --batch -L . -l ./djot.elc -l ./djot-incremental.elc -l ./djot-mode.elc \
  -l ./test/djot-mode-tests.elc -l ./bench/bench-scaling.elc -l ./bench/bench-copies.elc \
  -l ./bench/bench-e3.elc -l ./bench/bench-structure.elc -l ./scratch/review.el off
```

```elisp
;;; -*- lexical-binding: t; -*-
(let ((variant (pop command-line-args-left))
      (gc-cons-threshold (* 64 1024 1024)))
  (when (equal variant "off")
    (fset 'djot--edit-try-split #'ignore)
    (fset 'djot--edit-try-join #'ignore))
  (dolist (n '(1 10 100 1000))
    (dolist (op '(split join))
      (with-temp-buffer
        (let* ((width (/ 24000 n))
               (unit (concat (make-string (- width 2) ?a) "\n\n")))
          (insert (djot-bench--repeat n unit))
          (goto-char (+ (* (/ n 2) width) (/ width 2)))
          (when (eq op 'join) (insert "\n\n"))
          (djot-mode)
          (setq-local font-lock-mode t)
          (font-lock-mode-internal t)
          (unwind-protect
              (progn
                (font-lock-ensure)
                (princ (concat variant ","))
                (djot-structure--measure n op (if (eq op 'split) "\n\n")))
            (font-lock-mode -1)))))))
```

### 中断复核

两版分别用独立批处理缓冲区执行。先完整着色并复制旧快照，修改后用临时 `:after` advice 在下表的
指定调用返回时 `throw`，外层捕获后移除 advice。重新查询同一点并着色，使用
[`djot-e3--check`](../../../bench/bench-e3.el)和[独立着色](../../../test/djot-mode-tests.el)
核对事件、HTML、路径、全部区间、旧快照及逐字符 face。每个中断点单独重置缓冲区。

| 修改 | 中断位置 | 每版次数 |
|---|---|---:|
| 在 `word *oneTwo*` 的 `one` 后拆段，或删除该位置的两个 LF | `djot--edit-resize` 第一次、第二次返回后 | 4 |
| 两个普通段落各修改一个词 | `djot--edit-reparse` 第一次、第二次返回后 | 2 |
| 修改已缓存定义正文中的粗体 | `djot--source-move-tail` 返回后 | 1 |
| 删除闭围栏的最后一个字符 | `djot--edit-rebuilt-damage` 返回后 | 1 |

两个版本各 8 次都能重试。已有 [ERT](../../../test/djot-tests.el#L3890) 覆盖区间拼接中断，
另有[拆合及撤销](../../../test/djot-tests.el#L3911)、[未消费失效范围](../../../test/djot-tests.el#L3451)
及[间接缓冲区](../../../test/djot-tests.el#L2109)测试。基线中其余中断点只用单独探针复核。
没有模拟每条写入指令之间的退出、任意重入或交互窗口重绘失败。

## 重构复核

4.2d 将段落范围判定移到 [`djot--edit-provisional-damage`](../../../djot-incremental.el#L122)。
主模式不再读取前述四个变量。[通知测试](../../../test/djot-mode-tests.el#L472)在变更钩子执行时禁止刷新，
核对缩窄下返回的范围，并检查预览后仍有一次待消费的重画通知。

普通刷新由 [`djot--edit-refresh-ranges`](../../../djot-incremental.el#L1534) 统一写回。
只有失败后才尝试拆段。原 `djot--edit-replace-prose` 拆为[校验旧上下文](../../../djot-incremental.el#L1299)、
[准备替换结果](../../../djot-incremental.el#L1387)和[提交](../../../djot-incremental.el#L1436)。
拆合成功时临时分配一个八槽向量，提交端一次解构，不保存在缓冲区中。
[两次索引重排](../../../test/djot-tests.el#L4094)和[批量重读、完整重建](../../../test/djot-tests.el#L4122)
的中断重试均已加入 ERT。两版重新执行上表的 8 个中断探针，结果一致。

在 `7425f04` 与重构版上分别运行 [E4](../../../bench/bench-repaint.el) 和 [E6](../../../bench/bench-structure.el)
测量入口。每版 Emacs 的 42 组通知长度与着色字符数相同，17 组结构修改的重读区间、重建判断也相同。
32.0.50 字节码抽测如下。计时局部 64 MiB，期间无 GC，各取 7 次中位数，单轮只用于检查成本量级。

| 输入及操作 | 毫秒 | cons | 字符串计数 | 向量槽 |
|---|---:|---:|---:|---:|
| 120,008 字符，定义列表首段输入 | 1.375 → 1.367 | 115 → 115 | 68 → 68 | 245 → 240 |
| 24,000 字符，千段中拆段 | 0.664 → 0.708 | 145 → 146 | 96 → 96 | 9,359 → 9,367 |
| 24,002 字符，千段中合段 | 0.781 → 0.688 | 107 → 107 | 84 → 84 | 9,242 → 9,245 |

拆段只在原范围重读失败后重新定位一次，因此多一个 cons。结构更新的临时记录不影响普通输入。
回退时可分别恢复两处调用及对应实现，复测上述范围和重建判断。新测试直接引用私有接口，回退时也需同步处理。
