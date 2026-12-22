#!/usr/bin/env bash
# Verify mutable vendor installers against explicitly approved checksums.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"

# shellcheck source=scripts/lib.sh
source "$DOTFILES_DIR/scripts/lib.sh"

verify_installer() {
  local section="$1" key="$2" filename="$3" url expected
  [[ "$(package_metadata "$section" "$key" source)" == install_script ]]
  [[ "$(package_metadata "$section" "$key" integrity)" == pinned-sha256 ]]
  url="$(package_metadata "$section" "$key" url)"
  expected="$(package_metadata "$section" "$key" sha256)"
  download_verified "$url" "$TMP_ROOT/$filename" "sha256:$expected" "$filename"
}

verify_installer \
  ai_tools codex_cli codex-install.sh
verify_installer \
  ai_tools antigravity_cli antigravity-install.sh
# The bootstrap redirects the vendor installer's HOME and passes an explicit bin directory.
bash -n "$TMP_ROOT/antigravity-install.sh"
HOME="$TMP_ROOT" timeout 10 bash "$TMP_ROOT/antigravity-install.sh" --help >"$TMP_ROOT/usage"
grep -Fq -- '--dir' "$TMP_ROOT/usage"
DOTFILES_DOWNLOAD_CACHE=0 download_vendor_installer codex_cli "$TMP_ROOT/codex-uncached.sh"

printf 'Mutable vendor installer checksum smoke passed\n'
