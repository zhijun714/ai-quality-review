#!/usr/bin/env python3
"""
score-common.py — shared utilities for score.sh and score-detect-std.sh

Subcommands (all read/write via stdin/stdout for easy piping):
  dedup    <runs_dir>                                                — union-dedup Stage1 ensemble runs
  merge    <runs_dir> <top> <min_dim> <pass_rate> <escalate>        — ensemble merge for single-stage
  finalize [--min-dim N] [--pass-rate F] [--escalate-on-critical]   — inject total/flags/status into Stage2 JSON
  render   [--max-findings N] [--min-dim N]                         — print human report from JSON on stdin
"""

import json, re, sys, glob, math

# ── Constants (single authoritative copy) ────────────────────────────────────
DIMS = ['architecture', 'correctness', 'naming', 'boundary', 'duplication', 'testing']
SEV_ORDER = {'critical': 0, 'major': 1, 'minor': 2}

ICONS = {5: '✅', 4: '✅', 3: '⚠️ ', 2: '⚠️ ', 1: '❌', 0: '❌'}
DIM_LABELS = {
    'architecture': '架构契合度',
    'correctness':  '正确性/逻辑',
    'naming':       '命名规范  ',
    'boundary':     '边界条件  ',
    'duplication':  '重复逻辑  ',
    'testing':      '测试覆盖  ',
}
SEV_ICON = {'critical': '🔴', 'major': '🟠', 'minor': '🟡'}

# ── Jaccard dedup helpers (single authoritative implementation) ──────────────

def _id_tokens(text):
    """Extract meaningful identifier tokens from free text for Jaccard similarity."""
    toks = re.findall(r'@\w+|\b[A-Z][a-zA-Z]{2,}\b|\b[a-z]{2,}[A-Z][a-zA-Z]+\b|\b\w+\.\w+\b', text)
    return {t.lower() for t in toks if len(t) > 3}

def _sym_tokens(sym):
    """Split a dotted/slashed symbol into component tokens."""
    return {t for t in re.split(r'[./:]+', sym.strip().lower()) if len(t) > 2}

def is_same_finding(f1, f2, threshold=0.85):
    """
    Conservative dedup: only merge when BOTH conditions hold:
      1. Same symbol anchor (at least one shared token)
      2. High desc similarity (Jaccard >= threshold)
    Threshold 0.85 is intentionally high — same symbol can have multiple distinct bugs.
    Better to keep a near-dup than to silently lose a critical finding.
    """
    s1 = (f1.get('symbol') or '').strip().lower()
    s2 = (f2.get('symbol') or '').strip().lower()
    if not s1 or not s2:
        return False
    if not (_sym_tokens(s1) & _sym_tokens(s2)):
        return False
    d1 = _id_tokens(f1.get('desc', ''))
    d2 = _id_tokens(f2.get('desc', ''))
    if not d1 or not d2:
        return False
    return len(d1 & d2) / len(d1 | d2) >= threshold


def dedup_findings(findings, threshold=0.85):
    """Return deduplicated list preserving first occurrence."""
    deduped = []
    for f in findings:
        if not any(is_same_finding(f, e, threshold) for e in deduped):
            deduped.append(f)
    return deduped


# ── Subcommand: dedup ────────────────────────────────────────────────────────

def cmd_dedup(runs_dir):
    """
    Union-dedup Stage1 ensemble runs.
    Reads s1_run_*.json from runs_dir, outputs renumbered JSON array to stdout.
    """
    union = []
    for run_file in sorted(glob.glob(f'{runs_dir}/s1_run_*.json')):
        for f in json.load(open(run_file)):
            if not any(is_same_finding(f, e) for e in union):
                union.append(f)
    # Renumber after union
    for i, f in enumerate(union, 1):
        f['id'] = f'S1-{i:03d}'
    print(json.dumps(union, ensure_ascii=False, indent=2))


# ── Shared finalize helper (single authoritative implementation) ─────────────

