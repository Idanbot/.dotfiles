#!/usr/bin/env bash
# Post-bootstrap acceptance checks for the selected installation contract.

set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

registry=(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/section-state.py" --source "$DOTFILES_SOURCE_DIR")
VALID_SECTIONS="$("${registry[@]}" list | paste -sd, -)"
SECTIONS=""
EXPLICIT_SELECTION=false
ACCEPTANCE=false
JSON_OUTPUT=false
QUICK=false
STRICT=false
OWNERSHIP=false
READINESS=false
VERIFY_ACCESS=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --readiness)
      READINESS=true
      shift
      ;;
    --verify-access)
      READINESS=true
      VERIFY_ACCESS=true
      shift
      ;;
    --sections)
      [[ $# -ge 2 ]] || {
        printf 'Missing value for --sections\n' >&2
        exit 2
      }
      SECTIONS="${2:-}"
      EXPLICIT_SELECTION=true
      shift 2
      ;;
    --sections=*)
      SECTIONS="${1#*=}"
      EXPLICIT_SELECTION=true
      shift
      ;;
    --all)
      SECTIONS="$VALID_SECTIONS"
      EXPLICIT_SELECTION=true
      shift
      ;;
    --acceptance)
      ACCEPTANCE=true
      shift
      ;;
    --json)
      JSON_OUTPUT=true
      shift
      ;;
    --quick)
      QUICK=true
      shift
      ;;
    --ownership)
      OWNERSHIP=true
      shift
      ;;
    --strict)
      STRICT=true
      shift
      ;;
    -h | --help)
      printf 'Usage: scripts/doctor.sh [--acceptance] [--sections a,b | --all] [--json] [--quick] [--strict] [--ownership] [--readiness [--verify-access]]\n'
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

if [[ "$READINESS" == true ]]; then
  if [[ "$ACCEPTANCE" == true || "$EXPLICIT_SELECTION" == true || "$OWNERSHIP" == true ]]; then
    printf 'Readiness is advisory; do not combine it with installation acceptance, section selection or ownership checks\n' >&2
    exit 2
  fi
  args=()
  [[ "$JSON_OUTPUT" == false ]] || args+=(--json)
  [[ "$VERIFY_ACCESS" == false ]] || args+=(--verify-access)
  exec /usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/readiness.py" "${args[@]}"
fi

if [[ "$EXPLICIT_SELECTION" == false ]]; then
  if ! SECTIONS="$("${registry[@]}" --state "$(managed_state_root)" selected 2>/dev/null)"; then
    printf 'No installed selection available; run bootstrap or specify --sections a,b or --all\n' >&2
    exit 2
  fi
fi
if [[ -z "$SECTIONS" ]]; then
  printf 'At least one section is required\n' >&2
  exit 2
fi
IFS=',' read -r -a REQUESTED_SECTIONS <<<"$SECTIONS"
for section in "${REQUESTED_SECTIONS[@]}"; do
  if [[ -z "$section" || ",$VALID_SECTIONS," != *",$section,"* ]]; then
    printf 'Unknown section: %s\nValid sections: %s\n' "${section:-<empty>}" "$VALID_SECTIONS" >&2
    exit 2
  fi
done

CHECKS=0
FAILURES=0
WARNINGS=0
RESULTS="$(mktemp)"
TMUX_PROBE=""
cleanup() {
  rm -f "$RESULTS"
  if [[ -n "$TMUX_PROBE" ]]; then
    timeout 3 tmux -S "$TMUX_PROBE/socket" kill-server >/dev/null 2>&1 || true
    rm -rf -- "$TMUX_PROBE"
  fi
}
trap cleanup EXIT

selected() { [[ ",$SECTIONS," == *",$1,"* ]]; }

doctor_step() {
  [[ "$JSON_OUTPUT" == true ]] || log_step "$1"
}

