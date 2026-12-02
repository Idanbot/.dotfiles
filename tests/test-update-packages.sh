#!/usr/bin/env bash
# Verify non-mutating upgrade reports and explicit transactional acceptance.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() {
  printf '  [FAIL] %s\n' "$*" >&2
  exit 1
}

pass() { printf '  [PASS] %s\n' "$*"; }

copy_repo() {
  local target="$1"
  mkdir -p "$target"
  tar -C "$DOTFILES_DIR" --exclude-vcs --exclude-vcs-ignores \
    --exclude=artifacts --exclude=__pycache__ --exclude=.ruff_cache --exclude=.pytest_cache \
    --exclude=.codex --exclude=.antigravitycli --exclude=.e2e --exclude=graphify-out -cf - . |
    tar -C "$target" -xf -
  # The grouped-upgrade workflow tests an already-mutated checkout. Reset the
  # fixture's covered tools to a known baseline so the test remains meaningful
  # after a real update set has been applied.
  sed -i \
    -e 's/^  chezmoi: .*/  chezmoi: "2.74.0"/' \
    -e 's/^  fzf: .*/  fzf: "0.74.0"/' \
    -e 's/^  github_cli: .*/  github_cli: "2.98.0"/' \
    -e 's/^  eza: .*/  eza: "0.7.4"/' \
    -e 's/^  kitty: .*/  kitty: "0.48.1"/' \
    -e 's/^  claude_cli: .*/  claude_cli: "2.1.206"/' \
    "$target/packages.yaml"
  sed -i \
    "s/\${DOTFILES_CHEZMOI_VERSION:-[^}]*}/\${DOTFILES_CHEZMOI_VERSION:-2.74.0}/" \
    "$target/scripts/install.sh"
  sed -i \
    "s/\$(package_version bootstrap chezmoi [^)]*)/\$(package_version bootstrap chezmoi 2.74.0)/" \
    "$target/scripts/install-chezmoi.sh"
}

old_eza_amd64=bc0fc02d4ba500f9cac2353a43e67fe036785ecca6eb55378e050fac3c103059
old_eza_arm64=544e0002de42806d1ab64ccdef3a7e7414f24717b0b6b022bc9e57d2eefd26a2
new_eza_amd64=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
new_eza_arm64=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
old_kitty_amd64=ab7d4978b146a3f4799d74fdd6fddf322e5cf93601494e3fcbed925141611963
old_kitty_arm64=6b0d8fe0af20ba03348e97e303f3c6084b5338bb4abd52737d8e2ffd2dba3d33
new_kitty_amd64=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
new_kitty_arm64=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
old_codex_sha=ba92dd27e5c06f0d3bbc58bfa4b9cfb6599cd2742fbb1f92a2765e6c07dedb5a
new_codex_sha=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
old_antigravity_sha=ee1ea43ce4e9e56356c4ab6dad907ef357ae4bdfcaadb682735909fb57c9c640
new_antigravity_sha=9999999999999999999999999999999999999999999999999999999999999999
old_fzf_sha=55ab5f2256edd8890f81d407b63d3a3e81cffe10e318cd196031dc85efdeb079
new_fzf_sha=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
old_gh_amd64=3b8ac6b30336802fc1a858d7c084e11cdf24ac1a761ca90b68022d7d729208de
old_gh_arm64=cf689084f3a3618f7eae4a2420d335d74626d65f5e594b9828d125d69f800d86
new_gh_amd64=1111111111111111111111111111111111111111111111111111111111111111
new_gh_arm64=2222222222222222222222222222222222222222222222222222222222222222

fixture="$TMP_ROOT/upgrades.tsv"
cat >"$fixture" <<EOF
bootstrap.chezmoi	2.74.9	upstream-checksum:old	upstream-checksum:new
core.eza	0.7.5	amd64:$old_eza_amd64;arm64:$old_eza_arm64	amd64:$new_eza_amd64;arm64:$new_eza_arm64
terminal.kitty	0.48.2	amd64:$old_kitty_amd64;arm64:$old_kitty_arm64	amd64:$new_kitty_amd64;arm64:$new_kitty_arm64
ai_tools.claude_cli	2.1.207	npm:sha512-old	npm:sha512-new
ai_tools.codex_cli	standalone	sha256:$old_codex_sha	sha256:$new_codex_sha	true
ai_tools.antigravity_cli	standalone	sha256:$old_antigravity_sha	sha256:$new_antigravity_sha	true
core.fzf	0.75.0	sha256:$old_fzf_sha	sha256:$new_fzf_sha
core.github_cli	2.99.0	amd64:$old_gh_amd64;arm64:$old_gh_arm64	amd64:$new_gh_amd64;arm64:$new_gh_arm64
EOF

