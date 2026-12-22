#!/usr/bin/env bash
# Verify conflict previews, decisions, and append-merge behavior.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

export HOME="$TMP_ROOT/home"
mkdir -p "$HOME" "$TMP_ROOT/bin" "$TMP_ROOT/source"
export PATH="$TMP_ROOT/bin:$PATH"
export FAKE_MANAGED='export MANAGED=1
printf "%s\\n" managed'

printf '%s\n' \
  '#!/usr/bin/env bash' \
  'case "${1:-}" in' \
  '  cat) [[ "${CAT_FAILURE:-false}" == true ]] && exit 7; printf "%b\\n" "$FAKE_MANAGED" ;;' \
  '  diff) printf "%s\\n" "- password=super-secret" "+ password = spaced-secret"; for line in 1 2 3; do printf "%s\\n" "diff-$line"; done; exit 1 ;;' \
  '  apply) printf "%s\\n" "$*" >>"${APPLY_LOG:-/dev/null}"; if [[ "${APPLY_FAILURE:-false}" == true ]]; then exit 9; fi; exit 0 ;;' \
  '  *) exit 0 ;;' \
  'esac' >"$TMP_ROOT/bin/chezmoi"
chmod 755 "$TMP_ROOT/bin/chezmoi"

log_info() { printf 'INFO %s\n' "$*"; }
log_warn() { printf 'WARN %s\n' "$*"; }
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_skip() { printf 'SKIP %s\n' "$*"; }

