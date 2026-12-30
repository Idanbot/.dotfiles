#!/usr/bin/env bash
# Repository architecture contracts that should never regress silently.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
FAILED=0
pass() { printf '  [PASS] %s\n' "$*"; }
fail() {
  printf '  [FAIL] %s\n' "$*"
  FAILED=1
}

printf '\n== Repository Layout ==\n'

required=(
  scripts/install.sh scripts/lib.sh scripts/environment.sh scripts/backup.sh scripts/conflicts.sh
  scripts/reconcile-packages.sh scripts/doctor.sh scripts/validate-neovim.sh
  scripts/download-cache.sh
  scripts/e2e-shell.sh scripts/update-packages.sh scripts/install-kitty.sh
  scripts/e2e-report.sh scripts/performance-report.sh scripts/performance-history.sh scripts/hyperfine-benchmark.sh scripts/performance-format.sh scripts/performance-format.jq scripts/classify-ci-run.sh
  scripts/update-kitty.sh dot_local/bin/executable_update-kitty
  profiles/minimal.conf profiles/base.conf profiles/developer.conf profiles/agent.conf
  profiles/cloud.conf profiles/full.conf agents.yaml .chezmoiversion
  .github/e2e/compose.yaml tests/e2e/test-install.sh tests/e2e/test-agent-workspace.sh tests/test-e2e-shell.sh
  tests/test-external-tools.sh tests/test-tmux-config.sh tests/test-update-packages.sh
  tests/test-mutable-installers.sh
  tests/test-kitty.sh tests/test-kubecolor.sh tests/test-cloud-context.sh tests/test-cloud-context-starship.sh tests/test-dot-doctor.sh
  tests/test-e2e-report.sh tests/test-performance-format.sh tests/test-performance-report.sh tests/test-performance-history.sh
  tests/test-ci-outcome.sh tests/test-network-faults.sh tests/test-download-cache.sh
  tests/test-ci-operations.sh tests/test-system-configuration.sh tests/test-git-credential.sh
  tests/test-npm-global-cli.sh tests/test-ubuntu-package-tools.sh tests/test-agent-mcp.sh tests/test-ai-optimization.sh tests/test-agent-status.sh
  tests/test-hyperfine-benchmark.sh
  tests/test-telemetry-policy.sh
  tests/test-ssh-access.sh
  tests/test-conflict-resolution.sh
  tests/test-bootstrap-lock.sh tests/test-json-escape.sh
  .github/workflows/ci-outcome.yml .github/workflows/grouped-upgrades.yml
  .github/workflows/native-vm-e2e.yml
  dot_local/bin/executable_cloud-context dot_config/dotfiles/cloud_context.py
  dot_local/bin/executable_agent-mcp dot_local/bin/executable_dot-agent-status
  dot_local/bin/executable_dot-privacy dot_config/dotfiles/privacy.sh dot_config/rtk/config.toml
  dot_local/bin/executable_git-credential-dotfiles
  dot_local/bin/executable_cloudflare-ssh dot_local/bin/executable_ssh-key-load
  dot_local/bin/executable_tmux-help
  dot_config/dotfiles/agents.yaml.tmpl
  dot_config/agents/AGENTS.md dot_codex/symlink_AGENTS.md
  dot_claude/symlink_CLAUDE.md dot_config/opencode/symlink_AGENTS.md
  dot_gemini/symlink_GEMINI.md dot_omp/agent/symlink_AGENTS.md
)
for path in "${required[@]}"; do
  [[ -e "$DOTFILES_DIR/$path" ]] && pass "$path exists" || fail "$path is missing"
done

if find "$DOTFILES_DIR" \( -path "$DOTFILES_DIR/.git" -o -path "$DOTFILES_DIR/artifacts" \) -prune -o \
  -type f \( -name .keep -o -name .gitkeep \) -print | grep -q .; then
  fail "placeholder files must not materialize empty target directories"
else
  pass "no placeholder-managed empty target directories"
