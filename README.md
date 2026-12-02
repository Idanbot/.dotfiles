# Idan's Dotfiles

[![CI](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml/badge.svg)](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml)

A personal development-environment bootstrap for Ubuntu 24.04 and 26.04 LTS, native or WSL2.
Chezmoi deploys configuration; one installer handles tools, verification, logs,
backups, and recovery.

## Quick Start

On Ubuntu, the same commands work on 24.04 (Noble) or 26.04 (Resolute).
The installer reads `/etc/os-release` and does not upgrade the OS.
On Android, use the [Termux SSH profile](#termux) instead.

Interactive setup:

```bash
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | bash
```

Full unattended setup:

```bash
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | \
  bash -s -- --full --yes
```

Test first without changing your machine: [two-pass full Docker install](#verification).

Requires internet access and sudo. After installation, restart the shell and
check the result:

```bash
exec zsh
dot doctor
```

## Scope and Guarantees

- A full run installs eligible tools and deploys the shell, terminal, editor,
  cloud helpers, and agent configuration. Preserved installations can remain
  older than the repository baselines.
- SSH keys, secrets, cloud/agent logins, and Windows terminal/font setup remain
  manual. This public repository contains no credentials or encrypted secrets.
- Existing histories, completion caches, credentials, and local overlays are
  preserved. Unowned or modified software is not silently adopted or replaced.
- Managed configuration is backed up before replacement. npm/uv upgrades have
  package-scoped recovery; this is not whole-machine rollback.
- Two-pass Docker tests check managed-state convergence. Reruns can still apply
  approved or policy-allowed updates; the environment is not frozen forever.

The Ubuntu installer supports amd64 and arm64 and uses the host's APT suite.
Docker cannot prove GUI, physical-device, or Windows interoperability behavior.
A successful run means the selected health checks passed, not that every tool
is current or every account is authenticated. Review the final warnings.

## Termux

For remote access from native Termux (including an Android emulator), deploy
the shared SSH aliases without running the Ubuntu bootstrap:

```bash
pkg install git chezmoi openssh cloudflared
git clone https://github.com/Idanbot/.dotfiles.git ~/.dotfiles
cd ~/.dotfiles
bash scripts/install.sh --profile termux
```

The profile writes only a missing `~/.ssh/config`. It uses Termux's
`cloudflared` for the repo's Access hosts, keeps `~/.ssh/config.local` available
for personal hosts or overrides, and never provisions keys or signs in. If
you already have a config, use `bash scripts/install.sh --profile termux --print`
to review and merge the aliases. Verify with `ssh -G rpi4` before connecting.

## Install Profiles

| Profile | Scope |
| --- | --- |
| `minimal` | Core packages |
| `base` | Shell and terminal utilities |
| `developer` | Languages, history, tmux, Neovim, system and theme |
| `agent` | Developer setup plus AI tools |
| `cloud` | Developer setup plus container/cloud tools |
| `full` | All applicable sections for the detected Ubuntu release |
| `termux` | [SSH aliases only](#termux), from a local checkout; no package install |

From a checkout:

```bash
./scripts/install.sh --full --print-plan
./scripts/install.sh --with ai,neovim --yes
./scripts/install.sh --full --without cloud,vscode --yes
./scripts/install.sh --list-options
```

`--print-plan` previews Ubuntu sections without installing. For Termux, use
`--profile termux --print` to preview the SSH config instead.
`--with` starts from `base`; dependencies are added automatically.
[Selector details](docs/handbook.md#install-profiles).

## Daily Workflow

```bash
dot status                         # Source, last run, and managed installs
dot diff                           # Preview managed config changes
dot sync                           # Pull fast-forward and run the installer
dot tools sql                      # Find tools by name, purpose, or tags
dot tools --available --pick        # fzf catalog with details and examples
dot workspace "$PWD"                # tmux agent workspace
dot-agent-status --check            # Agent readiness, without starting agents
agent-mcp status                    # Inspect manually configured MCP integrations
cloud-context --recent              # Recent saved cloud contexts
kfzf -t pods,deployments             # Cached Kubernetes describe picker
dot privacy                        # Managed telemetry policy audit
```

Standard `cat` and `ls` are not replaced by aliases.
[Catalog](docs/handbook.md#discover-installed-software),
[workspaces](docs/handbook.md#agent-workspace),
[cloud contexts](docs/handbook.md#cloud-contexts),
[SSH and Cloudflare](docs/handbook.md#ssh-and-cloudflare-access).
A prompt context identifies selected configuration, not authenticated access.

### Agent Defaults

The `agent` and `full` profiles install coding CLIs without adding plugins,
skills, hooks, or MCP servers. Existing add-ons are left alone.
Use `dot agent-addons <addon> --agent <harness|all>` to opt in. Shared skills
require `--agent all`; MCP registration requires an already-installed server.
[Agent setup and boundaries](docs/handbook.md#agent-workspace).

## Configuration Conflicts

Interactive runs offer skip, replace, reviewed merge, diff, and quit.
`--yes` approves managed configuration replacement after backup, not takeover of
unowned software. Local customizations belong in overlays such as
`~/.config/dotfiles/local.zsh`, `~/.config/git/config.local`, and
`~/.ssh/config.local`.
[Conflict choices and overlay behavior](docs/handbook.md#configuration-conflicts).

## Installation Preflight

Use `dot tools refresh --isolated` for sandboxed version probes (unavailable
isolation never falls back to unrestricted execution). Workspace presets are
available with `dot workspace . --preset review --plan`; omit `--plan` to launch.

`dot doctor --readiness` gives an offline, identifier-free capability checklist.
Add `--verify-access` for bounded native read-only probes; these are advisory,
may contact providers/use configured credential plugins, and never automate login.

`dot preflight` reports active versions, paths, ownership, and upgrade targets.
Newer runtimes are preserved. Selected cloud tools follow reviewed update policies;
checksums/signatures are verified and cached downloads are revalidated.
Required vendor installer scripts are verified before configuration apply;
existing preserved tools skip those downloads.
For discovery outages, `--reviewed-baseline` uses exact repository pins and reports
freshness unknown; it never bypasses integrity checks or supports unpinned tools.

Explicit named replacement is supported only by implemented backends:

```bash
DOTFILES_REPLACE_BINARIES=gh ./scripts/install.sh --only core --yes
```

Unowned npm/uv packages, Rust, legacy Java activation, distro packages, and other
unsupported takeovers require manual migration. Verified owned upgrades remain
supported. [Policies](docs/handbook.md#installation-preflight),
[integrity and update reports](docs/handbook.md#versions-and-supply-chain).

## Recovery and Logs

```bash
dot backup
dot backup verify latest
dot restore BACKUP_ID
./scripts/install.sh --resume=latest
dot logs
```

Private run records live under `~/.local/state/dotfiles/`: text logs, JSONL events,
summaries, checkpoints, and backups. Full installs keep native npm/uv progress in
the text log; warnings and error summaries remain visible. Use
`DOTFILES_VERBOSE=1` for full manager output.

Successful runs end with text/event log paths. Timings separate prompt wait from
remaining elapsed time; compact recaps retain complete advisories in the logs.
Preserved older tools require reviewed migration, not blanket ownership adoption.
Review logs before sharing: private permissions do not make their contents safe
to publish. Prefer the [offline private review](docs/local-review.md) for diagnostics.

Backup creation, restore, pruning, and reconciliation coordinate with bootstrap's
state lock. Snapshots become visible only after verification and atomic
publication. Lock contention fails clearly; `DOTFILES_LOCK_TIMEOUT` allows waiting.
[Recovery details](docs/handbook.md#recovery-and-resume),
[logging](docs/handbook.md#logs-and-diagnostics).

## Tools and Versions

These are reviewed repository baselines, not observed machine versions.
Profiles determine what is installed; `distro` uses signed repositories and
`standalone` uses the vendor installation policy. See
[the complete inventory](docs/tool-inventory.md) or `dot tools` for descriptions,
commands, examples, tags, and observed paths/versions.

<!-- tool-versions:start -->
| Category | Tools and Requested Versions |
| --- | --- |
| bootstrap | `chezmoi` 2.74.2 |
| core | `bubblewrap` distro, `fzf` 0.75.0, `fd` 10.4.2, `ripgrep` 15.1.0, `bat` 0.26.1, `eza` 0.23.5, `lazygit` 0.66.3, `btop` 1.4.7, `starship` 1.27.0, `github_cli` 2.106.0, `jq` distro, `gojq` distro, `yq` distro, `pigz` distro, `zstd` distro, `htop` distro, `zoxide` distro, `direnv` distro, `git-delta` distro, `hyperfine` distro, `duf` distro, `sops` 3.13.3, `lazydocker` 0.25.2, `tealdeer` 1.9.1, `curlie` 1.8.2, `trippy` 0.13.0, `ast_grep` 0.51.3, `gitleaks` 8.30.1 |
| languages | `go` 1.27.4, `rust` 1.100.1, `cargo` 1.100.1, `node` 26.14.0, `npm` 12.2.3, `typescript` 7.0.2, `python` 3.14.10, `java` 25.0.5.1+2, `uv` 0.13.12 |
| history | `atuin` 18.25.1 |
| editor | `neovim` 0.12.7 |
| database | `usql` 0.21.6, `iredis` 1.16.1, `pgloader` distro |
| cloud | `docker` distro, `kubectl` 1.37.3, `helm` 4.3.2, `terraform` 1.17.2, `ansible` distro, `k9s` 0.51.0, `aws_cli` 2.43.1, `gcloud` distro, `azure_cli` distro, `cloudflared` 2026.11.2, `s5cmd` 2.3.0, `kcat` distro, `stern` 1.35.0, `helmfile` 1.8.6, `kubectx` 0.11.0, `kubens` 0.11.0, `kubecolor` 0.9.0, `radar` 1.22.1 |
| terminal | `kitty` 0.51.1, `tmux` distro, `tmuxp` 1.84.0 |
| system | `git_credential_manager` 3.0.2 |
| fonts | `nerd_font` FiraMono, `nerd_font_version` 3.5.1 |
| ai_tools | `claude_cli` 2.1.334, `codex_cli` standalone, `antigravity_cli` standalone, `opencode` 1.19.6, `omp` 19.4.1, `bun` 1.4.5, `graphify` 0.9.124, `rtk` 1.3.0, `ponytail` 5.3.3, `caveman` 5.1.0, `ponytail_caveman` 0.3.4 |
| media | `yt_dlp` 2026.11.23, `rmpc` 0.11.0, `cava` distro |
<!-- tool-versions:end -->

## Upgrade and CVE Advisories

[Issue #34](https://github.com/Idanbot/.dotfiles/issues/34) stays open and is
refreshed weekly with version, checksum, and pinned-version CVE recommendations.
It distinguishes compatible-line upgrades from newer stable release lines.
CVE checks also run on the other days; their reports are workflow artifacts,
not daily edits to #34. Unknown coverage is not evidence of vulnerability-free tools.

Monthly automation proposes one grouped upgrade PR with verified integrity and
an explicit install canary; it never merges automatically.
[Update policies and coverage](docs/handbook.md#versions-and-supply-chain).

## Verification

From a checkout, with Docker and Compose v2 installed:

```bash
git clone https://github.com/Idanbot/.dotfiles.git
cd .dotfiles
./scripts/e2e-shell.sh --profile full --platform native --passes 2
./scripts/e2e-shell.sh --profile full --platform wsl --passes 2
```

The wrapper runs installation and acceptance, then opens an interactive shell.
Check `DOTFILES_E2E_STATUS`; zero means validation passed. Exit to remove the
container. Logs, convergence reports, and timings remain under `artifacts/`.
The interactive wrapper uses Ubuntu 24.04. WSL here is simulated; real WSL
uses the separate opt-in Windows workflow. For a non-interactive, two-pass
Ubuntu 26.04 check, run `./scripts/ci/e2e.sh full-native-resolute`.

Every push/PR runs security/static checks, parallel native behavior shards,
focused WSL checks, and Ubuntu 26.04 native two-pass base and recovery tests.
Ubuntu 24.04 remains covered by the full-native compatibility job and WSL tests.
Extended WSL/resume tests and heavy profiles run weekly, on heavy manual dispatch,
and for grouped upgrade canaries. [Verification reference](docs/handbook.md#verification).
Outcome classification explains CI failures; it does not replace installation
acceptance.

## Documentation

- [Operations handbook](docs/handbook.md): configuration, agents, contexts, SSH,
  Kitty, updates, recovery, and test commands.
- [Architecture](docs/architecture.md), [reliability](docs/reliability.md),
  [security model](docs/security-model.md), and [decisions](docs/adr/README.md).
- [Keybindings](docs/keybindings.md), [tool inventory](docs/tool-inventory.md),
  and [offline private review](docs/local-review.md).

## License

See [LICENSE](LICENSE).
