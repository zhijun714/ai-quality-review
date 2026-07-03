# ai-quality-review — AI Code Quality Review

English | [中文](README.zh-CN.md)

A standalone CLI tool for AI-powered semantic code review. Finds issues that static analysis tools miss: wrong constants, broken singletons, missing ownership checks, untested critical paths.

## Quick Start

```bash
# Install
./install.sh

# Check dependencies
ai-quality-review check-deps

# Review a diff (light mode)
git diff main...HEAD | ai-quality-review review

# Review a PR branch (deep mode, 2-stage pipeline)
ai-quality-review review --pr-branch feature/my-feature --config ai-quality-review.config.json
```

## How It Works

ai-quality-review uses a two-stage pipeline when `--pr-branch` is provided (deep mode):

1. **Stage 1 — Detection**: Unconstrained scan of the diff (no rubric). High-recall, finds everything suspicious. Runs `deep_ensemble_runs` times; results are union-deduped using Jaccard ≥ 0.85.

2. **Stage 2 — Standardization**: Maps findings to 6 dimensions, assigns severity, filters Type-B noise (pure style/lint), produces scored JSON.

Light mode (no `--pr-branch`) runs a single-stage ensemble with min-score-across-runs merging.

## 6 Scoring Dimensions

| Dimension | Covers |
|---|---|
| `architecture` | Singleton integrity, lifecycle, framework boundary |
| `correctness` | Wrong constant/decorator, inverted condition, state machine errors |
| `naming` | Convention violations with documented rule citations |
| `boundary` | Missing null checks, auth/ownership validation, concurrency races |
| `duplication` | Semantic duplication: reimplementing existing util/hook |
| `testing` | Missing tests for critical paths |

Score 0–5 per dimension. Dimensions without an injected standards file are N/A (excluded from total).

Pass threshold: `ceil(possible_max × pass_rate)` (default 70%).

## Configuration

```json
{
  "pass_rate": 0.7,
  "standards": {
    "context": ["AGENTS.md", "docs/code-review.md"],
    "dimension_map": {
      "naming": "docs/naming-rules.md",
      "testing": "docs/testing-guide.md"
    }
  }
}
```

Config is discovered automatically from `./ai-quality-review.config.json` or `~/.config/ai-quality-review/config.json`. Override with `--config FILE`.

All paths in `standards` are relative to `--standards-root` (default: current directory).

See `schema/config.schema.json` for full schema. See `examples/` for sample configs.

## Dependencies

Required: `bash >= 4`, `python3 >= 3.9`, `jq`, `claude` CLI

Optional: `codegraph` (enables deep symbol analysis in Stage 1)

## Exit Codes

| Code | Meaning |
|---|---|
| 0 | PASS — quality gate met |
| 1 | WARNING — gate not met (look at score report on stderr) |
| 2 | ERROR — setup/invocation problem |

## CLI Reference

```
ai-quality-review review [options]
  --diff FILE            Read diff from FILE (default: stdin)
  --config FILE          Config file
  --standards-root DIR   Base dir for relative rule file paths
  --pr-branch BRANCH     Branch to review (enables deep mode)
  --pass-rate RATE       Pass threshold 0.0–1.0 (default: 0.7)
  --ensemble N           Stage1 ensemble runs (deep mode)
  --mock-stage1 FILE     Skip Stage1, use fixture (for testing)

ai-quality-review check-deps          Check installed dependencies
```

## Development

```bash
# Run fixture tests locally
cd /path/to/ai-quality-review
chmod +x bin/ai-quality-review engine/scripts/*.sh engine/scripts/*.py
python3 engine/scripts/score-common.py finalize --help

# T4: verify pass-rate formula
python3 -c "
import sys; sys.path.insert(0, 'engine/scripts')
from score_common import _finalize_scores
scores = {d: {'score': 5, 'reason': 'ok', 'findings': []} for d in ['architecture','correctness','naming','boundary','duplication','testing']}
total, pmax, threshold, flags, status = _finalize_scores(scores, min_dim=2, pass_rate=0.7)
print(f'possible_max={pmax}, threshold={threshold}, status={status}')
"
```

## License

MIT — see [LICENSE](LICENSE)
