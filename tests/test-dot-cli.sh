#!/usr/bin/env bash
# Verify dot CLI argument forwarding, backup subcommands, and XDG profile handling.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

export HOME="$TMP_ROOT/home"
export XDG_CONFIG_HOME="$TMP_ROOT/xdg-config"
export DOTFILES_STATE_DIR="$TMP_ROOT/state"
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"

mkdir -p "$HOME/.local/bin" "$XDG_CONFIG_HOME" "$TMP_ROOT/bin" "$TMP_ROOT/candidates"

DOT_BIN="$DOTFILES_DIR/dot_local/bin/executable_dot"
BACKUP_SCRIPT="$DOTFILES_DIR/scripts/backup.sh"

# 1. dot uninstall forwards --dry-run and --include-packages in any order.
(
  # shellcheck source=scripts/lib.sh
  source "$DOTFILES_DIR/scripts/lib.sh"
  printf '#!/bin/sh\necho fixture-eza\n' >"$TMP_ROOT/candidates/eza"
  chmod 755 "$TMP_ROOT/candidates/eza"
  install_managed_binary "$TMP_ROOT/candidates/eza" eza 1.0 terminal
  record_install apttool 1.0 apt apttool
)

out_after="$("$DOT_BIN" uninstall eza --dry-run)"
grep -Fq "would remove $HOME/.local/bin/eza" <<<"$out_after"
[[ -x "$HOME/.local/bin/eza" ]]
grep -Fq $'eza\t' "$DOTFILES_STATE_DIR/installed.tsv"

out_before="$("$DOT_BIN" uninstall --dry-run eza)"
grep -Fq "would remove $HOME/.local/bin/eza" <<<"$out_before"
[[ -x "$HOME/.local/bin/eza" ]]

out_apt_skip="$("$DOT_BIN" uninstall apttool --dry-run)"
grep -Fq 'preserved apt package apttool' <<<"$out_apt_skip"

out_apt_inc="$("$DOT_BIN" uninstall apttool --include-packages --dry-run)"
grep -Fq 'would apt remove apttool' <<<"$out_apt_inc"

status=0
"$DOT_BIN" uninstall >/dev/null 2>&1 || status=$?
[[ "$status" -eq 2 ]]

# 2. dot backup list/verify/prune and dot restore --force work end-to-end.
printf 'original-zshrc\n' >"$HOME/.zshrc"
printf 'MM .zshrc\n' >"$TMP_ROOT/status.txt"
"$BACKUP_SCRIPT" create --status-file "$TMP_ROOT/status.txt" --run-id run1 >/dev/null
"$BACKUP_SCRIPT" create --status-file "$TMP_ROOT/status.txt" --run-id run2 >/dev/null
"$BACKUP_SCRIPT" create --status-file "$TMP_ROOT/status.txt" --run-id run3 >/dev/null

backup_default="$("$DOT_BIN" backup)"
backup_list="$("$DOT_BIN" backup list)"
[[ "$backup_default" == "$backup_list" ]]
[[ "$(wc -l <<<"$backup_list")" -eq 3 ]]

verify_out="$("$DOT_BIN" backup verify latest)"
grep -Fq 'Backup verified:' <<<"$verify_out"

printf 'modified-zshrc\n' >"$HOME/.zshrc"
"$DOT_BIN" restore latest --force </dev/null >/dev/null
[[ "$(<"$HOME/.zshrc")" == "original-zshrc" ]]

prune_out="$("$DOT_BIN" backup prune 1)"
grep -Fq 'pruned ' <<<"$prune_out"
[[ "$(wc -l <<<"$("$DOT_BIN" backup list)")" -eq 1 ]]

status=0
"$DOT_BIN" backup invalid-subcmd >/dev/null 2>&1 || status=$?
[[ "$status" -eq 2 ]]

status=0
"$DOT_BIN" restore >/dev/null 2>&1 || status=$?
[[ "$status" -eq 2 ]]

# 3. dot privacy forwards arguments both via PATH and via fallback source binary.
cat >"$TMP_ROOT/bin/dot-privacy" <<'EOF'
#!/usr/bin/env bash
printf 'path-privacy:%s\n' "$*"
EOF
chmod 755 "$TMP_ROOT/bin/dot-privacy"

