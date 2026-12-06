#!/usr/bin/env bash
# Shared, secret-safe utility library for all install sections.

set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=scripts/environment.sh
source "$DOTFILES_SOURCE_DIR/scripts/environment.sh"

# Modules are loaded together; their public helpers may call across boundaries.
# shellcheck source=scripts/lib/redact.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/redact.sh"
# shellcheck source=scripts/lib/logging.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/logging.sh"
# shellcheck source=scripts/lib/downloads.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/downloads.sh"
# shellcheck source=scripts/lib/ownership.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/ownership.sh"
# shellcheck source=scripts/lib/packages.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/packages.sh"
# shellcheck source=scripts/lib/versions.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/versions.sh"
# shellcheck source=scripts/lib/github-releases.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/github-releases.sh"
# shellcheck source=scripts/lib/runtimes.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/runtimes.sh"
# shellcheck source=scripts/lib/agent-addons.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/agent-addons.sh"
# shellcheck source=scripts/lib/assets.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/assets.sh"
# shellcheck source=scripts/lib/managers.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/managers.sh"
# shellcheck source=scripts/lib/state-lock.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib/state-lock.sh"

# Keep preflight's active executable selection; missing managed directories are
# fallbacks. Installers deliberately prepend a newly selected runtime themselves.
append_runtime_paths "$HOME/.local/bin" "$(npm_global_prefix)/bin" \
  "$HOME/.cargo/bin" "$HOME/.fzf/bin" /usr/local/go/bin

# Populate package/metadata/plan lookup tables once per section shell so
# $(package_version ...)/$(package_metadata ...) subshells reuse parent memory.
_packages_ensure_cache >/dev/null 2>&1 || true