def _finalize_scores(scores, min_dim, pass_rate, escalate_on_critical=False):
    """
    Compute total/possible_max/threshold/flags/status from a scores dict.
    Called by both cmd_merge (ensemble path) and cmd_finalize (detect-std path).

    pass_rate: float 0.0-1.0 (e.g. 0.7 = require 70% of possible_max to pass)
    threshold = ceil(possible_max * pass_rate)
    """
    scored_dims  = [d for d in DIMS if d in scores and scores[d].get('score') is not None]
    total        = sum(scores[d]['score'] for d in scored_dims)
    possible_max = len(scored_dims) * 5
    threshold    = math.ceil(possible_max * pass_rate) if possible_max > 0 else 0
    flags        = [d for d in scored_dims if scores[d]['score'] < min_dim]
    status       = 'pass' if (not flags and total >= threshold) else 'warning'
    if possible_max == 0:
        status = 'pass'
    if escalate_on_critical and status == 'pass':
        for dim_data in scores.values():
            for f in dim_data.get('findings', []):
                if isinstance(f, dict) and f.get('severity') == 'critical':
                    status = 'warning'
                    break
            if status == 'warning':
                break
    return total, possible_max, threshold, flags, status


# ── Subcommand: finalize ──────────────────────────────────────────────────────

def cmd_finalize(min_dim, pass_rate, escalate_on_critical=False):
    """
    Inject total/possible_max/threshold/flags/status into a Stage2 result JSON.
    Reads JSON from stdin, outputs enriched JSON to stdout.
    Used by score-detect-std.sh to eliminate the duplicated inline Python block.
    """
    d = json.loads(sys.stdin.read())
    scores = d.get('scores', {})
    total, possible_max, threshold, flags, status = _finalize_scores(
        scores, min_dim, pass_rate, escalate_on_critical
    )
    d['total']        = total
    d['possible_max'] = possible_max
    d['threshold']    = threshold
    d['flags']        = flags
    d['status']       = status
    print(json.dumps(d, ensure_ascii=False, indent=2))


# ── Subcommand: merge ────────────────────────────────────────────────────────

def cmd_merge(runs_dir, ensemble_top, min_dim, pass_rate, escalate_on_critical):
    """
    Ensemble merge for single-stage score.sh: take min score per dimension,
    union-dedup findings (same Jaccard logic), escalate on critical.
    """
    run_files = sorted(glob.glob(f'{runs_dir}/run_*.json'))
    if not run_files:
        sys.stderr.write(f'[score-common] 错误：cmd_merge: runs_dir 中没有找到 run_*.json 文件: {runs_dir}\n')
        sys.exit(2)
    runs = [json.load(open(f)) for f in run_files]

    per_run_scores = [{} for _ in runs]
    for i, run in enumerate(runs):
        for dim in DIMS:
            if dim in run.get('scores', {}):
                per_run_scores[i][dim] = run['scores'][dim]['score']

    merged_scores = {}
    for dim in DIMS:
        dim_scores = []
        all_findings = []
        for run in runs:
            sc = run.get('scores', {})
            if dim in sc:
                dim_scores.append(sc[dim]['score'])
                for f in sc[dim].get('findings', []):
                    if isinstance(f, dict):
                        all_findings.append(f)

        if not dim_scores:
            merged_scores[dim] = {'score': None, 'reason': '本次改动不涉及，N/A', 'findings': []}
            continue

        min_score = min(dim_scores)
        deduped = dedup_findings(all_findings)
        deduped.sort(key=lambda x: SEV_ORDER.get(x.get('severity', 'minor'), 2))

        worst_runs = [r for r in runs if dim in r.get('scores', {}) and r['scores'][dim]['score'] == min_score]
        primary_reason = worst_runs[0]['scores'][dim].get('reason', '') if worst_runs else ''

        merged_scores[dim] = {'score': min_score, 'reason': primary_reason, 'findings': deduped}

    total, possible_max, threshold, flags, status = _finalize_scores(
        merged_scores, min_dim, pass_rate, escalate_on_critical
    )

    worst_total = min(runs, key=lambda r: r.get('total', 0))
    summary = worst_total.get('summary', '')

    all_notes = []
    for run in runs:
        notes = run.get('non_diff_notes') or ''
        lines = notes if isinstance(notes, list) else str(notes).split('\n')
        for line in lines:
            line = str(line).strip()
            if line and line not in all_notes:
                all_notes.append(line)

    result = {
        'scores':         merged_scores,
        'total':          total,
        'possible_max':   possible_max,
        'threshold':      threshold,
        'flags':          flags,
        'status':         status,
        'summary':        summary,
        'non_diff_notes': '\n'.join(all_notes[:3]),
        'ensemble':       {'runs': len(runs), 'per_run_scores': per_run_scores},
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))


# ── Subcommand: render ───────────────────────────────────────────────────────