CHOICE=""
CHOICE_QUEUE=()
read_user() {
  local _prompt="$1" destination="$2" selected_choice
  [[ "${READ_FAILURE:-false}" == true ]] && return 1
  if [[ ${#CHOICE_QUEUE[@]} -gt 0 ]]; then
    selected_choice="${CHOICE_QUEUE[0]}"
    CHOICE_QUEUE=("${CHOICE_QUEUE[@]:1}")
  else
    selected_choice="$CHOICE"
  fi
  printf -v "$destination" '%s' "$selected_choice"
}

# shellcheck source=../scripts/conflicts.sh
source "$DOTFILES_DIR/scripts/conflicts.sh"

# Routine generated helper/data updates do not evaluate or print a diff.
(
  dotfiles_conflict_show_diff() {
    printf 'unexpected diff\n'
    return 99
  }
  for path in .config/dotfiles/catalog.json .config/dotfiles/privacy.sh .local/bin/dot .config/rtk/config.toml; do
    output="$(dotfiles_conflict_preview "$TMP_ROOT/source" "$path")"
    grep -Fq 'press d to inspect' <<<"$output"
    ! grep -Fq 'unexpected diff' <<<"$output"
  done
)

mkdir -p "$HOME/.ssh"
printf 'Host review-host\n  ServerAliveInterval 5\n' >"$HOME/.ssh/config"
printf '[credential]\n  helper = local-helper\n' >"$HOME/.gitconfig"
for sensitive_format in .ssh/config .gitconfig; do
  original="$(sha256sum "$HOME/$sensitive_format")"
  if dotfiles_conflict_merge_append "$TMP_ROOT/source" "$sensitive_format"; then
    printf 'unsafe append allowed: %s\n' "$sensitive_format" >&2
    exit 1
  fi
  [[ "$original" == "$(sha256sum "$HOME/$sensitive_format")" ]]
done
CHOICE=y
EDITOR=true
export EDITOR
before_ssh="$(ssh -G -F "$HOME/.ssh/config" review-host 2>/dev/null)"
before_git="$(git config --file "$HOME/.gitconfig" --get-all credential.helper)"
dotfiles_conflict_review_merge "$TMP_ROOT/source" .ssh/config
dotfiles_conflict_review_merge "$TMP_ROOT/source" .gitconfig
[[ "$(ssh -G -F "$HOME/.ssh/config" review-host 2>/dev/null)" == "$before_ssh" ]]
[[ "$(git config --file "$HOME/.gitconfig" --get-all credential.helper)" == "$before_git" ]]

# Non-shell/SSH/Git plain-text and TOML configs support [e]dit/review merge.
mkdir -p "$HOME/.config/kitty" "$HOME/.config/nvim"
printf 'set -g mouse on\n' >"$HOME/.tmux.conf"
printf 'format = "$all"\n' >"$HOME/.config/starship.toml"
printf 'font_size 11.0\n' >"$HOME/.config/kitty/kitty.conf"
printf 'vim.g.mapleader = " "\n' >"$HOME/.config/nvim/init.lua"
cat >"$TMP_ROOT/bin/append-review-editor" <<'EOF'
#!/usr/bin/env bash
printf '\n# reviewed\n' >>"$1"
EOF
chmod 755 "$TMP_ROOT/bin/append-review-editor"
EDITOR="$TMP_ROOT/bin/append-review-editor"
export EDITOR
for review_target in .tmux.conf .config/starship.toml .config/kitty/kitty.conf .config/nvim/init.lua; do
  dotfiles_conflict_review_merge "$TMP_ROOT/source" "$review_target"
  grep -Fq '# reviewed' "$HOME/$review_target"
done

cat >"$TMP_ROOT/bin/bad-toml-editor" <<'EOF'
#!/usr/bin/env bash
printf 'broken = [\n' >"$1"
EOF
chmod 755 "$TMP_ROOT/bin/bad-toml-editor"
EDITOR="$TMP_ROOT/bin/bad-toml-editor"
export EDITOR
before_toml="$(sha256sum "$HOME/.config/starship.toml")"
if dotfiles_conflict_review_merge "$TMP_ROOT/source" .config/starship.toml >/dev/null 2>&1; then
  printf 'invalid TOML review accepted\n' >&2
  exit 1
fi
[[ "$before_toml" == "$(sha256sum "$HOME/.config/starship.toml")" ]]

# On fresh hosts before zsh/ssh are installed, validation degrades cleanly.
printf 'export ZSH_OK=1\n' >"$HOME/.zshrc"
mkdir -p "$TMP_ROOT/no-zsh-ssh-bin"
for required_cmd in awk basename bash cat chmod cmp cp dirname find grep head ln ls mkdir mktemp mv od printf rm sed sha256sum stat tail tr wc; do
  cmd_path="$(command -v "$required_cmd" || true)"
  [[ -n "$cmd_path" ]] && ln -sf "$cmd_path" "$TMP_ROOT/no-zsh-ssh-bin/$required_cmd"
done
ln -sf "$TMP_ROOT/bin/chezmoi" "$TMP_ROOT/no-zsh-ssh-bin/chezmoi"
ln -sf "$TMP_ROOT/bin/append-review-editor" "$TMP_ROOT/no-zsh-ssh-bin/append-review-editor"
EDITOR="$TMP_ROOT/bin/append-review-editor"
export EDITOR
PATH="$TMP_ROOT/no-zsh-ssh-bin" dotfiles_conflict_review_merge "$TMP_ROOT/source" .zshrc
grep -Fq '# reviewed' "$HOME/.zshrc"
PATH="$TMP_ROOT/no-zsh-ssh-bin" dotfiles_conflict_review_merge "$TMP_ROOT/source" .ssh/config
grep -Fq '# reviewed' "$HOME/.ssh/config"
export FAKE_MANAGED='export MANAGED=missing_zsh'
PATH="$TMP_ROOT/no-zsh-ssh-bin" dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc
grep -Fq 'MANAGED=missing_zsh' "$HOME/.zshrc"
export FAKE_MANAGED='export MANAGED=1
printf "%s\\n" managed'

EDITOR=true
export EDITOR

[[ "$(dotfiles_conflict_status_path 'MM .zshrc')" == .zshrc ]]
[[ "$(dotfiles_conflict_status_path $'MM .zshrc\r')" == .zshrc ]]
touch "$HOME/.zshrc"
dotfiles_conflict_destination_modified 'MM .zshrc'

diff_output="$(dotfiles_conflict_diff "$TMP_ROOT/source" .zshrc 20)"
grep -Fq 'password=[REDACTED]' <<<"$diff_output"
grep -Fq 'password = [REDACTED]' <<<"$diff_output"
! grep -Fq super-secret <<<"$diff_output"
! grep -Fq spaced-secret <<<"$diff_output"
limited_diff="$(dotfiles_conflict_diff "$TMP_ROOT/source" .zshrc 2)"
grep -Fq '... 3 more diff line(s)' <<<"$limited_diff"

# A requested preview reaches the controlling terminal, never redirected logs.
/usr/bin/python3 - "$DOTFILES_DIR" "$TMP_ROOT" <<'PY'
import errno
import os
from pathlib import Path
import pty
import subprocess
import sys

root, fixture = sys.argv[1:]
logfile = Path(fixture) / "preview.log"
command = 'source "$1/scripts/conflicts.sh"; log_info() { printf "%s\\n" "$*"; }; dotfiles_conflict_show_diff "$2/source" .zshrc >"$2/preview.log"'
child, terminal = pty.fork()
if child == 0:
    os.execvp("bash", ["bash", "-c", command, "_", root, fixture])
output = bytearray()
try:
    while True:
        try:
            part = os.read(terminal, 4096)
        except OSError as error:
            if error.errno == errno.EIO:
                break
            raise
        if not part:
            break
        output.extend(part)
finally:
    os.close(terminal)
_, status = os.waitpid(child, 0)
assert os.waitstatus_to_exitcode(status) == 0, output
assert b"diff-1" in output, output
assert "diff-1" not in logfile.read_text()
result = subprocess.run(["bash", "-c", command, "_", root, fixture],
                        capture_output=True, start_new_session=True, timeout=10)
assert result.returncode == 0, result.stderr
assert "Diff omitted" in logfile.read_text()
assert "diff-1" not in logfile.read_text()

# Review-merge editor output reaches only the controlling terminal, never redirected logs.
editor_script = Path(fixture) / "bin/pty-review-editor"
editor_script.write_text(
    "#!/usr/bin/env bash\n"
    "printf 'SENSITIVE_EDITOR_STDOUT_LINE\\n'\n"
    "printf 'SENSITIVE_EDITOR_STDERR_LINE\\n' >&2\n"
    "printf 'Host reviewed-from-pty\\n  ServerAliveInterval 15\\n' >\"$1\"\n"
)
editor_script.chmod(0o755)
review_log = Path(fixture) / "review.log"
ssh_target = Path(os.environ["HOME"]) / ".ssh/config"
ssh_target.write_text("Host before-pty\n")
review_cmd = (
    'source "$1/scripts/conflicts.sh"; '
    'log_info() { printf "%s\\n" "$*"; }; '
    'read_user() { printf -v "$2" y; }; '
    'EDITOR="$2/bin/pty-review-editor" dotfiles_conflict_review_merge "$2/source" .ssh/config '
    '>"$2/review.log" 2>&1'
)
child, terminal = pty.fork()
if child == 0:
    os.execvp("bash", ["bash", "-c", review_cmd, "_", root, fixture])
review_pty_output = bytearray()
try:
    while True:
        try:
            part = os.read(terminal, 4096)
        except OSError as error:
            if error.errno == errno.EIO:
                break
            raise
        if not part:
            break
        review_pty_output.extend(part)
finally:
    os.close(terminal)
_, status = os.waitpid(child, 0)
assert os.waitstatus_to_exitcode(status) == 0, review_pty_output
assert b"SENSITIVE_EDITOR_STDOUT_LINE" in review_pty_output, review_pty_output
assert b"SENSITIVE_EDITOR_STDERR_LINE" in review_pty_output, review_pty_output
assert "Host reviewed-from-pty" in ssh_target.read_text()
review_log_text = review_log.read_text()
assert "SENSITIVE_EDITOR_STDOUT_LINE" not in review_log_text, review_log_text
assert "SENSITIVE_EDITOR_STDERR_LINE" not in review_log_text, review_log_text

ssh_target.write_text("Host before-headless\n")
headless = subprocess.run(
    ["bash", "-c", review_cmd, "_", root, fixture],
    capture_output=True, start_new_session=True, timeout=10
)
assert headless.returncode == 0, headless.stderr
headless_log_text = review_log.read_text()
assert "SENSITIVE_EDITOR_STDOUT_LINE" not in headless_log_text, headless_log_text
assert "SENSITIVE_EDITOR_STDERR_LINE" not in headless_log_text, headless_log_text
ssh_target.write_text("Host review-host\n  ServerAliveInterval 5\n")
PY

export CONFLICT_AUTO_APPROVE=false
CHOICE=s
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == skip ]]
CHOICE=r
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == replace ]]
CHOICE=m
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == merge ]]
CHOICE=a
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == replace-all ]]
CHOICE=k
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == skip-all ]]
CHOICE=q
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == quit ]]
CHOICE_QUEUE=(invalid d s)
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == skip ]]
CONFLICT_AUTO_APPROVE=true
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == replace ]]
CONFLICT_AUTO_APPROVE=false
READ_FAILURE=true
dotfiles_conflict_prompt "$TMP_ROOT/source" .zshrc
[[ "$DOTFILES_CONFLICT_ACTION" == quit ]]
unset READ_FAILURE

