#!/usr/bin/env bash
# Ensure the pinned prompt renderer is present without requiring a full install.
set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

VERSION="${DOTFILES_STARSHIP_VERSION:-$(package_version core starship)}"
if command -v starship >/dev/null 2>&1 &&
  version_ge "$(starship --version 2>/dev/null || true)" "$VERSION"; then
  log_skip "starship $VERSION already installed or newer"
  exit 0
fi

ARCH="$(get_arch)"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
asset="$(package_release_field core starship "$VERSION" "$ARCH" asset)"
url="$(package_release_field core starship "$VERSION" "$ARCH" url)"
checksum="$(package_release_field core starship "$VERSION" "$ARCH" checksum)"
log_info "Installing starship $VERSION validator"
download_verified "$url" "$temporary/$asset" "$checksum" "$asset"
tar --no-same-owner -xzf "$temporary/$asset" -C "$temporary" starship
chmod +x "$temporary/starship"
"$temporary/starship" --version >/dev/null
bin_dir="${DOTFILES_BIN_DIR:-$HOME/.local/bin}"
mkdir -p "$bin_dir"
install -m 0755 "$temporary/starship" "$bin_dir/starship"
log_success "starship $VERSION validator installed"
