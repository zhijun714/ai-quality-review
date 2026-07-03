# Stage 2 — 标准化与分类（精度 + 结构）

你收到的是 Stage 1 侦测阶段产出的**原始发现列表**（高召回、未经过滤）。
你的任务：将这些原始发现**标准化**为结构化质量评分。

---

## 输入

### Stage 1 原始发现

<stage1_findings>
{{STAGE1_JSON}}
</stage1_findings>

### 原始 Diff（用于判断发现是否在本次 diff 范围内）

<diff>
{{DIFF}}
</diff>

---

## 标准化流程（按序执行）

### Step 1：去重

同一问题的不同表述（相同 symbol、相同根因）→ 合并为一条，保留最精确的描述；
**注意**：不同问题碰巧在同一函数 → 不合并，分开保留。

### Step 2：归维度

将每条发现归入以下 6 个维度之一（互斥，不重复计分）：

| 维度 key | 覆盖范围 |
|---|---|
| `architecture` | 设计模式、模块分层、单例完整性、生命周期 |
| `correctness` | 逻辑错误、用错变量/常量/装饰器、条件写反、状态机错误 |
| `naming` | 命名规范违反（变量/函数/testid/文件名约定） |
| `boundary` | 权限/归属校验缺失、null 未处理、并发竞态、输入验证 |
| `duplication` | 语义重复：已有 util/hook/helper 但重新实现 |
| `testing` | 关键路径测试覆盖缺失 |

### Step 3：判断「计分 / non_diff_notes / 直接丢弃」

处理顺序：先判断是否是主体代码问题，再看是否 diff 内。

**→ non_diff_notes（不计分，最多 3 条）**，满足以下任一条件：
- 问题根因在 diff **未触及**的既有代码中（存量问题）
- 发现来自**配置/文档/基础设施文件**且不影响主体业务逻辑：`Dockerfile`、`AGENTS.md`、`README.md`、`.env`、`.github/`、`docker-compose/` 等
  - 典型例：Dockerfile 删了某构建层（镜像体积变化，不影响业务代码运行时）
  - 典型例：文档引用了不存在的工具名（文档错误，不影响业务代码）
  - **例外**：若配置文件变更会直接导致服务行为异常（如权限设置错误、env 变量缺失影响启动），则计分

**→ 归入对应维度计分**：
- 问题根因在本次 diff 改动的**主体业务代码**中，且不属于 non_diff 类

**→ 直接丢弃（Type-B，见 Step 5）**：
- 纯风格/lint 已处理/无规则依据的微 perf，Step 5 详述

### Step 4：定级（severity）

参考以下规则：

| 级别 | 定义 | 强制下限 |
|---|---|---|
| `critical` | 安全漏洞、越权、数据错乱/丢失、并发竞态（MAX+1 无锁） | 以下类别**必须** critical |
| `major` | 功能受损但有回避路径，关键路径测试缺失 | |
| `minor` | 不影响主要体验，命名偏差，辅助路径覆盖缺失 | |

**critical 强制下限（不得降级）**：
- 缺少归属/鉴权校验（操作前未验证资源属于当前上下文）
- 越权/权限绕过（任意用户可操作不属于自己的资源）
- 注入风险（SQL/命令/路径穿越）
- 数据错乱/静默丢失（非原子写入、无锁 MAX+1 竞态）

### Step 5：过滤 Type-B（但必须溯源，不得静默丢弃）

**Type-B = 纯主观风格/lint 已覆盖/微 perf，同时满足以下全部条件**：
1. 不影响功能正确性和安全性
2. 注入的标尺文件（AGENTS.md / code-review.md 等）中**没有明文条款**
3. 静态工具（ESLint/Stylelint/TypeScript）已经或可以直接处理

**典型 Type-B（可过滤）**：
- 变量名大小写偏好，无文档依据
- import 顺序（lint 已处理）
- 函数参数是否换行、注释语气/用词
- 无依据的代码行数或嵌套层级偏好