CONFLICT_AUTO_APPROVE=false
printf '%s\n' 'export LOCAL=1' >"$HOME/.zshrc"
chmod 640 "$HOME/.zshrc"
dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc
grep -Fq 'export MANAGED=1' "$HOME/.zshrc"
grep -Fq 'export LOCAL=1' "$HOME/.zshrc"
[[ "$(stat -c '%a' "$HOME/.zshrc")" == 640 ]]
merged_once="$(sha256sum "$HOME/.zshrc")"
if dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc; then
  printf 'expected an already-merged result\n' >&2
  exit 1
else
  [[ "$?" -eq 3 ]]
fi
[[ "$merged_once" == "$(sha256sum "$HOME/.zshrc")" ]]

printf '%s\n' 'export LOCAL_AFTER=1' >>"$HOME/.zshrc"
export FAKE_MANAGED='export MANAGED=2'
dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc
grep -Fq 'export MANAGED=2' "$HOME/.zshrc"
[[ "$(grep -Fc 'export LOCAL=1' "$HOME/.zshrc")" -eq 1 ]]
[[ "$(grep -Fc 'export LOCAL_AFTER=1' "$HOME/.zshrc")" -eq 1 ]]

before_cat_failure="$(sha256sum "$HOME/.zshrc")"
export CAT_FAILURE=true
if dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc; then
  printf 'merge should fail when managed content cannot be rendered\n' >&2
  exit 1