result() {
  local state="$1" name="$2" detail="$3" remedy="${4:-}"
  ((CHECKS++)) || true
  detail="${detail//$'\t'/ }"
  detail="${detail//$'\n'/ }"
  remedy="${remedy//$'\t'/ }"
  remedy="${remedy//$'\n'/ }"
  printf '%s\t%s\t%s\t%s\n' "$state" "$name" "$detail" "$remedy" >>"$RESULTS"
  if [[ "$JSON_OUTPUT" == true ]]; then
    case "$state" in
      warn) ((WARNINGS++)) || true ;;
      fail) ((FAILURES++)) || true ;;
    esac
    return
  fi
  case "$state" in
    pass) printf '  %b[PASS]%b %s: %s\n' "$GREEN" "$NC" "$name" "$detail" ;;
    warn)
      printf '  %b[WARN]%b %s: %s\n' "$YELLOW" "$NC" "$name" "$detail"
      [[ -z "$remedy" ]] || printf '         Fix: %s\n' "$remedy"
      ((WARNINGS++)) || true
      ;;
    fail)
      printf '  %b[FAIL]%b %s: %s\n' "$RED" "$NC" "$name" "$detail"
      [[ -z "$remedy" ]] || printf '         Fix: %s\n' "$remedy"
      ((FAILURES++)) || true
      ;;
  esac
}

check_command() {
  local command="$1" required="${2:-true}" label="${3:-$1}"
  if command -v "$command" >/dev/null 2>&1; then
    result pass "$label" "$(command -v "$command")"
  elif [[ "$required" == true ]]; then
    result fail "$label" "command not found" "rerun the section that owns $label"
  else
    result warn "$label" "optional command not found"
  fi
}

run_privacy_audit() {
  local privacy_config="$HOME/.config/dotfiles/privacy.sh"
  [[ -r "$privacy_config" ]] || return 1
  (
    # shellcheck source=/dev/null
    source "$privacy_config"
    "$HOME/.local/bin/dot-privacy"
  )
}

check_stable_command() {
  local command="$1" expected="$HOME/.local/bin/$1" actual
  actual="$(command -v "$command" 2>/dev/null || true)"
  if [[ "$actual" == "$expected" ]]; then
    result pass "$command-shim" "$expected"
  elif [[ -n "$actual" ]]; then
    result warn "$command-shim" "external command preserved at $actual (managed path: $expected)" \
      "use its original installer to update it; bootstrap preserves newer/unowned runtimes"
  else
    result fail "$command-shim" "command not found" "rerun the languages section"
  fi
}

check_file() {
  local path="$1" label="$2"
  [[ -e "$path" ]] && result pass "$label" "$path" ||
    result fail "$label" "missing $path" "rerun the section that manages $label"
}

check_instruction_link() {
  local path="$1" label="$2" canonical="$HOME/.config/agents/AGENTS.md"
  if [[ -f "$canonical" && -L "$path" ]] &&
    [[ "$(readlink -f "$path")" == "$(readlink -f "$canonical")" ]]; then
    result pass "$label" "$path -> $canonical"
  else
    result fail "$label" "$path does not resolve to $canonical" \
      "rerun dot sync (or scripts/install.sh --only ai) to restore shared agent instructions"
  fi
}

