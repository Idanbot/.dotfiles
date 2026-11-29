#!/usr/bin/env bash
# test-install-options.sh - Validate bootstrap install profile and flag planning
set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
INSTALL_SCRIPT="$DOTFILES_DIR/scripts/install.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
NC='\033[0m'

FAILED=0
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

run_plan() {
  "$INSTALL_SCRIPT" "$@" --print-plan
}

assert_plan() {
  local label="$1" expected_mode="$2" expected_sections="$3" expected_apply="$4"
  shift 4
  local output
  if ! output=$(run_plan "$@" 2>&1); then
    echo -e "  ${RED}✗${NC} $label failed"
    echo "$output"
    FAILED=1
    return
  fi
  local standalone
  standalone="$(cd "$TMP_ROOT" && HOME="$TMP_ROOT" DOTFILES_SOURCE_OVERRIDE='' bash -s -- "$@" --print-plan <"$INSTALL_SCRIPT")"
  if [[ "$standalone" != "$output" ]]; then
    printf 'Standalone/file-backed plan mismatch: %s\n' "$label" >&2
    FAILED=1
    return
  fi

  if grep -Fxq "mode=$expected_mode" <<<"$output" &&
    grep -Fxq "sections=$expected_sections" <<<"$output" &&
    grep -Fxq "apply_scripts=$expected_apply" <<<"$output"; then
    echo -e "  ${GREEN}✓${NC} $label"
  else
    echo -e "  ${RED}✗${NC} $label produced unexpected plan"
    echo "$output"
    FAILED=1
  fi
}

assert_menu_plan() {
  local label="$1" input="$2" expected_mode="$3" expected_sections="$4" expected_apply="$5"
  local output
  if ! output=$(printf '%b' "$input" | "$INSTALL_SCRIPT" --menu --print-plan 2>&1); then
    echo -e "  ${RED}✗${NC} $label failed"
    echo "$output"
    FAILED=1
    return
  fi

  if grep -Fxq "mode=$expected_mode" <<<"$output" &&
    grep -Fxq "sections=$expected_sections" <<<"$output" &&
    grep -Fxq "apply_scripts=$expected_apply" <<<"$output"; then
    echo -e "  ${GREEN}✓${NC} $label"
  else
    echo -e "  ${RED}✗${NC} $label produced unexpected plan"
    echo "$output"
    FAILED=1
  fi
}

assert_failure() {
  local label="$1"
  shift
  if "$INSTALL_SCRIPT" "$@" --print-plan >/tmp/dotfiles-install-options.err 2>&1; then
    echo -e "  ${RED}✗${NC} $label should have failed"
    FAILED=1
  else
    echo -e "  ${GREEN}✓${NC} $label"
  fi
  rm -f /tmp/dotfiles-install-options.err
}

assert_output_contains() {
  local label="$1" expected="$2"
  shift 2
  local output
  if ! output=$("$INSTALL_SCRIPT" "$@" 2>&1); then
    echo -e "  ${RED}✗${NC} $label failed"
    echo "$output"
    FAILED=1
    return
  fi
  if grep -Fq -- "$expected" <<<"$output"; then
    echo -e "  ${GREEN}✓${NC} $label"
  else
    echo -e "  ${RED}✗${NC} $label missing expected output: $expected"
    echo "$output"
    FAILED=1
  fi
}

FULL_SECTIONS="detect,core,zsh,terminal,languages,history,cloud,tmux,neovim,ai,media,fonts,desktop,system,theme,vscode,services"
MINIMAL_SECTIONS="detect,core"
BASE_SECTIONS="detect,core,zsh,terminal"

echo -e "\n${BOLD}══ Install Option Plans ══${NC}\n"