fi

if grep -Fq 'cache [status|prune]' "$DOTFILES_DIR/dot_local/bin/executable_dot" &&
  grep -Fq 'scripts/download-cache.sh' "$DOTFILES_DIR/dot_local/bin/executable_dot"; then
  pass "dot exposes verified download cache maintenance"
else
  fail "dot is missing verified download cache maintenance"
fi

PERFORMANCE_REPORT="$DOTFILES_DIR/scripts/performance-report.sh"
if grep -Fq 'full_install:' "$PERFORMANCE_REPORT" &&
  grep -Fq 'value_seconds:' "$PERFORMANCE_REPORT" &&
  grep -Fq 'value_human:' "$PERFORMANCE_REPORT" &&
  grep -Fq 'format_duration_ms' "$PERFORMANCE_REPORT" &&
  grep -Fq 'include "performance-format"' "$DOTFILES_DIR/scripts/performance-history.sh"; then
  pass "performance reports include full-install timing and human duration formats"
else
  fail "performance reports are missing full-install or human duration metrics"
fi

DOCKERFILE="$DOTFILES_DIR/.github/e2e/Dockerfile.ubuntu-24.04"
if grep -Fq 'USER 10000:10000' "$DOCKERFILE" &&
  grep -Fq 'ENV HOME="/home/testuser"' "$DOCKERFILE" &&
  ! grep -Fq 'USER testuser' "$DOCKERFILE"; then
  pass "Docker test image uses a resolvable numeric user identity"
else
  fail "Docker test image still uses a non-numeric USER"
fi

CLOUD_INSTALLER="$DOTFILES_DIR/.chezmoiscripts/run_once_05-install-containers-cloud.sh.tmpl"
if grep -Fq '/etc/apt/sources.list.d/azure-cli.sources' "$CLOUD_INSTALLER" &&
  grep -Fq '/etc/apt/sources.list.d/azure-cli.list' "$CLOUD_INSTALLER" &&
  grep -Fq 'reconcile_apt_source' "$CLOUD_INSTALLER"; then
  pass "Azure CLI repository converges legacy and Deb822 sources"
else
  fail "Azure CLI repository migration does not prevent duplicate apt sources"
fi

if grep -Fq 'url="https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${RELEASE_ARCH}/kubectl"' "$CLOUD_INSTALLER" &&
  grep -Fq 'download_verified "$url" "$tmpdir/kubectl" "$url.sha256" kubectl' "$CLOUD_INSTALLER" &&
  grep -Fq 'install_managed_binary "$tmpdir/kubectl" kubectl "$KUBECTL_VERSION" dl.k8s.io' "$CLOUD_INSTALLER" &&
  awk '/^  kubectl:/ { block = 1; next } block && /^  [a-z_]+:/ { exit } block' \
    "$DOTFILES_DIR/packages.meta.yaml" | grep -Fq 'source: direct' &&
  awk '/^  kubectl:/ { block = 1; next } block && /^  [a-z_]+:/ { exit } block' \
    "$DOTFILES_DIR/packages.meta.yaml" | grep -Fq 'owner: dotfiles-binary' &&
  awk '/^  kubectl:/ { block = 1; next } block && /^  [a-z_]+:/ { exit } block' \
    "$DOTFILES_DIR/packages.meta.yaml" | grep -Fq 'integrity: upstream-checksum'; then
  pass "kubectl installs as a checksum-verified dl.k8s.io binary"
else
  fail "kubectl direct checksum installation contract is incomplete"
fi

if grep -RiqE 'pkgs\.k8s\.io|kubernetes\.list|kubernetes-apt-keyring\.gpg' \
  "$DOTFILES_DIR/.chezmoiscripts" "$DOTFILES_DIR/scripts" \
  "$DOTFILES_DIR/packages.yaml" "$DOTFILES_DIR/packages.meta.yaml" "$DOTFILES_DIR/packages.lock"; then
  fail "runtime scripts or manifests must not configure Kubernetes APT repositories"