check_ownership() {
  local ledger="$1" tool target stamp expected observed
  while IFS=$'\t' read -r tool _ _ target _; do
    # Package and manager receipts do not describe filesystem objects.
    [[ "$target" == /* ]] || continue
    stamp="$(ownership_stamp "$target")"
    if [[ "$target" == / || "$target" == */. || "$target" == */.. ||
      "$(realpath -m -- "$(dirname -- "$target")")" != "$(dirname -- "$target")" ||
      "$(realpath -m -- "$(dirname -- "$stamp")")" != "$(dirname -- "$stamp")" || -L "$stamp" ]]; then
      result fail ownership-unsafe "$tool has a redirected or unsafe path" "review the path and ownership record"
    elif [[ ! -e "$target" && ! -L "$target" ]]; then
      result fail ownership-missing "$tool target is missing" "review the owning section"
    elif [[ ! -f "$stamp" || ! -r "$stamp" ]] || ! expected="$(<"$stamp")" ||
      [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
      result warn ownership-unverifiable "$tool lacks a valid ownership stamp" "review the installation manually"
    elif ! observed="$(managed_target_digest "$target" 2>/dev/null)" || [[ "$observed" == absent ]]; then
      result fail ownership-unverifiable "$tool target cannot be hashed" "review the path and permissions"
    elif [[ "$expected" != "$observed" ]]; then
      result fail ownership-modified "$tool differs from its ownership stamp" "review local changes before updating"
    else
      result pass ownership-verified "$tool matches its ownership stamp"
    fi
  done <"$ledger"
}

check_ledger() {
  local ledger="$1" malformed duplicates
  [[ -f "$ledger" ]] || {
    result warn install-ledger "not created yet" "run a managed installation"
    return
  }
  [[ -r "$ledger" && ! -L "$ledger" ]] || {
    result fail install-ledger "cannot read $ledger" "check permissions on $ledger"
    return
  }
  malformed="$(awk -F '\t' 'NF != 6 || $1 == "" || $3 == "" || $4 == "" { count++ } END { print count + 0 }' "$ledger")"
  duplicates="$(awk -F '\t' '{ key = $1 FS $4; seen[key]++ } END { for (key in seen) if (seen[key] > 1) count++; print count + 0 }' "$ledger")"
  if ((malformed > 0)); then
    result fail install-ledger "$malformed malformed row(s) in $ledger" \
      "inspect the ledger and rerun the owning install sections"
  elif ((duplicates > 0)); then
    result warn install-ledger "$duplicates duplicate tool/target row(s)" \
      "rerun the owning install sections to reconcile the ledger"
  else
    result pass install-ledger "$(wc -l <"$ledger") valid entries"
  fi
  if [[ "$OWNERSHIP" == true && "$malformed" == 0 ]]; then
    check_ownership "$ledger"
  fi
}

check_private_mode() {
  local path="$1" label="$2" mode target_mode
  [[ -e "$path" ]] || return 0
  mode="$(stat -c '%a' "$path")"
  if ((8#$mode & 8#077)); then
    if [[ -d "$path" ]]; then
      target_mode=700
    else
      target_mode=600
    fi
    result fail "$label" "mode $mode exposes local-only data" "run: chmod $target_mode \"$path\""
  else
    result pass "$label" "mode $mode"
  fi
}

doctor_step "Platform"
if assert_supported_platform; then
  result pass platform "$(get_platform)"
else
  result fail platform "unsupported $(get_platform)" "use native Ubuntu or WSL Ubuntu"
fi
check_command chezmoi true

for section in "${REQUESTED_SECTIONS[@]}"; do
  command_checks="$("${registry[@]}" commands "$section")"
  [[ -n "$command_checks" ]] || continue
  doctor_step "$section commands"
  while IFS=$'\t' read -r kind command platform; do
    [[ "$platform" != native ]] || is_native || continue
    case "$kind" in
      required) check_command "$command" true ;;
      optional) check_command "$command" false ;;
      stable) check_stable_command "$command" ;;
    esac
  done <<<"$command_checks"
done

if selected zsh; then
  doctor_step "Shell"
  check_file "$HOME/.zshrc" zsh-config
  check_file "$HOME/.oh-my-zsh/oh-my-zsh.sh" oh-my-zsh
  if timeout 8 zsh -dfn "$HOME/.zshrc" </dev/null >/dev/null 2>&1; then
    result pass zsh-syntax "configuration syntax is valid"
    if [[ "$QUICK" == false ]]; then
      startup_status=0
      # shellcheck disable=SC2016
      timeout 8 zsh -dfi -c '
        source "$HOME/.zshrc" || exit 1
        if [[ -r "$HOME/.fzf.zsh" ]] && (( $+commands[fzf] && ! $+widgets[fzf-history-widget] )); then
          exit 42
        fi
      ' </dev/null >/dev/null 2>&1 || startup_status=$?
      case "$startup_status" in
        0) result pass zsh-startup "interactive config loaded" ;;
        42)
          result pass zsh-startup "interactive config loaded"
          result warn zsh-fzf-history "fzf is available but its history widget did not load" \
            "check ~/.fzf.zsh and the shell integration matching the active fzf executable"
          ;;
        *) result fail zsh-startup "interactive config failed or exceeded 8s" \
          "run: timeout 8 zsh -dfi -c 'source ~/.zshrc'" ;;
      esac
    fi
  else
    result fail zsh-syntax "configuration syntax check failed or exceeded 8s" \
      "run: zsh -n ~/.zshrc"
  fi
