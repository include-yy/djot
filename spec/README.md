# Djot 规范快照

查看某一版 djot.el 时，以**同一 Git 提交里的 [versions.json](versions.json)** 为准。
它将 `djot.el` 文件头的包版本、语法文本的提交和 JavaScript 参考实现的提交放在一起。
比较两个发行版时，直接对比它们的 `spec/versions.json`。如果包版本号相同，
仍需用各自的 Git 提交区分实现。

| 对象 | 当前基准 | 本地内容 |
|---|---|---|
| djot.el | `0.1.0` | [核心实现](../djot.el) · [章节、实现与测试对应表](conformance.zh-CN.md) |
| [jgm/djot](https://github.com/jgm/djot/tree/d77f8a0cbea6785c42b3e2b03463195b5ca6f7c7) | `d77f8a0` | [完整语法参考](djot/syntax.md) · [变更记录](djot/changelog.md) · [速查表](djot/cheatsheet.md) · [Markdown 用户入门](djot/quickstart-for-markdown-users.md) |
| [jgm/djot.js](https://github.com/jgm/djot.js/tree/f39060e169cb51c8c7e457504e9299583cdb543f) | `0.3.2`，`f39060e` | [全部 .test 文件](djot.js/test/) · [JavaScript AST 的 JSON Schema](djot.js/djot-schema.json) |

上游的语法变更记录包含尚未发布的修改。`0.3.2` 是参考实现的包版本。
判定语法行为时先查同一快照的正文和变更记录，再看对应的测试与实现。
遇到表述不清或上游实现相互冲突时，在对应表记录输入、输出和选择理由。
Schema 描述 djot.js 的 AST，djot.el 对外提供[事件流](../README.md#public-api)。

两份上游材料均保留原始 MIT 许可及版权声明，见 [djot/LICENSE](djot/LICENSE)
和 [djot.js/LICENSE](djot.js/LICENSE)。原仓库 `doc/` 下的三个 Markdown 文件
在本地放在 `spec/djot/` 的第一层。所有上游文件取自 Git 对象，保留行尾空格、
空白行和示例中的换行。请把项目自己的注释、译文和回归用例放在快照目录之外。
本仓库不捆绑上游运行时、编辑器插件或生成的网页。

## 离线验证

在仓库根目录执行。Windows 下可将 `python3` 换为 `python`，Emacs 路径配置见
[本地环境说明](../test/corpus/README.md#选择-emacs)。

```sh
python3 spec/snapshot.py
python3 spec/links.py
emacs -Q --batch -L . -l ./djot.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit '(member djot-spec-upstream djot-spec-boundaries))"
```

第一条命令核对包版本、仓库标识、提交格式、文件集合、SHA-256 和样例分类。
第二条命令检查语法章节顺序、实现和测试符号、行号以及上游用例链接。
ERT 默认读取本地快照。复现基准时请清除指向其他目录的 `DJOT_TEST_DIR`。
上述步骤不需要 Node.js、网络或其他项目的检出。

当前 26 个测试文件共有 320 个样例，按以下四类分别统计。

| 分类 | 数量 | 验证范围 |
|---|---:|---|
| 无标记的 HTML 样例，排除 filters.test | 311 | 逐字比较直接渲染和事件列表渲染与预期 HTML |
| `a` | 6 | AST 输出，包含 filters.test 中的一例 |
| `ap` | 1 | 带位置的 AST 输出 |
| filters.test 中的无标记样例 | 2 | 需要执行 Lua 过滤器 |

后三类只保存并校验文件完整性。`djot-spec-boundaries` 使用本项目的
[固定边界样本](../test/fixtures/inline-boundaries.json)，另检查逐事件 Pull 与全量解析的一致性。
它们不计入上游的 311 例。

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
如果出现新的样例标记或路径结构，先更新导出器、统计口径与 ERT 读取规则。

### 3. 用当前实现分别跑两份测试

先运行上面的离线验证，再临时切换到候选目录。候选测试读取它自己的版本清单。

```sh
DJOT_TEST_DIR=../djot-candidate/djot.js/test \
  emacs -Q --batch -L . -l ./djot.el -l ./test/djot-spec.el \
  --eval "(ert-run-tests-batch-and-exit 'djot-spec-upstream)"
```

按文件和用例位置排查失败，分别记录新增规则、既有回退和仍有争议的预期。
对每项行为变化补一个最小 ERT 用例，保留原场景。需要参考实现的实时输出时，
按[测试说明](../README.md#running-tests)设置 `DJOT_JS`。

### 4. 合入并记录对应关系

审查通过后，将候选目录中的 `djot/`、`djot.js/` 和 `versions.json` 同步到本目录。
核对被删除的旧文件，保留本项目自己的脚本和文档。同步更新本页版本与计数、根 README
及章节对应表。只改实现版本时，更新 `djot.el` 文件头和清单的 `djot.el` 字段即可。

符号位置变化时执行 `python3 spec/links.py --refresh`，检查生成的行号差异。
章节增删或符号改名时先手工更新对应表。清除候选目录覆盖后，重跑离线验证、
[源码与字节码测试](../docs/architecture.zh-CN.md#验证修改)，并在干净检出中复核。
提交时让实现、清单、快照和对应表一起可用。

**历史差分基线单独维护。** [14,500 例语料](../test/corpus/README.md)记录的是
`1fab2fd` 与特定参考版本的比较。更新本目录时保留那份输入、快照和摘要。
只有决定另建历史基线时，才按语料指南生成新参考输出并记录新旧差异。
