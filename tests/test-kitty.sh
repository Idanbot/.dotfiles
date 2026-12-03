#!/usr/bin/env bash
# Verify Kitty remains versioned, checksum-pinned, updateable, and vertically tabbed.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
CONFIG="$DOTFILES_DIR/dot_config/private_kitty/kitty.conf.tmpl"
INSTALLER="$DOTFILES_DIR/scripts/install-kitty.sh"
DESKTOP="$DOTFILES_DIR/.chezmoiscripts/run_once_11-install-desktop.sh.tmpl"

version="$(awk '/^terminal:$/ { inside=1; next } inside && $1 == "kitty:" { gsub(/"/, "", $2); print $2; exit }' "$DOTFILES_DIR/packages.yaml")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
grep -Fq 'repo: kovidgoyal/kitty' "$DOTFILES_DIR/packages.meta.yaml"
grep -Fq 'integrity: pinned-sha256' "$DOTFILES_DIR/packages.meta.yaml"
grep -Eq 'sha256_amd64: [0-9a-f]{64}$' "$DOTFILES_DIR/packages.meta.yaml"
grep -Eq 'sha256_arm64: [0-9a-f]{64}$' "$DOTFILES_DIR/packages.meta.yaml"
grep -Fq 'download_verified "$URL" "$ARCHIVE" "sha256:$CHECKSUM"' "$INSTALLER"
grep -Fq '"$DOTFILES_SOURCE_DIR/scripts/install-kitty.sh"' "$DESKTOP"
! grep -Fq 'apt_install kitty' "$DESKTOP"

grep -Fq 'tab_bar_edge left' "$CONFIG"
grep -Fq 'update_check_interval 0' "$CONFIG"
! grep -Fq 'update_check_interval 24' "$CONFIG"
grep -Fq 'map ctrl+shift+t new_tab_with_cwd' "$CONFIG"
grep -Fq 'map ctrl+shift+q close_tab' "$CONFIG"
grep -Fq 'map ctrl+shift+space select_tab' "$CONFIG"
release_spec="$(/usr/bin/python3 "$DOTFILES_DIR/scripts/dotfiles/metadata.py" \
  release-spec "$DOTFILES_DIR/packages.meta.yaml" "$DOTFILES_DIR/packages.yaml" terminal.kitty)"
[[ "$release_spec" == 'kovidgoyal/kitty|v{version}|kitty-{version}-{arch}.txz|x86_64|arm64' ]]
grep -Fq 'kitty --version | grep -Fq "kitty $kitty_version "' \
  "$DOTFILES_DIR/tests/e2e/test-install.sh"

# Offline behavioral checks: external/unowned Kitty preservation and owned Kitty upgrade.
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
sed '/^source .*scripts\/lib.sh/d' "$INSTALLER" >"$TMP_ROOT/installer.sh"
mkdir -p "$TMP_ROOT/archive-src/bin" "$TMP_ROOT/archive-src/share/applications"
printf '#!/bin/sh\necho "kitty %s created by fixture"\n' "$version" >"$TMP_ROOT/archive-src/bin/kitty"
printf '#!/bin/sh\necho "kitten %s"\n' "$version" >"$TMP_ROOT/archive-src/bin/kitten"
chmod +x "$TMP_ROOT/archive-src/bin/kitty" "$TMP_ROOT/archive-src/bin/kitten"
printf '[Desktop Entry]\nName=Kitty\nExec=kitty\nIcon=kitty\n' \
  >"$TMP_ROOT/archive-src/share/applications/kitty.desktop"
tar -cJf "$TMP_ROOT/kitty.txz" -C "$TMP_ROOT/archive-src" .

for scenario in external-older external-newer external-unknown unowned-target owned-upgrade; do
  (
    export HOME="$TMP_ROOT/$scenario" DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
    export DOTFILES_STATE_DIR="$HOME/state"
    mkdir -p "$HOME/.local/bin" "$HOME/ext/bin"
    source "$DOTFILES_DIR/scripts/lib.sh"
    export PATH="$HOME/.local/bin:$HOME/ext/bin:/usr/bin:/bin"
    case "$scenario" in
      external-older)
        printf '#!/bin/sh\necho "kitty 0.1.0"\n' >"$HOME/ext/bin/kitty"
        chmod +x "$HOME/ext/bin/kitty"
        ;;
      external-newer)
        printf '#!/bin/sh\necho "kitty 999.0.0"\n' >"$HOME/ext/bin/kitty"
        chmod +x "$HOME/ext/bin/kitty"
        ;;
      external-unknown)
        printf '#!/bin/sh\nexit 37\n' >"$HOME/ext/bin/kitty"
        chmod +x "$HOME/ext/bin/kitty"
        ;;
      unowned-target)
        mkdir -p "$HOME/.local/kitty.app/bin"
        printf '#!/bin/sh\necho "kitty 0.1.0"\n' >"$HOME/.local/kitty.app/bin/kitty"
        chmod +x "$HOME/.local/kitty.app/bin/kitty"
        ;;
      owned-upgrade)
        mkdir -p "$HOME/.local/kitty.app/bin"
        printf '#!/bin/sh\necho "kitty 0.1.0"\n' >"$HOME/.local/kitty.app/bin/kitty"
        chmod +x "$HOME/.local/kitty.app/bin/kitty"
        record_install kitty 0.1.0 github:kovidgoyal/kitty "$HOME/.local/kitty.app"
        ;;
    esac
    export KITTY_TXZ="$TMP_ROOT/kitty.txz" KITTY_CALLS="$HOME/download-calls"
    download_verified() {
      printf 'download\n' >>"$KITTY_CALLS"
      cp "$KITTY_TXZ" "$2"
    }
    bash -c 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; eval "$1"; script="$2"; set --; source "$script"' _ \
      "$(declare -f download_verified)" "$TMP_ROOT/installer.sh" >"$HOME/output" 2>&1
    case "$scenario" in
      external-*)
        [[ ! -e "$KITTY_CALLS" && ! -e "$HOME/.local/kitty.app" && ! -e "$HOME/.local/bin/kitty" ]]
        ;;
      unowned-target)
        [[ ! -e "$KITTY_CALLS" ]]
        grep -Fq '0.1.0' "$HOME/.local/kitty.app/bin/kitty"
        ;;
      owned-upgrade)
        [[ "$(wc -l <"$KITTY_CALLS")" == 1 ]]
        target_is_owned "$HOME/.local/kitty.app"
        target_is_owned "$HOME/.local/bin/kitty"
        target_is_owned "$HOME/.local/bin/kitten"
        target_is_owned "$HOME/.local/share/applications/kitty.desktop"
        "$HOME/.local/bin/kitty" --version | grep -Fq "kitty $version "
        ;;
    esac
  )
done

printf 'Kitty management test passed\n'
