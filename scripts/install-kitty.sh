#!/usr/bin/env bash
# Install the repository-approved Kitty release from its checksum-pinned archive.

set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

VERSION="$(package_version terminal kitty)"
ARCH="$(get_arch)"
CHECKSUM="$(package_metadata terminal kitty "sha256_$ARCH")"
TARGET="$HOME/.local/kitty.app"
FORCE=false

if [[ "${1:-}" == --force ]]; then
  FORCE=true
elif (($#)); then
  printf 'Usage: %s [--force]\n' "${0##*/}" >&2
  exit 2
fi

current="$("$TARGET/bin/kitty" --version 2>/dev/null || true)"
if [[ "$FORCE" == false ]]; then
  decision_blocks_mutation kitty terminal.kitty "$VERSION" && exit 0
fi
if [[ "$FORCE" == false && -x "$TARGET/bin/kitty" ]] && version_ge "$current" "$VERSION"; then
  log_skip "Kitty $VERSION already installed or newer"
  exit 0
fi

REPO="$(package_release_field terminal kitty "$VERSION" "$ARCH" repo)"
ASSET="$(package_release_field terminal kitty "$VERSION" "$ARCH" asset)"
URL="$(package_release_field terminal kitty "$VERSION" "$ARCH" url)"
PARENT="$(dirname "$TARGET")"
mkdir -p "$PARENT"
STAGING="$(mktemp -d "$PARENT/.kitty-install.XXXXXXXX")"
ARCHIVE="$STAGING/$ASSET"
NEW_APP="$STAGING/kitty.app"

cleanup() { rm -rf "$STAGING"; }
trap cleanup EXIT

log_info "Installing Kitty $VERSION from its checksum-pinned release archive"
download_verified "$URL" "$ARCHIVE" "sha256:$CHECKSUM"
mkdir -p "$NEW_APP"
tar -xJf "$ARCHIVE" -C "$NEW_APP"
[[ -x "$NEW_APP/bin/kitty" && -x "$NEW_APP/bin/kitten" ]] || {
  log_error "Kitty archive is missing its expected executables"
  exit 1
}

kitty_probe() {
  "$1/bin/kitty" --version && "$1/bin/kitten" --version
}
install_managed_app "$NEW_APP" "$TARGET" kitty "$VERSION" "github:$REPO" kitty_probe kitty kitten

for desktop_file in kitty.desktop kitty-open.desktop; do
  install_kitty_launcher "$TARGET" "$desktop_file" "$VERSION"
done

log_success "$("$TARGET/bin/kitty" --version) installed"
((_INSTALLED++)) || true
