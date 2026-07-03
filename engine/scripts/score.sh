#!/usr/bin/env bash
# score.sh — AI 语义层代码质量评分（6 维，集成多跑）
# 用法: git diff HEAD~1 | ./score.sh [--diff FILE] [--config FILE] [--standards-manifest FILE]
# stdout: 纯 JSON  stderr: 可读报告  exit: 0=pass 1=warning 2=error

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUBRIC_FILE="$SCRIPT_DIR/../prompts/core-rubric.md"
OUTPUT_CI_FILE="$SCRIPT_DIR/../prompts/output-ci.md"

# ── 参数解析 ──────────────────────────────────────────────────────────────────
DIFF_FILE=""
CONFIG_FILE=""
STANDARDS_MANIFEST=""
REPO_ROOT="$PWD"
MOCK_RESPONSE_FILE=""
MOCK_MODEL_OUTPUT_FILE=""
PR_DESC_FILE=""
REVIEW_BRANCH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --diff)               DIFF_FILE="$2"; shift 2 ;;
    --config)             CONFIG_FILE="$2"; shift 2 ;;
    --standards-manifest) STANDARDS_MANIFEST="$2"; shift 2 ;;
    --repo-root)          REPO_ROOT="$2"; shift 2 ;;
    --mock-response)      MOCK_RESPONSE_FILE="$2"; shift 2 ;;
    --mock-model-output)  MOCK_MODEL_OUTPUT_FILE="$2"; shift 2 ;;
    --pr-desc)            PR_DESC_FILE="$2"; shift 2 ;;
    --review-branch)      REVIEW_BRANCH="$2"; shift 2 ;;
    *) echo "[score.sh] 未知参数: $1" >&2; exit 2 ;;
  esac
done

command -v jq >/dev/null 2>&1 || { echo "[score.sh] 错误：jq 未安装" >&2; exit 2; }

# ── 读取配置（可选）──────────────────────────────────────────────────────────
MIN_DIMENSION=2
PASS_RATE=0.7
ENSEMBLE_RUNS=1
DEEP_ENSEMBLE_RUNS=3
ENSEMBLE_TOP=3
ESCALATE_ON_CRITICAL=true
MAX_TURNS=12
MAX_BUDGET_USD=1.0

if [[ -n "$CONFIG_FILE" ]]; then
  [[ -f "$CONFIG_FILE" ]] || { echo "[score.sh] 错误：配置文件不存在: $CONFIG_FILE" >&2; exit 2; }
  MIN_DIMENSION=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('min_dimension',2))" "$CONFIG_FILE")
  PASS_RATE=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('pass_rate',0.7))" "$CONFIG_FILE")
  ENSEMBLE_RUNS=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('ensemble_runs',1))" "$CONFIG_FILE")
  DEEP_ENSEMBLE_RUNS=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('deep_ensemble_runs',3))" "$CONFIG_FILE")
  ENSEMBLE_TOP=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('ensemble_top_per_dim',3))" "$CONFIG_FILE")
  ESCALATE_ON_CRITICAL=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print('true' if d.get('escalate_on_critical',True) else 'false')" "$CONFIG_FILE")
  MAX_TURNS=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('max_turns',12))" "$CONFIG_FILE")
  MAX_BUDGET_USD=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(d.get('max_budget_usd',1.0))" "$CONFIG_FILE")
fi

# ── 读取 standards manifest ────────────────────────────────────────────────────
CONTEXT_FILES_JSON="[]"

if [[ -n "$STANDARDS_MANIFEST" ]]; then
  [[ -f "$STANDARDS_MANIFEST" ]] || { echo "[score.sh] 错误：standards-manifest 不存在: $STANDARDS_MANIFEST" >&2; exit 2; }
  CONTEXT_FILES_JSON=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d.get('context_files',[])))" "$STANDARDS_MANIFEST")
fi

