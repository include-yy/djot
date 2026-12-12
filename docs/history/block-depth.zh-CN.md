# 块级递归的首次失败深度

2026-12-12 在 Windows、Emacs 32.0.50 上测量 `86b0e07` 的 [djot.el](../../djot.el)。
有两处要独立处理。预扫描为了登记定义而进入子容器，事件生成则为了读子块重新进入块读取器。
只改事件生成，含定义的输入仍可能在取得第一个事件之前失败。

## 复现

从仓库根目录运行。两次都显式加载[基准源码](../../bench/bench-depth.el)，只切换解析器。
第三次用本机 Emacs 的默认上限补测源码。

```sh
emacs -Q --batch -L . -f batch-byte-compile djot.el
emacs -Q --batch -L . -l ./djot.el -l bench/bench-depth.el -f djot-bench-depth
emacs -Q --batch -L . -l ./djot.elc -l bench/bench-depth.el -f djot-bench-depth
emacs -Q --batch -L . -l ./djot.el -l bench/bench-depth.el \
  --eval '(djot-bench-depth max-lisp-eval-depth)'
```

前两次与已有深层测试一样，将 `max-lisp-eval-depth` 局部绑定为 400。
每组从 N = 1 逐一增加到首次失败，最多 256。表中数字是首次失败的 N，前一档均通过。
例如源码在 400 下读 `list-code` 时，14 层通过，15 层失败。默认上限 1,600 下，
65 层就能触发同一问题，输入只有 269 字节。可以用
`(djot-bench-depth-input 'list-code 65)` 取出原文。

| 输入族 | N 的含义 | 源码 400 | 字节码 400 | 源码 1,600 |
|---|---|---:|---:|---:|
| scan-lists | 连续列表层数，空行后在最深处定义链接 | 19 | 126 | 82 |
| scan-quotes | 引用层数，每层都重新定义同一链接 | 27 | 189 | 119 |
| scan-note-lists | 脚注和列表的组数，末尾另有一条脚注定义 | 10 | 63 | 44 |
| mixed-lists | 无序和有序列表交替，每层单独一段 | 15 | 95 | 65 |
| definitions | 定义列表层数，术语与释义间留空行 | 13 | 95 | 58 |
| quotes | 引用层数，各层有独立段落 | 26 | 126 | 111 |
| mixed-blocks | 列表和引用的组数，每组两层，有独立段落 | 13 | 76 | 56 |
| note-body | 一条已引用脚注正文中的混合列表层数 | 15 | 94 | 64 |
| list-code | 最内层含多行代码围栏的列表层数 | 15 | 95 | 65 |

三组对照从 1 到 1,024 按 2 的幂采样，三次运行的所有采样点都通过。
`scan-notes` 在同一行串接 N 个脚注定义，`div-code` 用 N 层具名 div 包住含有字面
`:::` 的代码块，`mixed-prefixes` 在同一行连续写 N 组 `- > `。最后一组实际有 2N 层。

- `scan-` 组只调用 `djot-parser-create`，核对最深处的定义或最终链接目标。
  其他组调用 `djot-parse`，从事件核对末端文本所在的容器深度和闭合后的计数。
  引用每层之间保留带前缀的空行，否则后续标记可能只是段落文字。
- 只把 `excessive-lisp-nesting` 和明确提到 `max-lisp-eval-depth` 的错误计为深度失败。
  Emacs 版本、字节编译、外层调用和插桩都会影响可用深度。复测时保持命令一致，
  不把表中数字写成跨版本断言。
- 单独复查了 400 下的失败输入。后六组仅创建解析器都成功。恢复本机默认上限后，
  两种加载方式各自的失败输入都通过了结构检查。对每组的 N = 1、3 和对应失败点
  （对照组取 1,024）也核对了全量与 Pull 事件、事件渲染与直接 HTML，结果一致。

## 预扫描如何重新进入自身

从 `djot-parser-create` 进入 `djot--prescan`。列表通过 `djot--prescan-item` 去掉缩进，
引用先用 `djot--quote-body` 取出正文。两条分支都调用 `djot--container-definitions`。
发现疑似链接或脚注定义后，它调用 `djot--prescan` 判断定义是否有效。
因此引用组每层都放一个可见定义，只有最深处有定义时，外层可能根本看不到候选行。

脚注本身已有工作队列。下面的输入每层在脚注和子脚注之间插入一个列表，能让队列失去作用。

```djot
[^0]:
 - a

  [^1]:
   - a

    [^end]: x
```

`djot--prescan-footnote` 通过 `djot--collect-note-children` 把 `children` 传给
下一次 `djot--prescan`。直接遇到子脚注时，只需入队。但中间经过列表后，
`djot--container-definitions` 用 `nil` 作为 `children` 开始子扫描。
下一条脚注又创建一轮工作队列，上一轮还在等待返回。单独在源码版 N = 4 时计数，
`scan-note-lists` 进入 `djot--prescan` 9 次，进入 `djot--collect-note-children` 4 次。
同一行的 `scan-notes` 由 `djot--register-note-line` 循环处理，只进入预扫描一次。

## 生成事件时的调用链

共同入口是 `djot--parse-blocks → djot--parse-block-batch`。以下分支将子块交给
`djot--push-blocks`，普通路径随后又调用 `djot--parse-blocks`。

| 分支 | 到达 `djot--push-blocks` 的路径 |
|---|---|
| 引用 | `djot--parse-block-batch` 取出引用正文后直接调用 |
| 多行列表项 | `djot--parse-list → djot--push-list` |
| 单行列表项内的块 | `djot--parse-list → djot--push-list → djot--push-list-line` |
| 定义列表释义 | `djot--parse-list → djot--push-list → djot--push-definition-item` |
| 脚注正文 | `djot--parser-refill → djot--next-footnote`，随后沿正文中的容器分支下降 |

`djot--push-blocks` 还有两条捷径。`djot--strip-common-quotes` 一次剥掉所有行共有的
引用前缀后，函数会自调用一次。可合并的连续标记则经 `djot--push-container-chain`
保留最后一个标记交给 `djot--parse-blocks`。分层段落、定义列表和多行代码会限制合并。
例如 N = 4 时，`mixed-prefixes` 与 `mixed-blocks` 都产生八层容器，
前者进入 `djot--parse-block-batch` 3 次，后者进入 5 次。调用计数与失败深度分开采集。

具名 div 由 `djot--scan-div` 用显式栈找边界，读取时用 `outer-limits` 恢复外层范围。
代码围栏内部按原文读取。`list-code` 的每层列表仍要单独进入块读取器，围栏只在最深处出现一次。

修复时建议先处理预扫描，保留同名定义优先级、脚注登记顺序和无换行末行的归属。
再处理事件生成，核对容器关闭顺序、列表松紧、脚注队列及顶层块的批次边界。
