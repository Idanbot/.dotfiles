#!/usr/bin/env bash
# test-templates.sh — Validates all chezmoi template files and rendered config syntax
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

PASSED=0
FAILED=0
SKIPPED=0

DOTFILES_DIR="${1:-$HOME/.dotfiles}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

pass() {
  echo -e "  ${GREEN}✓${NC} $*"
  ((PASSED++)) || true
}
fail() {
  echo -e "  ${RED}✗${NC} $*"
  ((FAILED++)) || true
}
skip() {
  echo -e "  ${YELLOW}⚠${NC} $*"
  ((SKIPPED++)) || true
}

render_template() {
  local src="$1" dest="$2" is_wsl="$3"
  awk -v is_wsl="$is_wsl" -v source_dir="$DOTFILES_DIR" '
    function emit(line) {
      gsub(/{{ \.chezmoi\.sourceDir }}/, source_dir, line)
      gsub(/{{ \.chezmoi\.sourceFile }}/, source_dir, line)
      gsub(/{{ \.sessionizer_dirs \| quote }}/, "\"~/Code ~/Scripts ~/Education\"", line)
      gsub(/{{ \.sessionizer_dirs }}/, "~/Code ~/Scripts ~/Education", line)
      gsub(/{{ \.email }}/, "test@example.com", line)
      gsub(/{{ \.name }}/, "Test User", line)
      gsub(/{{ include "packages.yaml" \| sha256sum }}/, "test-packages-hash", line)
      print line
    }
    /^[[:space:]]*{{-? if \.is_wsl }}[[:space:]]*$/ { stack[++depth] = include; include = include && (is_wsl == "true"); next }
    /^[[:space:]]*{{ if not \.is_wsl }}[[:space:]]*$/ { stack[++depth] = include; include = include && (is_wsl != "true"); next }
    /^[[:space:]]*{{-? else }}[[:space:]]*$/ { parent = stack[depth]; include = parent && !include; next }
    /^[[:space:]]*{{-? end }}[[:space:]]*$/ { include = stack[depth--]; next }
    BEGIN { include = 1; depth = 0 }
    { if (include) emit($0) }
  ' "$src" >"$dest"
}

echo -e "\n${BOLD}══ Template Validation Test ══${NC}\n"

while IFS= read -r -d '' tmpl; do
  set +o pipefail
  opens=$(grep -o '{{' "$tmpl" 2>/dev/null | wc -l)
  closes=$(grep -o '}}' "$tmpl" 2>/dev/null | wc -l)
  set -o pipefail
  if [[ "$opens" -ne "$closes" ]]; then
    fail "$tmpl: unbalanced delimiters ({{ = $opens, }} = $closes)"
  else
    pass "$tmpl has balanced delimiters ($opens template expressions)"
  fi
done < <(find "$DOTFILES_DIR" -name '*.tmpl' -print0)