else
  pass "no Kubernetes APT repositories or keyrings are configured by dotfiles"
fi

if find "$DOTFILES_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.sh.tmpl' \) | grep -q .; then
  fail "shell entrypoints must live under scripts/, tests/, or .chezmoiscripts/"
else
  pass "no root-level shell entrypoints"
fi

if grep -Fq 'repo: skyhook-io/radar' "$DOTFILES_DIR/packages.meta.yaml" &&
  grep -Fq 'package_release_field cloud radar' "$CLOUD_INSTALLER" &&
  grep -Fq 'install_github_archive' "$CLOUD_INSTALLER" &&
  grep -Fq 'kubectl-radar "$RADAR_REPO"' "$CLOUD_INSTALLER" &&
  grep -Fq 'managed_link "$HOME/.local/bin/kubectl-radar"' "$CLOUD_INSTALLER"; then
  pass "Radar is checksum-pinned and installed as a kubectl plugin with shorthand"
else
  fail "Radar installation contract is incomplete"
fi

INSTALL="$DOTFILES_DIR/scripts/install.sh"
CONFLICTS="$DOTFILES_DIR/scripts/conflicts.sh"
for expected in \
  'run_stage "section-$section"' \
  'DOTFILES_FAIL_AT' \
  'scripts/backup.sh" create' \
  'dotfiles_config_apply --source="$CHEZMOI_SOURCE" --exclude=scripts --force' \
  '--no-tty' \
  'HAS_CONTROLLING_TTY' \
  'done 3<<<"$CHEZMOI_STATUS_OUTPUT"' \
  'read_menu_user' \
  'rel=".local/bin/$name"' \
  'ensure_managed_entrypoint dot-privacy' \
  'chmod 600 "$LOG_FILE" "$EVENT_LOG"' \
  'acquire_bootstrap_lock' \
  'DOTFILES_LOCK_TIMEOUT' \
  'json_escape' \
  'orchestrator=explicit'; do
  grep -Fq -- "$expected" "$INSTALL" "$CONFLICTS" && pass "installer contract: $expected" || fail "installer missing: $expected"
done

if grep -R -E 'curl[^|]*(\||[[:space:]])[[:space:]]*(ba)?sh|wget[^|]*\|[[:space:]]*(ba)?sh' \
  "$DOTFILES_DIR/.chezmoiscripts" "$DOTFILES_DIR/scripts" --include='*.sh' --include='*.tmpl' | grep -v 'scripts/install.sh:.*curl -fsSL'; then
  fail "runtime scripts contain an unverified download-to-shell pipeline"
else
  pass "no runtime download-to-shell pipelines"
fi

if grep -Rq 'checksum: null' "$DOTFILES_DIR/packages.lock" "$DOTFILES_DIR/packages.meta.yaml"; then
  fail "package integrity contains null checksums"
else
  pass "package integrity declarations are non-null"
fi

if grep -Eq 'sha256: [0-9a-f]{64}$' "$DOTFILES_DIR/.chezmoiexternal.yaml"; then
  fail "external SHA256 values must be quoted for chezmoi's HexBytes decoder"
else
  pass "external SHA256 values use chezmoi-compatible quoted strings"
fi

if grep -Eq "alias[[:space:]]+(ls|cat)=['\"](eza|bat)" \
  "$DOTFILES_DIR/dot_zshrc.tmpl" "$DOTFILES_DIR/dot_bashrc"; then
  fail "core commands must not be replaced by eza or bat aliases"
else
  pass "core ls and cat commands retain their standard implementations"
fi

if grep -RiqE 'gemini_cli|binary:[[:space:]]*gemini|command:[[:space:]]*gemini' \
  "$DOTFILES_DIR/packages.yaml" "$DOTFILES_DIR/packages.meta.yaml" \
  "$DOTFILES_DIR/packages.lock" "$DOTFILES_DIR/scripts/update-packages.sh" ||
  grep -Fq 'npm_install_global @google/gemini-cli' \
    "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl"; then
  fail "deprecated Gemini CLI references remain"