# ── 临时文件 ──────────────────────────────────────────────────────────────────
DIFF_TMP=$(mktemp)
PROMPT_TMP=$(mktemp)
RUNS_DIR=$(mktemp -d)
PARSE_SCRIPT=$(mktemp)
WORKTREE_DIR=""
CODEGRAPH_READY=false
SURVIVING_RUNS=0
COMMON_PY="$SCRIPT_DIR/score-common.py"

cleanup() {
  rm -f "$DIFF_TMP" "$PROMPT_TMP" "$PARSE_SCRIPT" 2>/dev/null
  rm -rf "$RUNS_DIR" 2>/dev/null
  if [[ -n "$WORKTREE_DIR" && -d "$WORKTREE_DIR" ]]; then
    git -C "$REPO_ROOT" worktree remove --force "$WORKTREE_DIR" 2>/dev/null || rm -rf "$WORKTREE_DIR" 2>/dev/null
  fi
}
trap cleanup EXIT

if [[ -n "$DIFF_FILE" ]]; then
  [[ ! -f "$DIFF_FILE" ]] && { echo "[score.sh] 错误：指定的 diff 文件不存在: $DIFF_FILE" >&2; exit 2; }
  cp "$DIFF_FILE" "$DIFF_TMP"
else
  cat > "$DIFF_TMP"
fi

[[ -s "$DIFF_TMP" ]] || { echo "[score.sh] 错误：diff 内容为空，无法评分" >&2; exit 2; }

# ── Worktree + codegraph（可选，--review-branch 时）────────────────────────────
if [[ -n "$REVIEW_BRANCH" ]]; then
  WORKTREE_DIR=$(mktemp -u /tmp/ai-quality-review-review-XXXXXX)
  if ! git -C "$REPO_ROOT" worktree add --detach "$WORKTREE_DIR" "$REVIEW_BRANCH" >/dev/null 2>&1; then
    echo "[score.sh] 错误：无法创建 worktree（分支 '$REVIEW_BRANCH' 是否存在？）" >&2; exit 2
  fi
  echo "[score.sh] 已创建评审 worktree: ${WORKTREE_DIR} (branch: ${REVIEW_BRANCH})" >&2
  echo "[score.sh] 初始化 codegraph 索引（PR 分支）..." >&2
  if ! codegraph init -i "$WORKTREE_DIR" >/dev/null 2>&1; then
    echo "[score.sh] ⚠️  codegraph init 失败，继续评审" >&2
  else
    echo "[score.sh] codegraph 索引完成: ${WORKTREE_DIR}" >&2
    CODEGRAPH_READY=true
  fi
fi

# ── 路由：深度档（--review-branch）vs 轻量档 ──────────────────────────────────
if [[ -n "$REVIEW_BRANCH" ]]; then
  echo "[score.sh] 深度档：两段式 detect-then-standardize，Stage1×${DEEP_ENSEMBLE_RUNS} → Stage2×1" >&2
  DETECT_STD="$SCRIPT_DIR/score-detect-std.sh"
  [[ -x "$DETECT_STD" ]] || { echo "[score.sh] 错误：score-detect-std.sh 不存在或不可执行: $DETECT_STD" >&2; exit 2; }
  DEEP_CODEGRAPH_FLAG=""
  [[ "$CODEGRAPH_READY" == "true" ]] && DEEP_CODEGRAPH_FLAG="--codegraph-ready"
  RESULT=$("$DETECT_STD" \
    --diff "$DIFF_TMP" \
    --worktree "$WORKTREE_DIR" \
    $DEEP_CODEGRAPH_FLAG \
    --stage1-runs "$DEEP_ENSEMBLE_RUNS" \
    --max-findings "$ENSEMBLE_TOP" \
    --pass-rate "$PASS_RATE" \
    --min-dimension "$MIN_DIMENSION" \
    ${STANDARDS_MANIFEST:+--standards-manifest "$STANDARDS_MANIFEST"} \
    2>&1 >&2)
  DEEP_EXIT=$?
  echo "$RESULT"
  exit $DEEP_EXIT
fi

