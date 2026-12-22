# djot.el 源码阅读指南

创建游标后，定义写在文末的 `[喝 *茶*][r]` 已经有了地址。
标题 `# *茶*` 就在第一行，`[*茶*][]` 要用的纯文本别名却还没登记。跟着这两个链接读一遍
[djot.el](../djot.el)，就能看清两遍解析的分工。

本文只追踪一个解析器从创建到耗尽的过程。查公开用法看 [README](../README.md#公开接口)，
按故障定位看[架构指南](architecture.md)，核对语法裁决看[补漏规范](../spec/clarifications.md)。
下文带 `djot--` 或 `djot-parser--` 的名字供读源码时观察，包外程序不应依赖这些内部布局。

## 从一篇可以单步读取的文档开始

```djot
# *茶*

- [喝 *茶*][r][^n]
- [*茶*][]

[r]: /tea
[^n]: 趁热。
```

从仓库根目录运行 `emacs -Q -L . -l ./djot.el`，在同一个 `*scratch*` 缓冲区依次执行下文的
Elisp 表达式。把光标放在右括号之后，按 `C-j` 查看值。若源文件旁有旧字节码，先清理或重新编译。
第一个例子用缓冲区局部变量保存输入，后面用到游标的例子会各自创建一个。

```elisp
(require 'djot)
(setq-local djot-demo-source
            (concat "# *茶*\n\n"
                    "- [喝 *茶*][r][^n]\n"
                    "- [*茶*][]\n\n"
                    "[r]: /tea\n"
                    "[^n]: 趁热。\n"))

(let ((p (djot-parser-create djot-demo-source)))
  (list (djot-parser-next p) (funcall p) (djot-parser-next p)))
```

前三个事件依次是 `(start section (("id" . "茶")))`、`(start heading (:level 1 :attrs nil))`、
`(start strong nil)`。这里已经能看到三层结构。章节包住标题和后面的列表，标题包住粗体。
解析器能在读完标题后一直记着未闭合的章节。

### 第一次读，先跳到文件末尾

源码把结构和内联辅助函数放在使用它们的代码前面。第一次通读可以沿调用方向跳几次，
再回头按文件顺序看局部实现。先抓住三个动词。

| 动作 | 从这里读 | 要找的答案 |
|---|---|---|
| 创建 | [`djot-parser-create`](../djot.el#L4620) → [`djot--make-parser`](../djot.el#L4604) → [`djot--block-parse`](../djot.el#L2513) | 第一次拉取之前已经做了什么？ |
| 拉取 | [`djot-parser-next`](../djot.el#L4629) → [`djot--pstate-next`](../djot.el#L4577) → [`djot--parser-refill`](../djot.el#L4555) | 返回一个事件需要展开多少内容？ |
| 收集 | [`djot-parse`](../djot.el#L4636) → [`djot--parse-blocks`](../djot.el#L4484) → [`djot--emit-ir-range`](../djot.el#L2811) | 一次性解析和逐条拉取在哪里共用代码？ |

`djot-parser-create` 返回一个可调用的闭包，类型是 [`djot-parser`](../djot.el#L4414)。`oclosure` 为这个闭包声明了三个字段，
`blocks` 保存正文块，`ctx` 保存文档上下文，`state` 保存本次读取的进度。`djot-parser-next` 的函数体只有 `(funcall parser)`，
所以上面两种写法推进的是同一个游标。传入的源串可能被借用，游标耗尽前请保持它不变。

## 第一遍　把文档变成可跳过的块

先看 [`djot--block-parse`](../djot.el#L2513) 的最后一行 `(cons blocks ctx)`。`blocks` 是按源文顺序排列的
块级中间表示（IR）向量，`ctx` 是这篇文档的解析上下文。前者告诉第二遍去哪里读，
后者保存链接、脚注和已占用的 ID。创建游标时，第一遍就已经扫过全文。

```elisp
(let* ((p (djot-parser-create djot-demo-source))
       (blocks (djot-parser--blocks p)))
  (mapcar (lambda (ir)
            (list (djot--ir-kind ir) (djot--ir-beg ir)
                  (djot--ir-end ir) (djot--ir-end-idx ir)))
          blocks))
```

对照 [`djot--ir`](../djot.el#L1135) 里的字段读结果。这个结构用 `cl-defstruct` 的 `:type vector` 表示。
在调试器中会看到一排向量。用 `djot--ir-kind` 等访问器读字段，就不用记槽位的次序。
表中原文区间按从 0 开始的**字符偏移**计算，右端不包含在内。
这篇文档含末尾 LF，共 55 个字符、69 个 UTF-8 字节。把字节数当下标，读到第一个“茶”之后就会错位。

| 下标 | `kind` | 原文区间 | `end-idx` |
|---:|---|---|---:|
| 0 | `heading` | `[0, 5)` | — |
| 1 | `open-list` | `[7, 33)` | 8 |
| 2 | `open-list-item` | `[7, 23)` | 4 |
| 3 | `paragraph` | `[9, 23)` | — |
| 4 | `close-list-item` | `[23, 23)` | — |
| 5 | `open-list-item` | `[24, 33)` | 7 |
| 6 | `paragraph` | `[26, 33)` | — |
| 7 | `close-list-item` | `[33, 33)` | — |
| 8 | `close-list` | `[33, 33)` | — |
| 9 | `link-def` | `[35, 44)` | — |
| 10 | `footnote-def` | `[45, 54)` | — |

`end` 和 `end-idx` 用的单位不同。前者可以传给 `substring`，后者指向向量中的闭合节点。
从下标 1 跨过整个列表，[`djot--ir-next-top`](../djot.el#L4429) 只需算 `1 + 8 = 9`。
列表嵌套再深，也不用遍历每个孩子才能找到下一个顶层块。

最末两项标出了定义在原文中的位置。`link-def` 的地址已写入 `ctx` 的 `links` 表，
`footnote-def` 的正文另存成一份 IR。它们在这里都不会给正文增加可见事件。

### 回到行循环，跟着两个列表项走

在 [`djot--bstate`](../djot.el#L1227) 里先认三个字段。`cstack` 保存尚未关闭的容器，`cdepth` 是有效帧数，
`leaf` 是当前还在收集内容的叶子。下面只画读完相应行时仍开放的部分。

```text
# *茶*                  doc                     leaf = heading
空行                    doc                     leaf = nil
- [喝 *茶*][r][^n]      doc → list → list-item  leaf = paragraph
- [*茶*][]              doc → list → list-item  leaf = paragraph
```

1. 文档根帧下，[`djot--pass1-open-blocks`](../djot.el#L2112) 根据首字符尝试开块。第一行开始一个标题。
   遇到空行，[`djot--pass1-close-leaf`](../djot.el#L1622) 把标题写入 IR，留待统一分配 ID。
2. 第一个 `-` 打开列表和列表项。`next-col` 指向同一行的正文，所以开块循环再走一次，
   从偏移 9 开始收集段落。`[r]` 和 `[^n]` 此时仍是段落原文。
3. 第二个 `-` 从行首开始，缩进不足以继续上一项。看 [`djot--pass1-process-line`](../djot.el#L2343) 的
   Case D 和 E。列表标记排除了懒延续，[`djot--pass1-unwind-to`](../djot.el#L1835) 先收好段落再关闭第一项，
   随后 [`djot--pass1-try-list-sibling`](../djot.el#L2321) 在原列表里打开第二项。
4. 读到定义行时，外层列表关闭。[`djot--pass1-close-frame`](../djot.el#L1771) 把闭合节点的下标写回开头。
   所以表里两项的栈形状相同，`open-list-item` 对应的却是两个不同区间。

读这一段时可以暂时跳过字符表和标记匹配器。需要追踪某种开头，再从分派回到
[`djot--list-marker-match`](../djot.el#L838)、[`djot--code-fence-match`](../djot.el#L647) 或 [`djot--try-block-attrs-src`](../djot.el#L1363)。
容器有缩进、引用前缀和围栏时的完整判定顺序见[逐行算法](architecture.md#单遍开放容器栈逐行算法)。

### 定义行的右括号

现在回头读 `[r]: /tea` 和 `[^n]: 趁热。`。行首的 `[` 让开块循环先试
[`djot--link-def-match`](../djot.el#L1094)，再试
[`djot--footnote-def-match`](../djot.el#L1115)。二者共用
[`djot--definition-close`](../djot.el#L1075)，要求标签非空，右括号后有冒号，
冒号后是水平空白或行尾。

这里适合熟悉文件中常见的 `when-let*` 写法。`(close …)` 既检查结果又给它取名，
`(_ (> close beg))` 只检查标签非空。某一步返回 `nil` 就停，后面的 `aref` 因而不会越界。
Elisp 中下标 0 和空字符串都是真值。`defsubst` 允许字节编译器内联这段逻辑，
单步调试时建议像开头那样显式加载 `.el`。

试把本例的 `[r]: /tea` 改成 `[r]:/tea`。它不再登记为链接定义，
正文中 `[喝 *茶*][r]` 对应的 `start link` 仍在，`:href` 变成 `nil`。

### 标题为什么有两次登记机会

第一遍结束前，[`djot--resolve-pass1-headings`](../djot.el#L2496) 按文档顺序处理所有标题，此时后面的显式
ID 也已预留。它根据可见文字生成 ID，同时用去掉脚注标签的原文登记引用名。
生成 ID 时，格式化标题已经可能调用行内解析器。这是理解“按需展开”的第一个例外。

```elisp
(let* ((p (djot-parser-create djot-demo-source))
       (ctx (djot-parser--ctx p))
       (links (djot--ctx-links ctx)))
  (list (car (gethash "r" links))
        (car (gethash "*茶*" links))
        (car (gethash "茶" links))
        (djot-parser-next p)
        (car (gethash "茶" links))))
```

结果中前三项是 `"/tea"`、`"#茶"`、`nil`。第四项是首个事件，第五项变成 `"#茶"`。
拉取首个事件时，[`djot--emit-heading-ir`](../djot.el#L2684) 已经展开整个标题，补上了纯文本别名 `茶`。
两次登记都经过 [`djot--register-heading-link`](../djot.el#L2490)，已有的显式定义优先。

把下面两处完全相同的引用放在标题两侧，观察 `:href` 的变化。

```elisp
(cl-loop for ev in (djot-parse "[茶][]\n\n# *茶*\n\n[茶][]")
         when (and (eq (car ev) 'start) (eq (cadr ev) 'link))
         collect (plist-get (nth 2 ev) :href))
```

结果为 `(nil "#茶")`。如果把两次登记都提前到第一遍，标题前的引用也会得到地址。
[标题换行测试](../test/djot-tests.el#L6352)还验证了同一条规则在编辑前后的表现。

## 第二遍　一次拉取与一次展开

回到 [`djot--pstate-next`](../djot.el#L4577)。事件队列非空时，取出第一个事件并推进队列。队列空了，
[`djot--parser-refill`](../djot.el#L4555) 才会调用 [`djot--emit-top-batch`](../djot.el#L4441)。在普通 Pull 路径上，
它跳过不产生事件的块，读到第一个有输出的完整顶层块为止。遇到本例的列表，
一次展开会覆盖下标 1 至 8 的 IR。

下面把几次调用后的状态保留下来。`cursor` 指向接下来要读取的 **IR 下标**，
`events` 是已经生成但尚未交付的事件。`phase` 记录接下来从哪里补充事件。
这几个字段都属于 [`djot--pstate`](../djot.el#L2578)，表里的数字只用于核对当前实现。

```elisp
(let* ((p (djot-parser-create djot-demo-source))
       (st (djot-parser--state p))
       rows)
  (dotimes (i 37 (nreverse rows))
    (let ((ev (djot-parser-next p)))
      (when (memq (1+ i) '(1 7 16 21 28 29 30 36 37))
        (push (list (1+ i) ev (djot--pstate-cursor st)
                    (length (djot--pstate-events st))
                    (djot--pstate-phase st))
              rows)))))
```

| 调用 | 本次交付的事件，省略部分元数据 | `cursor` | 队列剩余 | `phase` |
|---:|---|---:|---:|---|
| 1 | `start section` | 1 | 5 | `blocks` |
| 7 | `start list` | 9 | 21 | `blocks` |
| 16 | `footnote-ref "n"` | 9 | 12 | `blocks` |
| 21 | `start link`，目标为 `#茶` | 9 | 7 | `blocks` |
| 28 | `end list` | 9 | 0 | `blocks` |
| 29 | `end section` | 11 | 0 | `footnotes` |
| 30 | `start footnote-section` | 11 | 5 | `footnotes` |
| 36 | `end footnote-section` | 11 | 0 | `done` |
| 37 | `nil` | 11 | 0 | `done` |

第 7 次调用只交付了列表的开始事件。第 21 次才交付的链接，其目标这时已经解析完了。
第 29 次跳过两条定义，关掉一级标题开启的章节。IR 表中找不到 `open-section`，
因为章节层级由第二遍的 `sections` 栈维护。每个顶层标题先关掉同级或更深的章节，
再开新章节，容器内的标题不参与这层分组。

### 读懂反向累积的事件

[`djot--emit-ir-range`](../djot.el#L2811) 按下标递增遍历 IR。遇到段落，看 [`djot--push-paragraph-slices`](../djot.el#L2638)，
它先 `push` 开头，再让 [`djot--push-inlines`](../djot.el#L4247) 把行内事件压在同一条链表上，最后压入结尾。
所以读完 `*茶*` 后，临时列表的头部依次是 `end strong`、`str`、`start strong`。
交付前一次 `nreverse` 就恢复了阅读顺序。

`djot-parse` 直接对整个正文调用这套展开逻辑，正文只需整体反转一次。
普通 Pull 每批反转一次。两者的共同约束是只在构造期间改动私有链表。
例如 `(start strong nil)` 可能是多个位置共享的常量，给某个元素加属性时，
只能替换当前链表单元的内容。可对照 [`djot--attach-trailing-attrs`](../djot.el#L3124) 的 `setcar`。

## 行内解析　给第二个链接补上地址

列表的两段正文分别是 `[喝 *茶*][r][^n]` 和 `[*茶*][]`。
前者从后缀直接取键 `r`。后者后缀为空，必须先读出粗体里的文字，才知道要查哪个键。

[`djot--push-inlines`](../djot.el#L4247) 先用 `djot--inline-special-re` 跳过普通文字。
主循环的 `beg` 和 `len` 分别是当前切片的起点和排他终点，`len` 在子层也用绝对偏移。
`i` 指向下一个触发字符，`run-start` 记住尚未输出的文字从哪里开始。
单独解析 `*茶*` 时可以直接找到闭合符。当链接、引号、定界符彼此竞争时，
[`djot--inline-pairs`](../djot.el#L3763) 才建立这段输入的配对索引。先单独观察一次索引。

```elisp
(let* ((text "[*茶*][]")
       (pairs (djot--inline-pairs text 0 (length text))))
  (mapcar (lambda (i) (cons i (gethash i pairs))) '(0 1 5)))
```

```text
位置    0   1   2   3   4   5   6
字符    [   *   茶  *   ]   [   ]
配对    0 → 4   标签
        1 → 3   粗体
        5 → 6   空引用键
```

在这条路径上要分清两套栈。配对阶段回答“哪个符号能关闭我”，生成事件时则要知道
“读完这段子串后，回到哪里继续”。

1. **确定配对。** `heads` 保存各类最近的候选开头，`stack` 保存它们的打开次序。
   [`djot--pair-delimiter`](../djot.el#L3689) 和 [`djot--pair-close-bracket`](../djot.el#L3600) 确认配对后，
   [`djot--pop-through`](../djot.el#L3549) 撤掉不能跨越本次闭合的候选。试读 `_[bar_](url)`，
   第二个下划线先关闭强调，内层 `[` 就失去了与后面 `]` 配对的资格。
2. **生成事件。** [`djot--inline-read-label`](../djot.el#L3983) 先为链接开头留一个链表单元，
   [`djot--inline-enter-child`](../djot.el#L4179) 把父层的结束事件、恢复位置和标签上下文压入 `frames`。
   子层只读 `[1,4)`，也就是 `*茶*`，复用同一份索引。
   [`djot--inline-exit-frame`](../djot.el#L4207) 关闭标签时调用 [`djot--finish-reference`](../djot.el#L3430)，
   由子事件得到 `茶`，查到 `#茶`，把预留位置填为 `(start link (:href "#茶" :attrs nil))`。
   父层在偏移 7 恢复，跳过整个 `[]` 后缀。

这里的 `nil` 占位只存在于构造中的批次。外部第一次读到这个链接时，地址已经确定。
想继续追深层嵌套，可看 [`djot--label-text`](../djot.el#L3360) 与 [`djot--resolve-labels`](../djot.el#L3391) 如何让多个
待解析的引用共用一份规范化文字，避免每层都重新拼接。

如果跟读时找不到 `i` 的赋值，展开 [`djot--inline-call-reader`](../djot.el#L4238)。
它在首次需要时创建 `djot--istate`。读取器把新位置和待输出的文字写回该对象，
宏再把它们同步到主循环的局部变量。进入子层则另存一帧
[`djot--iframe`](../djot.el#L3839)，这样嵌套深度不会变成 Lisp 函数递归深度。

## 脚注　何时登记，何时输出

拿第 16 次调用做分界。第一遍已经把 `n` 的正文保存在 `ctx` 的 `footnotes` 表中，
第 7 次调用已经生成引用事件。直到第 16 次真正交付 `(footnote-ref "n")`，
[`djot--record-footnote-ref`](../djot.el#L4512) 才给它编号并入队。下面先读 15 条，再读一条。

```elisp
(let* ((p (djot-parser-create djot-demo-source))
       (st (djot-parser--state p)))
  (dotimes (_ 15) (djot-parser-next p))
  (list (djot--pstate-footnotes st)
        (djot-parser-next p)
        (djot--fn-queue (djot--pstate-footnotes st))))
```

结果为 `(nil (footnote-ref "n") ("n"))`。第一次读取脚注正文时，
[`djot--next-footnote`](../djot.el#L4527) 从队首取出 `n`，用同一个 [`djot--emit-ir-range`](../djot.el#L2811) 展开
那份独立的 IR。脚注正文若引用另一条脚注，交付那条引用时还会向队尾追加。
已经编过号的标签不会再次入队。删掉原文中的 `[^n]` 引用，保留定义，再读一次，最后一个事件就会变成 `(end section)`。

### 交给 HTML 渲染器

直接从源码使用时，求值 `(require 'djot-html)` 加载渲染器。下面在整个列表结束处交接。

```elisp
(require 'djot-html)
(let ((p (djot-parser-create djot-demo-source)))
  (dotimes (_ 28) (djot-parser-next p))
  (list (djot-events-to-html p) (djot-parser-next p)))
```

返回的 HTML 以 `</section>` 开头，仍然包含“趁热。”，第二个值为 `nil`。
渲染器接手了尚未闭合的章节和已登记的脚注。只截取完整事件列表的尾部会丢掉已读上下文。
若交接点在图片或紧列表中间，继续读
[批次恢复](../djot-html.el#L400)和[交接约定](../README.md#从-pull-游标切换至-html-渲染)。

## 再读一次　从逻辑文字找回源位置

只为拿到事件，读到这里就可以停下。若你准备调试高亮或跳转，试着找出下面粗体中“茶”的原文位置。

```djot
> *红
> 茶*
```

段落去掉了两行的 `> ` 前缀。行内解析器读到 `"*红\n茶*"`，其中“茶”在偏移 3。
把段落起点 2 直接加上去会得到 5，也就是第二行的 `>`。

```elisp
(let* ((src "> *红\n> 茶*\n")
       (blocks (car (djot--block-parse src)))
       (para (aref blocks 1))
       (slices (djot--para-meta-slices (djot--ir-meta para)))
       (smap (djot--slice-map-create slices)))
  (list slices smap (djot--slice-map-pos smap 3)))
```

结果为 `(((2 . 4) (7 . 9)) [[0 2 2] [3 5 7]] 7)`。
每段记录逻辑起点、逻辑终点和原文起点。第二段里的 3 映回 7，在从 `point-min = 1`
开始的完整缓冲区中对应位置 8。只有一个连续切片时，映射只需保存整数起点。

[`djot--make-observer`](../djot.el#L74) 允许调用方按需接收块、行内元素、定义和引用回调。
例如 [`djot--push-paragraph-slices`](../djot.el#L2638) 只在要报告行内位置或引用时才调用
[`djot--slice-map-create`](../djot.el#L1418)。回到编辑器时，再通过 [`djot--slice-map-pos`](../djot.el#L1440) 换算字符位置。
完整的跨行和表格规则见[源码偏移换算](architecture.md#源码偏移换算)。

## 按文件顺序复读

现在从文件开头往下读，每一段都能对应到刚才观察过的一个值。

| 看到的章节 | 带着什么问题读 |
|---|---|
| `Observer hooks` 到 `Attribute groups` | 哪些回调可以跳过？哪些空白会改变引用键？`{#茶}` 怎样成为显式 ID？ |
| `Line boundaries and block markers` 到 `Link and footnote definitions` | 怎样在一行的边界内识别列表、围栏、表格和定义？ |
| `Block IR and Pass 1 state` 到 `Pass 1: Document scan` | 哪一行使叶子关闭？哪个容器拥有它？何时能确定标题 ID？ |
| `Pass 2: Block events` 和 `Pass 2: Emit an IR range` | 哪些 IR 产生事件？哪些只供定位？`section` 从哪里出现？ |
| `Inline parser` 各节 | 谁决定配对，谁保存恢复位置，谁补写链接开头？ |
| `Pull parser` 与 `Public parsing API` | 一批事件在哪里恢复顺序？何时需要开辟脚注队列？ |

最后用下面的表达式把两条路径合起来。它应返回 `(36 t nil)`。

```elisp
(let ((p (djot-parser-create djot-demo-source)) ev events)
  (while (setq ev (funcall p))
    (push ev events))
  (list (length events)
        (equal (nreverse events) (djot-parse djot-demo-source))
        (funcall p)))
```

若要改动某一条规则，从[章节对应表](../spec/conformance.md)查它的实现和测试。
想看同一输入怎样验证多条路径，从
[`djot-invariants-spec`](../test/djot-invariants.el#L671) 开始。