else
  pass "Gemini CLI has been removed"
fi

if grep -Fq 'download_vendor_installer antigravity_cli ' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl" &&
  grep -Fq 'package_metadata ai_tools "$tool" sha256' \
    "$DOTFILES_DIR/scripts/lib/downloads.sh" &&
  grep -Fq 'command: agy' "$DOTFILES_DIR/agents.yaml"; then
  pass "Antigravity uses the verified official agy installer"
else
  fail "Antigravity must use the verified official agy installer"
fi

if grep -Fq 'load_nvm' "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" ||
  grep -Fq 'nvm.sh' "$DOTFILES_DIR/dot_zshrc.tmpl"; then
  fail "Node still depends on shell-time NVM initialization"
else
  pass "Node uses stable user-local shims"
fi

if grep -Fq 'npm_install_global @oh-my-pi/pi-coding-agent' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl"; then
  fail "OMP npm installation requires an undeclared Bun runtime"
else
  pass "OMP uses its checksum-pinned standalone release"
fi

if grep -Fq 'export PATH="$NODE_ROOT/bin:$PATH"' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl"; then
  pass "managed Node is on PATH before npm executes"
else
  fail "managed Node must be on PATH before npm executes its env-based node shebang"
fi

if python3 - "$DOTFILES_DIR" <<'PYTEST'; then
import json
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
sections = json.loads((root / "scripts/sections.json").read_text())
registered = {entry["script"] for entry in sections.values()}
on_disk = {str(path.relative_to(root)) for path in (root / ".chezmoiscripts").iterdir() if path.is_file()}
unregistered = sorted(on_disk - registered)
missing = sorted(registered - on_disk)
if unregistered or missing:
    if unregistered:
        print("unregistered .chezmoiscripts entries:", unregistered)
    if missing:
        print("missing registered .chezmoiscripts entries:", missing)
    raise SystemExit(1)
PYTEST
  pass "every .chezmoiscripts entry is registered in scripts/sections.json"
else
  fail "unregistered or missing .chezmoiscripts entries exist"
fi

if grep -Fq 'chezmoi apply' "$DOTFILES_DIR/scripts/doctor.sh" ||
  grep -Fq 'chezmoi apply' "$DOTFILES_DIR/dot_local/bin/executable_dot"; then
  fail "doctor.sh or dot still recommends raw chezmoi apply"
else
  pass "doctor.sh and dot recommend managed orchestrator commands"
fi

if bash -c 'source "$1/scripts/lib.sh"; declare -F redact_sensitive_output extract_version install_github_archive runtime_is_current omp_install_package install_kitty_launcher npm_install_global >/dev/null' _ "$DOTFILES_DIR"; then
  pass "shared library exposes npm installation and managed-link APIs"
else
  fail "shared library is missing its npm/managed-link APIs"
fi

if grep -Fq 'managed_link "$JAVA_CURRENT/bin/$binary"' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl"; then
  pass "managed Java exposes stable user-local shims"
else
  fail "managed Java requires stable shims for same-run and future command discovery"
fi

if grep -Fq 'managed_link "$GO_BIN_DIR/$binary"' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" &&
  grep -Fq 'managed_link "$HOME/.cargo/bin/$binary"' \
    "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl"; then
  pass "managed Go and Rust expose stable user-local shims"
else
  fail "managed Go and Rust require stable shims for same-run command discovery"
fi

if grep -Fq 'retry_command "Codex standalone installer" 4 5' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl" &&
  grep -Fq 'env CODEX_NON_INTERACTIVE=1 sh "$tmpdir/codex-install.sh"' \
    "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl"; then
  pass "Codex standalone installation is noninteractive and retries transient vendor failures"
else
  fail "Codex standalone installation must suppress vendor prompts and retry transient failures"
fi

