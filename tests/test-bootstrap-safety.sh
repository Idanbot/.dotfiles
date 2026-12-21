#!/usr/bin/env bash
# Static safety contract for backup, conflict, logging, and resume behavior.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
FAILED=0
pass() { printf '  [PASS] %s\n' "$*"; }
fail() {
  printf '  [FAIL] %s\n' "$*"
  FAILED=1
}

INSTALL="$DOTFILES_DIR/scripts/install.sh"
BACKUP="$DOTFILES_DIR/scripts/backup.sh"

for expected in \
  'DOTFILES_CONFLICT_POLICY="${DOTFILES_CONFLICT_POLICY:-backup}"' \
  'DOTFILES_ROLLBACK_ON_ERROR' \
  'write_run_summary failure' \
  'Resume after fixing the cause' \
  'sed -u -E' \
  'chmod 700 "$STATE_ROOT"' \
  'chmod 600 "$LOG_FILE" "$EVENT_LOG"' \
  'acquire_bootstrap_lock' \
  'DOTFILES_LOCK_TIMEOUT' \
  'json_escape' \
  'RUN_STARTED_NANOS' \
  'bootstrap_elapsed_ms'; do
  grep -Fq "$expected" "$INSTALL" && pass "$expected" || fail "installer missing $expected"
done

if grep -Fq 'RUN_STARTED_EPOCH' "$INSTALL"; then
  fail "installer still references the removed RUN_STARTED_EPOCH timer"
else
  pass "installer uses one nanosecond-based elapsed timer"
fi

for expected in \
  'type=absent' \
  'sha256sum "$target"' \
  'preflight_restore' \
  'rmdir -- "$target"' \
  'chmod -R go-rwx' \
  'verify_backup_id' \
  'Backup verified:' \
  'scripts/backup.sh verify'; do
  grep -Fq "$expected" "$BACKUP" && pass "backup contract: $expected" || fail "backup missing $expected"
done

if grep -Eq 'age-keygen|APPLY_EXCLUDES.*encrypted|Age Identity Key Required' "$INSTALL"; then
  fail "public bootstrap still creates or requires an age identity"
else
  pass "bootstrap is explicitly secret-free"
fi

if grep -Fq '[[ -n "$CHEZMOI_STATUS_OUTPUT" ]] || return 0' "$INSTALL"; then
  fail "clean config status incorrectly skips chezmoi externals"
else
  pass "clean config status still converges checksum-pinned externals"
fi

# Unified log redaction across install.sh fallback, logging.sh, conflicts.sh, and e2e-report.sh.
awk '/^  # Standalone fallback mirroring scripts\/lib\/redact\.sh/ { f = 1; next } /^  \}$/ && f { print; exit } f { print }' \
  "$INSTALL" >"$temporary/install-redact.sh"
[[ -s "$temporary/install-redact.sh" ]]
redact_sample=$'\033[31mtoken=tok-secret-1\033[0m\napi_key = key-secret-2\npassword: pw-secret-3\nAuthorization: Bearer bear-secret-4\nauthorization=bearer bear-secret-5\nBearer bear-secret-6'
redact_lib_out="$(printf '%s\n' "$redact_sample" | bash -c 'source "$1/scripts/lib/redact.sh"; redact_sensitive_output --strip-ansi' _ "$DOTFILES_DIR")"
redact_install_out="$(printf '%s\n' "$redact_sample" | bash -c 'source "$1"; redact_sensitive_output --strip-ansi' _ "$temporary/install-redact.sh")"
[[ "$redact_lib_out" == "$redact_install_out" ]]
redact_mgr_out="$(printf '%s\n' "$redact_sample" | bash -c 'source "$1/scripts/environment.sh"; source "$1/scripts/lib/logging.sh"; redact_manager_output' _ "$DOTFILES_DIR")"
[[ "$redact_mgr_out" == "$redact_lib_out" ]]
for out in "$redact_lib_out" "$redact_mgr_out"; do
  ! grep -Eq 'tok-secret-1|key-secret-2|pw-secret-3|bear-secret-4|bear-secret-5|bear-secret-6' <<<"$out"
  grep -Fq 'token=[REDACTED]' <<<"$out"
  grep -Fq 'api_key = [REDACTED]' <<<"$out"
  grep -Fq 'password: [REDACTED]' <<<"$out"
  grep -Fq 'Authorization: Bearer [REDACTED]' <<<"$out"
  grep -Fq 'authorization=bearer [REDACTED]' <<<"$out"
  grep -Fq 'Bearer [REDACTED]' <<<"$out"
