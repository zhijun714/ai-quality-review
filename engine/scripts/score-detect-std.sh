#!/usr/bin/env bash
# score-detect-std.sh — 两段式侦测-标准化（detect-then-standardize pipeline）
# Stage 1: 全功率侦测（无 rubric/封顶）→ 扁平发现列表 [{id,symbol,desc,evidence,category_hint}]
# Stage 2: 标准化（6维+severity+去重+过滤+溯源）→ 现有 JSON schema + stage1_trace
#
# 用法: git diff <branch> | ./score-detect-std.sh [--diff FILE] [--standards-manifest FILE] ...
# stdout: Stage 2 最终 JSON（含 stage1_trace）
# stderr: Stage 1 原始摘要 + Stage 2 渲染报告 + 溯源审计表

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DETECT_STAGE1_FILE="$SCRIPT_DIR/../prompts/detect-stage1.md"
STANDARDIZE_STAGE2_FILE="$SCRIPT_DIR/../prompts/standardize-stage2.md"
CORE_RUBRIC_FILE="$SCRIPT_DIR/../prompts/core-rubric.md"
OUTPUT_CI_FILE="$SCRIPT_DIR/../prompts/output-ci.md"
MCP_CONFIG="$SCRIPT_DIR/mcp-codegraph-only.json"
FILTER_DIFF_PY="$SCRIPT_DIR/filter-diff.py"

# ── 参数解析 ──────────────────────────────────────────────────────────────────
DIFF_FILE=""
STANDARDS_MANIFEST=""
REPO_ROOT="$PWD"
REVIEW_BRANCH=""
STAGE1_OUT_FILE="/tmp/ai-quality-review-stage1-raw.json"
STAGE2_OUT_FILE="/tmp/ai-quality-review-stage2-final.json"
MOCK_STAGE1_FILE=""
MAX_TURNS_S1=18
MAX_TURNS_S2=10
MAX_BUDGET_S1=2.0
MAX_BUDGET_S2=4.0
MIN_DIMENSION=2
PASS_RATE=0.7
STAGE1_RUNS=1
EXTERNAL_WORKTREE=""
CODEGRAPH_READY=false
MAX_FINDINGS=3

while [[ $# -gt 0 ]]; do
  case "$1" in
    --diff)               DIFF_FILE="$2"; shift 2 ;;
    --standards-manifest) STANDARDS_MANIFEST="$2"; shift 2 ;;
    --repo-root)          REPO_ROOT="$2"; shift 2 ;;
    --review-branch)      REVIEW_BRANCH="$2"; shift 2 ;;
    --stage1-out)         STAGE1_OUT_FILE="$2"; shift 2 ;;
    --stage2-out)         STAGE2_OUT_FILE="$2"; shift 2 ;;
    --mock-stage1)        MOCK_STAGE1_FILE="$2"; shift 2 ;;
    --worktree)           EXTERNAL_WORKTREE="$2"; shift 2 ;;
    --codegraph-ready)    CODEGRAPH_READY=true; shift ;;
    --stage1-runs)        STAGE1_RUNS="$2"; shift 2 ;;
    --max-findings)       MAX_FINDINGS="$2"; shift 2 ;;
    --pass-rate)          PASS_RATE="$2"; shift 2 ;;
    --min-dimension)      MIN_DIMENSION="$2"; shift 2 ;;
    --max-budget-s1)      MAX_BUDGET_S1="$2"; shift 2 ;;
    --max-budget-s2)      MAX_BUDGET_S2="$2"; shift 2 ;;
    *) echo "[detect-std] 未知参数: $1" >&2; exit 2 ;;
  esac
done

# ── 读取 standards manifest ────────────────────────────────────────────────────
# If no manifest provided, use empty (engine will generate generic prompts without project rules)
CONTEXT_FILES_JSON="[]"
DIMENSION_RULES_JSON="{}"

if [[ -n "$STANDARDS_MANIFEST" ]]; then
  [[ -f "$STANDARDS_MANIFEST" ]] || { echo "[detect-std] 错误：standards-manifest 不存在: $STANDARDS_MANIFEST" >&2; exit 2; }
  CONTEXT_FILES_JSON=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d.get('context_files',[])))" "$STANDARDS_MANIFEST")
  DIMENSION_RULES_JSON=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d.get('dimension_rules',{})))" "$STANDARDS_MANIFEST")
