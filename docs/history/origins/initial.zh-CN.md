# 拆解首版 djot.el

[首个提交 `f73ec0e`](https://github.com/include-yy/djot/commit/f73ec0ee17233c5bbf27396648a6242bb5618a16) 已经能把文本解析成事件，再输出 HTML。
想了解它如何工作，可以先追踪 `*_x_*` 这一例。想独立重写其中一部分，可以从
[功能单元](#功能单元)挑一个短例，在查看实现前写下预期事件，最后用[历史回放](#历史回放)对照。

## 历史从哪里开始

| 证据 | 能说明什么 |
|---|---|
| Git 根提交 | 同时加入 `.gitignore`、`LICENSE`、`README.md`、`djot-tests.el` 和 `djot.el`。没有父提交。核心文件共 2,107 行、96,187 字节，含 46 个函数。 |
| [首版文件头](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1-L46)和 [README](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/README.md) | 包版本为 0.1.0，最低 Emacs 29.1。作者列出 jotdown 和 Djot 语法规范作为参考。首版没有固定上游提交，也没有收入上游测试集。 |
| [首版测试](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el) | 7 个 ERT、13 条 `should`。README 提及上游 311 例。后续[跨版本复测](decisions.zh-CN.md#跨版本复测)用后来固定的样本验证了这项数字。 |
| 维护者回忆（2026-12-13） | 记得要求 Gemini 参考 jotdown 实现 Pull 解析器并利用它的测试，也记得它直接生成了大段代码。见[测试来源核对](decisions.zh-CN.md#测试究竟来自哪里)。没有原始提示词、模型输出或提交前的中间版本可供逐字核对。 |

一个提交只提供一个可比较的快照。无法据此确定生成轮次、人工修改范围、各函数的编写顺序，
也无法证明选择递归是出于 Elisp 与 Rust 的性能差别。下文的拆分是走查建议。
今天的[架构指南](../../architecture.zh-CN.md)描述后续实现，不能直接套用到首版。

```sh
git rev-list --parents -n 1 f73ec0e
git ls-tree -r --long f73ec0e
git show f73ec0e:djot.el
git show f73ec0e:djot-tests.el
```

## 一段文字经过哪些函数

输入 `*_x_*`，从 `djot-render-html` 进入，按执行顺序追踪。

1. `djot-parse` 先调用 `djot-parser-create`。切行得到 `["*_x_*"]`，预扫描建立
   `:links`、`:footnotes`、`:used-ids`、`:heading-ids` 四张表。这一例没有定义或标题。
2. `djot--parse-blocks` 判为段落，把整段交给 `djot--parse-inlines`。
   [普通定界符分支](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1640-L1663)先寻找外层 `*` 的闭合位置，
   截取 `_x_` 后再次进入同一函数。内层 `_` 再把 `x` 交给它。
3. 各层先逆序积累事件，在返回前恢复顺序。首版创建解析器时，下面的完整队列已经在向量的第 1 号槽里。
   `djot-parser-next` 取队首并把该槽改为队尾。`djot-parse` 读完后返回文档顺序的列表。
4. `djot-events-to-html` 接收列表，将事件映射为字符串片段，最终输出
   `<p><strong><em>x</em></strong></p>` 和一个换行。

```elisp
((start paragraph nil)
 (start strong nil)
 (start emphasis nil)
 (str "x")
 (end emphasis)
 (end strong)
 (end paragraph))
```

只比较 HTML 看不出什么时候完成了解析。首版逐条**交付**事件，直到
[第 4 项](../provenance.zh-CN.md#实例第-4-项究竟延迟了什么)才把正文块的**解析**推迟到读取时。
首版 `djot-events-to-html` 的参数也是列表，直接传入解析器是第 5 项才有的路径。

## 功能单元

下表按职责分组。链接指向首版行号。私有函数省略 `djot--` 前缀，公开函数保留全名。
同一函数的不同分支可以分开复核，例如单元 13 位于单元 01 的创建函数内部。
短例中的 `\n`、`\r` 表示实际换行和回车。观察列只摘出决定行为的部分，完整事件可用详细回放查看。

| 单元 | 入口与依赖 | 短例 | 首版可观察结果 |
|---|---|---|---|
| 01 公开接口 | [`djot-parser-create`、`djot-parser-next`、`djot-parse`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1776-L1836) 调用 02、04、05、13。[`djot-render-html`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L2101-L2104) 再调用 14 | `x` | 创建时已有段落开始、文字、段落结束三条事件，耗尽后返回 `nil` |
| 02 行和缩进 | [`split-lines`、`blank-line-p`、`leading-spaces`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L261-L280)、[`strip-indent`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L503-L509) 给预扫描和块读取提供行 | `a\r\nb\n` | 两行组成一个段落，事件中间有一个 `softbreak` |
| 03 属性 | [`parse-attrs-at`、`parse-consecutive-attrs`、`attrs-merge`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L94-L249) 合并属性表。[`try-block-attrs`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L633-L652) 和 [`attach-trailing-attrs`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1322-L1365) 分别处理块和行内归属 | `w{.a}{.b}` | `w` 被包在 `span` 内，`class` 为 `a b` |
| 04 预扫描 | [`prescan`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L510-L632) 使用 [`link-def-match`、`footnote-def-match`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L486-L502)、[`normalize-ref`、`slugify`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L74-L93) 及块识别函数 | `[r][]\n\n[r]: /a\n[r]: /b` | 前向引用的 `href` 为 `/a`，可追到第 588 行的缺键检查 |
| 05 块和章节 | [`parse-blocks`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L655-L916) 使用 [`thematic-break-p`、`heading-match`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L281-L293)，依赖 03、04 和行内解析 | `---` 与 `# A/B` | 前者输出 `<hr>`，后者的 `section` ID 为 `AB`。同级或更浅的标题先关闭旧章节 |
| 06 围栏和引用 | [`code-fence-match`、`div-fence-match`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L294-L314) 决定边界。[容器分支](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L763-L874) 对 div 和引用的子行再次调用 05 | `> # A` 与 `~~~\n<&\n~~~` | 引用里的标题自己带 `id="A"`，没有 `section`。代码正文保留换行，文字转义为 `&lt;&amp;` |
| 07 列表 | [`list-marker-match`、`roman-to-int`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L315-L392) 识别候选。[`disambiguate-roman-style`、`parse-list`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L917-L1060) 查看相邻项并把正文交回 05 | `i. a\nii. b` | `lower-roman`、起点 1、紧凑列表。事件里仍有段落，HTML 的 `li` 内没有 `p` |
| 08 表格 | [`table-row-p`、`table-separator-alignments`、`trim-table-cell`、`split-table-cells`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L393-L485) 识别各行和单元格。[`parse-table`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1061-L1127) 调用 09，切格时也会跳过反引号跨度 | `\|x\|\n\|-\|\n\n^ C` | 题注在源码中最后出现，却先于表头输出。`x` 的单元格带 `:head t` |
| 09 文字和转义 | [`parse-inlines`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1366-L1410) 累积文字，遇到标记时按分支清空文字缓冲。字符判定用 [`ws-char-p`、`ascii-punct-p`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1149-L1159) | `a\*` | 一个 `(str "a*")`，星号不再开启强调 |
| 10 等宽、数学和原始内容 | [`find-matching-backticks`、`trim-verbatim`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1160-L1189) 供[数学和等宽分支](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1411-L1467)使用 | `` `x` `` 与 `` `<i>`{=html} `` | 一个渲染为 `<code>x</code>`，另一个将 `<i>` 原样插入段落 |
| 11 标签与目标 | [`find-balanced`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1190-L1217) 跳过转义和代码跨度。[链接分支](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1529-L1584) 递归解析标签，隐式引用用 [`events-plain-text`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1130-L1148) 取键，再查 04 | `[x](a(b))` 与 `![x][missing]` | 第一个目标为 `a(b)`。第二个先发出文字 `!`，再发出没有目标的链接 |
| 12 定界符和引号 | [`find-braced-delim-close`、`find-simple-delim-close`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1218-L1321) 查找闭合位置。[`resolve-quotes`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1736-L1775) 在当前行内调用结束时处理暂存的引号 | `{=x=}`、`*x`、`"x"` | 分别得到 `mark`、字面 `*x`、左右双引号事件 |
| 13 脚注 | [`djot-parser-create` 的脚注队列](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1785-L1818) 用 04 的定义表和 05 的子正文事件，按首次引用排队并去重 | `[^a]\n\n[^a]: [^b]\n[^b]: x` | 解析 `a` 正文时发现 `b`，依次追加 `(:label "a" :num 1)`、`(:label "b" :num 2)` |
| 14 HTML | [`djot-events-to-html`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1840-L2099) 使用 [`escape-html`、`escape-attr`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L48-L73) 和 [`format-attrs`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L250-L258)，另存列表、图片和脚注状态 | `a < b & c` 与 `![x](u)` | 正文成为 `a &lt; b &amp; c`。图片在结束事件处组装为 `<img alt="x" src="u">` |

## 哪些地方依赖递归

首版已经同时使用了循环、递归、栈和队列。要解释一段代码，应先问它把哪种未完成的工作放在了哪里。

- **定义扫描**。[第 611 行](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L610-L616)对脚注正文再次调用 `prescan`，合并发现的子定义。
  这和输出脚注时遍历队列是两件事。子定义的存在不决定其输出编号。
- **块嵌套**。div 和引用直接重入 `parse-blocks`。列表经 [`parse-list`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1040-L1059)
  间接重入。标题另有 `section-stack`，div 寻找结束围栏时也维护自己的边界。
- **行内嵌套**。除递归读取已确定的子串外，[第 1308 行](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot.el#L1299-L1317)还会在查找普通定界符的
  闭合位置时再次调用同一查找函数。只改输出事件的递归，未必消除查找阶段的递归。
- **非递归的配对**。`find-balanced` 用深度计数，`resolve-quotes` 用打开位置栈和可写的临时向量。
  两者处理的范围和撤销条件不同。后来[第 63、72、79 项](../provenance.zh-CN.md#如何拆开几个容易混淆的提交)
  分别涉及行内嵌套、配对与块读取。

## 历史回放

在含完整历史的检出根目录运行。只需要 Git 和 Emacs。新进程从固定提交取出两个 Lisp 文件，
临时加载显式的 `.el`，不会切换分支或改写工作区。不要给这个命令预加载当前版 `djot.el`。

```sh
emacs -Q --batch -l test/initial.el -f djot-initial-check
emacs -Q --batch -l test/initial.el --eval '(djot-initial-check t)'
```

第二条会额外打印短例的输入、事件和 HTML，以及嵌套脚注事件。为便于跨终端核对，多字节字符按十六进制转义。
[回放程序](../../../test/initial.el)先在首版的函数入口加计数探针，再运行首版测试。
原测试包含 Pull、标题与前向引用、属性、列表、表格、行内与数学、脚注七组。
脚注测试的说明提到嵌套，实际输入只重复引用同一个标签。单元 13 另测了嵌套引用。

原测试触达 46 个函数中的 45 个。`a\*` 能单独补到 `ascii-punct-p`。
这个数字只反映是否进入函数。比如 `parse-inlines` 被调用一次并不能说明所有后缀分支都执行过。
另外 22 个 HTML 短例逐一比较初始队列、逐事件读取、完整解析和两条渲染路径。
这些断言保存了旧行为，不能用作当前版本的兼容目标。

## 哪些结果后来变了

以 `7cae97c` 为截止，把同一组 22 个 HTML 短例依次交给主线上改动过 `djot.el` 的 69 个版本。
在 Windows Emacs 32.0.50 下，各版本用独立进程加载源码。观察到以下三次输出变化。
这项比较没有覆盖所有输入，也不能发现 HTML 不变时的事件差异。

| 输入 | 首版 | 第一次变化 | 追查入口 |
|---|---|---|---|
| `![x][missing]` | `!<a>x</a>` | `<img>` | [第 46 项 `b6c5fbf`](https://github.com/include-yy/djot/commit/b6c5fbf0e715e416c1dd4e373748bf75ea8301a2) |
| `# A/B` | `id="AB"` | `id="A-B"` | [第 63 项 `1fab2fd`](https://github.com/include-yy/djot/commit/1fab2fd8ba8a6856aaa8e14f1667385dd3ab3634) |
| `[r][]\n\n[r]: /a\n[r]: /b` | `href="/a"` | `href="/b"` | [第 77 项 `86b0e07`](https://github.com/include-yy/djot/commit/86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1) |

### 重做跨版本比较

以下脚本从 `test/initial.el` 读取同一组短例，按序号打印变化的提交、输入和新旧结果。
在仓库根目录将代码保存到 `scratch/initial-history.py`（按需创建 `scratch/`），运行
`python -B scratch/initial-history.py`。脚本只加载截至 `7cae97c` 的历史源码。
选择 Emacs 的方法见[复现指南](../../../test/corpus/README.md#选择-emacs)。

```python
import json
import subprocess
import sys

sys.path.insert(0, "test/corpus")
import check

emacs = check.find_emacs(None)
pairs = json.loads(subprocess.check_output([
    emacs, "-Q", "--batch", "-l", "./test/initial.el", "--eval",
    "(princ (json-serialize (vconcat (mapcar #'vconcat djot-initial--examples))))"
]))
docs, previous = zip(*pairs)
data = check.compact(docs)
commits = subprocess.check_output([
    "git", "rev-list", "--first-parent", "--reverse", "7cae97c", "--", "djot.el"
]).decode().splitlines()
assert len(commits) == 69 and len(docs) == 22
for commit in commits:
    current = check.render(data, emacs, check.git_source(commit)[1])
    assert len(current) == len(docs)
    for text, old, new in zip(docs, previous, current):
        if old != new:
            print(commit[:7], repr(text), repr(old), "->", repr(new))
    previous = current
```