done
! grep -Fq $'\033' <<<"$redact_lib_out"

# Unified JSONL event schema: install.sh, logging.sh, and install-policy.py all use "section".
awk '/^json_escape\(\)/ { block = 1 } /^on_error\(\)/ { block = 0 } block' \
  "$INSTALL" >"$temporary/write-event.sh"
event_check="$temporary/unified-events.jsonl"
(
  # Used by the sourced write_event helper.
  # shellcheck disable=SC2034
  EVENT_LOG="$event_check"
  # shellcheck disable=SC2034
  DOTFILES_RUN_ID="run-fixture"
  # shellcheck disable=SC2034
  CURRENT_STAGE="stage-fixture"
  source "$temporary/install-redact.sh"
  source "$temporary/write-event.sh"
  write_event warn "$redact_sample"$'\n\001\033\037 token="fixture hidden"'
)
(
  export DOTFILES_EVENT_LOG="$event_check" DOTFILES_RUN_ID="run-fixture" DOTFILES_SECTION="lib-fixture"
  source "$DOTFILES_DIR/scripts/environment.sh"
  source "$DOTFILES_DIR/scripts/lib/logging.sh"
  emit_event info "$redact_sample"$'\n\001\033\037 token="fixture hidden"'
)
DOTFILES_EVENT_LOG="$event_check" DOTFILES_RUN_ID="run-fixture" python3 -c '
import importlib.util, json, sys
from pathlib import Path
root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
spec = importlib.util.spec_from_file_location("install_policy", root / "scripts/install-policy.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.say("INFO", "TOKEN=tok-secret-1 password=\"fixture hidden\" \n\x01\x1b\x1f Authorization: Bearer bear-secret-5", section="policy-fixture")
' "$DOTFILES_DIR" >/dev/null
python3 - "$event_check" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8")]
assert len(rows) == 3, rows
for row in rows:
    assert "\x01\x1b\x1f" in row["message"]
    assert "[REDACTED]" in row["message"]
    assert "secret-" not in row["message"] and "hidden" not in row["message"]
assert [r["section"] for r in rows] == ["stage-fixture", "lib-fixture", "policy-fixture"], rows
assert all("stage" not in r for r in rows), rows
PY

# backup.sh status_path strips CRLF line endings cleanly.
crlf_home="$temporary/crlf-home"
crlf_state="$temporary/crlf-state"
mkdir -p "$crlf_home" "$crlf_state"
printf 'crlf-content\n' >"$crlf_home/.zshrc"
printf 'MM .zshrc\r\n' >"$temporary/crlf-status.txt"
HOME="$crlf_home" DOTFILES_STATE_DIR="$crlf_state" \
  "$BACKUP" create --status-file "$temporary/crlf-status.txt" --run-id crlf-test >/dev/null
crlf_manifest="$(find "$crlf_state/backups" -name manifest.tsv -print -quit)"
[[ -n "$crlf_manifest" ]]
python3 -c 'import sys; data = open(sys.argv[1], "rb").read(); assert b"\r" not in data and b".zshrc\t" in data' "$crlf_manifest"

# Execute the actual recap and orchestrator loggers, using synthetic events only.
awk '/^print_run_diagnostics\(\)/ { block = 1 } /^setup_run_state$/ { block = 0 } block' \
  "$INSTALL" >"$temporary/diagnostics.sh"
awk '/^log_warn\(\)/ { block = 1 } /^log_skip\(\)/ { block = 0 } block' \
  "$INSTALL" >"$temporary/loggers.sh"