fi

# ── 必需文件检查 ───────────────────────────────────────────────────────────────
for f in "$DETECT_STAGE1_FILE" "$STANDARDIZE_STAGE2_FILE" "$CORE_RUBRIC_FILE" "$OUTPUT_CI_FILE" "$MCP_CONFIG"; do
  [[ -f "$f" ]] || { echo "[detect-std] 错误：必需文件不存在: $f" >&2; exit 2; }
done

command -v jq >/dev/null 2>&1 || { echo "[detect-std] 错误：jq 未安装" >&2; exit 2; }

# ── 临时文件 ──────────────────────────────────────────────────────────────────
DIFF_TMP=$(mktemp)
S1_PROMPT_TMP=$(mktemp)
S2_PROMPT_TMP=$(mktemp)
FILTERED_DIFF_TMP=$(mktemp)
PARSE_SCRIPT=$(mktemp)
WORKTREE_DIR=""
S1_RUNS_DIR=""

cleanup() {
  rm -f "$DIFF_TMP" "$S1_PROMPT_TMP" "$S2_PROMPT_TMP" "$FILTERED_DIFF_TMP" "$PARSE_SCRIPT" 2>/dev/null
  rm -rf "$S1_RUNS_DIR" 2>/dev/null
  if [[ -n "$WORKTREE_DIR" && -d "$WORKTREE_DIR" && -z "$EXTERNAL_WORKTREE" ]]; then
    git -C "$REPO_ROOT" worktree remove --force "$WORKTREE_DIR" 2>/dev/null || rm -rf "$WORKTREE_DIR" 2>/dev/null
  fi
}
trap cleanup EXIT

# ── 读取 diff ─────────────────────────────────────────────────────────────────
if [[ -n "$DIFF_FILE" ]]; then
  [[ -f "$DIFF_FILE" ]] || { echo "[detect-std] 错误：diff 文件不存在: $DIFF_FILE" >&2; exit 2; }
  cp "$DIFF_FILE" "$DIFF_TMP"
else
  cat > "$DIFF_TMP"
fi
[[ -s "$DIFF_TMP" ]] || { echo "[detect-std] 错误：diff 内容为空" >&2; exit 2; }

# ── Worktree + codegraph（深度档）────────────────────────────────────────────
if [[ -n "$EXTERNAL_WORKTREE" ]]; then
  WORKTREE_DIR="$EXTERNAL_WORKTREE"
  echo "[detect-std] 使用已创建 worktree: $WORKTREE_DIR (codegraph=$CODEGRAPH_READY)" >&2
elif [[ -n "$REVIEW_BRANCH" ]]; then
  WORKTREE_DIR=$(mktemp -u /tmp/ai-quality-review-review-XXXXXX)
  if ! git -C "$REPO_ROOT" worktree add --detach "$WORKTREE_DIR" "$REVIEW_BRANCH" >/dev/null 2>&1; then
    echo "[detect-std] 错误：无法创建 worktree（分支 '$REVIEW_BRANCH' 是否存在？）" >&2; exit 2
  fi
  echo "[detect-std] worktree: $WORKTREE_DIR (branch: $REVIEW_BRANCH)" >&2
  echo "[detect-std] 初始化 codegraph 索引（Stage 1 用）..." >&2
  if codegraph init -i "$WORKTREE_DIR" >/dev/null 2>&1; then
    echo "[detect-std] codegraph 索引完成" >&2
    CODEGRAPH_READY=true
  else
    echo "[detect-std] ⚠️  codegraph init 失败，继续（工具不可用）" >&2
  fi
fi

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
                    fixed = True; break
            if not fixed: break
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

for open_c, close_c in [('{', '}'), ('[', ']')]:
    try:
        start = text.index(open_c)
        end   = text.rindex(close_c) + 1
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

sys.stderr.write('[detect-std] 错误：模型输出不是合法 JSON\n')
sys.stderr.write(f'原始输出（前500字符）: {text[:500]}\n')
sys.exit(2)
PYEOF

# ── Helper: inject context files from manifest ─────────────────────────────────
inject_context_files() {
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
        print(f'## {label}')
        print()
        print(f'⚠️ 文件不存在: {path}')
        print()
        print('---')
        print()
PYEOF
}