AI_INSTALLER="$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl"
ADDON_INSTALLER="$DOTFILES_DIR/scripts/install-agent-addons.sh"
if ! grep -Eq 'SERENA_VERSION|CONTEXT_MODE_VERSION|agent-mcp enable|mcp add|install_github_agent_skill|graphify install|omp_install_package|remove_retired_omp_optimizer' "$AI_INSTALLER" &&
  grep -Fq 'package_version ai_tools graphify' "$AI_INSTALLER" &&
  grep -Fq 'install_uv_tool graphify graphifyy "$GRAPHIFY_VERSION" 3.13' "$AI_INSTALLER" &&
  grep -Fq 'graphify install --platform agents' "$ADDON_INSTALLER" &&
  grep -Fq 'package_version ai_tools rtk' "$AI_INSTALLER" &&
  grep -Fq 'package_release_field ai_tools rtk' "$AI_INSTALLER" &&
  grep -Fq 'install_github_archive rtk' "$AI_INSTALLER" &&
  grep -Fq 'package_release_field ai_tools bun' "$AI_INSTALLER" &&
  grep -Fq 'install_github_archive bun' "$AI_INSTALLER" &&
  grep -Fq 'repo: rtk-ai/rtk' "$DOTFILES_DIR/packages.meta.yaml" &&
  grep -Fq 'repo: oven-sh/bun' "$DOTFILES_DIR/packages.meta.yaml" &&
  grep -Fq 'install_github_agent_skill ponytail DietrichGebert/ponytail' "$ADDON_INSTALLER" &&
  grep -Fq 'omp_install_package omp-ponytail-caveman' "$ADDON_INSTALLER"; then
  pass "standalone agent tools are separate from optional integrations"
else
  fail "optional agent context or optimization tool installation contracts are incomplete"
fi

MCP_MANAGER="$DOTFILES_DIR/dot_local/bin/executable_agent-mcp"
if grep -Fq 'ALL_AGENTS=(codex claude agy opencode omp)' "$MCP_MANAGER" &&
  grep -Fq 'ALL_SERVERS=(serena context-mode)' "$MCP_MANAGER" &&
  grep -Fq 'Bootstrap does not install or configure MCP servers.' "$MCP_MANAGER"; then
  pass "optional MCP manager covers every supported agent and defaults off"
else
  fail "optional MCP manager coverage or default-off policy is incomplete"
fi

AGENT_GUIDANCE="$DOTFILES_DIR/dot_config/agents/AGENTS.md"
if [[ "$(wc -l <"$AGENT_GUIDANCE")" -le 100 ]] &&
  grep -Fq '`fdfind` or `fd`' "$AGENT_GUIDANCE" &&
  grep -Fq '`gojq` (or `jq`)' "$AGENT_GUIDANCE" &&
  grep -Fq '`pigz`' "$AGENT_GUIDANCE" &&
  grep -Fq '`zstd`' "$AGENT_GUIDANCE"; then
  pass "global agent guidance is concise and names the managed engineering tools"
else
  fail "global agent guidance is too long or omits managed tooling"
fi

for link_spec in \
  'dot_codex/symlink_AGENTS.md:../.config/agents/AGENTS.md' \
  'dot_claude/symlink_CLAUDE.md:../.config/agents/AGENTS.md' \
  'dot_config/opencode/symlink_AGENTS.md:../agents/AGENTS.md' \
  'dot_gemini/symlink_GEMINI.md:../.config/agents/AGENTS.md' \
  'dot_omp/agent/symlink_AGENTS.md:../../.config/agents/AGENTS.md'; do
  link_path="${link_spec%%:*}"
  link_target="${link_spec#*:}"
  if [[ "$(cat "$DOTFILES_DIR/$link_path")" == "$link_target" ]]; then
    pass "$link_path targets the canonical agent guidance"
  else
    fail "$link_path has an unexpected target"
  fi
done

