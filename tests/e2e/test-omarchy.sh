#!/usr/bin/env bash
# Live Arch packages, synthetic Omarchy checkout and desktop sentinels.
set -euo pipefail
[[ -e /.dockerenv && "$HOME" == /home/fixture && "$EUID" != 0 ]]
export PATH="$HOME/.local/bin:$PATH"
export OMARCHY_PATH="$HOME/.local/share/omarchy"
mkdir -p "$OMARCHY_PATH/bin" "$HOME/.config/hypr" "$HOME/.config/omarchy" "$HOME/.config/nvim" \
  "$HOME/.config/chezmoi" "$HOME/.ssh" "$HOME/.local/bin"
printf 'fixture\n' >"$OMARCHY_PATH/version"
printf '#!/bin/sh\nexit 92\n' >"$OMARCHY_PATH/bin/omarchy-version"
chmod 755 "$OMARCHY_PATH/bin/omarchy-version"
cd "$HOME"
protected=(.config/hypr/hyprland.conf .config/omarchy/current .config/nvim/init.lua .bashrc
  .zshrc .bash_history .zsh_history .ssh/config .ssh/id_fixture .config/chezmoi/chezmoi.yaml
  .local/bin/fzf-preview.sh .tmux.conf .local/share/omarchy/version)
for file in "${protected[@]}"; do
  printf 'fixture %s\n' "$file" >"$file"
done
snapshot() {
  sha256sum "${protected[@]}" /etc/pacman.conf
  stat -c '%n %a %i %y' "${protected[@]}"
}
snapshot >/tmp/preserved
state="$HOME/.local/state/dotfiles"
install=(/dotfiles/scripts/install.sh --profile omarchy)
"${install[@]}" --print-plan >/tmp/preview
grep -q '^install extra/hyperfine ' /tmp/preview
[[ ! -e "$state" ]]
"${install[@]}" --yes >/tmp/first 2>&1 || {
  tail -n 25 /tmp/first
  exit 1
}
pacman -Q hyperfine git-delta fd ripgrep tmux neovim
dot doctor --json | jq -e '.healthy and .platform=="arch-omarchy-native" and .warnings==1'
dot sync --print-plan >/tmp/sync
grep -q '^profile=omarchy$' /tmp/sync
dot backup verify latest
first="$(stat -c %i "$HOME/.local/bin/dot")"
backup="$(readlink "$state/backups/latest")"
"${install[@]}" --yes >/tmp/second 2>&1 || {
  tail -n 25 /tmp/second
  exit 1
}
[[ "$first" == "$(stat -c %i "$HOME/.local/bin/dot")" ]]
[[ "$backup" == "$(readlink "$state/backups/latest")" ]]
dot reconcile --dry-run >/tmp/reconcile
if grep -q '^install ' /tmp/reconcile; then exit 1; fi
snapshot | cmp - /tmp/preserved
jq -es 'length == 2 and all(.status=="success" and .platform=="arch-omarchy-native")' "$state"/runs/*/summary.json
dot restore latest --force >/tmp/restore
[[ ! -e "$HOME/.local/bin/dot" && ! -e "$HOME/.local/bin/tmux-cheat-sheet" ]]
snapshot | cmp - /tmp/preserved
pacman -Q hyperfine >/dev/null
printf 'Arch pacman installation, repeat run, restore and Omarchy preservation passed\n'