# ── Helper: inject dimension rules note for Stage2 ────────────────────────────
inject_dimension_rules_note() {
  python3 - "$DIMENSION_RULES_JSON" << 'PYEOF'
import sys, json

dim_rules = json.loads(sys.argv[1])
ALL_DIMS = ['architecture', 'correctness', 'naming', 'boundary', 'duplication', 'testing']

if not dim_rules:
    print("（未提供维度专属标尺文件——所有维度以通用标准评审，无法评估的维度设为 N/A）")
    sys.exit(0)

print("以下维度有注入的标尺文件：")
print()
for dim in ALL_DIMS:
    if dim in dim_rules:
        entry = dim_rules[dim]
        label = entry.get('label', dim)
        path  = entry.get('path', '')
        try:
            with open(path) as f:
                content = f.read()
            print(f'### {dim} — {label}')
            print()
            print(content)
            print()
            print('---')
            print()
        except FileNotFoundError:
            print(f'### {dim} — {label}')
            print()
            print(f'⚠️ 文件不存在: {path}（此维度降为通用标准评审）')
            print()
            print('---')
            print()
    else:
        print(f'### {dim}')
        print()
        print('（未提供标尺文件，以通用标准评审；若无法判断，设为 N/A）')
        print()
        print('---')
        print()
PYEOF
}

# ── Stage 1 Prompt 构建 ────────────────────────────────────────────────────────
echo "[detect-std] 构建 Stage 1 侦测 prompt..." >&2
{
  echo "# 项目上下文（供侦测参考）"
  echo ""
  echo "以下是项目编码规范和检查清单，用于理解什么是「项目内的真实问题」。"
  echo "**注意：这不是评分维度约束，只是上下文参考。**"
  echo ""
  echo "---"
  echo ""
  inject_context_files
  echo "========================="
  echo ""
  cat "$DETECT_STAGE1_FILE"
  echo ""
  echo "========================="
  echo ""
  echo "## 可用工具（只读，按需使用）"
  echo ""
  echo "以下工具用于补充 diff 上下文（查调用链、对比同模块操作等）。"
  echo ""
  echo "### codegraph 工具"
  echo "- codegraph_explore：探索符号定义、调用链和文件关系（首选）"
  echo "- codegraph_search：按名称定位符号"
  echo "- codegraph_callers：查询调用者"
  echo "- codegraph_callees：查询被调用的符号"
  echo "- codegraph_impact：评估改动的波及范围"
  if [[ "$CODEGRAPH_READY" == "true" ]]; then
    echo "✅ codegraph 已对 PR 分支建立独立索引，PR 新增符号完全可查。"
  else
    echo "⚠️ codegraph 仅索引 BASE 分支代码，PR 新增符号不可见，用 diff 文本直接分析。"
  fi
  echo ""
  echo "========================="
  echo ""
  echo "## 待侦测 Diff"
  echo ""
  echo "请对以下 diff 进行全功率侦测，严格输出纯 JSON 数组，不得有任何额外文字。"
  echo ""
  echo "<diff>"
  cat "$DIFF_TMP"
  echo "</diff>"
} > "$S1_PROMPT_TMP"

# ── Stage 1 调用（支持 ensemble loop，mock 时跳过 loop）─────────────────────
CLAUDE_CWD="${WORKTREE_DIR:-$REPO_ROOT}"
S1_RUNS_DIR=$(mktemp -d)

if [[ -n "$MOCK_STAGE1_FILE" ]]; then
  echo "[detect-std] --mock-stage1: 跳过 Stage 1，使用 mock fixture $MOCK_STAGE1_FILE" >&2
  [[ -f "$MOCK_STAGE1_FILE" ]] || { echo "[detect-std] 错误：mock-stage1 文件不存在: $MOCK_STAGE1_FILE" >&2; exit 2; }
  S1_JSON=$(python3 "$PARSE_SCRIPT" < "$MOCK_STAGE1_FILE") || { echo "[detect-std] 错误：mock Stage1 JSON 解析失败" >&2; exit 2; }