privacy_path_out="$(PATH="$TMP_ROOT/bin:/usr/bin:/bin" "$DOT_BIN" privacy --audit json)"
grep -Fqx 'path-privacy:--audit json' <<<"$privacy_path_out"

mkdir -p "$TMP_ROOT/source/scripts" "$TMP_ROOT/source/dot_local/bin"
touch "$TMP_ROOT/source/scripts/doctor.sh"
cat >"$TMP_ROOT/source/dot_local/bin/executable_dot-privacy" <<'EOF'
#!/usr/bin/env bash
printf 'fallback-privacy:%s\n' "$*"
EOF
chmod 755 "$TMP_ROOT/source/dot_local/bin/executable_dot-privacy"

privacy_fallback_out="$(DOTFILES_SOURCE_DIR="$TMP_ROOT/source" PATH="/usr/bin:/bin" \
  "$DOT_BIN" privacy --quiet check)"
grep -Fqx 'fallback-privacy:--quiet check' <<<"$privacy_fallback_out"

# 4. dot profile honors XDG_CONFIG_HOME without writing under $HOME/.config.
[[ "$("$DOT_BIN" profile)" == "profile=full" ]]
profile_set_out="$("$DOT_BIN" profile base)"
grep -Fq 'Machine profile set to base' <<<"$profile_set_out"
[[ -f "$XDG_CONFIG_HOME/dotfiles/machine.conf" ]]
[[ "$(stat -c '%a' "$XDG_CONFIG_HOME/dotfiles/machine.conf")" == 600 ]]
[[ "$(<"$XDG_CONFIG_HOME/dotfiles/machine.conf")" == "profile=base" ]]
[[ "$("$DOT_BIN" profile)" == "profile=base" ]]
[[ ! -e "$HOME/.config/dotfiles/machine.conf" ]]

# No Git access on preview, and no checkout changes while another run holds the lock.
cat >"$TMP_ROOT/bin/git" <<'EOF'
#!/bin/bash
if [[ "$*" == *"pull --ff-only"* ]]; then
  if flock -n "$DOTFILES_STATE_DIR/bootstrap.lock" true; then exit 41; fi
fi
printf '%s\n' "$*" >> "$HOME/git-calls"
EOF
chmod 755 "$TMP_ROOT/bin/git"
export PATH="$TMP_ROOT/bin:$PATH"
printf 'detect,core\n' >"$DOTFILES_STATE_DIR/selected-sections"
[[ "$("$DOT_BIN" sync --print-plan)" == *'profile=base'* ]]
rm "$XDG_CONFIG_HOME/dotfiles/machine.conf"
[[ "$("$DOT_BIN" profile)" == profile=minimal ]]
[[ "$("$DOT_BIN" sync --print-plan)" == *'profile=minimal'* ]]
[[ "$("$DOT_BIN" sync --profile developer --print-plan)" == *'profile=developer'* ]]
printf 'detect,terminal\n' >"$DOTFILES_STATE_DIR/selected-sections"
[[ "$("$DOT_BIN" sync --print-plan)" == *'sections=detect,terminal'* ]]
printf 'detect\n' >"$DOTFILES_STATE_DIR/selected-sections"
"$DOT_BIN" preflight --json | jq -e '.sections == ["detect"]' >/dev/null
status=0
flock "$DOTFILES_STATE_DIR/bootstrap.lock" "$DOT_BIN" sync || status=$?
[[ "$status" == 75 && ! -e "$HOME/git-calls" ]]
status=0
DOTFILES_FAIL_AT=prerequisites:before "$DOT_BIN" sync >"$TMP_ROOT/sync.log" 2>&1 || status=$?
[[ "$status" == 97 ]] || {
  cat "$TMP_ROOT/sync.log"
  exit 1
}
grep -Fq 'pull --ff-only' "$HOME/git-calls"
flock -w 3 "$DOTFILES_STATE_DIR/bootstrap.lock" true

printf 'dot CLI test passed\n'