printf '\n== Package Upgrade Interface ==\n'

check_repo="$TMP_ROOT/check"
copy_repo "$check_repo"
before_packages="$(sha256sum "$check_repo/packages.yaml")"
before_metadata="$(sha256sum "$check_repo/packages.meta.yaml")"
before_readme="$(sha256sum "$check_repo/README.md")"
DOTFILES_SOURCE_DIR="$check_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$check_repo/scripts/update-packages.sh" --check \
  --report "$check_repo/upgrade-report.md" >/dev/null

grep -Fq '`core.eza`' "$check_repo/upgrade-report.md" || fail "report omits eza"
grep -Fq '`core.github_cli`' "$check_repo/upgrade-report.md" || fail "report omits GitHub CLI"
grep -Fq '`0.7.4` -> `0.7.5`' "$check_repo/upgrade-report.md" || fail "report omits version delta"
grep -Fq "$old_eza_amd64 -> $new_eza_amd64" "$check_repo/upgrade-report.md" ||
  fail "report omits amd64 checksum delta"
grep -Fq './scripts/update-packages.sh --apply-all' "$check_repo/upgrade-report.md" ||
  fail "report omits apply-all guidance"
grep -Fq './scripts/update-packages.sh --apply core.eza@0.7.5' "$check_repo/upgrade-report.md" ||
  fail "report omits selective guidance"
[[ "$(sha256sum "$check_repo/packages.yaml")" == "$before_packages" ]] || fail "check mode changed versions"
[[ "$(sha256sum "$check_repo/packages.meta.yaml")" == "$before_metadata" ]] || fail "check mode changed checksums"
[[ "$(sha256sum "$check_repo/README.md")" == "$before_readme" ]] || fail "check mode changed README"
pass "check mode reports version/checksum deltas without mutation"

set +e
DOTFILES_SOURCE_DIR="$check_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$check_repo/scripts/update-packages.sh" --check --fail-on-updates \
  --report "$check_repo/failing-report.md" >/dev/null
fail_status=$?
set -e
[[ "$fail_status" -eq 3 ]] || fail "--fail-on-updates did not return status 3"
pass "check mode can explicitly fail when updates exist"

selective_repo="$TMP_ROOT/selective"
copy_repo "$selective_repo"
DOTFILES_SOURCE_DIR="$selective_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$selective_repo/scripts/update-packages.sh" --apply core.eza@0.7.5 \
  --report "$selective_repo/upgrade-report.md" >/dev/null
grep -Fq '  eza: "0.7.5"' "$selective_repo/packages.yaml" || fail "selective apply did not update eza"
grep -Fq '`eza` 0.7.5' "$selective_repo/README.md" || fail "selective apply left README stale"
grep -Fq "    sha256_amd64: $new_eza_amd64" "$selective_repo/packages.meta.yaml" ||
  fail "selective apply did not update amd64 checksum"
grep -Fq "    sha256_arm64: $new_eza_arm64" "$selective_repo/packages.meta.yaml" ||
  fail "selective apply did not update arm64 checksum"
grep -Fq '  claude_cli: "2.1.206"' "$selective_repo/packages.yaml" ||
  fail "selective apply changed an unselected tool"
grep -Fq '  github_cli: "2.98.0"' "$selective_repo/packages.yaml" ||
  fail "selective apply changed unselected GitHub CLI"
if (
  export DOTFILES_SOURCE_DIR="$selective_repo"
  # shellcheck source=scripts/lib.sh
  source "$selective_repo/scripts/lib.sh"
  [[ "$(package_metadata core eza sha256_amd64)" == "$new_eza_amd64" ]]
); then
  pass "install helpers read the accepted checksum from package metadata"
