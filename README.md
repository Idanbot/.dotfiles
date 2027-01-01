# Idan's Dotfiles

[![CI](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml/badge.svg)](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml)
[![CVE Audit](https://github.com/Idanbot/.dotfiles/actions/workflows/vulnerability-audit.yml/badge.svg)](https://github.com/Idanbot/.dotfiles/actions/workflows/vulnerability-audit.yml)
[![Version Audit](https://github.com/Idanbot/.dotfiles/actions/workflows/version-audit.yml/badge.svg)](https://github.com/Idanbot/.dotfiles/actions/workflows/version-audit.yml)

Repeatable, observable development-environment bootstrap for **Ubuntu 24.04 & 26.04 LTS** (`amd64`/`arm64`, native Linux or WSL2), with a [native Omarchy workstation profile](#omarchy) and a config-only SSH profile for **Android Termux**.
[Chezmoi](https://www.chezmoi.io/) renders configuration; a single orchestrator (`scripts/install.sh`) manages tool installs, integrity verification, backups, logging, and post-install acceptance.

## At a Glance

- **Single observable path** — One installer drives interactive, unattended, native, WSL, and CI runs with structured logs, checkpoints, and `--resume` support.
- **Preservation first** — Existing shell history, completion caches, local overlays, and unowned/modified binaries are kept intact. Managed files are backed up before replacement.
- **Secret-free public repo** — No credentials, SSH keys, tokens, or encrypted secret blobs. Logins, keys, and Windows terminal/font setup stay manual.
- **Verified supply chain** — Signed APT repositories with pinned key fingerprints, upstream/pinned SHA256 downloads with content-addressed caching, and an explicit ownership ledger.
- **Tested for convergence** — Offline Docker suites, live release-asset smoke tests, two-pass Docker E2E on Ubuntu 24.04/26.04, and monthly ephemeral Ubuntu VM acceptance.

## Quick Start

On an existing Omarchy workstation, use the [local checkout instructions](#omarchy). For Ubuntu, the commands below require internet access and `sudo`. The installer detects Ubuntu 24.04 (Noble) or 26.04 (Resolute) from `/etc/os-release` and never upgrades the OS.

```bash
# Interactive profile selector
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | bash

# Full unattended setup
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | \
  bash -s -- --full --yes
```

After installation, start Zsh and verify the machine:

```bash
exec zsh
dot doctor
```

Want to try it without touching your host? Run a [disposable two-pass Docker install](#verification). On Android, use the [Termux SSH profile](#termux).

## Install Profiles

| Profile | Scope |
| --- | --- |
| `minimal` | Core packages only |
| `base` | Shell and terminal utilities |
| `developer` | Languages, history, tmux, Neovim, system, and theme |
| `agent` | Developer setup plus AI coding CLIs |
| `cloud` | Developer setup plus container and cloud CLIs |
| `full` | All applicable sections for the detected Ubuntu release |
| `omarchy` | [Native x86_64 Arch workstation](#omarchy) with pacman, CLI tools and three standalone helpers |
| `termux` | [SSH aliases only](#termux) from a local checkout (no packages) |

From a local checkout, preview or customize selection before installing (`--with` extends `base` and resolves dependencies automatically):

```bash
./scripts/install.sh --full --print-plan
./scripts/install.sh --with ai,neovim --yes
./scripts/install.sh --full --without cloud,vscode --yes
./scripts/install.sh --list-options
```

See [Install Profiles](docs/handbook.md#install-profiles) for exact `--sections` mode and selector rules.

## Daily Reference

Standard `cat` and `ls` are never shadowed by aliases.

### Lifecycle & Diagnostics

| Command | Purpose |
| --- | --- |
| `dot status` | Source checkout, chezmoi status, managed installs, and recent runs |
| `dot diff` | Preview pending managed configuration changes |
| `dot sync` | Fast-forward pull source and run the installer |
| `dot doctor` | Run post-install acceptance checks |
| `dot doctor --ownership` | Recheck recorded paths and content hashes without changing installed tools (Ubuntu and WSL) |
| `dot doctor --readiness` | Offline, identifier-free capability checklist (`--verify-access` adds bounded read-only provider probes) |
| `dot preflight` | Preview active versions, paths, ownership, and upgrade targets |
| `dot reconcile` | Re-apply only package sections whose manifest inputs changed |
| `dot reconcile --dry-run --explain` | Show which inputs changed for each section without applying changes (Ubuntu and WSL) |
| `dot privacy` | Audit managed telemetry and nonessential traffic controls |
| `dot check-local` | Offline syntax and permission check (diagnostic codes only; [local review](docs/local-review.md)) |

### Tools, Workspaces & Cloud

```bash
dot tools sql                           # Search tools by name, description, or tags
dot tools --available --pick            # Interactive fzf catalog with examples
dot tools refresh --isolated            # Sandboxed version probe snapshot (no fallback)
dot workspace "$PWD"                    # Launch tmux agent workspace (add --preset review --plan to preview)
dot agent-addons <addon> --agent <name> # Opt-in agent add-ons (shared skills use --agent all)
dot-agent-status --check                # Agent readiness without starting harnesses
agent-mcp status                        # Inspect manually configured MCP servers
cloud-context --recent                  # Switch recent saved cloud/Kubernetes contexts
kfzf -t pods,deployments                # Cached Kubernetes describe picker
```

Coding CLIs install clean without auto-enabling plugins, skills, hooks, or MCP servers; existing add-ons are untouched. Prompt contexts reflect selected local config, not authenticated sessions. See [Catalog](docs/handbook.md#discover-installed-software), [Workspaces](docs/handbook.md#agent-workspace), [Cloud Contexts](docs/handbook.md#cloud-contexts), and [SSH & Cloudflare](docs/handbook.md#ssh-and-cloudflare-access).

### Recovery, Logs & State

```bash
dot backup                              # List configuration backup snapshots
dot backup verify latest                # Verify latest snapshot checksums without mutating files
dot restore BACKUP_ID                   # Restore a verified configuration backup
dot logs                                # List recent runs (pass a run ID to tail)
dot cache                               # Inspect or prune verified download cache
dot uninstall TOOL                      # Remove a ledger-owned tool safely
./scripts/install.sh --resume=latest
```

Private run state lives under `~/.local/state/dotfiles/` (redacted text logs, JSONL event streams, checkpoints, backups, and ownership ledger). Set `DOTFILES_VERBOSE=1` for full npm/uv output. Review logs before sharing; recovery is scoped to managed configs and package transactions, not whole-machine rollback. See [Recovery](docs/handbook.md#recovery-and-resume) and [Logs](docs/handbook.md#logs-and-diagnostics).

### Local Overlays & Conflicts

Machine-specific settings belong in ignored local overlays rather than editing deployed files:

| Overlay | Purpose |
| --- | --- |
| `~/.config/dotfiles/local.zsh` | Local Zsh exports, aliases, and overrides |
| `~/.config/dotfiles/local.bash` | Local Bash overrides |
| `~/.config/dotfiles/local.tmux.conf` | Local tmux overrides |
| `~/.config/git/config.local` | Machine-local Git identity or includes |
| `~/.ssh/config.local` | Personal SSH hosts, keys, and overrides |

Interactive runs prompt on conflicts (skip, replace, reviewed merge, diff, or quit); `--yes` backs up and replaces managed files without taking over unowned software. See [Conflicts](docs/handbook.md#configuration-conflicts) and [Preserved State](docs/handbook.md#preserved-local-state).

## Omarchy

Use a local checkout as your normal user on an existing **x86_64 Omarchy** workstation. Complete the usual Omarchy update first if your package databases are stale.

```bash
git clone https://github.com/Idanbot/.dotfiles.git ~/.dotfiles
cd ~/.dotfiles
./scripts/install.sh --profile omarchy --print-plan
./scripts/install.sh --profile omarchy
./dot_local/bin/executable_dot doctor
```

[Docker verification](#verification) exercises real pacman transactions with synthetic desktop files. A local Omarchy session is still needed to verify Hyprland, themes, keybindings and shell startup.

The profile checks the proposed pacman transaction and installs missing command-line tools from signed Arch repositories. It preserves existing commands, Hyprland, Omarchy themes and keybindings, Bash, mise, Neovim configuration, SSH and credentials. It leaves your Chezmoi source alone. Keep the checkout for `dot sync`. See [scope, recovery and verification](docs/handbook.md#omarchy-workstation).

## Termux

Deploy shared SSH aliases on native Android Termux (or an emulator) without running the Ubuntu bootstrap:

```bash
pkg install git chezmoi openssh cloudflared
git clone https://github.com/Idanbot/.dotfiles.git ~/.dotfiles
cd ~/.dotfiles
bash scripts/install.sh --profile termux
```

Writes `~/.ssh/config` only when missing, uses Termux's `cloudflared` for Access hosts, keeps `~/.ssh/config.local` for overrides, and never provisions keys or logins. Preview against an existing config with `bash scripts/install.sh --profile termux --print` and verify with `ssh -G rpi4`.

## Tools and Versions

Reviewed repository baselines (`distro` uses signed APT repositories; `standalone` uses checksum-pinned vendor installers). Observed machine versions can differ when newer or unowned software is preserved. See [Tool Inventory](docs/tool-inventory.md) or `dot tools` for command names, ownership, and examples.

<!-- tool-versions:start -->
| Category | Tools and Requested Versions |
| --- | --- |
| bootstrap | `chezmoi` 2.75.1 |
| core | `bubblewrap` distro, `fzf` 0.77.0, `fd` 10.4.2, `ripgrep` 15.1.0, `bat` 0.26.1, `eza` 0.23.5, `lazygit` 0.69.0, `btop` 1.4.7, `starship` 1.28.1, `github_cli` 2.108.0, `jq` distro, `gojq` distro, `yq` distro, `pigz` distro, `zstd` distro, `htop` distro, `zoxide` distro, `direnv` distro, `git-delta` distro, `hyperfine` distro, `duf` distro, `sops` 3.13.3, `lazydocker` 0.25.2, `tealdeer` 1.9.1, `curlie` 1.8.2, `trippy` 0.13.0, `ast_grep` 0.51.4, `gitleaks` 8.30.1 |
| languages | `go` 1.27.5, `rust` 1.101.0, `cargo` 1.101.0, `node` 26.15.1, `npm` 12.2.3, `typescript` 7.1.2, `python` 3.14.11, `java` 25.0.5.1+2, `uv` 0.14.0 |
| history | `atuin` 18.30.1 |
| editor | `neovim` 0.13.0 |
| database | `usql` 0.22.2, `iredis` 1.16.1, `pgloader` distro |
| cloud | `docker` distro, `kubectl` 1.38.0, `helm` 4.3.3, `terraform` 1.17.3, `ansible` distro, `k9s` 0.60.0, `aws_cli` 2.44.11, `gcloud` distro, `azure_cli` distro, `cloudflared` 2026.12.2, `s5cmd` 2.3.0, `kcat` distro, `stern` 1.35.0, `helmfile` 1.10.0, `kubectx` 0.11.0, `kubens` 0.11.0, `kubecolor` 0.9.0, `radar` 1.25.1 |
| terminal | `kitty` 0.51.1, `tmux` distro, `tmuxp` 1.84.0 |
| system | `git_credential_manager` 3.0.2 |
| fonts | `nerd_font` FiraMono, `nerd_font_version` 3.5.1 |
| ai_tools | `claude_cli` 2.1.358, `codex_cli` standalone, `antigravity_cli` standalone, `opencode` 1.19.6, `omp` 19.9.1, `bun` 1.5.0, `graphify` 0.9.139, `rtk` 1.4.0, `ponytail` 5.4.0, `caveman` 5.1.0, `ponytail_caveman` 0.3.4 |
| media | `yt_dlp` 2026.12.12, `rmpc` 0.12.0, `cava` distro |
<!-- tool-versions:end -->

## Supply Chain & Maintenance

- **Ownership & explicit replacement**: Unowned binaries are preserved rather than silently adopted. Supported backends allow explicit opt-in replacement after backup:
  ```bash
  DOTFILES_REPLACE_BINARIES=gh ./scripts/install.sh --only core --yes
  ```
- **Offline pin fallback**: Pass `--reviewed-baseline` during upstream discovery outages to install exact repository pins while keeping all checksum and signature checks active.
- CI checks mapped pins against OSV on every PR and push to `main`. Unresolved High or Critical findings and incomplete lookups fail the check. The [audit policy](docs/handbook.md#pinned-vulnerability-check) explains coverage gaps and time-limited exceptions.
- **Automated audits**: [Issue #34](https://github.com/Idanbot/.dotfiles/issues/34) stays open as the weekly version, checksum, and OSV CVE dashboard (daily CVE runs publish workflow artifacts). Monthly automation opens one grouped upgrade PR with a heavy install canary and never auto-merges.

See [Preflight Policies](docs/handbook.md#installation-preflight) and [Versions & Supply Chain](docs/handbook.md#versions-and-supply-chain).

## Verification

Run tests in disposable Docker containers (never directly on the host):

```bash
# Fast offline suites (static policy, lint, behavior contracts, updaters)
./scripts/ci/docker-suite.sh static
./scripts/ci/docker-suite.sh behavior
./scripts/ci/docker-suite.sh upgrades

# Check pinned versions against OSV and verify live release downloads
./scripts/ci/docker-suite.sh advisories
./scripts/ci/docker-suite.sh release

# Exercise Omarchy CLI installation and preservation in a disposable Arch container
./scripts/ci/omarchy.sh

# Interactive two-pass full install (defaults to Ubuntu 24.04; check DOTFILES_E2E_STATUS)
./scripts/e2e-shell.sh --profile full --platform native --passes 2
./scripts/e2e-shell.sh --profile full --ubuntu 26.04 --passes 2
./scripts/e2e-shell.sh --profile full --platform wsl --passes 2

# Non-interactive two-pass Ubuntu 26.04 acceptance
./scripts/ci/e2e.sh full-native-resolute
```

Exit the interactive shell to remove the container; logs and convergence reports stay in `artifacts/`. Docker WSL is simulated (real WSL2 runs via the separate opt-in Windows workflow), and Docker does not validate GUI or physical-device integration. Every push/PR runs static/security checks, parallel native and WSL-simulated behavior shards, release-asset smoke tests, and two-pass base + recovery E2E; heavy profiles run weekly, on manual dispatch, and for grouped upgrade canaries. See [Verification Reference](docs/handbook.md#verification).

## Documentation

| Document | Covers |
| --- | --- |
| [Operations Handbook](docs/handbook.md) | Configuration, profiles, agents, contexts, SSH, Kitty, updates, recovery, and testing |
| [Architecture](docs/architecture.md) | Ownership boundaries, bootstrap flow, state layout, and test tiers |
| [Reliability](docs/reliability.md) | Invariants, failure injection, convergence, and rollback contracts |
| [Security Model](docs/security-model.md) | Secret-free boundary, redaction, supply-chain controls, and incident response |
| [Architecture Decisions](docs/adr/README.md) | Accepted ADRs (`0001`–`0010`) |
| [Tool Inventory](docs/tool-inventory.md) | Generated table of sections, versions, sources, owners, and integrity policies |
| [Keybindings](docs/keybindings.md) | Generated Zsh, tmux, Neovim, and Kitty shortcuts |
| [Local Review](docs/local-review.md) | Offline diagnostics, software receipts, and typed setting capture |

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE).