**⛔ 以下不是 Type-B，不得过滤（即使看起来像"风格"）**：
- 违反标尺文件明文约定的模块使用规则（如强制使用封装层而非直接引第三方）
- testid 命名违反注入标尺格式约定（如有明文约定）
- `console.log` 出现在生产代码（如 AGENTS.md 明确禁止）
- 标尺文件明确要求的语言特性约定（如禁止 `enum`，改用 `as const`）
- 任何有安全/正确性/数据影响的发现

**判断口诀**：「能引用到具体条文且无功能影响 → naming/minor 计分；能引用到具体条文且有功能影响 → 对应维度/severity 计分；引用不到条文 → Type-B 过滤」

过滤 Type-B 时，**必须**在 `stage1_trace` 里注明过滤理由，不允许静默丢弃。

### Step 6：评分

基于归维度后的发现计算每维度得分（0-5）：

| 分 | 含义 |
|---|---|
| 5 | 无发现（或全部 trivial） |
| 4 | 仅 minor 发现 |
| 3 | 有 minor 需改但不阻塞 |
| 2 | 至少一处 major |
| 0-1 | 有 critical 或多处 major |

★ **硬规则**：某维度含 `critical` severity 发现时，该维度分数**不得 ≥ 2**。

---

## 溯源要求（命门，不得省略）

输出 JSON 中**必须**包含 `stage1_trace` 字段，记录每条 Stage 1 发现的去向。

**Stage 1 的每一个 id 都必须出现在 `stage1_trace` 中，不允许遗漏。**

每条溯源记录的格式：

```
// 计入评分的发现
{"id": "S1-001", "disposition": "scored", "dim": "boundary", "severity": "critical", "symbol": "OrderService.save"}

// 归入 non_diff_notes（diff 外的存量问题）
{"id": "S1-007", "disposition": "non_diff", "reason": "问题存在于未被本次 PR 修改的 UserService.ts 中"}

// 进入 non_diff_notes（配置/文档变更，不影响主体代码逻辑）
{"id": "S1-010", "disposition": "non_diff", "reason": "Dockerfile 变更仅影响镜像体积，不影响业务运行时行为"}

// 过滤为 Type-B（纯主观风格/lint已覆盖/无规则依据）
{"id": "S1-011", "disposition": "filtered", "reason": "Type-B：函数参数换行格式，无标尺文件条文依据，lint 未禁止"}
```

`disposition` 只能是 `scored` | `non_diff` | `filtered` 三者之一。

---

## 输出

**只输出纯 JSON，不输出任何其他文本**（不带 ``` 围栏，不带解释性文字）。

输出格式：现有 output-ci.md JSON schema + `stage1_trace` 字段追加到对象末尾：

```json
{
  "scores": {
    "architecture": {"score": <int 0-5>, "reason": "<string>", "findings": [...]},
    "correctness":  {"score": <int 0-5>, "reason": "<string>", "findings": [...]},
    "naming":       {"score": <int 0-5 or null>, "reason": "<string>", "findings": [...]},
    "boundary":     {"score": <int 0-5>, "reason": "<string>", "findings": [...]},
    "duplication":  {"score": <int 0-5>, "reason": "<string>", "findings": [...]},
    "testing":      {"score": <int 0-5>, "reason": "<string>", "findings": [...]}
  },
  "total": <int>,
  "status": "<'pass'|'warning'>",
  "flags": ["<维度名>", ...],
  "summary": "<string, 2-3句，适合贴 PR 评论>",
  "non_diff_notes": "<string, 最多3条 \\n 分隔，无则 ''>",
  "stage1_trace": [
    {"id": "S1-001", "disposition": "scored", "dim": "<维度key>", "severity": "<severity>", "symbol": "<symbol>"},
    {"id": "S1-002", "disposition": "non_diff", "reason": "<说明为何是 diff 外问题>"},
    {"id": "S1-003", "disposition": "filtered", "reason": "Type-B：<过滤理由>"}
  ]
}
```

**JSON 合法性要求**（同 output-ci.md）：
- 所有字符串值内换行用 `\n` 转义，不得有字面控制字符
- 字符串值内不得有裸双引号 `"`，用反引号 `` ` `` 替代
- 输出前自检：确保 `json.loads(output)` 无异常