else
  fail "install helpers cannot read the accepted checksum"
fi
"$selective_repo/tests/test-package-metadata.sh" "$selective_repo" >/dev/null ||
  fail "selective apply left generated metadata stale"
pass "selective apply updates one version and both architecture checksums"

all_repo="$TMP_ROOT/all"
copy_repo "$all_repo"
current_codex_sha="$(sed -n '/^  codex_cli:/,/^  [a-z_]*:/s/^    sha256: //p' "$all_repo/packages.meta.yaml" | head -1)"
current_antigravity_sha="$(sed -n '/^  antigravity_cli:/,/^  [a-z_]*:/s/^    sha256: //p' "$all_repo/packages.meta.yaml" | head -1)"
DOTFILES_SOURCE_DIR="$all_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$all_repo/scripts/update-packages.sh" --apply-all \
  --report "$all_repo/upgrade-report.md" >"$TMP_ROOT/apply-all.out" 2>&1
grep -Fq '  chezmoi: "2.74.9"' "$all_repo/packages.yaml" || fail "apply-all omitted chezmoi"
grep -Fq "local version=\"\${DOTFILES_CHEZMOI_VERSION:-2.74.9}\"" "$all_repo/scripts/install.sh" ||
  fail "apply-all left install.sh chezmoi fallback stale"
grep -Fq "VERSION=\"\${DOTFILES_CHEZMOI_VERSION:-\$(package_version bootstrap chezmoi 2.74.9)}\"" \
  "$all_repo/scripts/install-chezmoi.sh" || fail "apply-all left install-chezmoi.sh fallback stale"
grep -Fq '  eza: "0.7.5"' "$all_repo/packages.yaml" || fail "apply-all omitted eza"
grep -Fq '  kitty: "0.48.2"' "$all_repo/packages.yaml" || fail "apply-all omitted Kitty"
grep -Fq "    sha256_amd64: $new_kitty_amd64" "$all_repo/packages.meta.yaml" || fail "apply-all omitted Kitty amd64 checksum"
grep -Fq "    sha256_arm64: $new_kitty_arm64" "$all_repo/packages.meta.yaml" || fail "apply-all omitted Kitty arm64 checksum"
grep -Fq '  claude_cli: "2.1.207"' "$all_repo/packages.yaml" || fail "apply-all omitted Claude CLI"
grep -Fq "    sha256: $current_codex_sha" "$all_repo/packages.meta.yaml" ||
  fail "apply-all unexpectedly modified mutable codex_cli checksum without opt-in"
grep -Fq "    sha256: $current_antigravity_sha" "$all_repo/packages.meta.yaml" ||
  fail "apply-all unexpectedly modified mutable antigravity_cli checksum without opt-in"
grep -Fq "Skipping ai_tools.codex_cli: mutable vendor install script" "$TMP_ROOT/apply-all.out" ||
  fail "apply-all omitted skip warning for codex_cli"
grep -Fq "Skipping ai_tools.antigravity_cli: mutable vendor install script" "$TMP_ROOT/apply-all.out" ||
  fail "apply-all omitted skip warning for antigravity_cli"
grep -Fq './scripts/update-packages.sh --apply ai_tools.codex_cli' "$all_repo/upgrade-report.md" ||
  fail "report omitted explicit --apply guidance for mutable installer"
grep -Fq '  fzf: "0.75.0"' "$all_repo/packages.yaml" || fail "apply-all omitted external version"
grep -Fq '  github_cli: "2.99.0"' "$all_repo/packages.yaml" || fail "apply-all omitted GitHub CLI"
grep -Fq "    sha256_amd64: $new_gh_amd64" "$all_repo/packages.meta.yaml" ||
  fail "apply-all omitted GitHub CLI amd64 checksum"
grep -Fq "    sha256_arm64: $new_gh_arm64" "$all_repo/packages.meta.yaml" ||
  fail "apply-all omitted GitHub CLI arm64 checksum"
grep -Fq 'url: "https://codeload.github.com/junegunn/fzf/tar.gz/refs/tags/v0.75.0"' \
  "$all_repo/.chezmoiexternal.yaml" || fail "apply-all omitted external URL"