fi

if selected tmux; then
  doctor_step "Terminal Multiplexers"
  check_file "$HOME/.tmux.conf" tmux-config
  check_file "$HOME/.config/tmuxp/agent-workspace.yaml" agent-workspace
  check_file "$HOME/.config/dotfiles/agents.yaml" agent-registry
  if [[ "$QUICK" == false && -r "$HOME/.tmux.conf" ]]; then
    TMUX_PROBE="$(mktemp -d)"
    # Parse without executing plugins or hooks, even from a running tmux client.
    if timeout 8 tmux -S "$TMUX_PROBE/socket" -f /dev/null start-server \; \
      source-file -n "$HOME/.tmux.conf" >/dev/null 2>&1; then
      result pass tmux-config "server accepted configuration syntax"
    else
      result fail tmux-config "tmux rejected configuration or timed out" \
        "review ~/.tmux.conf with tmux source-file -n"
    fi
  elif [[ "$QUICK" == false && -e "$HOME/.tmux.conf" ]]; then
    result fail tmux-config "unreadable $HOME/.tmux.conf" \
      "check permissions on $HOME/.tmux.conf"
  fi
fi

if selected neovim; then
  doctor_step "Neovim"
  check_file "$HOME/.config/nvim/lazy-lock.json" neovim-lock
  if "$DOTFILES_SOURCE_DIR/scripts/validate-neovim.sh" --quick >/dev/null 2>&1; then
    result pass neovim-runtime "clean headless validation passed"
  else
    result fail neovim-runtime "headless validation failed" \
      "run scripts/validate-neovim.sh --quick without output redirection"
  fi
fi

if selected ai; then
  doctor_step "Agent CLIs"
  if run_privacy_audit >/dev/null 2>&1; then
    result pass telemetry-policy "managed telemetry controls are active"
  else
    result fail telemetry-policy "run 'dot privacy' for details"
  fi
  check_file "$HOME/.config/agents/AGENTS.md" agent-instructions
  check_instruction_link "$HOME/.codex/AGENTS.md" codex-instructions
  check_instruction_link "$HOME/.claude/CLAUDE.md" claude-instructions
  check_instruction_link "$HOME/.gemini/GEMINI.md" antigravity-instructions
  check_instruction_link "$HOME/.config/opencode/AGENTS.md" opencode-instructions
  check_instruction_link "$HOME/.omp/agent/AGENTS.md" omp-instructions
  result warn agent-auth "authentication is intentionally manual"
fi

if selected fonts; then
  doctor_step "Fonts"
  FONT_NAME="$(package_version fonts nerd_font FiraMono)"
  FONT_DIR="$HOME/.local/share/fonts/$FONT_NAME"
  if nerd_font_registered "$FONT_NAME"; then
    result pass nerd-font "$FONT_NAME detected by fontconfig"
  elif nerd_font_files_present "$FONT_NAME" "$FONT_DIR"; then
    result pass nerd-font "$FONT_NAME files installed at $FONT_DIR"
  else
    result fail nerd-font "$FONT_NAME Nerd Font missing" \
      "rerun: $DOTFILES_SOURCE_DIR/scripts/run-section.sh fonts"
  fi
fi
if selected system; then
  doctor_step "System"
  result warn github-auth "Access unverified; authentication remains manual" \
    "run: dot doctor --readiness --verify-access"
  check_file "$HOME/.ssh/config" ssh-config
fi
if selected theme; then
  doctor_step "Themes"
  check_file "$HOME/.config/btop/themes/catppuccin_mocha.theme" btop-theme
fi

