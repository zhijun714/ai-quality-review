#!/usr/bin/env bash
# install.sh — install ai-quality-review globally
# Usage: ./install.sh [--prefix /usr/local]

set -euo pipefail

AIQR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="${1:-/usr/local}"
BIN_DIR="$PREFIX/bin"

echo "Installing ai-quality-review from: $AIQR_DIR"
echo "Install prefix: $PREFIX"
echo ""

# ── Check dependencies ────────────────────────────────────────────────────────
MISSING=()
for dep in bash python3 jq; do
  command -v "$dep" >/dev/null 2>&1 || MISSING+=("$dep")
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "Error: missing required dependencies: ${MISSING[*]}"
  echo "Install them and retry."
  exit 2
fi

if ! command -v claude >/dev/null 2>&1; then
  echo "Warning: claude CLI not found. ai-quality-review will not run live reviews without it."
  echo "         Install from: https://claude.ai/claude-code"
  echo ""
fi

# ── Make scripts executable ───────────────────────────────────────────────────
chmod +x "$AIQR_DIR/bin/ai-quality-review"
chmod +x "$AIQR_DIR/engine/scripts/score.sh"
chmod +x "$AIQR_DIR/engine/scripts/score-detect-std.sh"
chmod +x "$AIQR_DIR/engine/scripts/score-common.py"
chmod +x "$AIQR_DIR/engine/scripts/filter-diff.py"

# ── Create symlink ────────────────────────────────────────────────────────────
mkdir -p "$BIN_DIR"
TARGET="$BIN_DIR/ai-quality-review"

if [[ -L "$TARGET" ]]; then
  echo "Removing existing symlink: $TARGET"
  rm "$TARGET"
elif [[ -e "$TARGET" ]]; then
  echo "Error: $TARGET exists and is not a symlink. Remove it manually."
  exit 2
fi

ln -s "$AIQR_DIR/bin/ai-quality-review" "$TARGET"
echo "✅ Created: $TARGET → $AIQR_DIR/bin/ai-quality-review"

# ── Verify ────────────────────────────────────────────────────────────────────
echo ""
echo "Verifying installation..."
if "$TARGET" --help >/dev/null 2>&1; then
  echo "✅ ai-quality-review installed successfully"
else
  echo "⚠️  ai-quality-review --help returned non-zero. Check $AIQR_DIR/bin/ai-quality-review"
fi

echo ""
echo "Run 'ai-quality-review check-deps' to verify all dependencies."
echo "Run 'ai-quality-review review --help' for usage."
