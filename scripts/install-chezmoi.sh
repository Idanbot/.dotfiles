#!/usr/bin/env bash
# Install a pinned chezmoi release after verifying its upstream checksum list.

set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

VERSION="${DOTFILES_CHEZMOI_VERSION:-$(package_version bootstrap chezmoi 2.74.0)}"
if command -v chezmoi >/dev/null 2>&1 && version_ge "$(chezmoi --version)" "$VERSION"; then
  log_skip "chezmoi $VERSION already installed or newer"
  exit 0
fi

ARCH="$(get_arch)"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
repo="$(package_release_field bootstrap chezmoi "$VERSION" "$ARCH" repo)"
asset="$(package_release_field bootstrap chezmoi "$VERSION" "$ARCH" asset)"
url="$(package_release_field bootstrap chezmoi "$VERSION" "$ARCH" url)"
checksum_url="$(package_release_field bootstrap chezmoi "$VERSION" "$ARCH" checksum)"
log_info "Installing chezmoi $VERSION"
download_verified "$url" "$tmpdir/$asset" "$checksum_url" "$asset"
tar -xzf "$tmpdir/$asset" -C "$tmpdir" chezmoi
install_managed_binary "$tmpdir/chezmoi" chezmoi "$VERSION" "github:$repo"
log_success "chezmoi $VERSION installed"