for profile in native wsl; do
  is_wsl=false
  [[ "$profile" == "wsl" ]] && is_wsl=true
  echo -e "\n${BOLD}── Rendered Syntax ($profile) ──${NC}"

  while IFS= read -r -d '' tmpl; do
    rel=${tmpl#"$DOTFILES_DIR"/}
    rendered="$TMP_DIR/${profile}-${rel//\//__}"
    render_template "$tmpl" "$rendered" "$is_wsl"

    case "$rel" in
      .chezmoiscripts/*.tmpl | dot_local/bin/*.tmpl)
        if bash -n "$rendered"; then
          pass "$rel renders as valid shell"
        else
          fail "$rel renders with shell syntax errors"
        fi
        ;;
      dot_tmux.conf.tmpl)
        if command -v tmux >/dev/null 2>&1; then
          socket="$TMP_DIR/tmux-$profile.sock"
          # Parse only: a syntax test must not start installed TPM plugins.
          tmux -S "$socket" -f /dev/null new-session -d -s syntax 'sleep 60'
          if tmux -S "$socket" source-file -n "$rendered"; then
            pass "$rel renders as valid tmux config"
          else
            fail "$rel renders with tmux syntax errors"
          fi
          tmux -S "$socket" kill-server
        else
          skip "tmux not installed; skipped rendered tmux parse"
        fi
        ;;
      dot_gitconfig.tmpl)
        if git config --file "$rendered" --list >/dev/null; then
          pass "$rel renders as valid gitconfig"
        else
          fail "$rel renders with gitconfig syntax errors"
        fi
        ;;
    esac
  done < <(find "$DOTFILES_DIR" -name '*.tmpl' -print0)
done

mkdir -p "$TMP_DIR/pin-source"
for pin in "$(yq -r '.terminal.tmuxp' "$DOTFILES_DIR/packages.yaml")" 99.1.2; do
  printf 'terminal:\n  tmuxp: "%s"\n' "$pin" >"$TMP_DIR/pin-source/packages.yaml"
  actual="$(chezmoi execute-template --source="$TMP_DIR/pin-source" <"$DOTFILES_DIR/dot_config/dotfiles/tmuxp-version.tmpl")"
  if [[ "$actual" == "$pin" ]]; then
    pass "tmuxp runtime configuration renders manifest pin $pin"
  else
    fail "tmuxp runtime configuration differs from manifest"
  fi
done

echo -e "\n${BOLD}── WSL Override, Ignore, and Neovim Contracts ──${NC}"

if command -v chezmoi >/dev/null 2>&1; then
  wsl_override_ok=true
  render_chezmoi_config() {
    local wsl_env="$1" kernel="$2"
    if [[ "$wsl_env" == unset ]]; then
      env -u DOTFILES_WSL chezmoi execute-template --init \
        --promptString="Full name=Test User" \
        --promptString="Git email=test@example.com" \
        --promptString="tmux-sessionizer search dirs (space-separated)=~/Code" \
        --override-data "{\"chezmoi\":{\"os\":\"linux\",\"kernel\":{\"osrelease\":\"$kernel\"}}}" \
        <"$DOTFILES_DIR/.chezmoi.yaml.tmpl"
    else
      DOTFILES_WSL="$wsl_env" chezmoi execute-template --init \
        --promptString="Full name=Test User" \
        --promptString="Git email=test@example.com" \
        --promptString="tmux-sessionizer search dirs (space-separated)=~/Code" \
        --override-data "{\"chezmoi\":{\"os\":\"linux\",\"kernel\":{\"osrelease\":\"$kernel\"}}}" \
        <"$DOTFILES_DIR/.chezmoi.yaml.tmpl"
    fi
  }

  for val in false 0 no; do
    rendered_cfg="$(render_chezmoi_config "$val" "6.6.0-microsoft-standard-WSL2")"
    grep -Fxq '  is_wsl: false' <<<"$rendered_cfg" &&
      grep -Fxq '  is_native: true' <<<"$rendered_cfg" || wsl_override_ok=false
  done
  for val in true 1 yes; do
    rendered_cfg="$(render_chezmoi_config "$val" "6.8.0-generic")"
    grep -Fxq '  is_wsl: true' <<<"$rendered_cfg" &&
      grep -Fxq '  is_native: false' <<<"$rendered_cfg" || wsl_override_ok=false
  done
  grep -Fxq '  is_wsl: true' <<<"$(render_chezmoi_config unset "6.6.0-microsoft-standard-WSL2")" ||
    wsl_override_ok=false
  grep -Fxq '  is_wsl: false' <<<"$(render_chezmoi_config unset "6.8.0-generic")" ||
    wsl_override_ok=false
  if [[ "$wsl_override_ok" == true ]]; then
    pass ".chezmoi.yaml.tmpl honors explicit DOTFILES_WSL on microsoft and generic kernels"
  else
    fail ".chezmoi.yaml.tmpl failed explicit DOTFILES_WSL / kernel detection"
  fi

  ignore_wsl="$(chezmoi execute-template --override-data '{"is_wsl":true}' <"$DOTFILES_DIR/.chezmoiignore")"
  ignore_native="$(chezmoi execute-template --override-data '{"is_wsl":false}' <"$DOTFILES_DIR/.chezmoiignore")"
  if grep -Fxq '.config/kitty/' <<<"$ignore_wsl" &&
    grep -Fxq '.config/ghostty/' <<<"$ignore_wsl" &&
    ! grep -Fxq '.config/kitty/' <<<"$ignore_native" &&
    ! grep -Fxq '.config/ghostty/' <<<"$ignore_native"; then
    pass ".chezmoiignore excludes both kitty and ghostty only on WSL"
  else
    fail ".chezmoiignore GUI exclusion mismatch"
  fi
else
  skip "chezmoi unavailable; skipped .chezmoi.yaml.tmpl and .chezmoiignore render checks"
fi

if grep -Fq 'miniai_disable = true' "$DOTFILES_DIR/dot_config/nvim/lua/plugins/mini-ai-safety.lua" &&
  ! grep -Fq 'opts.disable' "$DOTFILES_DIR/dot_config/nvim/lua/plugins/mini-ai-safety.lua"; then
  pass "mini-ai-safety.lua uses buffer-local miniai_disable autocmd"
else
  fail "mini-ai-safety.lua still uses invalid opts.disable"
fi

if grep -Fq 'cmd = "VimBeBetter"' "$DOTFILES_DIR/dot_config/nvim/lua/plugins/core.lua" &&
  ! grep -Fq 'vim_be_better_log_file' "$DOTFILES_DIR/dot_config/nvim/lua/plugins/core.lua" &&
  ! grep -Fq 'ThePrimeagen/refactoring.nvim' "$DOTFILES_DIR/dot_config/nvim/lua/plugins/core.lua" &&
  jq -e '(.extras | index("lazyvim.plugins.extras.editor.aerial")) != null and (.extras | index("lazyvim.plugins.extras.editor.outline")) == null' \
    "$DOTFILES_DIR/dot_config/nvim/lazyvim.json" >/dev/null; then
  pass "Neovim plugin spec removes eager logging and duplicate refactoring/outline extras"
else
  fail "Neovim plugin spec still contains eager or duplicate plugins"
fi

if ! grep -Fq -- '--branch=stable' "$DOTFILES_DIR/dot_config/nvim/lua/config/lazy.lua" &&
  grep -Fq '#vim.api.nvim_list_uis() > 0' "$DOTFILES_DIR/dot_config/nvim/lua/config/lazy.lua" &&
  grep -Fq 'enabled = false' "$DOTFILES_DIR/dot_config/nvim/lua/config/lazy.lua"; then
  pass "lazy.lua pins lazy.nvim bootstrap, guards headless UI prompt, and disables background checker"
else
  fail "lazy.lua retains mutable bootstrap, unguarded getchar, or background update checker"
fi

nvim_home="$TMP_DIR/nvim-home"
nvim_bin="$TMP_DIR/nvim-bin"
mkdir -p "$nvim_home/.config/nvim" "$nvim_bin"
printf '{"lazy.nvim":{"branch":"main","commit":"85c7ff3711b730b4030d03144f6db6375044ae82"}}\n' \
  >"$nvim_home/.config/nvim/lazy-lock.json"
cat >"$nvim_bin/nvim" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_NVIM_LOG"
if [[ "${MOCK_MUTATE_LOCK:-0}" == 1 && " $* " != *" --clean "* ]]; then
  printf '{"lazy.nvim":{"branch":"main","commit":"0000000000000000000000000000000000000000"}}\n' \
    >"$HOME/.config/nvim/lazy-lock.json"
fi
EOF
chmod +x "$nvim_bin/nvim"
export MOCK_NVIM_LOG="$TMP_DIR/nvim-calls.log"
: >"$MOCK_NVIM_LOG"
if HOME="$nvim_home" PATH="$nvim_bin:$PATH" \
  bash "$DOTFILES_DIR/scripts/validate-neovim.sh" --sync >/dev/null 2>&1 &&
  grep -Fq '+Lazy! restore' "$MOCK_NVIM_LOG" &&
  ! grep -Fq '+Lazy! sync' "$MOCK_NVIM_LOG" &&
  ! HOME="$nvim_home" MOCK_MUTATE_LOCK=1 PATH="$nvim_bin:$PATH" \
    bash "$DOTFILES_DIR/scripts/validate-neovim.sh" --sync >/dev/null 2>&1; then
  pass "validate-neovim.sh --sync runs '+Lazy! restore' and fails if lazy-lock.json mutates"
else
  fail "validate-neovim.sh --sync failed lock-restore verification"
fi

echo -e "\n${BOLD}── Results ──${NC}"
echo -e "  ${GREEN}Passed:${NC}  $PASSED"
echo -e "  ${YELLOW}Skipped:${NC} $SKIPPED"
echo -e "  ${RED}Failed:${NC}  $FAILED"

if [[ $FAILED -gt 0 ]]; then
  echo -e "\n${RED}${BOLD}TEMPLATE TESTS FAILED${NC}"
  exit 1
fi

echo -e "\n${GREEN}${BOLD}ALL TEMPLATES VALID${NC}"