# ── Helper: build context section from manifest ────────────────────────────────
build_context_section() {
  python3 - "$CONTEXT_FILES_JSON" << 'PYEOF'
import sys, json

context_files = json.loads(sys.argv[1])
if not context_files:
    print("（未提供项目标尺文件——以通用标准评审）")
    sys.exit(0)

for entry in context_files:
    label = entry.get('label', '规则文件')
    path  = entry.get('path', '')
    if not path:
        continue
    try:
        with open(path) as f:
            content = f.read()
        print(f'## {label}')
        print()
        print(content)
        print()
        print('---')
        print()
    except FileNotFoundError:
        print(f'## {label}  ⚠️ 文件不存在: {path}')
        print()
        print('---')
        print()
PYEOF
}

# ── 构建 prompt ───────────────────────────────────────────────────────────────
{
  echo "# 项目规则（实时注入）"
  echo ""
  echo "以下规则内容在每次运行时从规则文件实时读取，评分标尺以这些内容为准。"
  echo ""
  echo "---"
  echo ""
  build_context_section
  echo "========================="
  echo ""
  cat "$RUBRIC_FILE"
  echo ""
  echo "========================="
  echo ""
  cat "$OUTPUT_CI_FILE"
  echo ""
  echo "========================="
  echo ""
  echo "## 可用工具（只读，按需使用）"
  echo ""
  echo "以下工具用于补充 diff 上下文。**工具调用不是必须的**——diff 已充分时直接评分。"
  echo ""
  echo "### codegraph 工具"
  echo "- codegraph_explore：探索符号定义、调用链和文件关系（首选）"
  echo "- codegraph_search：按名称定位符号"
  echo "- codegraph_callers：查询调用者"
  echo "- codegraph_callees：查询被调用的符号"
  echo "- codegraph_impact：评估改动的波及范围"
  if [[ "$CODEGRAPH_READY" == "true" ]]; then
    echo "✅ codegraph 已对 PR 分支建立独立索引，PR 新增符号完全可查。"
  elif [[ -n "$WORKTREE_DIR" ]]; then
    echo "⚠️ codegraph init 失败，工具不可用。"
  else
    echo "⚠️ codegraph 索引 BASE 分支代码；PR 新增符号不可见，用 diff 文本直接分析。"
  fi
  echo ""
  echo "- **工具调用总次数建议 ≤ 3 次**；diff 充分时 0 次最佳"
  echo ""
  if [[ -n "$PR_DESC_FILE" && -f "$PR_DESC_FILE" ]]; then
    echo "========================="
    echo ""
    echo "## PR 描述（辅助理解改动意图）"
    echo ""
    cat "$PR_DESC_FILE"
    echo ""
  fi
  echo "========================="
  echo ""
  echo "## 待评审 Diff"
  echo ""
  echo "请对以下 diff 按上述规则进行评分，严格输出纯 JSON，不得有任何额外文字。"
  echo ""
  echo "<diff>"
  cat "$DIFF_TMP"
  echo "</diff>"
} > "$PROMPT_TMP"

# ── JSON 解析脚本 ──────────────────────────────────────────────────────────────
cat > "$PARSE_SCRIPT" << 'PYEOF'
import sys, json

def fix_ctrl(text):
    in_str = escape = False
    out = []
    for c in text:
        if escape:
            out.append(c); escape = False
        elif c == '\\' and in_str:
            out.append(c); escape = True
        elif c == '"':
            in_str = not in_str; out.append(c)
        elif in_str and c in '\n\r\t':
            out.append({'\n': '\\n', '\r': '\\r', '\t': '\\t'}[c])
        else:
            out.append(c)
    return ''.join(out)

def fix_quotes(text):
    for _ in range(30):
        try:
            json.loads(text); return text
        except json.JSONDecodeError as e:
            p = e.pos
            fixed = False
            for pos in [p, p - 1]:
                if 0 <= pos < len(text) and text[pos] == '"':
                    text = text[:pos] + '\\"' + text[pos + 1:]
                    fixed = True
                    break
            if not fixed:
                break
    return text

text = sys.stdin.read().strip()
_lines = text.split('\n')
if _lines and _lines[0].strip().startswith('```'):
    _lines = _lines[1:]
