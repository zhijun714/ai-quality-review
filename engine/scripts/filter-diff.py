#!/usr/bin/env python3
"""
filter-diff.py — extract only diff hunks for files mentioned in Stage1 findings

Usage:
  python3 filter-diff.py --stage1 <stage1.json> --diff <full.diff> [--output <out.diff>]

Purpose (Bug ② fix):
  Stage2 gets the full diff even for large PRs (hundreds of files).
  This script filters the diff to only include hunks for files
  that appear in Stage1 findings, reducing Stage2 prompt size by 70-80%
  for large PRs while preserving all evidence Stage2 needs.
"""

import sys
import json
import argparse
import re


def extract_files_from_stage1(stage1_json_path):
    """Return set of file path keywords from Stage1 findings for diff block matching."""
    with open(stage1_json_path) as f:
        findings = json.load(f)

    keywords = set()  # May be full paths OR CamelCase class names for substring matching
    for finding in findings:
        symbol = finding.get('symbol', '')
        evidence = finding.get('evidence', '')

        # Direct file path in symbol (e.g. "src/utils/helper.ts") — no spaces allowed in real paths
        if re.match(r'^[\w./\-]+\.(ts|tsx|js|py|go)$', symbol):
            keywords.add(symbol)
        else:
            # Symbol like "SagaRouter.assertAdmin" or "services.SagaRouter.retry"
            # Extract ALL CamelCase segments from every dot/space/slash token
            for part in re.split(r'[\s/]+', symbol):
                for segment in part.split('.'):
                    segment = segment.strip()
                    # Require len >= 6 to avoid broad false positives (e.g. "Item", "Auth")
                    if len(segment) >= 6 and segment[0].isupper():
                        keywords.add(segment)

        # Extract file paths from evidence diff headers (+++ b/path)
        for line in evidence.split('\n'):
            m = re.match(r'^[+-]{3}\s+[ab]/(.+)$', line.strip())
            if m:
                keywords.add(m.group(1))

    return keywords


def extract_files_from_diff_header(diff_content):
    """Parse diff and return list of (filename, start_line, end_line) for each file block."""
    blocks = []
    lines = diff_content.split('\n')
    current_file = None
    current_start = 0

    for i, line in enumerate(lines):
        # Git diff file header: "diff --git a/foo.ts b/foo.ts"
        m = re.match(r'^diff --git a/(.+) b/(.+)$', line)
        if m:
            if current_file is not None:
                blocks.append((current_file, current_start, i))
            current_file = m.group(2)
            current_start = i

    if current_file is not None:
        blocks.append((current_file, current_start, len(lines)))

    return blocks, lines


def filter_diff(stage1_path, diff_path, output_path=None):
    """Filter diff to only include file blocks for files in Stage1 findings."""
    target_files = extract_files_from_stage1(stage1_path)

    with open(diff_path) as f:
        diff_content = f.read()

    blocks, lines = extract_files_from_diff_header(diff_content)

    if not blocks:
        # No recognizable diff blocks — return as-is
        result = diff_content
    else:
        # If we have no target files, include everything (safety fallback)
        if not target_files:
            result = diff_content
        else:
            filtered_lines = []
            included_count = 0
            total_count = len(blocks)

            for (filename, start, end) in blocks:
                basename = filename.split('/')[-1]
                # Check if this file matches any keyword:
                # exact path match, path-suffix match, or CamelCase class keyword in basename
                include = any(
                    filename == t
                    or filename.endswith('/' + t)
                    or t.endswith('/' + filename)
                    or (t[0].isupper() and len(t) >= 6 and t in basename)
                    for t in target_files
                )
                if include:
                    filtered_lines.extend(lines[start:end])
                    included_count += 1

            if included_count == 0:
                # No matches at all — fall back to full diff with a warning
                sys.stderr.write(
                    f'[filter-diff] ⚠️  Stage1 keywords ({len(target_files)}) '
                    f'matched 0/{total_count} diff blocks — using full diff\n'
                )
                result = diff_content
            else:
                sys.stderr.write(
                    f'[filter-diff] Filtered diff: {included_count}/{total_count} file blocks '
                    f'(keywords: {sorted(target_files)[:5]}{"..." if len(target_files)>5 else ""})\n'
                )
                result = '\n'.join(filtered_lines)

    if output_path:
        with open(output_path, 'w') as f:
            f.write(result)
    else:
        sys.stdout.write(result)


def main():
    parser = argparse.ArgumentParser(description='Filter diff to Stage1 relevant files')
    parser.add_argument('--stage1', required=True, help='Stage1 JSON findings file')
    parser.add_argument('--diff', required=True, help='Full diff file')
    parser.add_argument('--output', help='Output file (default: stdout)')
    args = parser.parse_args()

    filter_diff(args.stage1, args.diff, args.output)


if __name__ == '__main__':
    main()
