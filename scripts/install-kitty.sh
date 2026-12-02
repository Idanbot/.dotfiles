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

active_kitty="$(command -v kitty 2>/dev/null || true)"
current=""
if [[ -x "$TARGET/bin/kitty" ]]; then
  current="$(observe_version "$TARGET/bin/kitty" --version || true)"
fi
if [[ "$FORCE" == false ]]; then
  decision_blocks_mutation kitty terminal.kitty "$VERSION" "$active_kitty" && exit 0
  if [[ -n "$active_kitty" ]]; then
    active_resolved="$(realpath -m -- "$active_kitty" 2>/dev/null || printf '%s' "$active_kitty")"
    target_resolved="$(realpath -m -- "$TARGET/bin/kitty" 2>/dev/null || printf '%s' "$TARGET/bin/kitty")"
    if [[ "$active_resolved" != "$target_resolved" ]] && ! target_is_owned "$active_kitty"; then
      active_version="$(observe_version "$active_kitty" --version || true)"
      if [[ -n "$(extract_version "$active_version" || true)" ]] && version_ge "$active_version" "$VERSION"; then
        log_skip "Kitty $(extract_version "$active_version") already installed externally at $active_kitty"
      else
        log_warn "Preserving external kitty at $active_kitty; manual migration required"
        ((_PRESERVED++)) || true
      fi
      exit 0
    fi
  fi
  if [[ -e "$TARGET" || -L "$TARGET" ]] && ! target_is_owned "$TARGET"; then
    if [[ -n "$(extract_version "$current" || true)" ]] && version_ge "$current" "$VERSION"; then
      log_skip "Preserving external or modified Kitty $(extract_version "$current") at $TARGET"
    else
      log_warn "Preserving unowned or locally modified Kitty at $TARGET; manual migration required"
      ((_PRESERVED++)) || true
    fi
    exit 0
  fi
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