if _lines and _lines[-1].strip() == '```':
    _lines = _lines[:-1]
text = '\n'.join(_lines).strip()

for candidate in [text, fix_ctrl(text), fix_quotes(text), fix_quotes(fix_ctrl(text))]:
    try:
        d = json.loads(candidate)
        print(json.dumps(d, ensure_ascii=False))
        sys.exit(0)
    except json.JSONDecodeError:
        pass

try:
    start = text.index('{')
    end   = text.rindex('}') + 1
    extracted = text[start:end]
    for candidate in [extracted, fix_ctrl(extracted), fix_quotes(extracted), fix_quotes(fix_ctrl(extracted))]:
        try:
            d = json.loads(candidate)
            print(json.dumps(d, ensure_ascii=False))
            sys.exit(0)
        except json.JSONDecodeError:
            pass
except ValueError:
    pass

sys.stderr.write('[score.sh] 错误：模型输出不是合法 JSON\n')
sys.stderr.write(f'原始输出（前500字符）: {text[:500]}\n')
sys.exit(2)
PYEOF

# ── 集成多跑循环 ──────────────────────────────────────────────────────────────
for i in $(seq 1 "$ENSEMBLE_RUNS"); do
  [[ "$ENSEMBLE_RUNS" -gt 1 ]] && echo "[score.sh] 第 $i/$ENSEMBLE_RUNS 轮评分..." >&2 || echo "[score.sh] 调用 Claude 评分中..." >&2

  if [[ -n "$MOCK_RESPONSE_FILE" ]]; then
    echo "[score.sh] --mock-response: 使用录制响应 $MOCK_RESPONSE_FILE" >&2
    cp "$MOCK_RESPONSE_FILE" "$RUNS_DIR/run_$i.json"
    SURVIVING_RUNS=$((SURVIVING_RUNS + 1))
    continue
  fi

  if [[ -n "$MOCK_MODEL_OUTPUT_FILE" ]]; then
    echo "[score.sh] --mock-model-output: 使用原始模型输出 $MOCK_MODEL_OUTPUT_FILE" >&2
    MODEL_TEXT=$(cat "$MOCK_MODEL_OUTPUT_FILE")
  else
    CLAUDE_CWD="${WORKTREE_DIR:-$REPO_ROOT}"
    CLAUDE_STDERR_TMP=$(mktemp)
    CLAUDE_RESPONSE=$(cd "$CLAUDE_CWD" && claude -p \
      --mcp-config "$SCRIPT_DIR/mcp-codegraph-only.json" \
      --strict-mcp-config \
      --allowedTools "mcp__codegraph__codegraph_explore,mcp__codegraph__codegraph_search,mcp__codegraph__codegraph_callers,mcp__codegraph__codegraph_callees,mcp__codegraph__codegraph_impact" \
      --disallowedTools "Bash,Write,Edit,MultiEdit,NotebookEdit,Task,KillShell,WebFetch,WebSearch,Read,Glob,Grep" \
      --max-turns "$MAX_TURNS" \
      --max-budget-usd "$MAX_BUDGET_USD" \
      --output-format json < "$PROMPT_TMP" 2>"$CLAUDE_STDERR_TMP" || true)
    CLAUDE_EXIT=$?
    rm -f "$CLAUDE_STDERR_TMP"

    if [[ $CLAUDE_EXIT -ne 0 ]]; then
      SUBTYPE=$(echo "$CLAUDE_RESPONSE" | jq -r '.subtype // empty' 2>/dev/null)
      if [[ "$SUBTYPE" == "error_max_budget_usd" ]]; then
        echo "[score.sh] ⚠️  第 $i/$ENSEMBLE_RUNS 轮触发预算上限（${MAX_BUDGET_USD} USD），跳过" >&2
      else
        echo "[score.sh] ⚠️  第 $i/$ENSEMBLE_RUNS 轮调用失败（exit=${CLAUDE_EXIT}），跳过" >&2
      fi
      continue
    fi

    MODEL_TEXT=$(echo "$CLAUDE_RESPONSE" | jq -r '.result // empty' 2>/dev/null)
    if [[ $? -ne 0 || -z "$MODEL_TEXT" ]]; then
      echo "[score.sh] ⚠️  第 $i/$ENSEMBLE_RUNS 轮响应解析失败（result 字段为空），跳过" >&2
      continue
    fi
  fi

  SCORE_JSON=$(echo "$MODEL_TEXT" | python3 "$PARSE_SCRIPT") || {
    echo "[score.sh] ⚠️  第 $i/$ENSEMBLE_RUNS 轮 JSON 解析失败，跳过" >&2
    continue
  }

  echo "$SCORE_JSON" > "$RUNS_DIR/run_$i.json"
  SURVIVING_RUNS=$((SURVIVING_RUNS + 1))