else
  [[ "$?" -eq 1 ]]
fi
unset CAT_FAILURE
[[ "$before_cat_failure" == "$(sha256sum "$HOME/.zshrc")" ]]

FAKE_MANAGED='if broken syntax'
if dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc; then
  printf 'invalid shell merge accepted\n' >&2
  exit 1
fi
[[ "$before_cat_failure" == "$(sha256sum "$HOME/.zshrc")" ]]
FAKE_MANAGED='export MANAGED=3'
mv() { return 37; }
if dotfiles_conflict_merge_append "$TMP_ROOT/source" .zshrc; then
  printf 'failed rename reported success\n' >&2
  exit 1
fi
unset -f mv
[[ "$before_cat_failure" == "$(sha256sum "$HOME/.zshrc")" ]]

printf '%s\n' '{"local":true}' >"$HOME/settings.json"
before_json="$(sha256sum "$HOME/settings.json")"
if dotfiles_conflict_merge_append "$TMP_ROOT/source" settings.json; then
  printf 'json append merge should be unsupported\n' >&2
  exit 1
else
  [[ "$?" -eq 2 ]]
fi
[[ "$before_json" == "$(sha256sum "$HOME/settings.json")" ]]

printf '%s\n' 'export REAL=1' >"$HOME/real.zsh"
real_before="$(sha256sum "$HOME/real.zsh")"
ln -s real.zsh "$HOME/link.zsh"
if dotfiles_conflict_merge_append "$TMP_ROOT/source" link.zsh; then
  printf 'symlink append merge should be unsupported\n' >&2
  exit 1
else
  [[ "$?" -eq 2 ]]
fi
! dotfiles_conflict_is_mergeable link.zsh
[[ "$real_before" == "$(sha256sum "$HOME/real.zsh")" ]]

mkdir -p "$HOME/.config"
! dotfiles_conflict_destination_modified 'MM .config'
! dotfiles_conflict_destination_modified 'AM missing.conf'
export APPLY_LOG="$TMP_ROOT/apply.log"
: >"$APPLY_LOG"
export CHEZMOI_SOURCE="$TMP_ROOT/source"
export CHEZMOI_STATUS_OUTPUT=$'MM .zshrc\nMM .config\n M .config/other.conf'
CONFLICT_AUTO_APPROVE=true
dotfiles_apply_selected_conflicts
grep -Fq -- "--force --no-tty $HOME/.zshrc $HOME/.config/other.conf" "$APPLY_LOG"
! grep -Fq -- '--force .config' "$APPLY_LOG"
! grep -Fq -- '--include=dirs,externals' "$APPLY_LOG"

export APPLY_FAILURE=true
if dotfiles_apply_selected_conflicts; then
  printf 'apply should propagate a chezmoi failure\n' >&2
  exit 1
else
  [[ "$?" -eq 1 ]]
fi
unset APPLY_FAILURE

read_user() {
  local _prompt="$1" destination="$2" selected_choice
  IFS= read -r selected_choice || return 1
  printf -v "$destination" '%s' "$selected_choice"
}
printf 's\ns\n' >"$TMP_ROOT/conflict-input"
export CHEZMOI_STATUS_OUTPUT=$'MM .zshrc\nMM .zshrc'
CONFLICT_AUTO_APPROVE=false
dotfiles_apply_selected_conflicts <"$TMP_ROOT/conflict-input"

