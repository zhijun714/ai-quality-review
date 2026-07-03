# Changelog

All notable changes to ai-quality-review will be documented here.

## [0.1.0] — 2026-07-03

### Added
- Initial open-source release
- Two-stage detect-then-standardize pipeline (`score-detect-std.sh`)
- Light-mode single-pass ensemble scoring (`score.sh`)
- Engine/standards separation: rule files come from user config, not hardcoded paths
- `--pass-rate` flag (0.0–1.0) replaces previous `min_total` integer
- Ensemble union-dedup with Jaccard ≥ 0.85 threshold
- Auto N/A for dimensions with no standards file provided
- Stage2 diff filtering: only hunks for files with Stage1 findings
- `install.sh` for global CLI installation
- JSON schema for config validation
- Example config: `generic.config.json`
- CI workflow running T1–T6 fixture tests

### Bug Fixes
- Stage2 silent failure: `mktemp` for stderr capture + `|| true` prevents `set -e` from swallowing claude CLI errors
- Large PR Stage2 input: filter diff to only hunks for files mentioned in Stage1 findings