done

[[ "$SURVIVING_RUNS" -eq 0 ]] && { echo "[score.sh] 错误：所有 $ENSEMBLE_RUNS 轮均失败" >&2; exit 2; }
[[ "$SURVIVING_RUNS" -lt "$ENSEMBLE_RUNS" ]] && echo "[score.sh] ⚠️  警告：仅 ${SURVIVING_RUNS}/${ENSEMBLE_RUNS} 轮有效" >&2

# ── 合并或单跑直通 ────────────────────────────────────────────────────────────
RESULT=$(python3 "$COMMON_PY" merge "$RUNS_DIR" "$ENSEMBLE_TOP" "$MIN_DIMENSION" "$PASS_RATE" "$ESCALATE_ON_CRITICAL") || {
  echo "[score.sh] 错误：集成合并失败" >&2; exit 2
}

TOTAL=$(echo "$RESULT" | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read())['total']))")
POSSIBLE_MAX=$(echo "$RESULT" | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read()).get('possible_max',30)))")
THRESHOLD=$(echo "$RESULT" | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read()).get('threshold',21)))")
STATUS=$(echo "$RESULT" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['status'])")
FLAGS=$(echo "$RESULT" | python3 -c "import sys,json; print(', '.join(json.loads(sys.stdin.read())['flags']) or '无')")

ESCALATED=false
if [[ "$STATUS" == "warning" && "$FLAGS" == "无" && "$TOTAL" -ge "$THRESHOLD" && "$ESCALATE_ON_CRITICAL" == "true" ]]; then
  ESCALATED=true
fi

echo "$RESULT"

{
  ENSEMBLE_LABEL=""
  [[ "$ENSEMBLE_RUNS" -gt 1 ]] && ENSEMBLE_LABEL="  集成模式：×${ENSEMBLE_RUNS} 轮，取各维度最低分"

  echo ""
  echo "╔══════════════════════════════════════════════╗"
  if [[ "$STATUS" == "pass" ]]; then
    printf "║  AI 质量评分：✅ PASS   总分 %2s/%-2s              ║\n" "$TOTAL" "$POSSIBLE_MAX"
  else
    printf "║  AI 质量评分：⚠️  WARNING  总分 %2s/%-2s            ║\n" "$TOTAL" "$POSSIBLE_MAX"
  fi
  echo "╚══════════════════════════════════════════════╝"
  [[ -n "$ENSEMBLE_LABEL" ]] && echo "$ENSEMBLE_LABEL"
  echo ""

  echo "$RESULT" | python3 "$COMMON_PY" render --max-findings "$ENSEMBLE_TOP" --min-dim "$MIN_DIMENSION"
  echo ""
  [[ "$ESCALATED" == "true" ]] && echo "⚡ critical 升级：总分 ${TOTAL}/${POSSIBLE_MAX}（≥${THRESHOLD}）、所有维度达标，但含 severity=critical 发现"
  echo "阈值：单维度 ≥${MIN_DIMENSION} | 总分 ≥${THRESHOLD}/${POSSIBLE_MAX} | 当前 flags：${FLAGS}"
  echo ""
} >&2

[[ "$STATUS" == "pass" ]] && exit 0 || exit 1
