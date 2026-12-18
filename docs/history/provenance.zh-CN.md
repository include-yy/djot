# 从提交追查 djot.el 的实现

想知道一段代码为什么在这里，先找改变行为的提交，再回到它的父版本看当时的问题。
这份索引固定在 [`7cae97c`](https://github.com/include-yy/djot/commit/7cae97c9c8000312103bb15e44abfed320cd2630)，
覆盖从首版开始的 97 个主线提交。第 98–153 项（至 `ee35472`）的完整续表与演进总览见
[演进编年与历史还原指南](chronicle.zh-CN.md)，也可随时用 `git log --reverse --first-parent 7cae97c..HEAD` 补查。

- 查一段具体的代码，用 `git log -L :djot-parser-create:djot.el` 追踪函数。
  若只想看引入某个名字的改动，用 `git log --reverse -S 'djot--parser-refill' -- djot.el`。
  `git blame` 指向最近一次改动该行的提交，排版和改名也会改变归属。
- 查一个问题，先搜索下面的表。比如第 43 项引入编辑缓存，第 63 项增加块位置索引，
  第 83 项测量 marker 清理成本，第 84 项替换索引表示。相邻编号不一定解决同一问题。
- 查一个决策，分开记下**当时留下的说明**、**后来能复现的行为**和**尚无证据的推测**。
  例如能查到首版调用了递归解析，也能复现后来改用显式栈的效果。首版为何没有选状态机、
  是否受 Elisp 与 Rust 的差别影响，现有材料不足以判定。提交署名也不能证明某一行由哪个模型写成。

要从第 1 项开始走查，见[首版的 14 个功能单元和历史回放](origins/initial.zh-CN.md)。
关于 Pull、递归和测试来源，另见[设计决策与后续取舍](origins/decisions.zh-CN.md)。

从干净检出复查第 4、48、84 项，运行 `python3 -B test/replay/handoff.py`。
[交接走查](origins/handoff.zh-CN.md)记录了测试入口和缺失对象的核对方法。

## 怎样查一行记录

提交链接打开当次改动。运行时列只统计该提交修改的 `djot.el`（核心）与
`djot-incremental.el`（编辑）。72 个提交涉及这两个文件之一或两者，另外 25 个没有改运行时。
其中 55 个同时改动了 `djot-tests.el`，末列选取当次版本中的相关 ERT 用例，省略
`djot-test-` 前缀。其余 17 个运行时提交给出当时的源码符号，保留 `djot-` 或
`djot--` 前缀。点击名称可查看当时的定义。文件改动记录不能证明测试是否执行过。
其他资料链接指向现有的说明或数据，可能晚于代码。

从含完整历史的检出根目录运行。下面以第 4 项为例，查看当时的实现、测试和父版本。
第 64 项把 `djot-tests.el` 从根目录移到了 `test/`，`bench-scaling.el` 则移到了 `bench/`。
首版没有父提交，能检查的是已提交的结果，无法从 Git 恢复写出首版前的步骤。

```sh
git log --reverse --first-parent --oneline 7cae97c
git show --stat --format=fuller 009f1c0
git diff 009f1c0~1 009f1c0 -- djot.el djot-tests.el
git show 009f1c0~1:djot.el
git grep -n djot-test-lazy-pull 009f1c0 -- djot-tests.el
```

## 主线索引

前 61 项沿用[逐提交改进记录](commit-history.zh-CN.md)的序号。
[吞吐原始数据](throughput.csv)的 `master` 行可按序号和完整提交号核对。
同一份指南上的耗时不能说明某个极端输入的增长趋势，专项输入见逐提交记录末节。

### 01–14 事件接口与常见输入

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 01 | [`f73ec0e`](https://github.com/include-yy/djot/commit/f73ec0ee17233c5bbf27396648a6242bb5618a16) | 核心 | 首版事件队列、HTML 和脚注收集 | [`pull-api`](https://github.com/include-yy/djot/blob/f73ec0ee17233c5bbf27396648a6242bb5618a16/djot-tests.el#L11) |
| 02 | [`470e893`](https://github.com/include-yy/djot/commit/470e89367fb62b3288cfaee9ed93eaefe4753ce5) | 核心 | 跳过普通行内文本与无须转义的 HTML | [`djot--escape-html`](https://github.com/include-yy/djot/blob/470e89367fb62b3288cfaee9ed93eaefe4753ce5/djot.el#L50) |
| 03 | [`b56a149`](https://github.com/include-yy/djot/commit/b56a149bc79bbbe8104681a040f50c2d374d39ad) | 核心 | 块分类、定界符查找和缓冲区输出 | [`djot-events-to-html`](https://github.com/include-yy/djot/blob/b56a149bc79bbbe8104681a040f50c2d374d39ad/djot.el#L1909) |
| 04 | [`009f1c0`](https://github.com/include-yy/djot/commit/009f1c059816f86a1ad9ec077a68e540ccf994dd) | 核心 | 延迟正文块读取，新增预览和文件命令 | [`lazy-pull`](https://github.com/include-yy/djot/blob/009f1c059816f86a1ad9ec077a68e540ccf994dd/djot-tests.el#L62) |
| 05 | [`7311cc9`](https://github.com/include-yy/djot/commit/7311cc961d179cbc7ad4e09b61f0f878994a094c) | 核心 | 行尾属性与直接从 Pull 渲染 | [`pull-api`](https://github.com/include-yy/djot/blob/7311cc961d179cbc7ad4e09b61f0f878994a094c/djot-tests.el#L11) |
| 06 | [`36af8d8`](https://github.com/include-yy/djot/commit/36af8d815f37bcaec82452d93f2aa207fd997c22) | 核心 | 表格、行内查找与 HTML 写出 | [`djot--split-table-cells`](https://github.com/include-yy/djot/blob/36af8d815f37bcaec82452d93f2aa207fd997c22/djot.el#L569) |
| 07 | [`39bf661`](https://github.com/include-yy/djot/commit/39bf66168c871ff6f78cb4fcb727acdd7128745d) | 核心 | 共享事件常量、合并文字和拼接事件链表 | [`djot--parse-inlines`](https://github.com/include-yy/djot/blob/39bf66168c871ff6f78cb4fcb727acdd7128745d/djot.el#L1600) |
| 08 | [`dd948e7`](https://github.com/include-yy/djot/commit/dd948e7cfb6c499e7d606f12a1e2f67828fa8579) | 核心 | 未闭合标记与切行时的额外复制 | [`adversarial-unclosed`](https://github.com/include-yy/djot/blob/dd948e7cfb6c499e7d606f12a1e2f67828fa8579/djot-tests.el#L97) |
| 09 | [`bf3a95a`](https://github.com/include-yy/djot/commit/bf3a95a8c85f87832a8560f90f343d406918fe4d) | 核心 | 热点函数内联、围栏扫描和大小写匹配 | [`djot--parser-refill`](https://github.com/include-yy/djot/blob/bf3a95a8c85f87832a8560f90f343d406918fe4d/djot.el#L2104) |
| 10 | [`dee1171`](https://github.com/include-yy/djot/commit/dee11718074fe1b724802a6259920d1417c6affc) | 核心 | HTML 分派、切行和列表标记 | [`djot-events-to-html`](https://github.com/include-yy/djot/blob/dee11718074fe1b724802a6259920d1417c6affc/djot.el#L2229) |
| 11 | [`4e2db5f`](https://github.com/include-yy/djot/commit/4e2db5f1994ed39c5c91c9092a403eb07380ceb5) | 核心 | 扫描器、输出缓冲区复用和预扫描分配 | [`djot--div-fence-match`](https://github.com/include-yy/djot/blob/4e2db5f1994ed39c5c91c9092a403eb07380ceb5/djot.el#L453) |
| 12 | [`065c996`](https://github.com/include-yy/djot/commit/065c996cb6b79f5a56817dd8b8782fb5c1bd81ca) | 核心 | 复用开始事件，简单叶节点和 HTML 批次 | [`attributes`](https://github.com/include-yy/djot/blob/065c996cb6b79f5a56817dd8b8782fb5c1bd81ca/djot-tests.el#L29) |
| 13 | [`185cd57`](https://github.com/include-yy/djot/commit/185cd57d6346a37e99fe21325c30f1b10716d000) | 核心 | 跳过输出钩子，复用行内区间和标题 | [`djot--parse-inlines`](https://github.com/include-yy/djot/blob/185cd57d6346a37e99fe21325c30f1b10716d000/djot.el#L2018) |
| 14 | [`caa53f4`](https://github.com/include-yy/djot/commit/caa53f4de6f58e620bd4c1a09340a0f4237e69ee) | 核心 | 块预扫描记录、字符表和行内分派 | [`djot--prescan`](https://github.com/include-yy/djot/blob/caa53f4de6f58e620bd4c1a09340a0f4237e69ee/djot.el#L1034) |

### 15–34 重复扫描和容器边界

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 15 | [`094413d`](https://github.com/include-yy/djot/commit/094413d6a77b4e78a74f0361d90cee63ab15d6d3) | 核心 | 复用事件列表，减少重复扫描 | [`heading-id-collisions`](https://github.com/include-yy/djot/blob/094413d6a77b4e78a74f0361d90cee63ab15d6d3/djot-tests.el#L29) |
| 16 | [`36db552`](https://github.com/include-yy/djot/commit/36db5526a3c7bd90ceeffadd73c7c8bda513e0a1) | 核心 | 混合智能引号的栈恢复和未配对输入 | [`many-unmatched-double-quotes`](https://github.com/include-yy/djot/blob/36db5526a3c7bd90ceeffadd73c7c8bda513e0a1/djot-tests.el#L100) |
| 17 | [`942f438`](https://github.com/include-yy/djot/commit/942f43832486f8190f1425831aa79fbde4d13cd0) | — | 引入独立的输入倍增基准 | [增长基准](../../bench/bench-scaling.el) |
| 18 | [`ad707d6`](https://github.com/include-yy/djot/commit/ad707d635296339222f3d70c94ef02071188c5e3) | 核心 | 自动链接失败后限制继续搜索的范围 | [`local-autolinks`](https://github.com/include-yy/djot/blob/ad707d635296339222f3d70c94ef02071188c5e3/djot-tests.el#L84) |
| 19 | [`9fc1229`](https://github.com/include-yy/djot/commit/9fc122992af37161e8ca5888473f27d8be8e4504) | 核心 | 多行段落复用开头的普通文本行 | [`plain-paragraph-prefix`](https://github.com/include-yy/djot/blob/9fc122992af37161e8ca5888473f27d8be8e4504/djot-tests.el#L98) |
| 20 | [`df9596c`](https://github.com/include-yy/djot/commit/df9596c8756ff7ef6a1d8eb3543ec1bf17be10cb) | 核心 | 跨行属性的扫描与多组属性的合并顺序 | [`attribute-order-and-overrides`](https://github.com/include-yy/djot/blob/df9596c8756ff7ef6a1d8eb3543ec1bf17be10cb/djot-tests.el#L61) |
| 21 | [`22168b7`](https://github.com/include-yy/djot/commit/22168b7fd4ca8f1fa0e0110d96e41cb44abc9ddd) | 核心 | 复用属性对和不冲突的默认值 | [`djot--attrs-merge`](https://github.com/include-yy/djot/blob/22168b7fd4ca8f1fa0e0110d96e41cb44abc9ddd/djot.el#L297) |
| 22 | [`c2aee2b`](https://github.com/include-yy/djot/commit/c2aee2b00fb1082b3f8ff16d4be9efbfc56152e1) | 核心 | 连续相同定界符共用一串开头 | [`delimiter-runs`](https://github.com/include-yy/djot/blob/c2aee2b00fb1082b3f8ff16d4be9efbfc56152e1/djot-tests.el#L131) |
| 23 | [`1144390`](https://github.com/include-yy/djot/commit/1144390cafc426f223ec688bfd5596968af38ff2) | 核心 | 标签和目标复用平衡括号的匹配 | [`balanced-inline-pairs`](https://github.com/include-yy/djot/blob/1144390cafc426f223ec688bfd5596968af38ff2/djot-tests.el#L155) |
| 24 | [`f2ffea9`](https://github.com/include-yy/djot/commit/f2ffea913e0c4de74c9c2c110602c4a9b72f4c9a) | 核心 | 缓存显式定界符查找失败的范围 | [`braced-search-context`](https://github.com/include-yy/djot/blob/f2ffea913e0c4de74c9c2c110602c4a9b72f4c9a/djot-tests.el#L180) |
| 25 | [`4bec66d`](https://github.com/include-yy/djot/commit/4bec66d7ea34f7f82c5f131f9ce1543abb55f031) | 核心 | 浅层标签推迟创建方括号索引 | [`balanced-slice-bounds`](https://github.com/include-yy/djot/blob/4bec66d7ea34f7f82c5f131f9ce1543abb55f031/djot-tests.el#L168) |
| 26 | [`d036ba5`](https://github.com/include-yy/djot/commit/d036ba5fee2c26dd24c1e3052786c20be55706d8) | 核心 | 多层嵌套共用错开的闭合位置 | [`delimiter-runs`](https://github.com/include-yy/djot/blob/d036ba5fee2c26dd24c1e3052786c20be55706d8/djot-tests.el#L131) |
| 27 | [`da86584`](https://github.com/include-yy/djot/commit/da8658410ad6f305b4437d39a0c54dd1f215249f) | 核心 | 复用闭合检查，处理未结束的括号串 | [`balanced-slice-bounds`](https://github.com/include-yy/djot/blob/da8658410ad6f305b4437d39a0c54dd1f215249f/djot-tests.el#L176) |
| 28 | [`8dbda31`](https://github.com/include-yy/djot/commit/8dbda31312276bb7d18763e431876c9eb8959e1e) | 核心 | 从标题中去掉完整脚注标签 | [`heading-footnote-labels`](https://github.com/include-yy/djot/blob/8dbda31312276bb7d18763e431876c9eb8959e1e/djot-tests.el#L29) |
| 29 | [`70492ec`](https://github.com/include-yy/djot/commit/70492ecb35bca26f4a842c142b22f1f648571ee9) | 核心 | 同一行向量上迭代处理嵌套 div | [`div-bounds`](https://github.com/include-yy/djot/blob/70492ecb35bca26f4a842c142b22f1f648571ee9/djot-tests.el#L129) |
| 30 | [`fb819c4`](https://github.com/include-yy/djot/commit/fb819c481188f6514c464a3051baf3093fed8684) | 核心 | 用偏移处理同行脚注定义链 | [`note-definition-chains`](https://github.com/include-yy/djot/blob/fb819c481188f6514c464a3051baf3093fed8684/djot-tests.el#L313) |
| 31 | [`7a9d442`](https://github.com/include-yy/djot/commit/7a9d4427a7905a50c92f57a88e1cd73b7e9de991) | 核心 | 引用共享前缀和制表符分隔 | [`quote-prefixes`](https://github.com/include-yy/djot/blob/7a9d4427a7905a50c92f57a88e1cd73b7e9de991/djot-tests.el#L129) |
| 32 | [`0e8addb`](https://github.com/include-yy/djot/commit/0e8addbe484c2824174b014417389a529029afd7) | 核心 | 混合容器前缀的逐层消耗 | [`mixed-container-prefixes`](https://github.com/include-yy/djot/blob/0e8addbe484c2824174b014417389a529029afd7/djot-tests.el#L129) |
| 33 | [`22e09f3`](https://github.com/include-yy/djot/commit/22e09f3ca5fcab6b1ea3db147cffc5abeb04870d) | 核心 | 展开嵌套脚注时保留缩进边界 | [`indented-note-definitions`](https://github.com/include-yy/djot/blob/22e09f3ca5fcab6b1ea3db147cffc5abeb04870d/djot-tests.el#L382) |
| 34 | [`48331e3`](https://github.com/include-yy/djot/commit/48331e37888dc6d97bf00240e3c2171fa911c402) | 核心 | 复用引用标记，直接处理简单子正文 | [`quote-prefixes`](https://github.com/include-yy/djot/blob/48331e37888dc6d97bf00240e3c2171fa911c402/djot-tests.el#L156) |

### 35–50 HTML、编辑和引用语义

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 35 | [`f488ce8`](https://github.com/include-yy/djot/commit/f488ce83134963a55c6d157d6b2251b23d249018) | 核心 | 直接写预览和文件，合并预览撤销记录 | [`insert-html-boundaries`](https://github.com/include-yy/djot/blob/f488ce83134963a55c6d157d6b2251b23d249018/djot-tests.el#L470) |
| 36 | [`592eeb6`](https://github.com/include-yy/djot/commit/592eeb668ddfbcf53fc6db98f9b33b37de928698) | 核心 | 单次切行与 HTML 批次的完整块边界 | [`block-batches`](https://github.com/include-yy/djot/blob/592eeb668ddfbcf53fc6db98f9b33b37de928698/djot-tests.el#L450) |
| 37 | [`61d0e9a`](https://github.com/include-yy/djot/commit/61d0e9ab8a7e3dfe92a9d967548ea4286c4574e8) | — | 基准固定局部 64 MiB GC 阈值 | [基准计时](../../bench/bench-scaling.el) |
| 38 | [`fb15f88`](https://github.com/include-yy/djot/commit/fb15f88d2d35199a5a48023453597080bc595075) | 核心 | 简单行内配对和链接目标的短路径 | [`plain-inline-boundaries`](https://github.com/include-yy/djot/blob/fb15f88d2d35199a5a48023453597080bc595075/djot-tests.el#L235) |
| 39 | [`c493f4e`](https://github.com/include-yy/djot/commit/c493f4e19b28f06b1e9c4d86b0defe4f894ca7d6) | 核心 | 段落、围栏代码与表格的边界复用 | [`heading-id-cleanup`](https://github.com/include-yy/djot/blob/c493f4e19b28f06b1e9c4d86b0defe4f894ca7d6/djot-tests.el#L41) |
| 40 | [`36f1789`](https://github.com/include-yy/djot/commit/36f17891c280fca448b32eb8ed551e4ed2a8ab6e) | 核心 | 段尾标记和合成换行 | [`plain-paragraph-prefix`](https://github.com/include-yy/djot/blob/36f17891c280fca448b32eb8ed551e4ed2a8ab6e/djot-tests.el#L384) |
| 41 | [`1d6aacb`](https://github.com/include-yy/djot/commit/1d6aacb73b7271bf8f9f7a9e26f636b0c561e63a) | 核心 | 密集 HTML 转义与相邻只读文字 | [`dense-html-escapes`](https://github.com/include-yy/djot/blob/1d6aacb73b7271bf8f9f7a9e26f636b0c561e63a/djot-tests.el#L575) |
| 42 | [`217c75f`](https://github.com/include-yy/djot/commit/217c75f99f31594cce4c309309dce111be0fb3bd) | 核心 | 共享标题收集，集中 HTML 辅助函数 | [`djot--push-heading`](https://github.com/include-yy/djot/blob/217c75f99f31594cce4c309309dce111be0fb3bd/djot.el#L1402) |
| 43 | [`0501205`](https://github.com/include-yy/djot/commit/050120581affcb719966939949336bf63e4e737c) | 核心、编辑 | 新增可选编辑缓存、局部解析与预览 | [`incremental-local-edits`](https://github.com/include-yy/djot/blob/050120581affcb719966939949336bf63e4e737c/djot-tests.el#L703) |
| 44 | [`a31e954`](https://github.com/include-yy/djot/commit/a31e95447415f4260d594f97026841abe61fd3e7) | 核心 | 图片描述中的事件读取和脚注编号 | [`image-note-numbering`](https://github.com/include-yy/djot/blob/a31e95447415f4260d594f97026841abe61fd3e7/djot-tests.el#L433) |
| 45 | [`eb0e0e3`](https://github.com/include-yy/djot/commit/eb0e0e391d3e9f95b3dfaa1344722e2847f15407) | 核心 | 行内与渲染状态、定义列表项的处理 | [`djot--push-definition-item`](https://github.com/include-yy/djot/blob/eb0e0e391d3e9f95b3dfaa1344722e2847f15407/djot.el#L1805) |
| 46 | [`b6c5fbf`](https://github.com/include-yy/djot/commit/b6c5fbf0e715e416c1dd4e373748bf75ea8301a2) | 核心 | 引用无定义时仍保留图片事件 | [`unresolved-reference-images`](https://github.com/include-yy/djot/blob/b6c5fbf0e715e416c1dd4e373748bf75ea8301a2/djot-tests.el#L289) |
| 47 | [`c075229`](https://github.com/include-yy/djot/commit/c0752292d7ce38248e438bef953369e05baac87e) | 核心 | 链接和图片目标共用转义规则 | [`destination-escapes`](https://github.com/include-yy/djot/blob/c0752292d7ce38248e438bef953369e05baac87e/djot-tests.el#L289) |
| 48 | [`469f5e0`](https://github.com/include-yy/djot/commit/469f5e06b830e1217a38beedf66e173ff799cd5d) | 核心 | 图片描述和隐式引用使用标签文字 | [`image-string-content`](https://github.com/include-yy/djot/blob/469f5e06b830e1217a38beedf66e173ff799cd5d/djot-tests.el#L506) |
| 49 | [`2200ec5`](https://github.com/include-yy/djot/commit/2200ec598b0e47e860f8f73443a286682a9d2c91) | 核心 | 裸词属性只作用于最后一个文字片段 | [`attribute-text-fragments`](https://github.com/include-yy/djot/blob/2200ec598b0e47e860f8f73443a286682a9d2c91/djot-tests.el#L87) |
| 50 | [`75fc18b`](https://github.com/include-yy/djot/commit/75fc18be410ec93b03bf125e30649286397ea30b) | 核心 | 目标属性组内的反斜杠 | [`destination-escapes`](https://github.com/include-yy/djot/blob/75fc18be410ec93b03bf125e30649286397ea30b/djot-tests.el#L301) |

### 51–62 可读性和历史测量

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 51 | [`56a582e`](https://github.com/include-yy/djot/commit/56a582ee3af20193fb5a24dc9ba594be99775ee0) | 核心 | 引号配对与图片标签渲染 | [`label-quote-events`](https://github.com/include-yy/djot/blob/56a582ee3af20193fb5a24dc9ba594be99775ee0/djot-tests.el#L520) |
| 52 | [`85a39dc`](https://github.com/include-yy/djot/commit/85a39dcc1e30b90d1ff08678500572a83684d112) | — | 当时尚未解决的兼容性和编辑器问题 | [当时的 README](https://github.com/include-yy/djot/blob/85a39dcc1e30b90d1ff08678500572a83684d112/README.md) |
| 53 | [`cb54a1b`](https://github.com/include-yy/djot/commit/cb54a1b4a788c0e1af6feeca4345960603906771) | 核心 | 预扫描匹配与消耗行数 | [`djot--prescan`](https://github.com/include-yy/djot/blob/cb54a1b4a788c0e1af6feeca4345960603906771/djot.el#L1133) |
| 54 | [`596a4ff`](https://github.com/include-yy/djot/commit/596a4ff743bd1b1cee9b8b27f3f48dbfaf11aab9) | 核心 | 列表的标记识别、收集和事件输出 | [`lists`](https://github.com/include-yy/djot/blob/596a4ff743bd1b1cee9b8b27f3f48dbfaf11aab9/djot-tests.el#L146) |
| 55 | [`dd07c60`](https://github.com/include-yy/djot/commit/dd07c6077dbb03dbb9d454da74888e99f50567a7) | 编辑 | 编辑索引中的结束围栏边界 | [`incremental-closing-fence-boundary`](https://github.com/include-yy/djot/blob/dd07c6077dbb03dbb9d454da74888e99f50567a7/djot-tests.el#L907) |
| 56 | [`3f2d02d`](https://github.com/include-yy/djot/commit/3f2d02d412dc1b11530f858ff3f476f882975334) | 核心 | 标签后定界符扫描游标如何前进 | [`djot--find-simple-delim-close`](https://github.com/include-yy/djot/blob/3f2d02d412dc1b11530f858ff3f476f882975334/djot.el#L2251) |
| 57 | [`6615b44`](https://github.com/include-yy/djot/commit/6615b442bf2d05ba01a2dbea836a1918eee28c14) | 核心 | 有序列表标记的字符分类 | [`djot--ordered-marker-match`](https://github.com/include-yy/djot/blob/6615b442bf2d05ba01a2dbea836a1918eee28c14/djot.el#L685) |
| 58 | [`d1ab603`](https://github.com/include-yy/djot/commit/d1ab603d018c3134cbde1b9cca030056232e8b89) | 核心 | 方括号后缀分派与显式定界符事件复用 | [`braced-delimiter-attributes`](https://github.com/include-yy/djot/blob/d1ab603d018c3134cbde1b9cca030056232e8b89/djot-tests.el#L281) |
| 59 | [`6ff6725`](https://github.com/include-yy/djot/commit/6ff6725df385213d222fbdefecc53068c68593e8) | 核心、编辑 | 简化解析控制流，整理运行时代码行宽 | [`djot--push-inlines`](https://github.com/include-yy/djot/blob/6ff6725df385213d222fbdefecc53068c68593e8/djot.el#L2700) |
| 60 | [`5ba42dd`](https://github.com/include-yy/djot/commit/5ba42dd0a392cd92cdba3266cc825eddb9119506) | — | 数学定界符回归与测试排版 | [`math-backtick-boundaries`](https://github.com/include-yy/djot/blob/5ba42dd0a392cd92cdba3266cc825eddb9119506/djot-tests.el#L341) |
| 61 | [`f93bc6c`](https://github.com/include-yy/djot/commit/f93bc6c53a14fcbe06926e7d85ce1b9deff70035) | — | 首批吞吐图和当时的公开接口说明 | [吞吐数据](throughput.csv) |
| 62 | [`ea18f35`](https://github.com/include-yy/djot/commit/ea18f351aba22505c75123c0318a073e13e74fad) | — | 补写前 61 个提交的改动与实测影响 | [逐提交记录](commit-history.zh-CN.md) |

### 63–77 显式行内栈和兼容性复核

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 63 | [`1fab2fd`](https://github.com/include-yy/djot/commit/1fab2fd8ba8a6856aaa8e14f1667385dd3ab3634) | 核心、编辑 | 显式行内栈、缓冲区块索引与差分基线 | [`deep-inline-frames`](https://github.com/include-yy/djot/blob/1fab2fd8ba8a6856aaa8e14f1667385dd3ab3634/djot-tests.el#L89) · [架构](../architecture.zh-CN.md) · [差分基线](../../test/corpus/README.md) |
| 64 | [`c027f9c`](https://github.com/include-yy/djot/commit/c027f9c2dacf3d229bc09ef6fb42c764a36afb67) | — | 移动测试、固定样本、基准和历史资料 | [目录约定](../../AGENTS.md#目录约定) |
| 65 | [`3913e6b`](https://github.com/include-yy/djot/commit/3913e6ba3c064cceed81286e3ded4bad84458ada) | — | 固定 14,500 例语料，建立协作与复现入口 | [语料](../../test/corpus/generate.py) · [核对](../../test/corpus/check.py) |
| 66 | [`b3618bc`](https://github.com/include-yy/djot/commit/b3618bc723b446716105c52263a616bc0ebee833) | — | 锁定规范快照，离线运行上游 HTML 用例 | [`spec-symbols`](https://github.com/include-yy/djot/blob/b3618bc723b446716105c52263a616bc0ebee833/test/djot-tests.el#L1413) · [快照](../../spec/versions.json) |
| 67 | [`91afa2d`](https://github.com/include-yy/djot/commit/91afa2d9f1ffc0804a399caa1e21141961cc5ec3) | — | 补齐规范资料、指南示例和测试来源 | [指南](../../test/djot-guide.el) · [核对](../../spec/snapshot.py) |
| 68 | [`d530850`](https://github.com/include-yy/djot/commit/d530850b516dd0e2bdf6d85ede4eb985ea91f8eb) | — | 按输入编号比较前后输出并回放历史回退 | [报告](../../test/corpus/report.py) · [测试](../../test/corpus/test_report.py) |
| 69 | [`e169d99`](https://github.com/include-yy/djot/commit/e169d99c6da6ceb42b8f85be93883d6ea22410a8) | — | 缩减差异并验证短例 | [缩减](../../test/corpus/reduce.py) · [测试](../../test/corpus/test_reduce.py) |
| 70 | [`626969c`](https://github.com/include-yy/djot/commit/626969cb4c0f8085d60c49f09416026b7b35c456) | — | 对原例与短例做受控改写，归类未决问题 | [归因](../triage.zh-CN.md) · [测试](../../test/corpus/test_triage.py) |
| 71 | [`92a9b80`](https://github.com/include-yy/djot/commit/92a9b8026c4f17959607a280ab2bbeff77bd36b1) | — | 对照三种实现，记录兼容选择 | [决策](../compatibility.zh-CN.md) · [对照](../../test/corpus/compat.py) |
| 72 | [`0aa2630`](https://github.com/include-yy/djot/commit/0aa2630f620e011526116d898ffa29bb6c454827) | 核心 | 引号、标签与定界符共用开头栈 | [`inline-pair-invalidation`](https://github.com/include-yy/djot/blob/0aa2630f620e011526116d898ffa29bb6c454827/test/djot-tests.el#L697) · [行内配对](parser/inline-pairs.zh-CN.md) |
| 73 | [`158c831`](https://github.com/include-yy/djot/commit/158c83167beeb4e7d10248744c920e94e6fcb2a0) | 核心 | 脚注引用逐次保留属性，恢复残缺属性组 | [`inline-attribute-ownership`](https://github.com/include-yy/djot/blob/158c83167beeb4e7d10248744c920e94e6fcb2a0/test/djot-tests.el#L256) · [属性](../compatibility.zh-CN.md#属性--18) |
| 74 | [`8365859`](https://github.com/include-yy/djot/commit/8365859307b4e504f8407fe348c94183f135e4fa) | 核心 | 链接和图片目标与标签、定界符竞争 | [`destination-labels`](https://github.com/include-yy/djot/blob/8365859307b4e504f8407fe348c94183f135e4fa/test/djot-tests.el#L204) · [目标](../compatibility.zh-CN.md#链接与图片--19) |
| 75 | [`bebc000`](https://github.com/include-yy/djot/commit/bebc00043132e7c1886cf7b7c706e8c8496fbe32) | 核心 | 脚注惰性续行和嵌套定义边界 | [`footnote-lazy-continuations`](https://github.com/include-yy/djot/blob/bebc00043132e7c1886cf7b7c706e8c8496fbe32/test/djot-tests.el#L1023) · [脚注](../compatibility.zh-CN.md#脚注与残缺输入--110-和-112) |
| 76 | [`9114caf`](https://github.com/include-yy/djot/commit/9114caf8529fe59456b9a7afa202379e301fae07) | 核心、编辑 | 段落、题注、列表、围栏和编辑范围 | [`caption-ownership`](https://github.com/include-yy/djot/blob/9114caf8529fe59456b9a7afa202379e301fae07/test/djot-tests.el#L608) · [块边界](../compatibility.zh-CN.md#块结构复核) |
| 77 | [`86b0e07`](https://github.com/include-yy/djot/commit/86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1) | 核心、编辑 | 残缺输入、编辑回放与第一阶段验收快照 | [`retained-boundaries`](https://github.com/include-yy/djot/blob/86b0e0707097ef0851bac9e4f13c9fbd7fb9f5f1/test/djot-tests.el#L489) · [复核](origins/stage-one.zh-CN.md) · [摘要](../../test/corpus/stage-one.json) |

### 78–86 深度、内存与编辑

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 78 | [`a9f4d77`](https://github.com/include-yy/djot/commit/a9f4d7732cde354603f6e8859f0b69d030db05fc) | — | 先测预扫描和块读取的递归失败点 | [深度基准](../../bench/bench-depth.el) · [失败点](parser/block-depth.zh-CN.md) |
| 79 | [`0d66a2b`](https://github.com/include-yy/djot/commit/0d66a2b26ec7074a6751c26412a2bdec833ae00e) | 核心 | 预扫描和块事件各自改用显式栈 | [`block-resume-order`](https://github.com/include-yy/djot/blob/0d66a2b26ec7074a6751c26412a2bdec833ae00e/test/djot-tests.el#L2070) · [深度复测](parser/block-depth.zh-CN.md) |
| 80 | [`79169fb`](https://github.com/include-yy/djot/commit/79169fb53ae0cf360c5ecef65c750571d000ce7b) | — | 重复块扫描与上游病态输入的缩放 | [扫描](parser/block-scans.zh-CN.md) · [数据](parser/pathological.csv) |
| 81 | [`a4da5aa`](https://github.com/include-yy/djot/commit/a4da5aa9411714342063b29dd20d7f6ae0a93d96) | — | 行内缓存峰值和编辑索引生命周期 | [缓存](parser/cache-space.zh-CN.md) · [探针](../../bench/bench-memory.el) |
| 82 | [`10705d2`](https://github.com/include-yy/djot/commit/10705d2f5d47a0c42e65b53e54dd39466991e402) | — | 事件批次、分配与垃圾回收 | [批次](parser/event-gc.zh-CN.md) · [数据](parser/event-gc.csv) |
| 83 | [`d218af4`](https://github.com/include-yy/djot/commit/d218af42a2b665ed06bb63ed0ac16744b550696d) | — | 分离大文档编辑、重建和 marker 清理成本 | [编辑](editing/buffer-edit.zh-CN.md) · [重建](editing/buffer-rebuild.csv) |
| 84 | [`f7a7f92`](https://github.com/include-yy/djot/commit/f7a7f92d68aace6b8232bcede48d735270dffa8e) | 编辑 | 两套索引改用整数边界和延迟偏移 | [`index-shifts`](https://github.com/include-yy/djot/blob/f7a7f92d68aace6b8232bcede48d735270dffa8e/test/djot-tests.el#L2121) · [整数索引](editing/integer-offsets.zh-CN.md) · [数据](editing/integer-edit.csv) |
| 85 | [`734e92b`](https://github.com/include-yy/djot/commit/734e92b56f1b53bf943838eb5eae1e0f760435cd) | 编辑 | 顶层表格单元格局部更新与回退条件 | [`incremental-table-cells`](https://github.com/include-yy/djot/blob/734e92b56f1b53bf943838eb5eae1e0f760435cd/test/djot-tests.el#L2189) · [表格](editing/table-edit.zh-CN.md) · [数据](editing/table-edit.csv) |
| 86 | [`3dc0b1f`](https://github.com/include-yy/djot/commit/3dc0b1f87541e60d20fd57dd9e7c7c43d218496a) | — | 汇总各入口复杂度，测量事件载荷与输出增长 | [复杂度](../complexity.zh-CN.md) · [数据](parser/output-sizes.csv) |

### 87–97 性能复测、接口和发布准备

| 编号 | 提交 | 运行时 | 可追查的改动 | 测试、源码或相关资料 |
|---:|---|---|---|---|
| 87 | [`0275f77`](https://github.com/include-yy/djot/commit/0275f7758bca0d03fc5c7e3abc6a1d47117ba7c8) | 核心 | 分阶段定位普通文档退化并逐项优化 | [`table-classification`](https://github.com/include-yy/djot/blob/0275f7758bca0d03fc5c7e3abc6a1d47117ba7c8/test/djot-tests.el#L2303) · [分阶段](parser/guide-phases.zh-CN.md) · [隔离](parser/guide-isolation.zh-CN.md) · [优化](parser/guide-recovery.zh-CN.md) |
| 88 | [`4501a7d`](https://github.com/include-yy/djot/commit/4501a7dc1a4a3a16348b0e80023b8b310dbea6a6) | — | 交替复测，区分输出一致与速度目标 | [验收](parser/guide-acceptance.zh-CN.md) · [数据](parser/guide-acceptance/interleaved.csv) |
| 89 | [`fdf6ce2`](https://github.com/include-yy/djot/commit/fdf6ce216a008500448475dc4d920225a3f67113) | — | 调整版本验证与性能专项的执行顺序 | [顺序](../roadmap.zh-CN.md#版本与编译方式) |
| 90 | [`ed53e29`](https://github.com/include-yy/djot/commit/ed53e29469c94ee3491052349f16c54fa0e45c28) | 核心 | 最低版本升至 30.1，原生编译研究与三项优化 | [`consume-nested-labels`](https://github.com/include-yy/djot/blob/ed53e29469c94ee3491052349f16c54fa0e45c28/test/djot-tests.el#L2385) · [原生](parser/native-comp.zh-CN.md) · [实验](parser/native-study.zh-CN.md) · [优化](parser/parser-costs.zh-CN.md) |
| 91 | [`fdf4461`](https://github.com/include-yy/djot/commit/fdf4461b5b3577cecd0ba4991891c4b6a64f4662) | 核心 | 精简子正文帧，根读取器按需建栈 | [`flat-batches-skip-work-stack`](https://github.com/include-yy/djot/blob/fdf4461b5b3577cecd0ba4991891c4b6a64f4662/test/djot-tests.el#L2513) · [块帧](parser/block-frames.zh-CN.md) · [数据](parser/block-frames/samples.csv) |
| 92 | [`c3548b5`](https://github.com/include-yy/djot/commit/c3548b54ffbde58392da5ea438135713b4e60a2e) | 核心、编辑 | 从部分消费的 Pull 队列恢复 HTML 状态 | [`handoff-at-every-event`](https://github.com/include-yy/djot/blob/c3548b54ffbde58392da5ea438135713b4e60a2e/test/djot-tests.el#L2569) · [交接](../architecture.zh-CN.md#从-pull-交给-html) · [数据](parser/pull-handoff.csv) |
| 93 | [`1a1d053`](https://github.com/include-yy/djot/commit/1a1d05371527665adf255e8500f1886d9b6350db) | 核心 | 整理行内帧、标题复用和 HTML 标签选择 | [`djot--block-heading`](https://github.com/include-yy/djot/blob/1a1d05371527665adf255e8500f1886d9b6350db/djot.el#L1831) · [验证方法](../architecture.zh-CN.md#验证修改) |
| 94 | [`3c405f9`](https://github.com/include-yy/djot/commit/3c405f942c95ba8fba37228e20ea2903e5739cec) | 核心 | 防止覆盖输入，处理写入失败与显示中断 | [`render-file-interrupted-write`](https://github.com/include-yy/djot/blob/3c405f942c95ba8fba37228e20ea2903e5739cec/test/djot-tests.el#L2802) · [失败处理](../architecture.zh-CN.md#预览和文件输出的失败处理) |
| 95 | [`090a73d`](https://github.com/include-yy/djot/commit/090a73d98c16773545121c6f372670b0bab79089) | — | 本地和 CI 共用测试入口，逐例检测回退 | [CI](../../test/ci.py) · [复现](../../test/corpus/README.md#持续集成) |
| 96 | [`6bebb4a`](https://github.com/include-yy/djot/commit/6bebb4a7d92482c4618c9dde54752a0d9ecd9cde) | — | 记录 30.1 和 30.2 的远程验证 | [远程作业](https://github.com/include-yy/djot/actions/runs/49028124665) |
| 97 | [`7cae97c`](https://github.com/include-yy/djot/commit/7cae97c9c8000312103bb15e44abfed320cd2630) | — | 安装包生成、隔离安装测试和发布草案 | [草案](../../CHANGELOG.md) · [安装检查](../../test/djot-package.el) |

## 如何拆开几个容易混淆的提交

- **第 1、4、5、36、91、92 项**。公开 Pull 接口最早就有。依次追查按需解析正文、直接渲染
  解析器、HTML 批量读取、按需分配块帧和中途交接时的状态恢复。下节只复核第 4 项的一个行为。
- **第 16 项之后的实验**。`codex/event-vector` 中的 `c030d8d` 以 `36db552` 为父提交，
  在本地另存，未进入这 97 项。可用 `git cat-file -t c030d8d` 检查本机是否有该对象。
  缺少对象时仍能查看[测量记录](commit-history.zh-CN.md)和 [CSV](throughput.csv) 的实验行，
  无法据此复原精确补丁。还可[按完整 ID 分开查提交和源码对象](origins/handoff.zh-CN.md#缺少对象向量实验)。
- **第 48、51 项**。图片描述去掉成对引号的[输出变化发生在第 48 项](origins/handoff.zh-CN.md#中期图片引号与正文的不同规则)。
  第 51 项的 `djot-test-label-quote-events` 直接检查事件标记，不能用它加入的时间代替行为变化的时间。
- **第 63、72、79 项**。行内嵌套用显式帧、竞争开头共用配对索引、块读取消除递归
  分属不同提交。第 79 项有第 78 项的旧版失败点可用。研究首版时要回到第 1 项的
  `djot--parse-inlines` 和 `djot--parse-blocks`，避免把后来的栈结构归给首版。
- **第 87、90 项**。一个提交包含多项优化。隔离实验记录了单项影响，但 Git 中的
  整体补丁不能直接当作各项独立实现。复查时分别列出测量对象、对照版本和样本。

## 实例：第 4 项究竟延迟了什么

**问题。** 对三个无标记段落，只取第一条事件时，后两个段落是否已经做过行内解析？
第 4 项的 `djot-test-lazy-pull` 检查了新解析器的行游标。下面改为观察两版共有的
`djot--parse-inlines`，不要求旧版解析器也有同样的私有槽位。

| 版本 | 创建后累计调用 | 取首事件后 | 读到 EOF 后 |
|---|---:|---:|---:|
| 第 3 项 `b56a149` | 3 | 3 | 3 |
| 第 4 项 `009f1c0` | 0 | 1 | 3 |

**复测。** Windows Emacs 30.1 和 32.0.50 显式加载历史源码，两个版本都得到上表结果。
两边按顺序返回相同的 9 条事件和相同的 HTML。第 3 项创建时调用 `djot--parse-blocks`，
第 4 项在队列为空时经 `djot--parser-refill` 调用 `djot--parse-next-block`。
两版创建时均调用 `djot--prescan`。这个实验只说明这份输入的正文工作推迟了，
不能据此推断首条事件的耗时与文档长度无关，也没有复原作者的选型过程。

**另一种实现。** [惰性 Pull 复现](origins/pull-replay.zh-CN.md)另从父版写了一个实验补丁，
对照了嵌套脚注的暂停时机、完整事件与 HTML，并分别测量首事件和读完整篇的成本。

**复现。** 在含完整历史的仓库根目录下，将以下代码保存到本地 `scratch/pull.py`
（需要时先创建 `scratch/`），运行 `python -B scratch/pull.py`。
脚本分别在两个新的 Emacs 进程加载指定提交的源码，不切换工作区。
Emacs 的选择沿用[语料脚本](../../test/corpus/README.md#选择-emacs)。

```python
import subprocess, sys, tempfile
from pathlib import Path

sys.path.insert(0, "test/corpus")
import check

probe = r'''
(progn
  (defvar calls 0)
  (setq print-escape-newlines t)
  (advice-add 'djot--parse-inlines :before
              (lambda (&rest _) (setq calls (1+ calls))))
  (let* ((doc "First para.\n\nSecond para.\n\nThird para.\n")
         (parser (djot-parser-create doc))
         (created calls)
         (first (djot-parser-next parser))
         (started calls)
         (events (list first)) event)
    (while (setq event (djot-parser-next parser)) (push event events))
    (let ((finished calls)
          (ordered (nreverse events)))
      (unless (and (equal ordered (djot-parse doc))
                   (not (djot-parser-next parser)))
        (error "Inconsistent event stream"))
      (prin1 (list created started finished ordered
                   (djot-events-to-html ordered))))))'''

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "djot.el"
    for rev in ("009f1c0^", "009f1c0"):
        sha, data = check.git_source(rev)
        src.write_bytes(data)
        out = subprocess.check_output([check.find_emacs(None), "-Q", "--batch",
                                       "-l", src, "--eval", probe])
        print(sha[:7], out.decode("utf-8"))
        counts, events = out.split(b" ((", 1)
        if rev.endswith("^"):
            assert counts == b"(3 3 3"
            before = events
        else:
            assert counts == b"(0 1 3" and events == before
```
