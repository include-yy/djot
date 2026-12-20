# Djot 规范快照

查看某一版 djot.el 时，以**同一 Git 提交里的 [versions.json](versions.json)** 为准。
它将 `djot.el` 文件头的包版本、语法文本的提交和 JavaScript 参考实现的提交放在一起。
比较两个发行版时，直接对比它们的 `spec/versions.json`。如果包版本号相同，
仍需用各自的 Git 提交区分实现。

| 对象 | 当前基准 | 本地内容 |
|---|---|---|
| djot.el | `0.1.0` | [核心实现](../djot.el) · [章节、实现与测试对应表](conformance.zh-CN.md) · [自维护补漏规范（Clarified Profile）](clarifications.zh-CN.md) |
| [jgm/djot](https://github.com/jgm/djot/tree/d77f8a0cbea6785c42b3e2b03463195b5ca6f7c7) | `d77f8a0` | [项目说明](djot/README.md) · [语法正文](djot/doc/syntax.md) · [带 HTML 输出的指南](djot/doc/syntax.html) · [变更记录](djot/changelog.md) · [速查表](djot/doc/cheatsheet.md) · [Markdown 用户入门](djot/doc/quickstart-for-markdown-users.md) |
| [jgm/djot.js](https://github.com/jgm/djot.js/tree/f39060e169cb51c8c7e457504e9299583cdb543f) | `0.3.2`，`f39060e` | [项目说明](djot.js/README.md) · [变更记录](djot.js/CHANGELOG.md) · [全部 .test 文件](djot.js/test/) · [TypeScript 测试](djot.js/src/) · [JavaScript AST 的 JSON Schema](djot.js/djot-schema.json) |

上游的语法变更记录包含尚未发布的修改。`0.3.2` 是参考实现的包版本。
判定语法行为时先查同一快照的正文和变更记录，再看对应的测试与实现。
遇到表述不清或上游实现相互冲突时，在[补漏规范](clarifications.zh-CN.md)记录输入、输出和选择理由，
用[配套样例](clarifications/)锁定裁决。[章节对应表](conformance.zh-CN.md)用于定位实现和测试。
Schema 描述 djot.js 的 AST，djot.el 对外提供[事件流](../README.md#公开接口)。

两份上游材料均保留原始 MIT 许可及版权声明，见 [djot/LICENSE](djot/LICENSE)
和 [djot.js/LICENSE](djot.js/LICENSE)。原件沿用上游相对路径，以 Git 对象为准。
保留行尾空格、空白行和示例中的换行。请把本项目的注释、译文和测试放在这两棵目录之外。

- `djot/` 共 10 个文件，含上游 [Makefile](djot/Makefile)、[Lua 过滤器](djot/doc/code-examples.lua)
  和[样式表](djot/doc/syntax.css)。上游用 Pandoc 和外部 `djot` 命令生成页面。
  离线测试直接读取发布的 HTML，无需重建。若要实验生成步骤，请在单独的上游检出中操作。
- `djot.js/` 共 43 个文件，含 26 份功能样本和 13 个 TypeScript 测试源文件。
  [移植清单](typescript-tests.zh-CN.md)逐一说明当前验证范围及移植建议。
  这里只保存测试原件，不包含运行这些测试所需的上游实现或 Jest 环境。

## 离线验证

在仓库根目录执行。Windows 下可将 `python3` 换为 `python`，Emacs 路径配置见
[本地环境说明](../test/corpus/README.md#选择-emacs)。其他验证入口见[测试总览](../test/README.md)。

```sh
python3 -B spec/snapshot.py
python3 -B spec/links.py
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit '(member djot-spec-upstream djot-spec-clarifications djot-spec-boundaries djot-spec-documents))"
```

第一条命令核对包版本、仓库标识、提交格式、文件集合、SHA-256 和样例分类。
第二条命令检查 39 个语法章节的顺序、实现和测试符号、行号、指南示例范围、TypeScript 清单，以及
[自维护补漏规范](clarifications.zh-CN.md)与 `clarifications/*.test` 的双向索引。
ERT 默认读取本地快照与自维护补漏套件。复现基准时请清除指向其他目录的 `DJOT_TEST_DIR`。
上述步骤不需要 Node.js、网络或其他项目的检出。

当前 26 个测试文件共有 320 个样例，按以下四类分别统计。

| 分类 | 数量 | 验证范围 |
|---|---:|---|
| 无标记的 HTML 样例，排除 filters.test | 311 | 逐字比较直接渲染和事件列表渲染与预期 HTML |
| `a` | 6 | AST 输出，包含 filters.test 中的一例 |
| `ap` | 1 | 带位置的 AST 输出 |
| filters.test 中的无标记样例 | 2 | 需要执行 Lua 过滤器 |

后三类只保存并校验文件完整性。以下三组检查另计，不计入上游的 311 例。

- `djot-spec-clarifications` 验证 34 条补漏规则的 107 个示例。
- `djot-spec-boundaries` 验证 194 份[固定边界样本](../test/fixtures/inline-boundaries.json)，并核对逐事件 Pull 与全量解析的一致性。
- `djot-spec-documents` 验证[第一阶段清单](../test/corpus/stage-one.json)中 7 份整篇文档的事件、渲染路径与 HTML 摘要。

## 语法指南示例

[独立测试](../test/djot-guide.el)从 `djot/doc/syntax.html` 中按文档顺序读取每组
`djot` 和 `html` 代码块。只解码一次实体，保留尾部换行和空字符串。指南 HTML 和
语法正文可能更新不同步，不能用当前渲染器的输出覆盖上游原件。
本次 74 组示例中，忽略输入末尾的换行后，有 66 份输入未出现在前述 311 例中。

```sh
# 运行全部 74 项回归检查
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-guide.el -f ert-run-tests-batch-and-exit

# 单独复查脚注示例
emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-guide.el \
  --eval "(ert-run-tests-batch-and-exit 'djot-guide-071)"

# 严格比较上游输出，当前预期退出码为 0
DJOT_GUIDE_STRICT=1 emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-guide.el \
  -f ert-run-tests-batch-and-exit
```

当前 **74/74** 与上游逐字一致。[第 66 例](djot/doc/syntax.html#L1598)的孤立题注不输出 HTML，
[第 71 例](djot/doc/syntax.html#L1700)的两段惰性续行都留在脚注内。

每项测试都比较直接渲染和事件列表渲染。[已知差异记录](../test/fixtures/guide-differences.json)现为空数组。
升级时如需记录差异，默认模式会同时检查输入、上游 HTML 和本地 HTML。确认修复后移除对应记录，
并同步更新本页和章节表。严格模式始终逐例对照上游 HTML。
PowerShell 下先设置 `$env:DJOT_GUIDE_STRICT = '1'`，运行测试后用
`$env:DJOT_GUIDE_STRICT = $null` 恢复默认模式。

## 升级流程

### 1. 选定两个上游提交

分别准备官方 [djot](https://github.com/jgm/djot) 和
[djot.js](https://github.com/jgm/djot.js) 的本地 Git 检出。在各自的独立目录中
检出要审查的提交，核对 `git remote get-url origin` 和 `git rev-parse HEAD`。
只升级一方时，另一方仍用当前清单中的提交。要复核现有快照的来源，两方都选清单中的提交。

### 2. 生成独立候选目录

```sh
python3 spec/snapshot.py --prepare ../djot-language ../djot-js ../djot-candidate
git diff --no-index -- spec/versions.json ../djot-candidate/versions.json
git diff --no-index -- spec/djot ../djot-candidate/djot
git diff --no-index -- spec/djot.js ../djot-candidate/djot.js
```

`--prepare` 从两个本地仓库的 `HEAD` 读取 Git 对象，忽略其工作区修改。目标目录
必须尚不存在，准备操作不会覆盖当前快照。`git diff --no-index` 返回 1 表示存在差异。
复核相同提交时，三次比较均应返回 0。离线摘要检查能发现本地文件漂移，
重新从已核对的上游提交导出才能复核来源。

审查变更记录、语法段落、许可证、Schema、增删的测试文件及每个变化的预期值。
检查 `doc/syntax.md` 与 `doc/syntax.html` 是否同步变动，逐条核对示例编号和已知差异。
核对 `src/*.spec.ts` 文件集合和文件内部变更，更新移植清单。如果出现新的样例标记
或路径结构，先更新导出器、统计口径与 ERT 读取规则。

### 3. 用当前实现分别跑两份测试

先运行上面的离线验证，再临时切换到候选目录。候选测试读取它自己的版本清单。

```sh
DJOT_TEST_DIR=../djot-candidate/djot.js/test \
  emacs -Q --batch -L . -l ./djot.el -l ./djot-html.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit 'djot-spec-upstream)"
```

按文件和用例位置排查失败，分别记录新增规则、既有回退和仍有争议的预期。
对每项行为变化补一个最小 ERT 用例，保留原场景。需要参考实现的实时输出时，
按[测试说明](../README.md#运行测试与基准)设置 `DJOT_JS`。

### 4. 合入并记录对应关系

审查通过后，将候选目录中的 `djot/`、`djot.js/` 和 `versions.json` 同步到本目录。
核对被删除的旧文件，保留本项目自己的脚本和文档。同步更新本页版本与计数、根 README
及章节对应表。只改实现版本时，更新 `djot.el` 文件头和清单的 `djot.el` 字段即可。

`DJOT_TEST_DIR` 仅切换功能样本。替换快照后还要运行[语法指南示例](#语法指南示例)的两种模式。
符号位置或示例范围变化时执行 `python3 spec/links.py --refresh`，检查生成的行号和编号差异。
章节增删或符号改名时先手工更新对应表。清除候选目录覆盖后，重跑离线验证、
[源码与字节码测试](../docs/architecture.zh-CN.md#验证修改)，并在干净检出中复核。
提交时让实现、清单、快照和对应表一起可用。

**历史差分基线单独维护。** [14,500 例语料](../test/corpus/README.md)记录的是
`1fab2fd` 与特定参考版本的比较。更新本目录时保留那份输入、快照和摘要。
只有决定另建历史基线时，才按语料指南生成新参考输出并记录新旧差异。