assert_plan "default full plan" profile "$FULL_SECTIONS" false
assert_plan "explicit full plan" profile "$FULL_SECTIONS" false --full
assert_plan "minimal profile" profile "$MINIMAL_SECTIONS" false --profile minimal
assert_plan "minimal profile equals syntax" profile "$MINIMAL_SECTIONS" false --profile=minimal
assert_plan "base-only plan" profile "$BASE_SECTIONS" false --base-only
assert_plan "base plus languages/tmux" profile "detect,core,zsh,terminal,languages,tmux" false --with languages,tmux
assert_plan "base plus cloud pulls languages" profile "detect,core,zsh,terminal,languages,cloud" false --with cloud
assert_plan "base plus equals syntax and dependency" profile "detect,core,zsh,terminal,languages,neovim,ai" false --with=ai,neovim
assert_plan "exact sections" custom "core,languages" false --sections core,languages
assert_plan "exact sections equals syntax sorted" custom "core,languages" false --sections=languages,core
assert_plan "full without heavy sections" profile "detect,core,zsh,terminal,languages,history,tmux,neovim,ai,media,fonts,desktop,system,theme,services" false --full --without cloud,vscode
assert_plan "yes defaults to full" profile "$FULL_SECTIONS" false --yes
assert_plan "developer profile" profile "detect,core,zsh,terminal,languages,history,tmux,neovim,system,theme,services" false --profile developer
assert_plan "agent profile" profile "detect,core,zsh,terminal,languages,history,tmux,neovim,ai,system,theme,services" false --profile agent
assert_plan "cloud profile" profile "detect,core,zsh,terminal,languages,history,cloud,tmux,neovim,system,theme,services" false --profile cloud
assert_menu_plan "menu full" '1\n' profile "$FULL_SECTIONS" false
assert_menu_plan "menu minimal" '2\n' profile "$MINIMAL_SECTIONS" false
assert_menu_plan "menu base" '3\n' profile "$BASE_SECTIONS" false
assert_menu_plan "menu developer" '4\n' profile "detect,core,zsh,terminal,languages,history,tmux,neovim,system,theme,services" false
assert_menu_plan "menu agent" '5\n' profile "detect,core,zsh,terminal,languages,history,tmux,neovim,ai,system,theme,services" false
assert_menu_plan "menu cloud" '6\n' profile "detect,core,zsh,terminal,languages,history,cloud,tmux,neovim,system,theme,services" false
assert_menu_plan "menu exact selected" '7\ncore,languages\n' custom "core,languages" false
assert_output_contains "backup conflict policy" "conflict_policy=backup" --profile base --conflict-policy backup --print-plan
assert_output_contains "skip conflict policy equals syntax" "conflict_policy=skip" --profile base --conflict-policy=skip --print-plan
assert_output_contains "abort conflict policy" "conflict_policy=abort" --profile base --conflict-policy abort --print-plan
assert_output_contains "list options" "All sections: $FULL_SECTIONS" --list-options
assert_output_contains "list Ubuntu releases" "24.04 or 26.04 LTS" --list-options
assert_output_contains "list Termux preview" "--profile termux --print" --list-options
assert_output_contains "help" "Usage: scripts/install.sh [options]" --help
assert_output_contains "help lists Termux preview" "Preview SSH config without writing files" --help
assert_output_contains "Termux help" "Existing SSH configs are preserved." --profile=termux --help
assert_output_contains "Termux help after --source" "Existing SSH configs are preserved." --source "$DOTFILES_DIR" --profile termux --help
assert_output_contains "Termux help before --profile=termux" "Existing SSH configs are preserved." --help --profile=termux --source="$DOTFILES_DIR"
assert_failure "missing only section rejected" --only
assert_failure "unknown section rejected" --sections nope
assert_failure "unknown option rejected" --bogus
assert_failure "invalid conflict policy rejected" --profile base --conflict-policy overwrite
assert_failure "required language dependency cannot be excluded" --with ai --without languages
assert_failure "cloud language dependency cannot be excluded" --with cloud --without languages

menu_home="$TMP_ROOT/menu-home"
mkdir -p "$menu_home/.config/dotfiles"
printf 'profile=minimal\n' >"$menu_home/.config/dotfiles/machine.conf"
machine_plan="$(HOME="$menu_home" XDG_CONFIG_HOME="$menu_home/.config" "$INSTALL_SCRIPT" --print-plan)"
if grep -Fxq "sections=$MINIMAL_SECTIONS" <<<"$machine_plan"; then
  echo -e "  ${GREEN}✓${NC} machine.conf applies by default"
else
  echo -e "  ${RED}✗${NC} machine.conf did not apply by default"
  FAILED=1
fi
menu_override_plan="$(printf '3\n' | HOME="$menu_home" XDG_CONFIG_HOME="$menu_home/.config" "$INSTALL_SCRIPT" --menu --print-plan)"
if grep -Fxq "sections=$BASE_SECTIONS" <<<"$menu_override_plan"; then
  echo -e "  ${GREEN}✓${NC} --menu overrides existing machine.conf"
else
  echo -e "  ${RED}✗${NC} --menu was bypassed by existing machine.conf"
  echo "$menu_override_plan"
  FAILED=1
fi

if [[ $FAILED -gt 0 ]]; then
  echo -e "\n${RED}${BOLD}INSTALL OPTION TESTS FAILED${NC}"
  exit 1
fi

echo -e "\n${GREEN}${BOLD}INSTALL OPTION TESTS PASSED${NC}"