else
  for run_i in $(seq 1 "$STAGE1_RUNS"); do
    if [[ "$STAGE1_RUNS" -gt 1 ]]; then
      echo "[detect-std] Stage 1 第 $run_i/$STAGE1_RUNS 轮侦测..." >&2
    else
      echo "[detect-std] 调用 Claude Stage 1（侦测）..." >&2
    fi

    # Bug ①: capture stderr via mktemp; use `if` to bypass set -e and correctly capture exit code
    # (|| true would mask non-zero exit — $? is always 0 after || true)
    S1_STDERR_TMP=$(mktemp)
    S1_EXIT=0
    if ! S1_RESPONSE=$(cd "$CLAUDE_CWD" && claude -p \
      --mcp-config "$MCP_CONFIG" \
      --strict-mcp-config \
      --allowedTools "mcp__codegraph__codegraph_explore,mcp__codegraph__codegraph_search,mcp__codegraph__codegraph_callers,mcp__codegraph__codegraph_callees,mcp__codegraph__codegraph_impact" \
      --disallowedTools "Bash,Write,Edit,MultiEdit,NotebookEdit,Task,KillShell,WebFetch,WebSearch,Read,Glob,Grep" \
      --max-turns "$MAX_TURNS_S1" \
      --max-budget-usd "$MAX_BUDGET_S1" \
      --output-format json < "$S1_PROMPT_TMP" 2>"$S1_STDERR_TMP"); then
      S1_EXIT=$?
    fi
    rm -f "$S1_STDERR_TMP"

    if [[ $S1_EXIT -ne 0 ]]; then
      SUBTYPE=$(echo "$S1_RESPONSE" | jq -r '.subtype // empty' 2>/dev/null)
      echo "[detect-std] ⚠️  Stage 1 第 $run_i 轮失败（exit=$S1_EXIT, subtype=$SUBTYPE），跳过" >&2
      continue
    fi

    S1_MODEL_TEXT=$(echo "$S1_RESPONSE" | jq -r '.result // empty' 2>/dev/null)
    if [[ -z "$S1_MODEL_TEXT" ]]; then
      echo "[detect-std] ⚠️  第 $run_i 轮 result 字段为空，跳过" >&2; continue
    fi

    RUN_JSON=$(echo "$S1_MODEL_TEXT" | python3 "$PARSE_SCRIPT") || {
      echo "[detect-std] ⚠️  第 $run_i 轮 JSON 解析失败，跳过" >&2; continue
    }
    echo "$RUN_JSON" > "$S1_RUNS_DIR/s1_run_${run_i}.json"
    echo "[detect-std] 第 $run_i 轮完成，发现 $(echo "$RUN_JSON" | python3 -c "import sys,json; print(len(json.loads(sys.stdin.read())))") 条" >&2
  done

  S1_RUN_COUNT=$(ls "$S1_RUNS_DIR"/s1_run_*.json 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$S1_RUN_COUNT" -eq 0 ]]; then
    echo "[detect-std] 错误：Stage 1 所有 $STAGE1_RUNS 轮均失败" >&2; exit 2
  fi

  if [[ "$STAGE1_RUNS" -gt 1 ]]; then
    echo "[detect-std] Stage 1 联合去重（${S1_RUN_COUNT}/${STAGE1_RUNS} 轮有效，Jaccard≥0.85）..." >&2
    S1_JSON=$(python3 "$SCRIPT_DIR/score-common.py" dedup "$S1_RUNS_DIR") || {
      echo "[detect-std] 错误：Stage1 联合去重失败" >&2; exit 2
    }
    UNION_COUNT=$(echo "$S1_JSON" | python3 -c "import sys,json; print(len(json.loads(sys.stdin.read())))")
    echo "[detect-std] 联合后发现 $UNION_COUNT 条（去重阈值 Jaccard≥0.85）" >&2
  else
    S1_JSON=$(cat "$S1_RUNS_DIR/s1_run_1.json")
  fi
fi

python3 -c "import sys,json; d=json.loads(sys.argv[1]); assert isinstance(d,list)" "$S1_JSON" || {
  echo "[detect-std] 错误：Stage 1 输出不是 JSON 数组" >&2
  echo "原始输出: $S1_JSON" >&2; exit 2
}

echo "$S1_JSON" > "$STAGE1_OUT_FILE"
echo "[detect-std] Stage 1 完成，共 $(echo "$S1_JSON" | python3 -c "import sys,json; print(len(json.loads(sys.stdin.read())))") 条发现，已保存到 $STAGE1_OUT_FILE" >&2

# ── Bug ②: 过滤 diff → 只保留 Stage1 发现所在文件的 hunks ──────────────────────
echo "[detect-std] 过滤 diff（仅保留 Stage1 发现相关文件）..." >&2
python3 "$FILTER_DIFF_PY" --stage1 "$STAGE1_OUT_FILE" --diff "$DIFF_TMP" --output "$FILTERED_DIFF_TMP" >&2
DIFF_FOR_S2="$FILTERED_DIFF_TMP"

# ── Stage 2 Prompt 构建 ────────────────────────────────────────────────────────
echo "[detect-std] 构建 Stage 2 标准化 prompt..." >&2
STAGE2_TEMPLATE=$(cat "$STANDARDIZE_STAGE2_FILE")

{
  echo "# 项目上下文（标准化参考）"
  echo ""
  inject_context_files
  echo "---"
  echo ""
  echo "## 维度评审标准（dimension rules）"
  echo ""
  inject_dimension_rules_note
  echo "---"
  echo ""
  echo "## 严重度标尺与 6 维度评分规则（core-rubric.md）"
  echo ""
  cat "$CORE_RUBRIC_FILE"
  echo ""
  echo "---"
  echo ""
  echo "## 输出格式规范（output-ci.md）"
  echo ""
  cat "$OUTPUT_CI_FILE"
  echo ""
  echo "========================="
  echo ""
  echo "$STAGE2_TEMPLATE" | \
    python3 -c "
import sys, json

template = sys.stdin.read()

with open('$STAGE1_OUT_FILE') as f:
    s1_json = json.dumps(json.load(f), ensure_ascii=False, indent=2)

with open('$DIFF_FOR_S2') as f:
    diff_content = f.read()

template = template.replace('{{STAGE1_JSON}}', s1_json)
template = template.replace('{{DIFF}}', diff_content)
print(template)
"
} > "$S2_PROMPT_TMP"

# ── Stage 2 调用（Bug ①: mktemp stderr + || true, NO 2>/dev/null）────────────
echo "[detect-std] 调用 Claude Stage 2（标准化）..." >&2

S2_STDERR_TMP=$(mktemp)
S2_EXIT=0
if ! S2_RESPONSE=$(cd "$CLAUDE_CWD" && claude -p \
  --mcp-config "$MCP_CONFIG" \
  --strict-mcp-config \
  --allowedTools "" \
  --disallowedTools "Bash,Write,Edit,MultiEdit,NotebookEdit,Task,KillShell,WebFetch,WebSearch,Read,Glob,Grep,mcp__codegraph__codegraph_explore,mcp__codegraph__codegraph_search,mcp__codegraph__codegraph_callers,mcp__codegraph__codegraph_callees,mcp__codegraph__codegraph_impact" \
  --max-turns "$MAX_TURNS_S2" \
  --max-budget-usd "$MAX_BUDGET_S2" \
  --output-format json < "$S2_PROMPT_TMP" 2>"$S2_STDERR_TMP"); then
  S2_EXIT=$?
fi

if [[ $S2_EXIT -ne 0 ]]; then
  echo "[detect-std] 错误：Stage 2 调用失败（exit=$S2_EXIT）" >&2
  cat "$S2_STDERR_TMP" >&2
  rm -f "$S2_STDERR_TMP"
  exit 2
fi
rm -f "$S2_STDERR_TMP"

S2_MODEL_TEXT=$(echo "$S2_RESPONSE" | jq -r '.result // empty' 2>/dev/null)
if [[ -z "$S2_MODEL_TEXT" ]]; then
  echo "[detect-std] 错误：Stage 2 响应 result 字段为空" >&2; exit 2
fi

S2_JSON=$(echo "$S2_MODEL_TEXT" | python3 "$PARSE_SCRIPT") || {
  echo "[detect-std] 错误：Stage 2 JSON 解析失败" >&2; exit 2
}

# ── 计算阈值、注入 total/flags/status（Bug ③: --pass-rate）────────────────────
RESULT=$(echo "$S2_JSON" | python3 "$SCRIPT_DIR/score-common.py" finalize \
  --min-dim "$MIN_DIMENSION" \
  --pass-rate "$PASS_RATE" \
  --escalate-on-critical) || { echo "[detect-std] 错误：finalize 失败" >&2; exit 2; }

echo "$RESULT" > "$STAGE2_OUT_FILE"
echo "[detect-std] Stage 2 完成，已保存到 $STAGE2_OUT_FILE" >&2

# ── 溯源审计 ─────────────────────────────────────────────────────────────────
echo "" >&2
python3 -c "
import sys, json

s1 = json.load(open('$STAGE1_OUT_FILE'))
s2 = json.load(open('$STAGE2_OUT_FILE'))

trace = {t['id']: t for t in s2.get('stage1_trace', [])}

print('=' * 70)
print('Stage1→Stage2 溯源审计')
print('=' * 70)

scored_count   = 0
non_diff_count = 0
filtered_count = 0
silent_count   = 0

rows = []
for item in s1:
    id_      = item.get('id', '?')
    symbol   = item.get('symbol', '?')
    hint     = item.get('category_hint', '')
    t        = trace.get(id_)
    if not t:
        rows.append(f'❌ SILENT DROP  {id_:8s}  [{symbol}] (category_hint={hint})')
        silent_count += 1
    elif t['disposition'] == 'scored':
        dim      = t.get('dim', '?')
        severity = t.get('severity', '?')
        rows.append(f'✅ SCORED       {id_:8s}  [{symbol}]  → {dim} / {severity}')
        scored_count += 1
    elif t['disposition'] == 'non_diff':
        reason = t.get('reason', '')
        rows.append(f'📦 NON_DIFF     {id_:8s}  [{symbol}]  → {reason}')
        non_diff_count += 1
    elif t['disposition'] == 'filtered':
        reason = t.get('reason', '')
        rows.append(f'🗑️  FILTERED(B)  {id_:8s}  [{symbol}]  → {reason}')
        filtered_count += 1
    else:
        rows.append(f'?  UNKNOWN      {id_:8s}  [{symbol}]  disposition={t[\"disposition\"]}')

for r in rows:
    print(r)

print()
print(f'汇总: Stage1={len(s1)} 条 | 计分={scored_count} | non_diff={non_diff_count} | 过滤(Type-B)={filtered_count} | 静默丢弃={silent_count}')
if silent_count > 0:
    print(f'⚠️  警告：有 {silent_count} 条 Stage1 发现被静默丢弃（未出现在 stage1_trace 中）')
else:
    print('✅ 溯源完整：Stage1 所有发现均有明确去向')
print('=' * 70)
" >&2

# ── Stage 2 渲染报告 ─────────────────────────────────────────────────────────
{
  TOTAL=$(echo "$RESULT"     | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read())['total']))")
  PMAX=$(echo "$RESULT"      | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read()).get('possible_max',30)))")
  THRESHOLD=$(echo "$RESULT" | python3 -c "import sys,json; print(int(json.loads(sys.stdin.read()).get('threshold',21)))")
  STATUS=$(echo "$RESULT"    | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['status'])")
  FLAGS=$(echo "$RESULT"     | python3 -c "import sys,json; print(', '.join(json.loads(sys.stdin.read())['flags']) or '无')")

  echo ""
  echo "╔══════════════════════════════════════════════╗"
  if [[ "$STATUS" == "pass" ]]; then
    printf "║  两段式结果：✅ PASS   总分 %2s/%-2s              ║\n" "$TOTAL" "$PMAX"
  else
    printf "║  两段式结果：⚠️  WARNING  总分 %2s/%-2s            ║\n" "$TOTAL" "$PMAX"
  fi
  echo "╚══════════════════════════════════════════════╝"
  echo ""

  echo "$RESULT" | python3 "$SCRIPT_DIR/score-common.py" render --max-findings "$MAX_FINDINGS" --min-dim "$MIN_DIMENSION"
  echo ""
  echo "阈值：单维度 ≥${MIN_DIMENSION} | 总分 ≥${THRESHOLD}/${PMAX} | 当前 flags：${FLAGS}"
  echo ""
} >&2

# ── stdout：Stage 2 最终 JSON ─────────────────────────────────────────────────
echo "$RESULT"

# ── exit code ─────────────────────────────────────────────────────────────────
STATUS=$(echo "$RESULT" | python3 -c "import sys,json; print(json.loads(sys.stdin.read())['status'])")
if [[ "$STATUS" == "pass" ]]; then exit 0; else exit 1; fi
