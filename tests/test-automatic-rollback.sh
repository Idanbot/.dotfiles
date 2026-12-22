#!/usr/bin/env bash
# Exercise the installer's apply stage with real chezmoi and disposable homes.
set -euo pipefail

root="${1:-/dotfiles}"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
# shellcheck source=../scripts/conflicts.sh
source "$root/scripts/conflicts.sh"
# shellcheck disable=SC1090
source <(sed -n '/^stage_apply() {/,/^}/p' "$root/scripts/install.sh")

# Read by the sourced installer and conflict handlers.
export CHEZMOI_STATUS_OUTPUT DOTFILES_CONFLICT_ACTION
log_info() { :; }
log_warn() { printf '%s\n' "$*" >&2; }
log_error() { printf '%s\n' "$*" >&2; }
log_skip() { :; }
log_success() { :; }

print_dry_run_summary() {
  CHEZMOI_STATUS_OUTPUT="$(chezmoi --source="$CHEZMOI_SOURCE" --exclude=scripts status)"
}

setup() {
  export HOME="$work/$1" DOTFILES_ROLLBACK_ON_ERROR=1 DOTFILES_CONFLICT_POLICY=backup
  export DOTFILES_RUN_ID=fixture CONFLICT_AUTO_APPROVE=true
  export DOTFILES_STATE_DIR="$HOME/state"
  RUN_DIR="$DOTFILES_STATE_DIR/runs/fixture"
  CHEZMOI_SOURCE="$work/source-$1"
  mkdir -p "$RUN_DIR" "$CHEZMOI_SOURCE"
  mkdir -p "$CHEZMOI_SOURCE/scripts"
  ln -s "$root/scripts/backup.sh" "$root/scripts/lib" "$root/scripts/dotfiles" "$CHEZMOI_SOURCE/scripts/"
  printf 'scripts\n' >"$CHEZMOI_SOURCE/.chezmoiignore"
  printf 'managed\n' >"$CHEZMOI_SOURCE/dot_probe"
  printf 'managed\n' >"$CHEZMOI_SOURCE/dot_later"
  printf 'old\n' >"$HOME/.probe"
}

expect_failure() {
  if stage_apply; then
    printf 'Expected configuration apply to fail\n' >&2
    exit 1
  fi
  "$root/scripts/backup.sh" verify latest >/dev/null
}

(
  setup prewrite
  export DOTFILES_CONFLICT_POLICY=skip
  chezmoi_with_retry() {
    [[ "$1" == managed ]] || exit 2
    printf 'editor-save\n' >"$HOME/.probe"
    printf 'user-created\n' >"$HOME/.later"
    return 1
  }
  expect_failure
  grep -Fxq editor-save "$HOME/.probe"
  grep -Fxq user-created "$HOME/.later"
)
printf 'Automatic rollback preserved concurrent saves before apply\n'

(
  setup partial
  printf 'managed\n' >"$CHEZMOI_SOURCE/dot_edited"
  printf 'new-link\n' >"$CHEZMOI_SOURCE/symlink_dot_link"
  ln -s old-link "$HOME/.link"
  printf 'managed\n' >"$CHEZMOI_SOURCE/dot_unwritten"
  chmod 600 "$HOME/.probe"
  chezmoi_with_retry() {
    if [[ "$1" == managed ]]; then
      chezmoi "$@"
      return
    fi
    # Emulate a failing command that got part way through its target list.
    chezmoi apply --source="$CHEZMOI_SOURCE" --force --no-tty \
      "$HOME/.probe" "$HOME/.link" "$HOME/.later" "$HOME/.edited" || exit 2
    printf 'editor-save\n' >"$HOME/.edited"
    printf 'user-created\n' >"$HOME/.unwritten"
    return 1
  }
  expect_failure
  grep -Fxq old "$HOME/.probe"
  [[ "$(stat -c %a "$HOME/.probe")" == 600 ]]
  [[ "$(readlink "$HOME/.link")" == old-link ]]
  [[ ! -e "$HOME/.later" ]]
  grep -Fxq editor-save "$HOME/.edited"
  grep -Fxq user-created "$HOME/.unwritten"
)
printf 'Partial apply restored only unmodified installer writes\n'

(
  setup merge
  export CONFLICT_AUTO_APPROVE=false
  printf 'export MANAGED=1\n' >"$CHEZMOI_SOURCE/dot_bashrc"
  printf 'export LOCAL=1\n' >"$HOME/.bashrc"
  dotfiles_conflict_preview() { :; }
  dotfiles_conflict_prompt() {
    if [[ "$2" == .bashrc ]]; then
      DOTFILES_CONFLICT_ACTION=merge
    else
      grep -Fxq 'export MANAGED=1' "$HOME/.bashrc" || exit 2
      DOTFILES_CONFLICT_ACTION=quit
    fi
  }
  expect_failure
  [[ "$(cat "$HOME/.bashrc")" == 'export LOCAL=1' ]]
)
printf 'Cancellation restored the completed merge\n'

(
  setup resume
  printf ' M .probe\n' >"$RUN_DIR/previous"
  "$root/scripts/backup.sh" create --status-file "$RUN_DIR/previous" --run-id fixture >/dev/null
  BACKUP_ID="$(readlink "$DOTFILES_STATE_DIR/backups/latest")"
  printf '%s\n' "$BACKUP_ID" >"$RUN_DIR/backup-id"
  print_dry_run_summary() { CHEZMOI_STATUS_OUTPUT=""; }
  chezmoi_with_retry() {
    printf 'editor-save\n' >"$HOME/.probe"
    return 1
  }
  expect_failure
  grep -Fxq editor-save "$HOME/.probe"
)
printf 'Resume with clean status ignored the previous backup\n'

(
  setup disabled
  export DOTFILES_ROLLBACK_ON_ERROR=0
  chezmoi_with_retry() {
    if [[ "$1" == managed ]]; then
      chezmoi "$@"
      return
    fi
    chezmoi "$@" || exit 2
    return 1
  }
  expect_failure
  grep -Fxq managed "$HOME/.probe"
  "$root/scripts/backup.sh" restore latest --force >/dev/null
  grep -Fxq old "$HOME/.probe"
)
printf 'Explicit restore remains available with automatic rollback disabled\n'

(
  setup late-save
  export CONFLICT_AUTO_APPROVE=false
  printf 'export MANAGED=1\n' >"$CHEZMOI_SOURCE/dot_bashrc"
  printf 'export LOCAL=1\n' >"$HOME/.bashrc"
  dotfiles_conflict_preview() { :; }
  dotfiles_conflict_prompt() {
    if [[ "$2" == .bashrc ]]; then
      DOTFILES_CONFLICT_ACTION=merge
    else
      grep -Fxq 'export MANAGED=1' "$HOME/.bashrc" || exit 2
      printf 'editor-save\n' >"$HOME/.bashrc"
      DOTFILES_CONFLICT_ACTION=quit
    fi
  }
  expect_failure
  grep -Fxq editor-save "$HOME/.bashrc"
)
printf 'A save after a confirmed merge survived cancellation\n'

(
  setup stale
  chezmoi apply --source="$CHEZMOI_SOURCE" --force --no-tty
  rm "$HOME/.later"
  chezmoi_with_retry() {
    [[ "$1" == apply ]] || exit 2
    # The only evidence is an old receipt with the same content.
    printf 'managed\n' >"$HOME/.later"
    return 1
  }
  expect_failure
  grep -Fxq managed "$HOME/.later"
)
printf 'A stale receipt alone never authorizes removal\n'
