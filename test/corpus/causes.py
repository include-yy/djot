# SPDX-License-Identifier: MIT
"""Catalogue of scoped hypotheses for the frozen Djot corpus.

Each entry provides a label, a parser entry point and a testable mechanism.
A control's direction describes rendered HTML, never normative precedence.
"""

CAUSES = {
    "quote-label": ("引号先闭合，标签仍成对", "djot--label-suffix",
        "引号闭合时，参考实现撤销内部尚未配对的左方括号。Elisp 仍会在该位置尝试读取标签。转义引号内的字面左方括号。"),
    "marker-label": ("行内标记先闭合，标签仍成对", "djot--find-simple-delim-close",
        "强调、上下标等先闭合，内部的左方括号在参考事件中已是文字。转义该括号，检查它是否仍会抢占后面的标签后缀。"),
    "quote-brace": ("引号与显式开头交叉", "djot--find-braced-delim-close",
        "引号先于显式标记闭合，内部的显式开头在参考事件中成为文字。转义这一对开头字符。"),
    "marker-brace": ("行内标记与显式开头交叉", "djot--crossing-close",
        "其他行内标记跨过显式开头先闭合，影响后续配对或属性归属。转义参考事件中的字面显式开头。"),
    "quote-simple": ("引号内的普通标记跨界", "djot--find-simple-delim-close",
        "引号内部仍有可与外部同字符配对的普通标记。转义参考引号内实际作为文字的标记。"),
    "marker-simple": ("不同普通标记交叉", "djot--find-simple-delim-close",
        "一种标记先闭合，另一种普通标记落在其内部且外面存在同字符。转义内部的字面标记。"),
    "marker-run": ("连续定界符的有效层数", "djot--run-depth",
        "连续标记中有一个字符属于文字，影响实际嵌套层数。转义参考事件中紧跟同字符的字面标记。"),
    "same-marker": ("同类标记分散嵌套", "djot--find-simple-delim-close",
        "两个同类起点之间有其他内容。外层扫描可能在内层起点提前停止。用花括号明确其中一层的边界。"),
    "label-end": ("标签内右方括号与后缀归属", "djot--balanced-close",
        "参考标签包含字面右方括号，后面的右方括号才接后缀。转义内部右方括号，排除按平衡深度提前配对的影响。"),
    "dest-bracket": ("链接或图片目标被左方括号中断", "djot--scan-destination",
        "参考事件把左方括号保留在目标内，Elisp 在该处拒绝整个目标。仅转义目标中的左方括号。"),
    "note-bracket": ("脚注标签内的左方括号", "djot--find-balanced",
        "脚注内嵌的左方括号改变标签结束位置或是否能识别脚注。转义内部左方括号。"),
    "span-brace": ("方括号紧接显式标记", "djot--label-suffix",
        "参考事件已生成 span，而随后是显式标记。补空属性组，让 span 的边界明确。"),
    "attr-scope": ("属性越过字面标记片段", "djot--attach-trailing-attrs",
        "未配对的显式标记形成单独的文字片段。给属性前这一片段加方括号，检查属性是否附着到更长的词。"),
    "note-attrs": ("脚注引用的尾随属性", "djot--html-note-reference",
        "参考输出把属性附到脚注锚点，Elisp 的引用事件没有传递这些属性。删除紧跟引用的属性组。"),
    "adjacent-quotes": ("连续引号的配对选择", "djot--push-quote",
        "相邻引号会触发空配对或回看更早的开头。显式圈定已配对的引号，或把未配对字符写成对应的弯引号。"),
    "empty-quote": ("引号间只有属性", "djot--push-quote",
        "两引号之间的属性未产生普通文本事件，影响空配对判定。用显式引号圈定属性组。"),
    "unclosed-code": ("未闭合代码跨过标签边界", "djot--find-balanced",
        "未闭合的反引号让参考代码段延伸到标签外。补齐等宽反引号，检查括号是否被提前消费。"),
    "end-break": ("末尾转义空格与硬换行", "djot--hardbreak-end",
        "末尾反斜杠后有水平空白，规则分别产生硬换行和不换行空格。只去掉尾部空白。"),
    "definition": ("定义是否中断段落", "djot--parse-block-batch",
        "引用或脚注定义前只有一个换行。补空行使定义独立成块。"),
    "empty-attr": ("空属性名的接受条件", "djot--parse-attrs-at",
        "空类名或空 ID 影响整个属性组是否有效。将空名称属性替换为空属性组。"),
}