grep -Fq "sha256: \"$new_fzf_sha\"" "$all_repo/.chezmoiexternal.yaml" ||
  fail "apply-all omitted external checksum"
"$all_repo/tests/test-package-metadata.sh" "$all_repo" >/dev/null ||
  fail "apply-all left generated metadata stale"
pass "apply-all updates non-mutable verified candidates and excludes mutable scripts by default"

DOTFILES_SOURCE_DIR="$all_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$all_repo/scripts/update-packages.sh" --apply ai_tools.codex_cli \
  --report "$all_repo/codex-report.md" >/dev/null
grep -Fq "    sha256: $new_codex_sha" "$all_repo/packages.meta.yaml" ||
  fail "explicit --apply did not update mutable codex_cli checksum"
grep -Fq "    sha256: $current_antigravity_sha" "$all_repo/packages.meta.yaml" ||
  fail "explicit --apply for codex_cli modified antigravity_cli"

mutable_repo="$TMP_ROOT/mutable"
copy_repo "$mutable_repo"
DOTFILES_SOURCE_DIR="$mutable_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$mutable_repo/scripts/update-packages.sh" --apply-all --include-mutable-scripts \
  --report "$mutable_repo/upgrade-report.md" >/dev/null
grep -Fq "    sha256: $new_codex_sha" "$mutable_repo/packages.meta.yaml" ||
  fail "--include-mutable-scripts omitted codex_cli checksum"
grep -Fq "    sha256: $new_antigravity_sha" "$mutable_repo/packages.meta.yaml" ||
  fail "--include-mutable-scripts omitted antigravity_cli checksum"
"$mutable_repo/tests/test-package-metadata.sh" "$mutable_repo" >/dev/null ||
  fail "--include-mutable-scripts left generated metadata stale"
pass "explicit opt-in and --include-mutable-scripts apply reviewed vendor script hashes"

if DOTFILES_SOURCE_DIR="$all_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$all_repo/scripts/update-packages.sh" --apply core.eza@9.9.9 >/dev/null 2>&1; then
  fail "mismatched fixture @VERSION unexpectedly succeeded"
fi
grep -Fq '  eza: "0.7.5"' "$all_repo/packages.yaml" || fail "mismatched @VERSION mutated packages.yaml"
pass "mismatched fixture @VERSION fails without mutation"

unknown_repo="$TMP_ROOT/unknown"
copy_repo "$unknown_repo"
if DOTFILES_SOURCE_DIR="$unknown_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$unknown_repo/scripts/update-packages.sh" --apply core.missing@1.0.0 >/dev/null 2>&1; then
  fail "unknown selective target succeeded"
fi
grep -Fq '  eza: "0.7.4"' "$unknown_repo/packages.yaml" || fail "failed apply mutated versions"
pass "unknown target fails before mutation"

rollback_repo="$TMP_ROOT/rollback"
copy_repo "$rollback_repo"
sed -i '/<!-- tool-versions:end -->/d' "$rollback_repo/README.md"
before_rollback="$(sha256sum "$rollback_repo"/{packages.yaml,packages.meta.yaml,packages.lock,README.md} "$rollback_repo/docs/tool-inventory.md" "$rollback_repo/scripts/install.sh" "$rollback_repo/scripts/install-chezmoi.sh")"
if DOTFILES_SOURCE_DIR="$rollback_repo" DOTFILES_UPGRADE_FIXTURE="$fixture" \
  "$rollback_repo/scripts/update-packages.sh" --apply core.eza@0.7.5 bootstrap.chezmoi@2.74.9 >/dev/null 2>&1; then
  fail "malformed README inventory unexpectedly succeeded"
fi
[[ "$(sha256sum "$rollback_repo"/{packages.yaml,packages.meta.yaml,packages.lock,README.md} "$rollback_repo/docs/tool-inventory.md" "$rollback_repo/scripts/install.sh" "$rollback_repo/scripts/install-chezmoi.sh")" == "$before_rollback" ]] ||
  fail "failed inventory generation did not roll back the complete update"
pass "README generation failure rolls back versions, checksums, lock, fallback scripts, and documentation"

printf 'Package upgrade interface test passed\n'