(
  EVENT_LOG="$temporary/events.jsonl" LOG_FILE="$temporary/full.log"
  export YELLOW='' RED='' NC=''
  timestamp() { printf '12:00:00'; }
  write_event() { printf '{"level":"%s","stage":"fixture","message":"%s"}\n' "$1" "$2" >>"$EVENT_LOG"; }
  source "$temporary/loggers.sh"
  source "$temporary/diagnostics.sh"
  log_warn 'preserved fixture' >"$LOG_FILE"
  log_error 'failed fixture' >>"$LOG_FILE" 2>&1
  log_warn 'preserved fixture' >>"$LOG_FILE"
  write_event high 'new major available'
  write_event low 'patch available'
  printf 'invalid interrupted event\n[]\n{"level":"info","message":"hidden"}\n' >>"$EVENT_LOG"
  DOTFILES_VERBOSE=1 print_run_diagnostics >"$temporary/recap"
  [[ "$(grep -Fc 'preserved fixture' "$temporary/recap")" == 1 ]]
  grep -Fq '[ERROR] fixture: failed fixture' "$temporary/recap"
  grep -Fq '[HIGH] fixture: new major available' "$temporary/recap"
  grep -Fq '[LOW] fixture: patch available' "$temporary/recap"
  grep -Fq 'preserved fixture' "$LOG_FILE"
  grep -Fq 'failed fixture' "$LOG_FILE"
  ! grep -Fq hidden "$temporary/recap"
  DOTFILES_VERBOSE=0 print_run_diagnostics >"$temporary/compact"
  ! grep -Fq 'preserved fixture' "$temporary/compact"
  grep -Fq '1 warn' "$temporary/compact"
  : >"$EVENT_LOG"
  print_run_diagnostics | grep -Fq 'No structured warnings or errors'
)

[[ "$FAILED" -eq 0 ]] || exit 1

awk '/^read_user\(\)/ { block = 1 } /^read_menu_user\(\)/ { block = 0 } block' \
  "$INSTALL" >"$temporary/read-user.sh"
(
  source "$temporary/read-user.sh"
  export HAS_CONTROLLING_TTY=false READ_USER_ALLOW_STDIN=true
  INTERACTIVE_WAIT_MS=0 choice=''
  read_user 'Fixture choice: ' choice < <(
    sleep 0.05
    printf 'r\n'
  )
  [[ "$choice" == r && "$INTERACTIVE_WAIT_MS" -ge 30 ]]
)
mkdir -p "$temporary/vendor/scripts"
cat >"$temporary/vendor/scripts/lib.sh" <<'VENDOR'
package_metadata() { printf '%s\n' "$3"; }
log_info() { :; }
log_error() { :; }
command() {
  if [[ "$1" == -v ]]; then
    [[ "${VENDOR_PRESENT:-0}" == 0 ]] || printf '/fixture/bin/%s\n' "$2"
    return 0
  fi
  builtin command "$@"
}
download_vendor_installer() {
  printf '%s\n' "$1" >>"$VENDOR_CALLS"
  [[ "${VENDOR_FAIL:-0}" == 0 ]]
}
VENDOR
export VENDOR_CALLS="$temporary/vendor-calls"
DOTFILES_SOURCE_DIR="$temporary/vendor" bash "$DOTFILES_DIR/scripts/vendor-preflight.sh"
[[ "$(wc -l <"$VENDOR_CALLS")" == 2 ]]
: >"$VENDOR_CALLS"
VENDOR_PRESENT=1 DOTFILES_SOURCE_DIR="$temporary/vendor" bash "$DOTFILES_DIR/scripts/vendor-preflight.sh"
[[ ! -s "$VENDOR_CALLS" ]]
if VENDOR_FAIL=1 DOTFILES_SOURCE_DIR="$temporary/vendor" bash "$DOTFILES_DIR/scripts/vendor-preflight.sh"; then
  printf 'Vendor preflight accepted failed integrity verification\n' >&2
  exit 1
fi

# Exercise the actual lock helper across abrupt owner death with a live child.
awk '/^acquire_bootstrap_lock\(\)/ { block = 1 } /^acquire_bootstrap_lock \|\|/ { block = 0 } block' \
  "$INSTALL" >"$temporary/lock-functions.sh"
