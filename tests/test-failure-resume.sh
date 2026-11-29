#!/usr/bin/env bash
# Inject a stage failure and prove checkpoint-based resume skips completed work.

set -euo pipefail

DOTFILES_DIR="${1:-/dotfiles}"
ARTIFACT_ROOT="${DOTFILES_ARTIFACT_DIR:-/artifacts}"
ARTIFACT_DIR="$ARTIFACT_ROOT/failure-resume"
if ! mkdir -p "$ARTIFACT_DIR" 2>/dev/null; then
  ARTIFACT_ROOT="${TMPDIR:-/tmp}/dotfiles-artifacts"
  ARTIFACT_DIR="$ARTIFACT_ROOT/failure-resume"
  mkdir -p "$ARTIFACT_DIR"
fi
STATE_ROOT="$HOME/.local/state/dotfiles"
mkdir -p "$STATE_ROOT"
chmod 755 "$STATE_ROOT"

set +e
DOTFILES_FAIL_AT=source:after \
  DOTFILES_LOG_FILE="$ARTIFACT_DIR/failed.log" \
  "$DOTFILES_DIR/scripts/install.sh" \
  --source "$DOTFILES_DIR" --profile minimal --yes --no-doctor \
  >"$ARTIFACT_DIR/failed-console.log" 2>&1
status=$?
set -e
[[ "$status" -eq 98 ]] || {
  printf 'Expected injected exit 98, got %s\n' "$status" >&2
  exit 1
}
[[ "$(stat -c '%a' "$STATE_ROOT")" == 700 ]] || {
  printf 'State root permissions were not repaired before resume\n' >&2
  exit 1
}

run_id="$(<"$STATE_ROOT/runs/latest")"
[[ -f "$STATE_ROOT/runs/$run_id/checkpoints/prerequisites.done" ]]
[[ -f "$STATE_ROOT/runs/$run_id/checkpoints/source.done" ]]
[[ ! -f "$STATE_ROOT/runs/$run_id/checkpoints/apply.done" ]]
[[ -f "$STATE_ROOT/runs/$run_id/plan.json" ]]

DOTFILES_LOG_FILE="$ARTIFACT_DIR/resumed.log" \
  "$DOTFILES_DIR/scripts/install.sh" --resume="$run_id" --yes --no-doctor \
  >"$ARTIFACT_DIR/resumed-console.log" 2>&1

grep -Fq 'prerequisites already completed' "$ARTIFACT_DIR/resumed-console.log"
grep -Fq 'source already completed' "$ARTIFACT_DIR/resumed-console.log"
jq -e '.status == "success"' "$STATE_ROOT/runs/$run_id/summary.json" >/dev/null
[[ "$(find "$STATE_ROOT/runs/$run_id/attempts" -name '*.json' | wc -l)" -eq 2 ]]
[[ "$(stat -c '%a' "$STATE_ROOT/runs/$run_id/plan.json")" == 600 ]]
[[ ! -f "$STATE_ROOT/runs/latest" ]]
cp "$STATE_ROOT/runs/$run_id/summary.json" "$ARTIFACT_DIR/summary.json"
cp -a "$STATE_ROOT/runs/$run_id/checkpoints" "$ARTIFACT_DIR/checkpoints"
chmod -R u=rwX,go=rX "$ARTIFACT_DIR"

# Also verify an early failure before plan.json (source:before) resumes cleanly.
set +e
DOTFILES_FAIL_AT=source:before \
  DOTFILES_LOG_FILE="$ARTIFACT_DIR/early-failed.log" \
  "$DOTFILES_DIR/scripts/install.sh" \
  --source "$DOTFILES_DIR" --profile minimal --yes --no-doctor \
  >"$ARTIFACT_DIR/early-failed-console.log" 2>&1
early_status=$?
set -e
[[ "$early_status" -eq 97 ]] || {
  printf 'Expected injected exit 97 at source:before, got %s\n' "$early_status" >&2
  exit 1
}
early_run_id="$(<"$STATE_ROOT/runs/latest")"
[[ ! -f "$STATE_ROOT/runs/$early_run_id/plan.json" ]]

DOTFILES_LOG_FILE="$ARTIFACT_DIR/early-resumed.log" \
  "$DOTFILES_DIR/scripts/install.sh" --resume="$early_run_id" --yes \
  >"$ARTIFACT_DIR/early-resumed-console.log" 2>&1

grep -Fq 'prerequisites already completed' "$ARTIFACT_DIR/early-resumed-console.log"
jq -e '.status == "success"' "$STATE_ROOT/runs/$early_run_id/summary.json" >/dev/null
[[ "$(stat -c '%a' "$STATE_ROOT/runs/$early_run_id/plan.json")" == 600 ]]
[[ ! -f "$STATE_ROOT/runs/latest" ]]
chmod -R u=rwX,go=rX "$ARTIFACT_DIR"

printf 'Failure/resume test passed: %s\n' "$run_id"
