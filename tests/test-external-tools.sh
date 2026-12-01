#!/usr/bin/env bash
# Download and apply every checksum-pinned chezmoi external in isolation.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
export HOME="$TMP_ROOT/home"
export DOTFILES_STATE_DIR="$TMP_ROOT/state"
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
export DOTFILES_WSL=false
# shellcheck source=scripts/lib.sh
source "$DOTFILES_DIR/scripts/lib.sh"
# shellcheck source=scripts/chezmoi-network.sh
source "$DOTFILES_DIR/scripts/chezmoi-network.sh"
mkdir -p "$HOME" "$TMP_ROOT/destination"

fzf_pin="$(package_version core fzf)"
grep -Fq "url: \"https://codeload.github.com/junegunn/fzf/tar.gz/refs/tags/v${fzf_pin}\"" \
  "$DOTFILES_DIR/.chezmoiexternal.yaml" || {
  printf 'Manifest core.fzf (%s) disagrees with .chezmoiexternal.yaml\n' "$fzf_pin" >&2
  exit 1
}

"$DOTFILES_DIR/scripts/install-chezmoi.sh" >/dev/null
export PATH="$HOME/.local/bin:$PATH"
chezmoi init \
  --source="$DOTFILES_DIR" \
  --promptString='Full name=External Smoke' \
  --promptString='Git email=external-smoke@example.invalid' \
  --promptString='tmux-sessionizer search dirs (space-separated)=~/Code'
chezmoi_with_retry apply \
  --source="$DOTFILES_DIR" \
  --destination="$TMP_ROOT/destination" \
  --include=dirs,externals \
  --force

for target in \
  .oh-my-zsh/oh-my-zsh.sh \
  .oh-my-zsh/custom/plugins/zsh-autosuggestions/zsh-autosuggestions.zsh \
  .oh-my-zsh/custom/plugins/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh \
  .oh-my-zsh/custom/plugins/fzf-tab/fzf-tab.plugin.zsh \
  .oh-my-zsh/custom/plugins/you-should-use/you-should-use.plugin.zsh \
  .tmux/plugins/tpm/tpm \
  .tmux/plugins/tmux-prefix-highlight/prefix_highlight.tmux \
  .tmux/plugins/tmux-resurrect/resurrect.tmux \
  .tmux/plugins/tmux-continuum/continuum.tmux \
  .tmux/plugins/tmux-battery/battery.tmux \
  .fzf/install; do
  [[ -f "$TMP_ROOT/destination/$target" ]] || {
    printf 'External target is missing: %s\n' "$target" >&2
    exit 1
  }
done

printf 'Chezmoi external smoke passed\n'