(
  export STATE_ROOT="$temporary/lock-state" DOTFILES_LOCK_TIMEOUT=0
  mkdir -p "$STATE_ROOT"
  bash -c '
    source "$1"
    acquire_bootstrap_lock
    sleep 2 &
    echo "$!" >"$STATE_ROOT/child"
    echo "$BASHPID" >"$STATE_ROOT/owner"
    wait
  ' bash "$temporary/lock-functions.sh" &
  owner=$!
  for _ in {1..100}; do
    [[ ! -f "$STATE_ROOT/child" ]] || break
    sleep 0.02
  done
  [[ -f "$STATE_ROOT/child" ]]
  kill -KILL "$owner"
  wait "$owner" 2>/dev/null || true
  if flock -n "$STATE_ROOT/bootstrap.lock" true; then
    printf 'Owner death released the lock before the mutation child exited\n' >&2
    exit 1
  fi
  flock -w 5 "$STATE_ROOT/bootstrap.lock" true
)
awk '/^run_stage\(\)/ { block = 1 } /^bootstrap_download\(\)/ { block = 0 } block' \
  "$INSTALL" >"$temporary/run-stage.sh"
(
  source "$temporary/run-stage.sh"
  CHECKPOINT_DIR="$temporary/checkpoints"
  mkdir -p "$CHECKPOINT_DIR"
  # Used by the sourced run_stage function.
  # shellcheck disable=SC2034
  SELECTED_SECTIONS=(detect)
  export STAGE_NUMBER=0 RESUME_REQUEST='' ONLY_SECTION='' RUN_DOCTOR=false
  log_step() { printf '%s\n' "$*"; }
  log_success() { :; }
  write_event() { :; }
  format_bootstrap_duration_seconds() { printf '%ss' "$1"; }
  stage_injection_matches() { return 1; }
  run_stage fixture true >"$temporary/stage-output"
  grep -Fq '[1/6] fixture' "$temporary/stage-output"
  [[ -f "$CHECKPOINT_DIR/fixture.done" ]]
)

# Unsupported OSes must fail before acquiring locks or running sudo/apt-get/chezmoi.
mkdir -p "$temporary/os-bin"
for canary in sudo apt-get chezmoi; do
  cat >"$temporary/os-bin/$canary" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "$0" "$*" >>"${OS_CANARY_LOG}"
exit 99
EOF
  chmod 755 "$temporary/os-bin/$canary"
done
printf 'ID=debian\nVERSION_ID="12"\n' >"$temporary/debian-os-release"
printf 'ID=ubuntu\nVERSION_ID="22.04"\n' >"$temporary/ubuntu22-os-release"
export OS_CANARY_LOG="$temporary/os-canary.log"
for release_file in "$temporary/debian-os-release" "$temporary/ubuntu22-os-release"; do
  for mode in file stdin; do
    os_home="$temporary/os-home-$mode-$(basename "$release_file")"
    os_state="$temporary/os-state-$mode-$(basename "$release_file")"
    set +e
    if [[ "$mode" == file ]]; then
      os_out="$(
        HOME="$os_home" DOTFILES_STATE_DIR="$os_state" \
          DOTFILES_ALLOW_UNSUPPORTED=0 DOTFILES_OS_RELEASE_FILE="$release_file" \
          DOTFILES_LOG=0 DOTFILES_COLOR=never \
          PATH="$temporary/os-bin:$PATH" \
          "$INSTALL" --source "$DOTFILES_DIR" --profile minimal --yes --no-doctor 2>&1
      )"
    else
      os_out="$(
        cd "$temporary"
        HOME="$os_home" DOTFILES_STATE_DIR="$os_state" DOTFILES_SOURCE_OVERRIDE='' \
          DOTFILES_ALLOW_UNSUPPORTED=0 DOTFILES_OS_RELEASE_FILE="$release_file" \
          DOTFILES_LOG=0 DOTFILES_COLOR=never \
          PATH="$temporary/os-bin:$PATH" \
          bash -s -- --profile minimal --yes --no-doctor <"$INSTALL" 2>&1
      )"
    fi
    os_status=$?
    set -e
    [[ "$os_status" -ne 0 ]] || {
      printf 'Unsupported OS unexpectedly succeeded (%s, %s)\n' "$mode" "$release_file" >&2
      exit 1
    }
    grep -Fq 'Unsupported platform' <<<"$os_out"
    [[ ! -e "$OS_CANARY_LOG" ]]
    [[ ! -e "$os_state/runs" ]]
  done
done

