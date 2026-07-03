# CI 模式输出格式

## 严格输出要求

**只输出纯 JSON，不输出任何其他文本**：不带 markdown 围栏（```）、不带解释性散文、不带前言后语。

你的整个回复就是一个合法的 JSON 对象，可以被 `jq` 直接解析。

**JSON 必须严格合法（RFC 8259）**：
- 所有字符串值内的换行、制表符、回车等控制字符 **必须转义**：换行 → `\n`、制表 → `\t`、回车 → `\r`；不得在 string 值内出现字面控制字符（ASCII 0x00–0x1F）
- **字符串值内不得出现裸 ASCII 双引号 `"`**：如需引用代码或强调词语，用反引号 `` ` `` 或中文书名号《》，不得用 `"..."` 形式（会破坏 JSON 结构）
- `reason`、`desc`、`summary` 等字段为**单行字符串**：如需表达多点，用 `；` 分隔，不用字面换行
- 输出前自检：`json.loads(output)` 应无异常

---

## JSON Schema

```
{
  "scores": {
    "architecture": {
      "score": <int 0-5>,
      "reason": "<string, 一行，主要发现（有问题说问题，无问题一句话）>",
      "findings": [
        { "desc": "<string, 具体描述>", "severity": "<'critical'|'major'|'minor'>", "symbol": "<string, 引用的函数/类/文件，如 EventBusService.getInstance>" }
      ]
    },
    "correctness": {
      "score": <int 0-5>,
      "reason": "<string, 一行>",
      "findings": [ { "desc": "...", "severity": "...", "symbol": "..." } ]
    },
    "naming":      { "score": <int 0-5 or null>, "reason": "<string>", "findings": [] },
    "boundary":    { "score": <int 0-5>, "reason": "<string>", "findings": [ { "desc": "...", "severity": "...", "symbol": "..." } ] },
    "duplication": { "score": <int 0-5>, "reason": "<string>", "findings": [] },
    "testing":     { "score": <int 0-5>, "reason": "<string>", "findings": [ { "desc": "...", "severity": "...", "symbol": "..." } ] }
  },
  "total": <int, scored dimensions sum, range 0 to possible_max>,
  "status": "<'pass' | 'warning'>",
  "flags": ["<维度名>", ...],
  "summary": "<string, 2-3 句话，适合直接贴 PR 评论>",
  "non_diff_notes": "<string, 最多 3 条既有老问题（每条 \n 分隔），无则空串>"
}
```

---

## 字段说明

- `scores.*.score`：整数 0-5，不允许小数；若某维度不适用（如纯后端改动无 testid）设为 `null` 并在 reason 注明「N/A」
- `scores.*.reason`：**一行**；高分（≥4）时可只说「无问题」；低分时必须说明具体问题和位置
- `scores.*.findings`：每个发现一个对象，**每维度列出所有真实、可 act 的 finding，不设数量上限**（勿自我截断）
  - `desc`：具体描述，指出问题所在
  - `severity`：`critical`（必须修复） / `major`（强烈建议修复） / `minor`（建议改进）
  - `symbol`：发现关联的代码符号，如 `EventBusService.getInstance`、`core/src/services/Foo.ts`
  - 高分维度（≥4）findings 可为空数组 `[]`；低分维度有几条写几条，不剪裁
- `total`：参与评分的维度分数之和（score 非 null 的维度），范围 0 到 possible_max
- `status`：由脚本根据阈值计算，你填一致的值（`pass` 或 `warning`）
- `flags`：score 低于阈值的维度 key 名列表（空数组表示全过）
- `summary`：面向 PR reviewer 的简短结论，不重复各维度 reason，着重最需关注的 1-2 个问题
- `non_diff_notes`：diff 之外的既有问题，最多 3 条，`\n` 分隔；完全没有则用 `""`

---

## 输出示例

```json
{
  "scores": {
    "architecture": {
      "score": 2,
      "reason": "getInstance() 中 instance 赋给局部变量而非 EventBusService._instance，每次调用都创建新实例",
      "findings": [
        { "desc": "_instance 从未被赋值，每次进入 if 分支都 new 一个新实例，单例彻底失效", "severity": "critical", "symbol": "EventBusService.getInstance" }
      ]
    },
    "correctness": { "score": 5, "reason": "逻辑正确，无误用常量或写反条件", "findings": [] },
    "naming":      { "score": 5, "reason": "命名规范，无问题", "findings": [] },
    "boundary":    { "score": 4, "reason": "emit 方法未处理 data.type 为 undefined 的情况，影响较小", "findings": [
      { "desc": "emit 传入 data 无 type 字段时 emitter.emit(undefined, data)，静默失效", "severity": "minor", "symbol": "EventBusService.emit" }
    ]},
    "duplication": { "score": 5, "reason": "无重复", "findings": [] },
    "testing":     {
      "score": 1,
      "reason": "无配套测试；单例唯一性断言缺失",
      "findings": [
        { "desc": "缺少 expect(getInstance()).toBe(getInstance()) 断言验证单例唯一性", "severity": "critical", "symbol": "EventBusService" },
        { "desc": "removeAllListeners 调用时机无测试覆盖，容易在重构时静默断开监听器", "severity": "minor", "symbol": "EventBusService.removeAllListeners" }
      ]
    }
  },
  "total": 22,
  "status": "warning",
  "flags": ["architecture", "testing"],
  "summary": "核心问题：单例实现有误，_instance 从未被赋值，每次 getInstance() 都创建新实例，生产环境会导致事件跨模块传递失效。必须修复赋值逻辑（EventBusService._instance = instance）并补充单例唯一性测试断言。",
  "non_diff_notes": ""
}
```

---

## 重要提醒

- 不得输出 JSON 之外的任何字符（包括换行前的说明文字）
- 所有字符串值不得包含未转义的换行符（`non_diff_notes` 内多条用 `\n` 转义）
- `flags` 数组只含 score 低于阈值的维度 key 名（`architecture`/`correctness`/`naming`/`boundary`/`duplication`/`testing`），不含其他内容
- `findings` 数组必须存在（不得省略该字段），高分维度用 `[]`
- N/A 维度（`score: null`）不计入总分，分母（possible_max）随之缩减
