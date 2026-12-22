#!/usr/bin/env bash
# Verify concurrent bootstraps fail before touching run state.

set -euo pipefail

DOTFILES_DIR=""
if [[ $# -gt 0 ]]; then
  DOTFILES_DIR="$1"
fi
if [[ -z "$DOTFILES_DIR" ]]; then
  DOTFILES_DIR="$(cd "$(dirname "$0")/.." && pwd)"
fi
INSTALL="$DOTFILES_DIR/scripts/install.sh"
TEST_HOME="$(mktemp -d)"
STATE_ROOT="$TEST_HOME/.local/state/dotfiles"
trap 'rm -rf "$TEST_HOME"' EXIT

mkdir -p "$STATE_ROOT"
exec 9>"$STATE_ROOT/bootstrap.lock"
flock -n 9

set +e
output="$(
  HOME="$TEST_HOME" \
    DOTFILES_STATE_DIR="$STATE_ROOT" \
    DOTFILES_COLOR=never \
    DOTFILES_LOG=0 \
    "$INSTALL" --source "$DOTFILES_DIR" --profile minimal --yes --no-doctor 2>&1
)"
status=$?
set -e

[[ "$status" -ne 0 ]] || {
  printf 'concurrent bootstrap unexpectedly succeeded\n%s\n' "$output" >&2
  exit 1
}
grep -Fq 'Another dotfiles bootstrap is already running' <<<"$output"
[[ ! -e "$STATE_ROOT/runs" ]]
[[ "$(stat -c '%a' "$STATE_ROOT/bootstrap.lock")" == 600 ]]

set +e
wait_output="$(
  HOME="$TEST_HOME" \
    DOTFILES_STATE_DIR="$STATE_ROOT" \
    DOTFILES_COLOR=never \
    DOTFILES_LOG=0 \
    "$INSTALL" --source "$DOTFILES_DIR" --profile minimal --yes --no-doctor --lock-timeout 1 2>&1
)"
wait_status=$?
set -e
[[ "$wait_status" -ne 0 ]]
grep -Fq 'Timed out after 1s waiting' <<<"$wait_output"

set +e
invalid_output="$(
  HOME="$TEST_HOME" \
    DOTFILES_STATE_DIR="$TEST_HOME/invalid-state" \
    "$INSTALL" --profile minimal --lock-timeout invalid --print-plan 2>&1
)"
invalid_status=$?
set -e
[[ "$invalid_status" -eq 2 ]]
grep -Fq 'Invalid lock timeout' <<<"$invalid_output"

# A logged run creates tee/sed processes. Verify those descendants do not keep
# the bootstrap lock held after either a successful or failed run.
exec 9>&-

assert_no_lock_ipc() {
  local state_root="$1"
  if compgen -G "$state_root/.bootstrap-lock-ready-*" >/dev/null ||
    compgen -G "$state_root/.bootstrap-lock-error-*" >/dev/null ||
    compgen -G "$state_root/.bootstrap-lock-release-*" >/dev/null; then
    printf 'bootstrap lock helper artifacts remain in %s\n' "$state_root" >&2
    return 1
  fi
}

lifecycle_home="$TEST_HOME/lifecycle-home"
lifecycle_state="$TEST_HOME/lifecycle-state"
lifecycle_bin="$TEST_HOME/lifecycle-bin"
lifecycle_source="$TEST_HOME/lifecycle source"
mkdir -p "$lifecycle_home" "$lifecycle_state" "$lifecycle_bin" \
  "$lifecycle_source/.chezmoiscripts" "$lifecycle_source/scripts"
