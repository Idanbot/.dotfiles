#!/usr/bin/env bash
# Offline denial, preservation and resume paths. The live suite tests real pacman.
set -euo pipefail
root="${1:-/dotfiles}"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
export HOME="$temp/home" DOTFILES_STATE_DIR="$temp/state" DOTFILES_OS_RELEASE_FILE="$temp/os-release"
export PATH="$HOME/.local/bin:$temp/bin:/usr/bin:/bin" DOTFILES_WSL=false
export OMARCHY_PATH="$HOME/.local/share/omarchy"
export CALLS="$temp/calls"
mkdir -p "$HOME/.local/bin" "$temp/bin" "$OMARCHY_PATH/bin"
printf 'ID=arch\n' >"$DOTFILES_OS_RELEASE_FILE"
install=("$root/scripts/install.sh" --profile omarchy)
denied() {
  if "$@" >"$temp/output" 2>&1; then
    printf 'Unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}
for name in apt-get dpkg chezmoi yay paru chsh systemctl; do
  printf '#!/bin/sh\necho forbidden >>"$CALLS"\nexit 91\n' >"$temp/bin/$name"
done
cat >"$temp/bin/pacman-conf" <<'MOCK'
#!/bin/sh
if [ "${BAD_SIG:-}" = true ]; then echo PackageOptional; else printf 'PackageRequired\nPackageTrustedOnly\n'; fi
MOCK
cat >"$temp/bin/pacman" <<'MOCK'
#!/bin/bash
case "$1" in
  -Qq) echo git ;;
  -Sp)
    while [[ "$1" != -- ]]; do shift; done
    shift
    for pkg in "$@"; do
      printf '%s %s\n' "$pkg" "${PKG_VERSION:-1}"
    done
    [[ -z "${BAD_DEP:-}" ]] || echo "$BAD_DEP 1"
    ;;
  *) echo forbidden >>"$CALLS"; exit 91 ;;
esac
MOCK
cat >"$temp/bin/sudo" <<'MOCK'
#!/bin/bash
set -eu
echo "$*" >>"$CALLS"
[[ "$*" == "-- /usr/bin/pacman -S --needed --noconfirm -- extra/duf" ]]
[[ "${FAIL_PACMAN:-}" != true ]] || exit 13
ln -s /bin/true "$(dirname "$CALLS")/bin/duf"
MOCK
for command in gh zoxide direnv delta hyperfine fzf fd rg bat eza btop lazygit less tmux nvim; do
  ln -s /bin/true "$temp/bin/$command"
done
chmod +x "$temp/bin/"{pacman,pacman-conf,sudo,apt-get,dpkg,chezmoi,yay,paru,chsh,systemctl}
denied "${install[@]}" --yes
printf 'fixture\n' >"$OMARCHY_PATH/version"
cp /bin/true "$OMARCHY_PATH/bin/omarchy-version"
DOTFILES_WSL=true denied "${install[@]}" --yes
WSL_DISTRO_NAME=fixture denied "${install[@]}" --yes
DOTFILES_ALLOW_UNSUPPORTED=1 denied "$root/scripts/install.sh" --profile base --yes
denied "${install[@]}" --with cloud --yes
denied "${install[@]}" --only core --yes
denied "${install[@]}" --no-doctor --yes
denied "${install[@]}" --conflict-policy backup --yes
printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$DOTFILES_OS_RELEASE_FILE"
denied "${install[@]}" --yes
printf 'ID=arch\n' >"$DOTFILES_OS_RELEASE_FILE"
BAD_SIG=true denied "${install[@]}" --print-plan
BAD_DEP=omarchy/untrusted denied "${install[@]}" --print-plan
BAD_DEP=extra/git denied "${install[@]}" --print-plan
"${install[@]}" --print-plan >"$temp/preview"
grep -q '^install extra/duf 1$' "$temp/preview"
[[ ! -e "$CALLS" && ! -e "$DOTFILES_STATE_DIR" ]]
ln -s "$HOME/missing" "$HOME/.local/bin/tmux-cheat-sheet"
FAIL_PACMAN=true denied "${install[@]}" --yes
[[ ! -f "$HOME/.local/bin/dot" && -s "$DOTFILES_STATE_DIR/runs/latest" ]]
PKG_VERSION=2 denied "${install[@]}" --resume --yes
grep -q 'transaction changed' "$temp/output"
[[ "$(wc -l <"$CALLS")" == 1 ]]
"$root/scripts/install.sh" --resume --yes >"$temp/resumed"
[[ -L "$HOME/.local/bin/tmux-cheat-sheet" && ! -e "$HOME/missing" ]]
dot doctor --json | jq -e '.healthy and .warnings == 1' >/dev/null
denied dot sync --profile full
denied dot profile base
denied dot workspace
printf 'modified\n' >"$HOME/.local/bin/fzf-preview.sh"
dot reconcile >"$temp/reconcile"
grep -Fxq modified "$HOME/.local/bin/fzf-preview.sh"
dot doctor --json | jq -e '.warnings==2' >/dev/null
[[ "$(wc -l <"$CALLS")" == 2 ]]
dot backup verify latest >/dev/null
# A different command called dot (for example Graphviz) must not be shadowed.
rm "$HOME/.local/bin/dot"
ln -s /bin/true "$temp/bin/dot"
"${install[@]}" --yes >"$temp/preserve"
[[ ! -e "$HOME/.local/bin/dot" ]]
"$root/dot_local/bin/executable_dot" doctor --json | jq -e '.warnings==3' >/dev/null
printf 'Omarchy selection, package policy, preservation and resume passed\n'