# Large external trees under conflict mode collapse to minimal roots without O(N^2) stall.
(
  perf_root="$TMP_ROOT/perf"
  export HOME="$perf_root/home"
  export CHEZMOI_SOURCE="$perf_root/source"
  export PATH="$perf_root/bin:$PATH"
  export PERF_LOG="$perf_root/apply.log"
  export PERF_HOME="$HOME"
  mkdir -p "$HOME" "$CHEZMOI_SOURCE" "$perf_root/bin"
  printf 'local bashrc\n' >"$HOME/.bashrc"
  : >"$PERF_LOG"

  cat >"$perf_root/bin/chezmoi" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
sub="${1:-}"
shift || true
case "$sub" in
  managed)
    if [[ "$*" == *'--include=externals'* ]]; then
      for ext in .fzf .fzf-extra .oh-my-zsh .tmux/plugins/tpm; do
        printf '%s/%s\n' "$PERF_HOME" "$ext"
        for i in $(seq 1 550); do
          printf '%s/%s/file-%04d\n' "$PERF_HOME" "$ext" "$i"
        done
      done
    elif [[ "$*" == *'--include=dirs'* ]]; then
      printf '%s/.config\n%s/.tmux\n%s/.tmux/plugins\n' "$PERF_HOME" "$PERF_HOME" "$PERF_HOME"
      printf '%s/.fzf\n%s/.fzf/bin\n%s/.fzf-extra\n%s/.oh-my-zsh\n%s/.oh-my-zsh/plugins\n%s/.tmux/plugins/tpm\n' \
        "$PERF_HOME" "$PERF_HOME" "$PERF_HOME" "$PERF_HOME" "$PERF_HOME" "$PERF_HOME"
    fi
    ;;
  apply)
    printf '%s\n' "$*" >>"$PERF_LOG"
    ;;
esac
SH
  chmod 755 "$perf_root/bin/chezmoi"

  status_lines=$'MM .bashrc\n A .zshrc\n A .config/starship.toml'
  status_lines+=$'\n A .oh-my-zsh\n A .oh-my-zsh/plugins\n A .tmux\n A .tmux/plugins\n A .fzf\n A .fzf-extra'
  status_lines+="$(
    for ext in .fzf .fzf-extra .oh-my-zsh .tmux/plugins/tpm; do
      for i in $(seq 1 550); do
        printf '\n A %s/file-%04d' "$ext" "$i"
      done
    done
  )"
  export CHEZMOI_STATUS_OUTPUT="$status_lines"
  CONFLICT_AUTO_APPROVE=true
  started="$(date +%s)"
  dotfiles_apply_selected_conflicts
  elapsed="$(($(date +%s) - started))"
  ((elapsed <= 10)) || {
    printf 'dotfiles_apply_selected_conflicts took too long (%ss)\n' "$elapsed" >&2
    exit 1
  }

  ext_calls="$(grep -E -- '--include=externals' "$PERF_LOG")"
  [[ "$(wc -l <<<"$ext_calls")" -eq 4 ]]
  for expected_ext in .fzf .fzf-extra .oh-my-zsh .tmux/plugins/tpm; do
    grep -Fq -- "--include=externals --force --no-tty $HOME/$expected_ext" "$PERF_LOG"
    grep -Fq -- "--exclude=scripts,externals --force --no-tty $HOME/$expected_ext" "$PERF_LOG"
  done
  ! grep -Eq 'file-0001' "$PERF_LOG"

  dir_line="$(grep -E -- '--include=dirs' "$PERF_LOG")"
  [[ "$(grep -Fc -- '--include=dirs' "$PERF_LOG")" -eq 1 ]]
  grep -Fq -- "$HOME/.config" <<<"$dir_line"
  grep -Fq -- "$HOME/.tmux/plugins" <<<"$dir_line"
  ! grep -Eq '\.oh-my-zsh|\.fzf|/tpm' <<<"$dir_line"

  file_line="$(grep -E -- '--exclude=scripts,externals' "$PERF_LOG" | tail -1)"
  grep -Fq -- "$HOME/.bashrc" <<<"$file_line"
  grep -Fq -- "$HOME/.zshrc" <<<"$file_line"
  grep -Fq -- "$HOME/.config/starship.toml" <<<"$file_line"
)

printf 'Conflict resolution test passed\n'