cat >"$lifecycle_bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -v ]] && exit 0
exec "$@"
EOF
printf '#!/bin/sh\nexit 0\n' >"$lifecycle_bin/apt-get"
chmod 755 "$lifecycle_bin/sudo" "$lifecycle_bin/apt-get"
mkdir -p "$lifecycle_source/scripts/lib"
cp "$DOTFILES_DIR/scripts/lib/state-lock.sh" "$DOTFILES_DIR/scripts/lib/redact.sh" "$lifecycle_source/scripts/lib/"
cp -a "$DOTFILES_DIR/.chezmoiscripts/." "$lifecycle_source/.chezmoiscripts/"
cp -a "$DOTFILES_DIR/profiles" "$lifecycle_source/"
cp "$DOTFILES_DIR/.chezmoi.yaml.tmpl" "$lifecycle_source/.chezmoi.yaml.tmpl"
cp "$DOTFILES_DIR/scripts/environment.sh" "$lifecycle_source/scripts/environment.sh"
cp "$DOTFILES_DIR/scripts/conflicts.sh" "$lifecycle_source/scripts/conflicts.sh"
cp "$DOTFILES_DIR/scripts/backup.sh" "$lifecycle_source/scripts/backup.sh"
cp "$DOTFILES_DIR/scripts/chezmoi-network.sh" "$lifecycle_source/scripts/chezmoi-network.sh"
cp "$DOTFILES_DIR/scripts/run-plan.py" "$DOTFILES_DIR/scripts/section-state.py" "$DOTFILES_DIR/scripts/sections.json" \
  "$DOTFILES_DIR/scripts/section-registry.py" "$DOTFILES_DIR/scripts/install-policy.py" \
  "$DOTFILES_DIR/scripts/catalog.py" "$lifecycle_source/scripts/"
cp -a "$DOTFILES_DIR/scripts/dotfiles" "$lifecycle_source/scripts/"
cp "$DOTFILES_DIR/packages.yaml" "$DOTFILES_DIR/packages.meta.yaml" "$lifecycle_source/"
printf '%s\n' 'bootstrap lock lifecycle fixture' >"$lifecycle_source/dot_bootstrap-lock-fixture"
printf '%s\n' '#!/usr/bin/env bash' \
  'printf "lock lifecycle section executed\\n"' \
  >"$lifecycle_source/.chezmoiscripts/run_once_before_00-detect-environment.sh.tmpl"
chmod 755 "$lifecycle_source/.chezmoiscripts/run_once_before_00-detect-environment.sh.tmpl"
lifecycle_path="$lifecycle_bin:$lifecycle_home/.local/bin:$PATH"

