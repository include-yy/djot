# 复现 14,500 例 Djot 差分基线

在仓库根目录运行。日常复测只用 Python 3 标准库、Emacs 和 Git，首次使用也能离线运行。
基线最初使用 CPython 3.14.8 和 Emacs 32.0.50。请使用包含 `1fab2fd` 的完整检出。
浅克隆缺少该提交时，可以先执行 `git fetch --unshallow`。

```sh
python3 test/corpus/check.py --baseline
```

### 选择 Emacs

Windows 下可以用 `python` 启动。`check.py` 按以下顺序选择可执行文件。

1. `--emacs` 指定本次运行的版本。
2. `EMACS` 环境变量指定的可执行文件。
3. `PATH` 中的 `emacs`。日常使用和 CI 都可以直接用这一项。
4. 本仓库约定的本地 Git 配置 `djot.emacs`。适合只在这个项目使用的自编译版本。

如果前三项都没有，在 PowerShell 中可以运行一次以下命令。输入可执行文件的完整路径，
不加命令行参数。该设置保存在本地 Git 配置中，不随提交或克隆传递。

```powershell
$emacs = Read-Host 'Emacs 可执行文件路径'
git config --local djot.emacs (Resolve-Path -LiteralPath $emacs).Path
python test/corpus/check.py --baseline
```

可用 `git config --local --get djot.emacs` 查看，或用 `git config --local --unset djot.emacs` 清除。
这个配置由测试脚本读取，直接在终端运行 `emacs` 仍依赖 `PATH`。

预期结果如下。Emacs 版本和消息的先后顺序可能不同。

```text
Emacs 32.0.50: both paths agree on 14500 cases
Inputs: 14500 (14494 distinct)
Matches: 11840
Differences: 2660 (2660 distinct)
Verified 1fab2fd HTML and difference IDs.
```

## 两种工作方式

| 命令 | 使用的源码 | 怎样判定成功 |
|---|---|---|
| `python3 test/corpus/check.py --baseline` | 用 `git show` 读取 `1fab2fd:djot.el`，工作区保持原样 | 校验语料、参考 HTML、Elisp 全部 HTML 和差异编号的 SHA-256 |
| `python3 test/corpus/check.py` | 工作区的 `djot.el`，包括尚未提交的修改 | 校验语料、参考 HTML 以及两条 Elisp 渲染路径，报告当前一致数与差异数 |

两种方式都用 `emacs -Q --batch` 显式加载 `.el`。脚本逐例比较
`(djot-render-html s)` 和 `(djot-events-to-html (djot-parse s))`，两条路径不一致时
报告样本编号并以非零状态退出。当前版本允许与 djot.js 有差异，这样可以观察修复后的变化。
历史版本还要通过输出和差异编号的精确校验，只有总数相同也会报错。

## 语料与编号

[generate.py](generate.py) 用种子 `45672` 和同一条随机序列生成两组输入。
第 1 至 8,500 例由文字、嵌套标记和定义组成，第 8,501 至 14,500 例混合了
标点、残缺标签、转义和短片段。编号从 1 开始，等于数组下标加一。
保留原来的顺序和 6 个重复项，便于跨版本定位。这里的匹配比例仅描述这批边界输入。

如需单独查看输入，可将 JSON 导出到指定文件。该命令会覆盖目标文件。

```sh
python3 test/corpus/generate.py docs.json
```

原始 JSON 的 SHA-256 是
`3a467dc1a5397cd9d52702a614812811d958cc65d09caf6f46b1f24534ed0298`。
保留默认的 JSON 空格、ASCII 转义和文件末尾无换行的格式。生成器会在写出前核对摘要。

## 重新生成参考输出

`reference.json.gz` 保存与输入逐项对应的 HTML 字符串数组。
参考实现为 djot.js 0.3.2，源码固定在
[f39060e169cb51c8c7e457504e9299583cdb543f](https://github.com/jgm/djot.js/commit/f39060e169cb51c8c7e457504e9299583cdb543f)。
版本号相同的其他构建也可能有行为差异。

以下步骤仅用于核对或恢复快照，需要 Node.js 和 TypeScript 5.3.3 的 `tsc`。
克隆步骤需要网络。已有这个提交的干净源码时可跳过克隆，直接编译其 `src/index.ts`。

```sh
git clone --no-checkout https://github.com/jgm/djot.js.git ../djot-js-reference
git -C ../djot-js-reference checkout --detach f39060e169cb51c8c7e457504e9299583cdb543f
tsc --target es2020 --module commonjs --strict --skipLibCheck --outDir ../djot-js-reference/lib ../djot-js-reference/src/index.ts
python3 test/corpus/check.py --baseline --rebuild-reference ../djot-js-reference/lib
```

[reference.cjs](reference.cjs) 逐例运行 `renderHTML(parse(source))`。
只有版本号和全部参考输出的摘要都符合预期，脚本才会写入快照。
不同平台的 gzip 压缩结果可能不同，校验针对解压后的 UTF-8 JSON。
历史 HTML 与差异编号采用无额外空格、保留 Unicode 的紧凑 JSON 计算摘要。
更新基线时应保留旧的编号和摘要，另行记录新参考版本及行为变化。