SSH_CONFIG="$DOTFILES_DIR/private_dot_ssh/private_config.tmpl"
if grep -Fq 'AddKeysToAgent 8h' "$SSH_CONFIG" &&
  grep -Fq 'ControlPath ~/.ssh/cm-%C' "$SSH_CONFIG" &&
  grep -Fq 'ProxyCommand "$HOME/.local/bin/cloudflare-ssh" proxy "%h" "%n"' "$SSH_CONFIG" &&
  grep -Fq 'ProxyUseFdpass yes' "$SSH_CONFIG" &&
  grep -Fq 'PreferredAuthentications publickey,password' "$SSH_CONFIG" &&
  grep -Fq 'PasswordAuthentication yes' "$SSH_CONFIG" &&
  grep -Fq 'KbdInteractiveAuthentication no' "$SSH_CONFIG" &&
  grep -Fq 'ConnectTimeout 15' "$SSH_CONFIG" &&
  ! grep -Eq '^[[:space:]]*IdentityFile[[:space:]]' "$SSH_CONFIG" &&
  ! grep -Eqi 'password[[:space:]]*=' "$SSH_CONFIG"; then
  pass "SSH has clean keyless defaults and delegates Access transport"
else
  fail "SSH key caching or Cloudflare Access configuration is unsafe or incomplete"
fi

if grep -Fq 'set -g prefix C-s' "$DOTFILES_DIR/dot_tmux.conf.tmpl"; then
  pass "tmux uses the Ctrl+S prefix"
else
  fail "tmux prefix is missing"
fi

for preserved in \
  .bash_history .zsh_history .lesshst '.zcompdump*' .zsh_sessions/ \
  .local/share/zsh/ .cloudflared/; do
  grep -Fxq "$preserved" "$DOTFILES_DIR/.chezmoiignore" && pass "preserves $preserved" || fail "missing preservation rule: $preserved"
done

for metadata in artifacts/ docs/ .gitleaks.toml .yamllint.yml; do
  grep -Fxq "$metadata" "$DOTFILES_DIR/.chezmoiignore" && pass "ignores repo metadata $metadata" || fail "missing metadata ignore: $metadata"
done

for local_path in \
  .config/dotfiles/local.zsh .config/dotfiles/local.bash \
  .config/dotfiles/local.tmux.conf .config/dotfiles/machine.conf \
  .config/git/config.local .ssh/config.local; do
  grep -Fxq "$local_path" "$DOTFILES_DIR/.chezmoiignore" && pass "local-only $local_path" || fail "missing local-only rule: $local_path"
done

if grep -Fq 'set-environment -g TMUX_PLUGIN_MANAGER_PATH "$HOME/.tmux/plugins/"' \
  "$DOTFILES_DIR/dot_tmux.conf.tmpl"; then
  pass "tmux declares the TPM plugin path before background initialization"
else
  fail "tmux must declare TMUX_PLUGIN_MANAGER_PATH before TPM initialization"
fi

if grep -Fq "set -g @plugin 'tmux-plugins/tpm'" "$DOTFILES_DIR/dot_tmux.conf.tmpl"; then
  fail "checksum-pinned TPM must not attempt to Git-manage itself"
else
  pass "chezmoi remains the sole owner of the pinned TPM installation"
fi

ZSH_INSTALLER="$DOTFILES_DIR/.chezmoiscripts/run_once_before_02-install-zsh-ecosystem.sh.tmpl"
if ! grep -Fq 'omz-pass-cli' "$ZSH_INSTALLER" &&
  ! grep -Fq 'plugins/pass-cli' "$ZSH_INSTALLER" &&
  grep -Fq 'is_wsl' "$ZSH_INSTALLER" &&
  grep -Fq 'omz-state-' "$ZSH_INSTALLER"; then
  pass "zsh section preserves upstream OMZ plugins while keeping WSL git-state cleanup"
else
  fail "zsh section must not remove upstream OMZ plugins or drop WSL git-state cleanup"
fi

[[ "$FAILED" -eq 0 ]] || exit 1
printf 'Repository layout test passed\n'