for pass in 1 2; do
  set +e
  lifecycle_output="$(
    PATH="$lifecycle_path" \
      HOME="$lifecycle_home" \
      DOTFILES_STATE_DIR="$lifecycle_state" \
      DOTFILES_COLOR=never \
      DOTFILES_LOG=1 \
      DOTFILES_CONFLICT_POLICY=skip \
      DOTFILES_LOG_FILE="$lifecycle_home/bootstrap-pass-$pass.log" \
      "$INSTALL" --source "$lifecycle_source" --sections detect --yes --no-doctor 2>&1
  )"
  lifecycle_status=$?
  set -e
  [[ "$lifecycle_status" -eq 0 ]] || {
    printf 'logged bootstrap pass %s failed (exit %s)\n%s\n' \
      "$pass" "$lifecycle_status" "$lifecycle_output" >&2
    exit 1
  }
  grep -Fq 'Bootstrap Complete' <<<"$lifecycle_output"
  [[ -s "$lifecycle_home/bootstrap-pass-$pass.log" ]]
  grep -Fq 'Text log:' <<<"$lifecycle_output"
  [[ "$(tail -1 <<<"$lifecycle_output")" == *'Event log:'* ]]
  jq -e '.interactive_wait_ms >= 0 and .execution_ms >= 0 and (.interactive_wait_ms + .execution_ms == .duration_ms) and (.event_log | length > 0)' \
    "$lifecycle_state/runs"/*/summary.json >/dev/null
  assert_no_lock_ipc "$lifecycle_state"
done

failure_home="$lifecycle_home"
failure_state="$lifecycle_state"

set +e
failure_output="$(
  PATH="$lifecycle_path" \
    HOME="$failure_home" \
    DOTFILES_STATE_DIR="$failure_state" \
    DOTFILES_COLOR=never \
    DOTFILES_LOG=1 \
    DOTFILES_CONFLICT_POLICY=skip \
    DOTFILES_LOG_FILE="$failure_home/bootstrap-failed.log" \
    DOTFILES_FAIL_AT=section-detect:before \
    "$INSTALL" --source "$lifecycle_source" --sections detect --yes --no-doctor 2>&1
)"
failure_status=$?
set -e
[[ "$failure_status" -eq 97 ]] || {
  printf 'injected bootstrap failure returned %s\n%s\n' \
    "$failure_status" "$failure_output" >&2
  exit 1
}
grep -Fq 'Injected failure before section-detect' <<<"$failure_output"
assert_no_lock_ipc "$failure_state"
failed_run_id="$(<"$failure_state/runs/latest")"
[[ -f "$failure_state/runs/$failed_run_id/plan.json" ]]
versions="$failure_state/runs/$failed_run_id/versions.json"
cp "$versions" "$versions.original"
printf ' ' >>"$versions"
if damaged_output="$(PATH="$lifecycle_path" HOME="$failure_home" DOTFILES_STATE_DIR="$failure_state" \
  DOTFILES_LOG=0 "$INSTALL" --resume="$failed_run_id" --yes 2>&1)"; then
  printf 'resume accepted a modified version plan\n' >&2
  exit 1
fi
grep -Fq 'version plan does not match the run' <<<"$damaged_output"
[[ ! -f "$failure_state/runs/$failed_run_id/checkpoints/section-detect.done" ]]
mv "$versions.original" "$versions"

set +e
recovery_output="$(
  PATH="$lifecycle_path" \
    HOME="$failure_home" \
    DOTFILES_STATE_DIR="$failure_state" \
    DOTFILES_COLOR=never \
    DOTFILES_LOG=1 \
    DOTFILES_CONFLICT_POLICY=skip \
    DOTFILES_LOG_FILE="$failure_home/bootstrap-recovered.log" \
    "$INSTALL" --resume="$failed_run_id" --yes 2>&1
)"
recovery_status=$?
set -e
[[ "$recovery_status" -eq 0 ]] || {
  printf 'bootstrap recovery failed (exit %s)\n%s\n' \
    "$recovery_status" "$recovery_output" >&2
  exit 1
}
grep -Fq 'Bootstrap Complete' <<<"$recovery_output"
grep -Fq 'apply already completed' <<<"$recovery_output"
[[ "$(find "$failure_state/runs/$failed_run_id/attempts" -name '*.json' | wc -l)" -eq 3 ]]
jq -e '.status == "success"' "$failure_state/runs/$failed_run_id/summary.json" >/dev/null
assert_no_lock_ipc "$failure_state"

printf 'changed input\n' >>"$lifecycle_source/dot_bootstrap-lock-fixture"
if changed_output="$(PATH="$lifecycle_path" HOME="$failure_home" DOTFILES_STATE_DIR="$failure_state" \
  DOTFILES_LOG=0 "$INSTALL" --resume="$failed_run_id" --yes 2>&1)"; then
  printf 'resume accepted changed source\n' >&2
  exit 1
fi
grep -Fq 'Resume inputs changed' <<<"$changed_output"
[[ "$(find "$failure_state/runs/$failed_run_id/attempts" -name '*.json' | wc -l)" -eq 4 ]]

# A completed doctor checkpoint must not suppress fresh health validation.
cp "$DOTFILES_DIR/scripts/backup.sh" "$lifecycle_source/scripts/backup.sh"
printf '%s\n' '#!/usr/bin/env bash' 'printf "checked\n" >>"$HOME/doctor-calls"' \
  >"$lifecycle_source/scripts/doctor.sh"
chmod +x "$lifecycle_source/scripts/doctor.sh"
mkdir -p "$failure_home/.local/bin"
for helper in dot dot-privacy; do
  printf '#!/bin/sh\nexit 0\n' >"$failure_home/.local/bin/$helper"
  chmod +x "$failure_home/.local/bin/$helper"
done
set +e
doctor_output="$(PATH="$lifecycle_path" HOME="$failure_home" DOTFILES_STATE_DIR="$failure_state" \
  DOTFILES_LOG=0 DOTFILES_FAIL_AT=doctor:after \
  "$INSTALL" --source "$lifecycle_source" --sections detect --yes 2>&1)"
doctor_status=$?
set -e
[[ "$doctor_status" -eq 98 ]] || {
  printf '%s\n' "$doctor_output"
  exit 1
}
doctor_run="$(<"$failure_state/runs/latest")"
[[ ! -e "$failure_state/package-sections/detect.sha256" ]]
backup_id="$(<"$failure_state/runs/$doctor_run/backup-id")"
[[ -n "$backup_id" && -f "$failure_state/runs/$doctor_run/checkpoints/doctor.done" ]]
PATH="$lifecycle_path" HOME="$failure_home" DOTFILES_STATE_DIR="$failure_state" DOTFILES_LOG=0 \
  "$INSTALL" --resume="$doctor_run" --yes >"$failure_home/doctor-resume.log" 2>&1 || {
  cat "$failure_home/doctor-resume.log"
  exit 1
}
[[ "$(wc -l <"$failure_home/doctor-calls")" -eq 2 ]]
[[ -s "$failure_state/package-sections/detect.sha256" ]]
jq -e --arg backup "$backup_id" '.status == "success" and .backup_id == $backup' \
  "$failure_state/runs/$doctor_run/summary.json" >/dev/null
[[ "$(find "$failure_state/runs/$doctor_run/attempts" -name '*.json' | wc -l)" -eq 2 ]]

# Drift during an otherwise accepted run must not publish a new baseline.
baseline="$failure_state/package-sections/detect.sha256"
before="$(stat -c %i "$baseline")"
printf '# changed during run\n' >>"$lifecycle_source/scripts/environment.sh"
if /usr/bin/python3 "$lifecycle_source/scripts/section-state.py" --source "$lifecycle_source" \
  --state "$failure_state" --run-dir "$failure_state/runs/$doctor_run" accept >"$failure_home/stale" 2>&1; then
  printf 'accepted an altered source checkout\n' >&2
  exit 1
fi
grep -Fq 'Source changed' "$failure_home/stale"
[[ "$(stat -c %i "$baseline")" == "$before" ]]

# Early failures before plan.json resume cleanly without duplicate plan preparation.
early_home="$TEST_HOME/early-home"
early_state="$TEST_HOME/early-state"
early_bin="$TEST_HOME/early-bin"
early_source="$TEST_HOME/early-source"
mkdir -p "$early_home" "$early_state" "$early_bin"
cp -a "$lifecycle_source/." "$early_source/"
cat >"$early_bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == -v ]] && exit 0
exec "$@"
EOF
printf '#!/bin/sh\nexit 0\n' >"$early_bin/apt-get"
chmod 755 "$early_bin/sudo" "$early_bin/apt-get"
cat >"$early_source/scripts/run-plan.py" <<'EOF'
#!/usr/bin/env python3
import os
import sys

log_path = os.environ.get("RUN_PLAN_CALLS")
if log_path and len(sys.argv) > 1 and sys.argv[1] == "prepare":
    with open(log_path, "a", encoding="utf-8") as handle:
        handle.write(" ".join(sys.argv[1:]) + "\n")
exec_path = os.environ["REAL_RUN_PLAN"]
os.execv(sys.executable, [sys.executable, exec_path, *sys.argv[1:]])
EOF
chmod 755 "$early_source/scripts/run-plan.py"
export REAL_RUN_PLAN="$DOTFILES_DIR/scripts/run-plan.py"

export RUN_PLAN_CALLS="$TEST_HOME/run-plan-fresh.calls"
: >"$RUN_PLAN_CALLS"
PATH="$early_bin:$early_home/.local/bin:$PATH" \
  HOME="$early_home" DOTFILES_STATE_DIR="$early_state" \
  DOTFILES_COLOR=never DOTFILES_LOG=0 DOTFILES_CONFLICT_POLICY=skip \
  "$INSTALL" --source "$early_source" --sections detect --yes --no-doctor >/dev/null
[[ "$(wc -l <"$RUN_PLAN_CALLS")" -eq 1 ]]

for early_stage in prerequisites source; do
  rm -rf "$early_state"
  mkdir -p "$early_state"
  export RUN_PLAN_CALLS="$TEST_HOME/run-plan-$early_stage.calls"
  : >"$RUN_PLAN_CALLS"
  set +e
  early_fail_out="$(
    PATH="$early_bin:$early_home/.local/bin:$PATH" \
      HOME="$early_home" DOTFILES_STATE_DIR="$early_state" \
      DOTFILES_COLOR=never DOTFILES_LOG=0 DOTFILES_CONFLICT_POLICY=skip \
      DOTFILES_FAIL_AT="$early_stage:before" \
      "$INSTALL" --source "$early_source" --sections detect --yes --no-doctor 2>&1
  )"
  early_fail_status=$?
  set -e
  [[ "$early_fail_status" -eq 97 ]] || {
    printf 'Expected 97 at %s:before, got %s\n%s\n' "$early_stage" "$early_fail_status" "$early_fail_out" >&2
    exit 1
  }
  early_run_id="$(<"$early_state/runs/latest")"
  [[ ! -f "$early_state/runs/$early_run_id/plan.json" ]]

  early_resume_out="$(
    PATH="$early_bin:$early_home/.local/bin:$PATH" \
      HOME="$early_home" DOTFILES_STATE_DIR="$early_state" \
      DOTFILES_COLOR=never DOTFILES_LOG=0 \
      "$INSTALL" --resume="$early_run_id" --yes 2>&1
  )"
  if [[ "$early_stage" == source ]]; then
    grep -Fq 'prerequisites already completed' <<<"$early_resume_out"
  fi
  grep -Fq 'Bootstrap Complete' <<<"$early_resume_out"
  jq -e '.status == "success"' "$early_state/runs/$early_run_id/summary.json" >/dev/null
  [[ "$(stat -c '%a' "$early_state/runs/$early_run_id/plan.json")" == 600 ]]
  [[ "$(wc -l <"$RUN_PLAN_CALLS")" -eq 1 ]]
  [[ ! -f "$early_state/runs/latest" ]]
done

# require_sudo keepalive must close FD 8 and preserve existing EXIT traps and exit codes.
sudo_test="$TEST_HOME/sudo-keepalive"
mkdir -p "$sudo_test"
mkfifo "$sudo_test/fifo"
timeout 3 cat "$sudo_test/fifo" >"$sudo_test/fifo-out" &
cat_pid=$!
set +e
bash -c '
  set -euo pipefail
  exec 8>"$1/fifo"
  trap "printf \"user-exit:%s\\n\" \"\$?\" >\"$1/exit-seen\"" EXIT
  source "$2/scripts/lib.sh"
  sudo() { return 0; }
  require_sudo
  printf "%s\n" "$_SUDO_KEEPALIVE_PID" >"$1/keepalive.pid"
  exit 19
' _ "$sudo_test" "$DOTFILES_DIR"
sudo_status=$?
set -e
[[ "$sudo_status" -eq 19 ]]
wait "$cat_pid"
[[ "$(cat "$sudo_test/exit-seen")" == user-exit:19 ]]
keepalive_pid="$(cat "$sudo_test/keepalive.pid")"
[[ -n "$keepalive_pid" ]]
if kill -0 "$keepalive_pid" 2>/dev/null; then
  printf 'sudo keepalive PID %s survived script exit\n' "$keepalive_pid" >&2
  exit 1
fi

printf 'Bootstrap lock test passed\n'