# Standalone install_chezmoi_fallback cleans temp dirs and records ledger/stamp.
awk '/^install_chezmoi_fallback\(\)/ { block = 1 } /^stage_prerequisites\(\)/ { block = 0 } block' \
  "$INSTALL" >"$temporary/chezmoi-fallback.sh"
expected_cz="$(awk '/^bootstrap:$/ { inside = 1; next } inside && $1 == "chezmoi:" { gsub(/"/, "", $2); print $2; exit }' "$DOTFILES_DIR/packages.yaml")"
arch_cz="$(uname -m)"
[[ "$arch_cz" != x86_64 ]] || arch_cz=amd64
[[ "$arch_cz" != aarch64 ]] || arch_cz=arm64
mkdir -p "$temporary/cz-fixture" "$temporary/cz-home" "$temporary/cz-state" "$temporary/cz-tmp"
printf '#!/bin/sh\necho "chezmoi version %s"\n' "$expected_cz" >"$temporary/cz-fixture/chezmoi"
chmod 755 "$temporary/cz-fixture/chezmoi"
tar -czf "$temporary/cz-fixture/chezmoi_${expected_cz}_linux_${arch_cz}.tar.gz" -C "$temporary/cz-fixture" chezmoi
good_sha="$(sha256sum "$temporary/cz-fixture/chezmoi_${expected_cz}_linux_${arch_cz}.tar.gz" | awk '{print $1}')"
printf '%s  chezmoi_%s_linux_%s.tar.gz\n' "$good_sha" "$expected_cz" "$arch_cz" >"$temporary/cz-fixture/checksums.txt"
(
  export HOME="$temporary/cz-home"
  export DOTFILES_STATE_DIR="$temporary/cz-state"
  export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
  export TMPDIR="$temporary/cz-tmp"
  export SOURCE_OVERRIDE="" LOCAL_SOURCE=""
  log_error() { printf '%s\n' "$*" >&2; }
  bootstrap_download() {
    case "$1" in
      *checksums.txt) cp "$temporary/cz-fixture/checksums.txt" "$2" ;;
      *.tar.gz) cp "$temporary/cz-fixture/chezmoi_${expected_cz}_linux_${arch_cz}.tar.gz" "$2" ;;
      *) return 1 ;;
    esac
  }
  source "$temporary/chezmoi-fallback.sh"
  mkdir -p "$HOME/.local/bin"
  printf 'user-owned\n' >"$HOME/.local/bin/chezmoi"
  if install_chezmoi_fallback >/dev/null 2>&1; then exit 1; fi
  grep -Fxq user-owned "$HOME/.local/bin/chezmoi"
  rm "$HOME/.local/bin/chezmoi"
  ln -s missing "$HOME/.local/bin/chezmoi"
  if install_chezmoi_fallback >/dev/null 2>&1; then exit 1; fi
  [[ -L "$HOME/.local/bin/chezmoi" && ! -e "$DOTFILES_STATE_DIR/installed.tsv" ]]
  rm "$HOME/.local/bin/chezmoi"
  install_chezmoi_fallback
  [[ -x "$HOME/.local/bin/chezmoi" ]]
  [[ -z "$(find "$TMPDIR" -mindepth 1 -print)" ]]
  [[ "$(stat -c '%a' "$DOTFILES_STATE_DIR/installed.tsv")" == 600 ]]
  grep -Fq $'chezmoi\t'"$expected_cz"$'\tgithub:twpayne/chezmoi\t'"$HOME/.local/bin/chezmoi"$'\tprerequisites\t' \
    "$DOTFILES_STATE_DIR/installed.tsv"
  source "$DOTFILES_DIR/scripts/lib.sh"
  target_is_owned "$HOME/.local/bin/chezmoi"

  # Use a fresh path so checksum rejection is tested independently of preservation.
  export HOME="$temporary/cz-empty-home"
  mkdir -p "$HOME"
  printf '%064d  chezmoi_%s_linux_%s.tar.gz\n' 0 "$expected_cz" "$arch_cz" >"$temporary/cz-fixture/checksums.txt"
  if install_chezmoi_fallback >/dev/null 2>&1; then
    printf 'Fallback installer accepted mismatched checksum\n' >&2
    exit 1
  fi
  [[ -z "$(find "$TMPDIR" -mindepth 1 -print)" ]]
)

printf 'Bootstrap safety test passed\n'