def cmd_render(max_findings, min_dim):
    """
    Print human-readable report from result JSON on stdin.
    Outputs to stdout (caller redirects to stderr as needed).
    """
    d = json.loads(sys.stdin.read())
    scores = d.get('scores', {})

    print('评分明细：')
    for dim, label in DIM_LABELS.items():
        if dim not in scores:
            continue
        s = scores[dim].get('score')
        reason = scores[dim].get('reason', '')
        if s is None:
            print(f'  ➖ {label} N/A  {reason}')
            continue
        icon = ICONS.get(s, '?')
        print(f'  {icon} {label} {s}/5  {reason}')
        if s < 4:
            findings = scores[dim].get('findings', [])
            shown  = findings[:max_findings] if max_findings is not None else findings
            hidden = len(findings) - len(shown)
            for f in shown:
                if not isinstance(f, dict):
                    continue
                sev      = f.get('severity', '')
                sym      = f.get('symbol', '')
                desc     = f.get('desc', '')
                sev_icon = SEV_ICON.get(sev, '·')
                sym_str  = f'({sym}) ' if sym else ''
                print(f'       {sev_icon} {sym_str}{desc}')
            if hidden > 0:
                print(f'       … 另有 {hidden} 条较低严重度，完整见 JSON')

    print()
    summary = d.get('summary', '')
    if summary:
        print('结论：')
        print(f'  {summary}')
        print()

    flags = d.get('flags', [])
    if flags:
        dim_names = {
            'architecture': '架构契合度', 'correctness': '正确性/逻辑',
            'naming': '命名规范', 'boundary': '边界条件',
            'duplication': '重复逻辑', 'testing': '测试覆盖',
        }
        flag_labels = [dim_names.get(f, f) for f in flags]
        print(f'⚠️  Flag 维度（<{min_dim}分）：{" | ".join(flag_labels)}')
        print()

    non_diff = (d.get('non_diff_notes') or '').strip()
    if isinstance(non_diff, str) and non_diff:
        print('⚠️  非本次改动，仅供参考：')
        for line in non_diff.split('\n'):
            if line.strip():
                print(f'   · {line.strip()}')


# ── CLI entry point ───────────────────────────────────────────────────────────

if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.stderr.write(f'Usage: {sys.argv[0]} <dedup|merge|render> [args...]\n')
        sys.exit(2)

    cmd = sys.argv[1]

    if cmd == 'dedup':
        if len(sys.argv) < 3:
            sys.stderr.write('Usage: score-common.py dedup <runs_dir>\n')
            sys.exit(2)
        cmd_dedup(sys.argv[2])

    elif cmd == 'merge':
        if len(sys.argv) < 7:
            sys.stderr.write('Usage: score-common.py merge <runs_dir> <top> <min_dim> <pass_rate> <escalate>\n')
            sys.exit(2)
        cmd_merge(
            runs_dir=sys.argv[2],
            ensemble_top=int(sys.argv[3]),
            min_dim=int(sys.argv[4]),
            pass_rate=float(sys.argv[5]),
            escalate_on_critical=(sys.argv[6] == 'true'),
        )

    elif cmd == 'finalize':
        min_dim = 2
        pass_rate = 0.7
        escalate = False
        i = 2
        while i < len(sys.argv):
            if sys.argv[i] == '--min-dim' and i + 1 < len(sys.argv):
                min_dim = int(sys.argv[i + 1]); i += 2
            elif sys.argv[i] == '--pass-rate' and i + 1 < len(sys.argv):
                pass_rate = float(sys.argv[i + 1]); i += 2
            elif sys.argv[i] == '--escalate-on-critical':
                escalate = True; i += 1
            else:
                i += 1
        cmd_finalize(min_dim=min_dim, pass_rate=pass_rate, escalate_on_critical=escalate)

    elif cmd == 'render':
        max_findings = None
        min_dim = 2
        i = 2
        while i < len(sys.argv):
            if sys.argv[i] == '--max-findings' and i + 1 < len(sys.argv):
                max_findings = int(sys.argv[i + 1])
                i += 2
            elif sys.argv[i] == '--min-dim' and i + 1 < len(sys.argv):
                min_dim = int(sys.argv[i + 1])
                i += 2
            else:
                i += 1
        cmd_render(max_findings=max_findings, min_dim=min_dim)

    else:
        sys.stderr.write(f'Unknown subcommand: {cmd}\n')
        sys.exit(2)
