#!/usr/bin/env bash
# test-package-metadata.sh — Validate package metadata, lock, and generated docs
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
NC='\033[0m'

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
FAILED=0

pass() { echo -e "  ${GREEN}✓${NC} $*"; }
fail() {
  echo -e "  ${RED}✗${NC} $*"
  FAILED=1
}

echo -e "\n${BOLD}══ Package Metadata Test ══${NC}\n"

for file in packages.yaml packages.meta.yaml packages.lock docs/tool-inventory.md docs/keybindings.md; do
  if [[ -f "$DOTFILES_DIR/$file" ]]; then
    pass "$file exists"
  else
    fail "$file is missing"
  fi
done

if PYTHONPATH="$DOTFILES_DIR/scripts${PYTHONPATH:+:$PYTHONPATH}" /usr/bin/python3 - "$DOTFILES_DIR" <<'PYTEST'; then
import sys
from dotfiles.metadata import load_repository, release_fields

versions, metadata = load_repository(sys.argv[1])
font = versions.get("fonts", {}).get("nerd_font", "FiraMono")
checked = 0
for section, tools in metadata.items():
    for name, meta in tools.items():
        if not (meta.get("asset_template") or meta.get("asset_template_amd64")):
            continue
        checked += 1
        version = versions[section][name]
        for arch in ("amd64", "arm64"):
            fields = release_fields(meta, version, arch, font=font)
            assert fields["repo"] and fields["tag"] and fields["asset"], (section, name, arch, fields)
            assert fields["url"].startswith(f"https://github.com/{fields['repo']}/releases/download/"), fields
            if meta.get("integrity") == "upstream-checksum":
                assert "checksum" in fields and fields["checksum"].startswith("https://github.com/"), (section, name, arch)
assert checked >= 20, checked
rmpc_arm = release_fields(metadata["media"]["rmpc"], versions["media"]["rmpc"], "arm64")
assert rmpc_arm["arch"] == "aarch64" and "aarch64-unknown-linux-gnu.tar.gz" in rmpc_arm["asset"], rmpc_arm
PYTEST
  pass "all packages have source, owner, integrity, and release metadata"
else
  fail "some packages are missing source or release metadata"
fi

if grep -rnE 'RELEASE_ARCH=aarch64|KUBECTX_ARCH=|S5CMD_ARCH=|AST_GREP_ARCH=|GITLEAKS_ARCH=|OMP_ASSET=omp-linux-|BUN_ARCH=(x64-baseline|aarch64)|RMPC_TARGET=(x86_64|aarch64)|NVIM_ARCH=|GCM_ARCH=|ATUIN_TARGET=(x86_64|aarch64)|UV_TARGET=(x86_64|aarch64)' \
  "$DOTFILES_DIR/.chezmoiscripts" \
  "$DOTFILES_DIR/scripts/install-kitty.sh" \
  "$DOTFILES_DIR/scripts/install-chezmoi.sh" \
  "$DOTFILES_DIR/scripts/python-installer.sh" \
  "$DOTFILES_DIR/tests/test-github-release-tools.sh" >/dev/null 2>&1; then
  fail "duplicate hardcoded release architecture mappings remain outside packages.meta.yaml"
else
  pass "GitHub release scripts use unified metadata without duplicate arch maps"
fi

tmp_lock=$(mktemp)
"$DOTFILES_DIR/scripts/generate-package-lock.sh" "$tmp_lock"
if cmp -s "$tmp_lock" "$DOTFILES_DIR/packages.lock"; then
  pass "packages.lock is up to date"
else
  fail "packages.lock is stale"
fi
rm -f "$tmp_lock"

tmp_inventory=$(mktemp)
tmp_readme=$(mktemp)
cp "$DOTFILES_DIR/README.md" "$tmp_readme"
"$DOTFILES_DIR/scripts/generate-tool-inventory.sh" "$tmp_inventory" "$tmp_readme"
if cmp -s "$tmp_inventory" "$DOTFILES_DIR/docs/tool-inventory.md"; then
  pass "tool inventory is up to date"
else
  fail "tool inventory is stale"
fi
if cmp -s "$tmp_readme" "$DOTFILES_DIR/README.md"; then
  pass "README tool versions are up to date"
else
  fail "README tool versions are stale"
fi
rm -f "$tmp_inventory" "$tmp_readme"

tmp_keys=$(mktemp)
"$DOTFILES_DIR/scripts/generate-keybinding-docs.sh" "$tmp_keys"
if cmp -s "$tmp_keys" "$DOTFILES_DIR/docs/keybindings.md"; then
  pass "keybinding docs are up to date"
else
  fail "keybinding docs are stale"
fi
rm -f "$tmp_keys"

if [[ $FAILED -gt 0 ]]; then
  echo -e "\n${RED}${BOLD}PACKAGE METADATA TEST FAILED${NC}"
  exit 1
fi

echo -e "\n${GREEN}${BOLD}PACKAGE METADATA TEST PASSED${NC}"