doctor_step "Source, State & Security"
if [[ -n "${DOTFILES_VERSION_PLAN:-}" ]]; then
  if validated_decisions="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/install-policy.py" \
    validate-plan --plan "$DOTFILES_VERSION_PLAN" 2>/dev/null)"; then
    result pass install-decisions "Run-plan backend decisions are internally consistent ($validated_decisions tools)"
  else
    result fail install-decisions "Run-plan decision contract is invalid" "start a new installation run"
  fi
fi
STATE_ROOT="$(managed_state_root)"
if [[ -e "$DOTFILES_SOURCE_DIR/.git" && -r "$DOTFILES_SOURCE_DIR/packages.yaml" ]]; then
  result pass source-integrity "$DOTFILES_SOURCE_DIR"
else
  result fail source-integrity "source is incomplete at $DOTFILES_SOURCE_DIR" \
    "repair with: dot sync --profile base"
fi
if [[ -d "$STATE_ROOT" && ! -L "$STATE_ROOT" && -w "$STATE_ROOT" ]]; then
  result pass state-directory "$STATE_ROOT is writable"
elif [[ ! -e "$STATE_ROOT" && ! -L "$STATE_ROOT" ]]; then
  result warn state-directory "$STATE_ROOT does not exist yet" \
    "run bootstrap to initialize private state"
else
  result fail state-directory "$STATE_ROOT is not writable" \
    "restore ownership with: sudo chown -R \"${USER:-user}\":\"${USER:-user}\" \"$STATE_ROOT\""
fi
check_private_mode "$STATE_ROOT" state-directory-mode
check_ledger "$STATE_ROOT/installed.tsv"
check_private_mode "$STATE_ROOT/installed.tsv" install-ledger-mode
for local_file in \
  "$HOME/.config/dotfiles/local.zsh" \
  "$HOME/.config/dotfiles/local.tmux.conf" \
  "$HOME/.config/dotfiles/machine.conf" \
  "$HOME/.config/git/config.local" \
  "$HOME/.ssh/config.local"; do
  check_private_mode "$local_file" "local-$(basename "$local_file")"
done
if [[ -n "$(find "$DOTFILES_SOURCE_DIR" -path "$DOTFILES_SOURCE_DIR/.git" -prune -o \
  -type f \( -name 'encrypted_*' -o -name 'key.txt' \) -print -quit)" ]]; then
  result fail secret-boundary "encrypted payload or age identity found in public source" \
    "remove identities and encrypted payloads from the public repository"
else
  result pass secret-boundary "public source is credential-free"
fi

if [[ "$JSON_OUTPUT" == false ]]; then
  printf '\n%b-- Doctor Summary --%b\n' "$BOLD" "$NC"
  printf '  Checks: %s  Warnings: %s  Failures: %s\n' "$CHECKS" "$WARNINGS" "$FAILURES"
fi

if [[ "$JSON_OUTPUT" == true ]]; then
  python3 - "$RESULTS" "$CHECKS" "$WARNINGS" "$FAILURES" \
    "$(get_platform)" "$DOTFILES_SOURCE_DIR" "$SECTIONS" <<'PY'
import json
import sys

path, checks, warnings, failures, platform, source, sections = sys.argv[1:]
results = []
with open(path, encoding="utf-8") as handle:
    for line in handle:
        state, name, detail, remedy = line.rstrip("\n").split("\t", 3)
        item = {"state": state, "name": name, "detail": detail}
        if remedy:
            item["remedy"] = remedy
        results.append(item)
print(json.dumps({
    "schema_version": 1,
    "healthy": int(failures) == 0,
    "platform": platform,
    "source": source,
    "sections": sections.split(","),
    "checks": int(checks),
    "warnings": int(warnings),
    "failures": int(failures),
    "results": results,
}, indent=2))
PY
fi

if [[ "$FAILURES" -gt 0 ]]; then
  exit 1
fi
if [[ "$STRICT" == true && "$WARNINGS" -gt 0 ]]; then
  exit 1
fi
if [[ "$ACCEPTANCE" == true ]]; then
  [[ "$JSON_OUTPUT" == true ]] || log_success "Selected installation contract is healthy"
fi
