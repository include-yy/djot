# djot.js 测试移植清单

审计对象为 [参考实现](https://github.com/jgm/djot.js/tree/f39060e169cb51c8c7e457504e9299583cdb543f/src)
在 [versions.json](versions.json) 指定提交里的全部 `src/*.spec.ts`。
这些文件原样保存，便于查阅断言、历史问题和输入构造。当前仓库不包含它们依赖的
TypeScript 实现和 Jest 工具链，CI 没有执行这些 TypeScript 文件。

下表的“部分”表示已有同类验证，尚未确认逐例等价。移植时把可观察行为改写成
[ERT](../test/djot-tests.el) 或[增长基准](../bench/bench-scaling.el)，保留原文件和用例名称。
JS 的 UTF-16 偏移、闭区间及 AST 节点不能直接当作 Emacs 缓冲区位置或公开事件。

| 上游文件 | 当前覆盖 | 移植判断与验收方式 |
|---|---|---|
| [attributes.spec.ts](djot.js/src/attributes.spec.ts) | 部分，`djot-test-multiline-attribute-state` | 核对换行、重复 class、引号转义和属性结束后的文本。比较属性顺序与剩余输入，保留分词位置断言供将来的位置 API 使用。 |
| [block.spec.ts](djot.js/src/block.spec.ts) | 部分，`djot-test-block-batches`、`djot-test-invalid-attribute-continuations` | 优先处理属性失败后引用前缀被重复读取、空行被吞和合法多行属性包含缩进空行。核对段落数、文本和软换行，再补表格题注、定义及围栏边界。 |
| [djot-renderer.spec.ts](djot.js/src/djot-renderer.spec.ts) | 暂缓，当前没有 Djot 源码再生成器 | 未来实现序列化时检查列表起始值 0、字母编号、表格分隔行、竖线和图片起始符转义、自动属性省略及换行。HTML 往返无法验证这些规则。 |
| [filter.spec.ts](djot.js/src/filter.spec.ts) | 暂缓，当前没有对应的 AST 过滤器 | 若引入转换接口，先明确节点替换、删除后的兄弟遍历、进入与退出顺序、空返回值及深层遍历，再测试不会重复退出或死循环。 |
| [find.spec.ts](djot.js/src/find.spec.ts) | 部分，`djot-test-destination-slice-bounds` | 把起点锚定、捕获内容、匹配恰好到边界和越界一字符改写成有界扫描断言。JS 正则对象本身不属于 Elisp API。 |
| [functional.spec.ts](djot.js/src/functional.spec.ts) | 已接入 HTML 子集，`djot-spec-upstream` | 它是 `.test` 驱动器。核对文件名、围栏、行号、标记和输出。上游列表未列入 `filters.test`，另有 AST 与源码位置模式，不能重复计算为新增 HTML 用例。 |
| [fuzz.spec.ts](djot.js/src/fuzz.spec.ts) | 有相邻语料，尚未移植该生成器 | 上游随机生成 10,000 份短输入。保留空行和标点分布，使用可记录的随机种子，捕获异常及超时，再验证 Pull、全量事件和 HTML 的一致性。 |
| [html.spec.ts](djot.js/src/html.spec.ts) | 部分，`djot-test-deep-labels`、`djot-test-deep-multiline-quotes` | 优先核对 CRLF 围栏、图片前的文本、嵌套引用和松紧列表的状态恢复。上游 20,000 层压力输入应分档运行，单独核对脚注回链、图片描述和标题 ID。渲染覆盖接口另议。 |
| [inline.spec.ts](djot.js/src/inline.spec.ts) | 部分，`djot-test-plain-inline-boundaries`、`djot-test-spec-symbols` | 按事件类型核验转义、引号、属性、链接和脚注。增加 0 到 70 个普通字符后出现强调标记的测试，以及 LF、CRLF、单独 CR 前的开头判定。 |
| [meta.spec.ts](djot.js/src/meta.spec.ts) | 不直接移植 | 它检查 JS 测试源码中数字注释的列对齐。Elisp 没有该约定。本仓库用 `spec/links.py` 维护符号与章节索引。 |
| [pandoc.spec.ts](djot.js/src/pandoc.spec.ts) | 暂缓，当前没有 Pandoc AST 转换器 | 将来核对任务列表、表格列信息、混合列表、缺失引用和输入不可变性。转换器专属断言不计入 Djot 语法覆盖率。 |
| [parse.spec.ts](djot.js/src/parse.spec.ts) | 部分，`djot-test-code-block-bodies`、`djot-test-block-at-point` | 先验证同一文档中不同宽度围栏各自闭合，再检查跨批次段落边界。精确节点位置、格式化 AST 和孤立属性诊断等待对应接口。 |
| [pathological.spec.ts](djot.js/src/pathological.spec.ts) | `djot-test-adversarial-unclosed`、[20 类缩放测量](../docs/history/parser/block-scans.zh-CN.md) | 保留原始名称和重复系数。另核对 `constructor`、`toString`、`hasOwnProperty` 和 `__proto__` 作为链接名、脚注名及标题时的行为。 |

## 优先验证的顺序

1. **事件与 HTML**　从 `block`、`inline`、`html`、`attributes` 和 `parse` 中抽出可独立运行的输入，先记录当前结果和上游预期，再关联到[章节对应表](conformance.zh-CN.md)。
2. **病态输入**　上游有 20 类构造。分别核对强调嵌套、单侧定界符、错配与重复串，方括号、引用和列表深度，递增反引号，残缺链接、属性、目标括号及脚注开头。把原始规模和缩小后的复现分开保存。
3. **随机输入**　记录种子、输入序号、运行环境和失败原文。上游 `Math.random` 没有固定种子，`random(low, high)` 不含上限。当前分支使随机 Unicode 路径不可达，忠实复现与扩大字符集应分两组统计。
4. **性能判断**　JS 的 80 毫秒随机输入阈值与 1 秒病态输入阈值只描述上游运行环境。Elisp 分开测量耗时、分配、GC 和输入倍增比，先识别增长过快的路径。

升级快照时，`python3 spec/links.py` 会核对每个测试文件都有且只有一行。
同名文件内容的变化仍需人工比较。具体执行进度记录到[开发清单](../docs/roadmap.zh-CN.md)。
