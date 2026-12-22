# Operations Handbook

[![CI](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml/badge.svg)](https://github.com/Idanbot/.dotfiles/actions/workflows/ci.yml)

Authoritative operational reference for the Ubuntu LTS (`24.04` and `26.04`, `amd64`/`arm64`, native Linux and WSL2) bootstrap and daily workstation tools. Chezmoi renders configuration; `scripts/install.sh` owns orchestration, package verification, recovery, logging, and acceptance.

The repository is public and contains no credentials, private keys, tokens, or encrypted secret payloads.

## Scope and Guarantees

Unsupported platforms fail before configuration is applied. A separate config-only `termux` profile (`bash scripts/install.sh --profile termux [--print]`) deploys missing `~/.ssh/config` aliases on Android Termux without installing packages.

A fresh `--full` run requires internet access and `sudo`; logins, SSH keys, secrets, and Windows terminal/font configuration remain manual. Existing unowned or modified software is preserved rather than silently overwritten, and recovery is scoped to managed files and package transactions (not whole-machine rollback).

For supported Ubuntu targets, the bootstrap guarantees:

- **One observable path** across interactive, unattended, CI, native, and WSL runs.
- **Transactional config backups** before overwriting existing destinations.
- **Local preservation** for shell histories, completion caches, credentials, and overlays.
- **Verified downloads and explicit ownership** via signed APT keys, checksums, and an ownership ledger.
- **Idempotent convergence** checked by two-pass Docker E2E (approved updates may still advance later runs).

Generic Arch and macOS installations remain outside the supported profiles. Authentication and secret distribution stay manual.

## Omarchy workstation

Run from a local checkout with `./scripts/install.sh --profile omarchy --print-plan`. Review the package list and helper actions before removing `--print-plan`. The preview runs read-only pacman queries. Add `--yes` for unattended package confirmation. This profile requires a regular user, native x86_64 Arch, system Python, sudo, pacman, and an existing [Omarchy version file and command](https://github.com/basecamp/omarchy/blob/master/bin/omarchy-version) under `$OMARCHY_PATH` or `~/.local/share/omarchy`. Plain Arch, WSL, and Ubuntu selectors fail closed.

| Area | Behavior |
| --- | --- |
| Packages | The [registry](../scripts/sections.json) maps Git, curl, GitHub CLI, jq, zoxide, direnv, delta, hyperfine, duf, fzf, fd, ripgrep, bat, eza, btop, lazygit, less, tmux, Neovim and cmp to Arch packages. Active commands are preserved. |
| Package safety | The installer checks trusted package signatures and requires proposed packages and dependencies to come from `core` or `extra`. It uses [`pacman -S --needed`](https://man.archlinux.org/man/pacman.8.en) and leaves package database refreshes, system upgrades, AUR and repository configuration to the user. If a database is stale or dependencies require upgrades, complete the normal Omarchy update and start a fresh run. |
| Helpers | The only candidate paths are `~/.local/bin/dot`, `fzf-preview.sh` and `tmux-cheat-sheet` in the same directory. Existing commands, links and modified files are preserved. If Graphviz or another command already owns `dot`, invoke `./dot_local/bin/executable_dot` from the checkout instead. |
| Desktop | The installer leaves Hyprland, themes, keybindings, login shell, shell startup, histories, SSH, authentication, services, language managers, editor configuration and Chezmoi state alone. The Ubuntu section templates, vendor installers and automatic takeover options are unavailable. |

Run `dot doctor --json` to check command availability and helper ownership. `dot status`, `dot diff`, `dot preflight` and `dot reconcile --dry-run` show pending work. `dot reconcile` reapplies the local profile. `dot sync` fast-forwards a clean checkout under the bootstrap lock. `dot sync --print-plan` stays local. `dot profile` reports the fixed profile.

Use `./scripts/install.sh --profile omarchy --resume` after interruption. The original source and remaining pacman transaction must still match the plan. Review the summary in `~/.local/state/dotfiles/runs/` and `dot logs`. `dot backup verify latest` and `dot restore <id>` cover helper files only. Installed packages stay under pacman control. The Ubuntu instructions below cover additional commands specific to that platform.

`./scripts/ci/omarchy.sh` runs two passes with real signed packages in a disposable Arch container and synthetic Omarchy markers. For desktop acceptance, use a disposable Omarchy VM, compare Hyprland bindings, theme and shell startup before and after both passes, reopen the terminal, run `dot doctor` and verify an existing tmux session and editor settings survive. Container results do not establish that a graphical session works.

## Quick Start

```bash
# Interactive profile selector
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | bash

# Full unattended setup
curl -fsSL https://raw.githubusercontent.com/Idanbot/.dotfiles/main/scripts/install.sh | \
  bash -s -- --full --yes

# Preview from a checkout without modifying the machine
./scripts/install.sh --profile agent --print-plan
./scripts/install.sh --list-options

# Post-install verification
exec zsh
dot doctor
dot status

# Try two full passes in disposable Docker without touching the host
./scripts/e2e-shell.sh --profile full --platform native --passes 2
```

## Tools and Versions

Version entries are reviewed repository baselines, not a report of installed host binaries. `distro` uses Ubuntu or vendor signed APT repositories; `standalone` tracks vendor install scripts pinned by checksum. Profile selection controls what is installed; install-time rolling policies and preservation rules live under [Installation Preflight](#installation-preflight).

Common manifest-to-command mappings: `github_cli` → `gh`, `tealdeer` → `tldr`, `ast_grep` → `ast-grep`/`sg`, `aws_cli` → `aws`, `azure_cli` → `az`, `claude_cli` → `claude`, `codex_cli` → `codex`, `antigravity_cli` → `agy`. Ubuntu packages `fd` as `fdfind` and `bat` as `batcat`; shell integration handles both without replacing coreutils.

See [Tool Inventory](tool-inventory.md) and [current requested versions](../README.md#tools-and-versions).

## Discover Installed Software

The offline catalog covers every manifest entry plus unmanaged optional clients (`psql`, `redis-cli`, `tailscale`, `wg`). Descriptions, per-binary notes, tags, and display-only examples live in `dot_config/dotfiles/catalog.json`; requested versions and ownership come from the package manifests. Search terms are case-insensitive AND filters.

```bash
dot tools refresh                     # Bounded version probes (3s timeout); private 0600 snapshot
dot tools                             # Installed commands, requested/observed versions, paths
dot tools sql                         # Search names, descriptions, and tags
dot tools --category languages
dot tools --tag vpn --available       # Include missing, package-only, skill, or font entries
dot tools --available --pick          # fzf picker with details preview (display-only)
dot catalog show database.usql        # Paths, upstream URL, tags, and example commands
dot tools --available --json
```

Queries never execute tools or contact external services. Observations remain cached in `~/.local/state/dotfiles/catalog.json` until `dot tools refresh`, invalidated automatically when executable paths, symlink targets, sizes, or mtimes change; unknown/missing probes show `?`.

The weekly Monday (and manual) `Version Audit` workflow refreshes [Issue #34](https://github.com/Idanbot/.dotfiles/issues/34) with both policy-compatible and latest-stable releases (e.g., JDK 25 maintenance separately from JDK 27). Workflow failures remain visible in Actions and never overwrite #34 with stale dates.

### Isolated Catalog Probes

`dot tools refresh --isolated` runs probes inside Bubblewrap (all namespaces including isolated networking, cleared env, read-only system libraries and target executable, temporary home, 3s timeout), skipping `uv` runtime discovery outside isolation. Host home, credentials, sockets, and `/proc` are never mounted.

If namespaces are blocked (e.g., restricted WSL/containers) or a tool needs unmounted runtime files, the entry remains unverified with **no** unrestricted fallback. Docker tests cover no-fallback behavior and live isolation checks (network, private-file visibility, read-only system mounts). See the [Bubblewrap interface](https://github.com/containers/bubblewrap/blob/main/bwrap.xml).

## Install Profiles

| Profile | Intended use | Sections beyond the common shell baseline |
| --- | --- | --- |
| `minimal` | Repair or small server | Core packages only |
| `base` | Shell workstation | Zsh and terminal utilities |
| `developer` | Main development machine | Languages, Atuin, tmux, Neovim, system/theme |
| `agent` | LLM/agent workstation | Developer plus AI CLI harnesses |
| `cloud` | Infrastructure workstation | Developer plus container/cloud CLIs |
| `full` | Complete native or WSL setup | All applicable sections |
| `termux` | Config-only Android Termux SSH setup | Local checkout only; deploys missing `~/.ssh/config` aliases without packages (supports `--print`) |

```bash
./scripts/install.sh --with ai,neovim --yes
./scripts/install.sh --full --without cloud,vscode --yes
./scripts/install.sh --sections core,languages --yes
```

`--with` starts from `base` and automatically resolves the `languages` dependency for `ai`, `tmux`, and `media`. `--sections` is exact expert mode without dependency expansion.

Chezmoi uses bootstrap’s private permission mask (077) for apply, diff and verify even when called from a shell with a different umask.

Explicit selectors take precedence over `machine.conf`, then the last installed sections, then first-run defaults. This applies to `dot sync` and the default `dot preflight`. Use `dot sync --print-plan` to preview locally without pulling. A real sync holds the bootstrap lock across the fast-forward and installation. Doctor and reconcile inspect the installed selection even if a new profile is pending.

Standard `cat` and `ls` are never shadowed by aliases. When `kubecolor` is installed, interactive Bash/Zsh alias `kubectl` to `kubecolor` while keeping completions and leaving scripts on plain `kubectl` (`DOTFILES_DISABLE_KUBECOLOR=1` disables the interactive alias).

## Reliability Model

Resume verifies the effective platform, architecture, and a digest of non-secret template settings; changed inputs fail closed and require a new run. Section helpers use `/usr/bin/python3` so active virtualenvs never interfere. Targeted reconciliation covers section-owned chezmoi externals and refuses to mark skipped external conflicts as reconciled. Managed font pins upgrade in place with rollback while preserving separate fonts.

Execution order:

1. Validate platform and section selection.
2. Create run ID, private logs (`0600`), and stage checkpoints.
3. Install prerequisites and checksum-verified `chezmoi`.
4. Resolve source checkout, run preflight, and freeze `versions.json`.
5. Back up pending config changes before modification.
6. Apply templates and checksum-pinned externals without running hidden chezmoi scripts.
7. Run selected sections with timing and structured JSONL events.
8. Run `doctor`, print freshness advisories, and write run summary.

## Installation Preflight

Preflight runs automatically before config apply or installs, and can be previewed standalone without creating run state:

```bash
dot preflight --sections core,languages,cloud
dot preflight --sections cloud --json
/usr/bin/python3 scripts/install-policy.py --sections core,languages
```

Preflight verifies OS/architecture, home permissions, disk headroom, `PATH`, interrupted `dpkg` state, and rolling release/integrity resolution.

| Tools | Install-time resolution & preservation policy |
| --- | --- |
| `gh`, `aws`, `helm`, `terraform`, `cloudflared` | Latest stable in the repository-configured major (or year for `cloudflared`); no automatic major bumps |
| `gcloud`, `az` | Latest stable in the installed major via vendor signed APT repo; fresh installs use latest stable major (`gcloud` increments major frequently) |
| `go`, Rust/Cargo, Node/npm, TypeScript, Python, Java, `uv`, Bun | Repository pin is the minimum; newer active versions are preserved with a warning |
| `kubectl` and other tools | Repository/distro policy (`kubectl` is intentionally pinned, not rolling) |

**Preservation and trust guards:**

- Unowned/locally modified binaries (anywhere on `PATH`), system Python, system Go, `JAVA_HOME`, externally managed Node/npm/Java, and project virtualenvs are preserved with warnings.
- Rust upgrades require separate ownership records for the manager, active toolchain, and default settings.
- Inactive managed Node/Java trees can reactivate only if path, ownership, and exact binary version match; Python installs side-by-side via `uv`.
- Usable legacy/modified Nerd Fonts are preserved without downloading replacements; empty protected font destinations stop for manual review.
- APT installs require the exact selected upstream version to be published; HashiCorp keyrings using dedicated `Signed-By` files are repaired before the first APT refresh (`scripts/hashicorp-keyrings.py`) against the fingerprint in [HashiCorp's packaging guide](https://www.hashicorp.com/official-packaging-guide), and APT refresh failures fail closed rather than using stale indexes.
- `versions.json` records schema-1 backend decisions (`operation`, `reason`, `backend`, `target`, integrity ref, and ownership/path/version evidence); GCM and Neovim validate decisions pre-download, and `doctor` verifies decision consistency.
- `--reviewed-baseline` disables upstream discovery, installs exact repository pins (rejecting required `distro`/unversioned tools), and keeps all checksum/signature checks mandatory.
- Completed runs print freshness warnings from preflight (`LOW` yellow minor/patch, `HIGH` red major, explicit unknown when unresolvable) and write `update-warnings.json`.

### Reviewed Update Lines

Monthly grouped updates follow `scripts/update-policy.json`:

| Component | Automatic PR update policy |
| --- | --- |
| Node, TypeScript | Minor/patch within configured major |
| Python, Go | Patch within configured minor/release line |
| Java | Maintenance updates within configured feature release |
| Rust/Cargo | Latest stable together |
| `uv`, Bun | Latest stable (including new majors, gated by CI canary) |
| npm | Latest stable engine-compatible with the proposed Node version |

When active `uv` cannot resolve the pinned Python, preflight validates a temporary checksum-verified repository-pinned `uv` before apply without replacing external `uv`/`uvx`. Failed optional freshness lookups only warn when the installed tool already meets the baseline; missing targets or unverifiable downloads fail closed.

## Configuration Conflicts

```bash
./scripts/install.sh --conflict-policy backup --profile base --yes   # default
./scripts/install.sh --conflict-policy skip --profile base --yes     # keep existing, apply dirs/externals
./scripts/install.sh --conflict-policy abort --profile base --yes    # stop on any pending change
```

Global `skip` backs up pending destinations and preserves conflicting external trees even with `--yes`. It can still apply clean archives and directories.

Under `backup` in an interactive terminal, the installer snapshots destinations first, displays a bounded redacted diff (`DOTFILES_DIFF_LINES=160` default; internal helper/catalog files prompt for `d` instead of auto-printing), and offers:

- `skip`: keep existing file (external archives with a skipped/merged child stay unchanged as a subtree).
- `replace`: overwrite with managed file.
- `merge`: shell configs only — apply managed block first, preserve existing local lines below a marker without duplication on repeat runs.
- `edit`: open temporary candidate + managed reference in `$VISUAL`/`$EDITOR` (`vi` default); SSH, Git, and shell candidates must validate before apply. (SSH/Git omit `merge` due to precedence; use `~/.ssh/config.local`.)
- `all replace` / `keep all` / `diff` / `quit`.

`--yes` applies deterministically after backup. Piped runs read choices from `/dev/tty`, or cancel safely if no terminal exists. Target-specific `chezmoi apply` prevents re-applying a skipped child via a parent directory. (Raw `chezmoi apply` uses its own `diff`/`overwrite`/`all-overwrite`/`skip`/`quit` prompts.)

## Recovery and Resume

```bash
./scripts/install.sh --resume
./scripts/install.sh --resume=<run-id>
dot backup
dot backup verify <id>
dot restore <backup-id>
scripts/reconcile-packages.sh --dry-run
```

On an Ubuntu configuration failure, automatic rollback checks each write from
this attempt against its verified backup and the current destination. Skipped
paths, later edits, and writes without fresh evidence stay in place. This can
leave a partial apply. Check the reported backup ID with `dot backup verify <id>`
and inspect your files before using `dot restore <id>`. That explicit restore
covers the full snapshot and may overwrite later edits. Set
`DOTFILES_ROLLBACK_ON_ERROR=0` to disable automatic recovery.

- **Backups & restore**: New snapshots bind the manifest digest and row count to the backup ID. Verification checks every saved payload and rejects extras. Legacy backups warn because missing rows for absent paths and directories are undetectable. These local checks detect corruption, and assume trusted private state. Snapshots stay hidden until verified and atomically published (failed copies never replace `latest`). Restore preflights every checksum, ancestor symlink, and file type before writing; removes formerly absent files and empty formerly absent directories (preserving files added later); and clears regular `.zshrc` bytecode caches (preserving symlinked caches with a warning).
- **Resume**: The first successful resolution stores a SHA-256 digest of `versions.json` in `plan.json`. Resume rejects changed or missing resolutions and checks exact tool membership and backend decisions before replay. Only failures before resolution can retry discovery. Resume validates the source fingerprint (ignoring validator caches, failing on unreadable files) and options; changed inputs require a new bootstrap. Re-runs `doctor`, keeps per-attempt summaries under `runs/<id>/attempts/`, and retains the apply backup ID.
- **Reconciliation** records accepted fingerprints only after doctor and the update report succeed and the checkout still matches the run plan. A run with `--no-doctor` leaves the last accepted baseline intact. Use `dot reconcile --dry-run --explain` to see changed input names without writing state. Reconciliation uses `scripts/sections.json` and canonical section fingerprints (manifest values, checksums, scripts), respecting saved selection (`--sections` overrides explicitly).
- **Locking**: Stateful bootstrap, backup, restore, and reconcile serialize via `~/.local/state/dotfiles/bootstrap.lock`. Fails fast by default; pass `--lock-timeout <seconds>` or `DOTFILES_LOCK_TIMEOUT` to wait. Logging children never hold the lock open.
- **Staged binary & manager rollback**: Binary/runtime/link publication smoke-tests candidates before switching and restores prior payloads/stamps/ledger entries on failure (or retains a private `records`/`previous`/`stamp` recovery dir). `npm` and `uv` updates lock and roll back per package + bindings + receipts (`uninstall` dry-runs verify identical ownership checks; legacy version-only Python receipts require manual review).

## Logs and Diagnostics

Private state (`0700` dirs, `0600` files) lives under `~/.local/state/dotfiles/`: `bootstrap.lock`, `logs/bootstrap-<run-id>.{log,jsonl}` (20 retained by default; ANSI-stripped, secret-redacted, JSON-escaped), `runs/<id>/`, `backups/`, and `installed.tsv`. Set `DOTFILES_LOG=0` to disable the text log. Private structured events and recovery state remain enabled. Set `DOTFILES_VERBOSE=1` for full `npm`/`uv` output, or `DOTFILES_COLOR=always|never|auto` / `NO_COLOR`.

```bash
dot status
dot logs
dot logs <run-id>
dot doctor [--sections S | --all | --quick | --json | --strict]
dot doctor --readiness [--json] [--verify-access]
dot doctor --ownership [--json]
./scripts/doctor.sh --acceptance --sections core,zsh,terminal --json
```

- `dot doctor` verifies commands, config, shims, source integrity, permissions, and ledger records (shell syntax is checked even in `--quick`; `--strict` turns warnings into failures). Diagnostics distinguish managed `uv` Python / pinned `uvx` `tmuxp` from `PATH` binaries, read MCP metadata without starting servers, validate OMP plugin trees only for owned installs, and cache VS Code inventories for 5 minutes (`DOTFILES_REFRESH_VSCODE=1` forces refresh).
- `dot doctor --ownership` rehashes ledger targets, including directories. Missing and changed targets fail. Older installations without valid stamps warn and need manual review. Package manager receipts are skipped. The check never repairs targets or stamps. The tmux check uses a private socket and parses configuration without running plugins.
- `dot doctor --readiness` emits an offline capability checklist without reading credential contents or running providers; `--verify-access` opts into bounded read-only provider probes (GitHub/AWS/GCP/Azure/K8s; discards raw CLI output, returns 0 for pending optional auth). Default installation `doctor` does not probe GitHub auth.

## Daily Workflow

```text
dot status                             repository, chezmoi, run, and ledger status
dot diff                               preview managed changes
dot sync [install flags]               fast-forward pull and reliable install
dot doctor [flags]                     acceptance checks (--readiness / --verify-access)
dot preflight [args]                   preview readiness, targets, ownership, and paths
dot check-local --json                 offline, code-only local checks; nothing uploaded
dot receipt [args]                     create or compare a software receipt offline
dot capture [args]                     export allowlisted settings as a private patch
dot audit --installed                  inspect observed-version CVEs (--online for OSV)
dot privacy                            audit telemetry and nonessential traffic controls
dot agent-addons [args]                opt in to one add-on for an explicit harness
dot tools [args]                       search the tools, languages, and agent catalog
dot catalog [args]                     alias for tools; --pick opens fzf preview
dot profile [name]                     read or set ~/.config/dotfiles/machine.conf (0600)
dot logs [run-id]                      list or follow bootstrap logs
dot backup [list|verify <id>|prune]    list, verify, or prune config backups
dot restore <id>                       restore a config backup
dot cache [status|prune [days]]        inspect or prune verified download cache
dot reconcile                          re-run only changed package sections
dot reconcile --dry-run --explain      list the inputs that changed for each section
dot uninstall <tool>                   remove a ledger-owned tool safely
dot workspace [dir]                    open a tmux agent workspace
dot-agent-status [flags]               show registered agent CLI readiness
cloud-context [cmd]                    save, load, inspect, or clear cloud CLI contexts
agent-mcp [cmd]                        enable, disable, or inspect optional MCP servers
ssh-key-load [flags]                   cache an SSH key passphrase in ssh-agent memory
cloudflare-ssh [cmd]                   authenticate and connect via Cloudflare Access
```

**Explicit named binary takeover**: Supported only by implemented backends (`core` binaries and `nvim`) after backing up originals under `~/.local/state/dotfiles/binary-backups/` and smoke-testing the replacement (`DOTFILES_REPLACE_BINARIES=gh,eza ./scripts/install.sh --source "$PWD" --only core --yes`). Unsupported takeovers (`npm`/`uv`, Rust, legacy Java pointers, distro packages) preserve and warn for manual migration.

## Private Local Review

Opt-in diagnostics never run automatically during bootstrap or CI:

```bash
dot check-local --json
dot receipt create --output /tmp/receipt-a.json
dot receipt compare /tmp/receipt-a.json /tmp/receipt-b.json
dot capture --list
dot capture tmux --output /tmp/tmux-settings.patch
dot audit --installed
dot audit --installed --online --cache-output /tmp/advisories.json
dot audit --installed --advisories /tmp/advisories.json
```

Receipts use cached catalog observations (omitting paths/hostnames/credentials, retaining software versions — review before sharing). Capture exports only allowlisted literals without applying patches. Advisory snapshots expire after 7 UTC days (`--max-age-days` adjusts without enabling network access). Explicit output files enforce `0600` and refuse symlinks/overwrites. See [Local Review](local-review.md).

## Agent Workspace

The `agent` profile installs Claude Code, Codex (`standalone`), Antigravity CLI (`agy`, `standalone`), OpenCode, and OMP, plus Graphify and RTK (`rtk init` hooks remain manual). Runtime probes use a 3s timeout (+1s cleanup) cached per run and invalidated on identity change; ownership/digest checks are never cached.

```bash
dot workspace
dot workspace ~/Code/project
dot workspace . --backend tmux --agents codex,claude --restart-agents
dot workspace . --preset review --plan
dot-workspace . --name project-agents --print
```

Launchers use `tmux` (`Ctrl+S` prefix) and pinned `tmuxp` via `uvx` (`DOTFILES_TMUXP_VERSION` overrides). Session names include a canonical directory hash so same-named checkouts do not collide; missing optional agents leave usable shells. Shared `~/.config/agents/AGENTS.md` is symlinked into Codex, Claude, Antigravity, OpenCode, and OMP (project files override). This is a supervised launcher — keep at most one writing agent per worktree.

**Add-ons & MCP**: Profiles never auto-install skills, plugins, hooks, or MCP servers. Opt in explicitly:

```bash
dot agent-addons ponytail --agent all          # shared ~/.agents/skills require --agent all
dot agent-addons caveman --agent all
dot agent-addons graphify --agent all
dot agent-addons omp-ponytail-caveman --agent omp
dot agent-addons context-mode --agent codex    # register separately installed MCP server
agent-mcp status all
agent-mcp disable all --agent all
```

`agent-mcp` supports `codex`, `claude`, `agy`, `opencode`, and `omp` (atomic `0600` JSON writes refusing symlinks/redirects; restart active agent sessions to apply; Serena requires one project activation inside Antigravity). OMP add-ons snapshot the plugin tree/receipts under lock with scoped rollback; retired Pix Optimizer is not managed. `dot privacy` audits RTK, Claude, Antigravity (`enableTelemetry`), Codex analytics/OTEL, and global `DO_NOT_TRACK` controls without overwriting existing Codex configs. Legacy Gemini cleanup removes only ownership-verified installs.

### Workspace Presets

`agents.yaml` defines `workspace.presets.review` (`codex`, `claude`) and `implementation` (`codex`, `agy`, `opencode`, `omp`). `dot workspace . --preset review --plan` prints JSON desired agents and read-only observed drift without starting agents; `--preset` and `--agents` are mutually exclusive. Default preset session names include the preset name; explicitly named existing sessions attach without modifying layout or restarting agents.

## Preserved Local State

Ignored local overlays (never overwritten or uploaded):

```text
~/.config/dotfiles/local.zsh
~/.config/dotfiles/local.bash
~/.config/dotfiles/local.tmux.conf
~/.config/git/config.local
~/.ssh/config.local
```

Shell histories (`~/.zsh_history`, `~/.bash_history`), `.zcompdump*`, and local Zsh state are also ignored; WSL excludes native Kitty/Ghostty config.

## SSH and Cloudflare Access

Managed SSH config omits `IdentityFile` and provides `rpi4`, `t420`, `github.com`, and `gitlab.com`. Put private hosts, bastions, `ProxyJump`, and custom keys in `~/.ssh/config.local` (included first) and test with `ssh -G rpi4`. `ssh-agent.service` holds unlocked keys in memory without overwriting a working forwarded agent (`ssh-key-load [--lifetime 2h|--list|--clear]`).

```bash
cloudflare-ssh setup rpi4                      # enroll key + install pubkey through Access
cloudflare-ssh connect rpi4                    # explicit preflight + SSH
```

Plain `ssh`/`scp` on `rpi4`/`t420` run native Access login via [OpenSSH FD passing](https://man.openbsd.org/ssh_config#ProxyUseFdpass) before SSH's 15s handshake timer (`DOTFILES_ACCESS_LOGIN_TIMEOUT` 1–900s, default 5m; `ssh -o BatchMode=yes` and `scp -B` require an existing Access session). Enable [Automatic Cloudflared Authentication](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/non-http/cloudflared-authentication/automatic-cloudflared-authentication/) in Cloudflare Access to skip repeat approval prompts when an IdP session exists. `~/.cloudflared/` and multiplexing sockets stay local; multiplexing reuses sessions for 10 minutes.

HTTPS Git auth uses GitHub CLI for `github.com` and `gist.github.com` (`gh auth login` / `gh auth switch`) and `git-credential-dotfiles` (Windows GCM on WSL when available, otherwise managed Linux GCM) for other hosts.

## Pinned vulnerability check

Run `./scripts/ci/docker-suite.sh advisories` to reproduce the required CI check.
It sends mapped package coordinates and exact repository versions to OSV.
It reads no provider inventory, needs no GitHub token and performs no release
discovery. Review the coverage summary and the individual unmapped entries.
A successful run covers only the queried pins. Unscored advisories and findings
below High remain visible for review.

The check blocks any unresolved High or Critical finding, including a newly
published advisory for an unchanged pin. Failed or incomplete queries, missing
CVSS support and invalid exceptions also fail CI. Transient request failures get
two retries. Re-run a failed lookup once OSV is available. For a blocked pin,
review the fix in [#34](https://github.com/Idanbot/.dotfiles/issues/34), update
it through the [verified updater](#versions-and-supply-chain) and run the check again.

If a fix has to wait, include a reviewed entry in the JSON array in
[`scripts/ci/advisory-exceptions.json`](../scripts/ci/advisory-exceptions.json).
Copy the exact `tool`, `version` and primary `advisory` ID from the blocked row.
Set `severity` to `high` or `critical` and document the exposure and mitigation in
`reason`. Set `expires` to a date in the next 30 days using `YYYY-MM-DD`. The
exception expires at 00:00 UTC on that date. Changing the pin or escalating
the severity requires fresh review. Remove the entry when the fix lands.
The daily and weekly audit reports still show excepted findings.

## Secrets Boundary

SOPS is installed as a utility, but no SOPS/age encryption or identities are configured. Keep SSH/GPG private keys, Git/GCM credentials, cloud credentials/kubeconfigs, `.env`/API tokens, AI session dirs, and any future age keys outside this repo. Future encrypted recovery belongs in a separate opt-in second phase. See [Security Model](security-model.md).

## Versions and Supply Chain

Manifests: `packages.yaml` (pins), `packages.meta.yaml` (source/owner/integrity), `packages.lock` (hashes + audit snapshot), `.chezmoiexternal.yaml` (immutable archive hashes), and `docs/tool-inventory.md`.

- **Download cache & integrity**: Checksummed payloads cache under `~/.cache/dotfiles/downloads` with per-object `flock` and digest revalidation on every read (`DOTFILES_DOWNLOAD_CACHE=0` bypasses; `DOTFILES_DOWNLOAD_CACHE_DIR` relocates; `dot cache status|prune`). Checksum manifests and AWS ZIP+PGP signatures cache under `downloads/verification` and are **reverified on every use**. Required Codex/Antigravity installer scripts are verified before config apply (unless preserved) and re-verified before execution.
- **Externals & download fallback**: Chezmoi externals retry transient HTTP errors up to 4 times (`DOTFILES_CHEZMOI_ATTEMPTS`, `DOTFILES_CHEZMOI_RETRY_DELAY`). Failed GitHub browser asset URLs retry via the public asset API without weakening checksum checks.
- **Audits & monthly automation**:
  - `Version Audit` (weekly Monday + manual) refreshes [Issue #34](https://github.com/Idanbot/.dotfiles/issues/34) with versions, checksums, and OSV CVEs; failed stages emit an explicit incomplete report. Preview locally: `scripts/ci/maintenance-audit.sh weekly /tmp/dotfiles-audit.md --no-publish`.
  - `Pinned Version CVE Audit` runs Tue–Sun against OSV (explicit unmapped gaps, scoped to queried package/repo, CVSS-scored, excludes yanked PyPI releases) and uploads workflow artifacts without failing bootstrap or touching #34.
  - `Grouped Tool Upgrades` (monthly 1st) updates `automation/grouped-tool-upgrades`, runs a heavy install canary, and opens one review PR (never auto-merges; Dependabot groups Actions PRs monthly).

```bash
/usr/bin/python3 scripts/install-policy.py recommendations
./scripts/update-packages.sh --check
./scripts/update-packages.sh --apply-all                          # excludes install_script unless --include-mutable-scripts
./scripts/update-packages.sh --apply core.eza@0.23.5
gh workflow run version-audit.yml
gh workflow run grouped-upgrades.yml
./scripts/generate-package-lock.sh && ./scripts/generate-tool-inventory.sh && ./scripts/generate-keybinding-docs.sh
```

## Kitty

Kitty installs from its official checksum-pinned Linux release archive (`update-kitty --check|--apply`, or `./scripts/install-kitty.sh` for the already-pinned release) and shows daily non-intrusive update notices. Desktop launchers and theme files publish atomically under lock while preserving unowned/modified/symlinked destinations.

| Action | Key |
| --- | --- |
| New tab in current directory / close tab | `Ctrl+Shift+T` / `Ctrl+Shift+Q` |
| Next / previous tab | `Ctrl+Shift+Right` / `Ctrl+Shift+Left` |
| Move tab forward / backward | `Ctrl+Shift+.` / `Ctrl+Shift+,` |
| Select tab / jump to tab 1–9 | `Ctrl+Shift+Space` / `Ctrl+Alt+1`..`9` |

## Kubernetes Resource Picker

`kfzf` is a read-only cross-resource describe picker with fzf-tab completion (`kfzf`, `kfzf api -n default`, `kfzf -t pods,deployments`, `kfzf --context CTX`, `kfzf --refresh`, `kfzf default/pods/NAME`; cluster-scoped namespace is `_`).

Caches live in `${XDG_CACHE_HOME:-~/.cache}/dotfiles/kfzf` keyed by kubeconfig identity/context/type/namespace (names/timestamps/errors only, never secrets; deployments expire after 31d, pods/others after 1d, contexts/namespaces never; NotFound invalidates cache while auth errors surface visibly). Never warms at shell startup or prints cluster events in previews.

## Cloud Contexts

Starship displays active Kubernetes context/namespace (`..` truncates contexts >28 chars), AWS profile/account ID, GCP project, and Azure subscription; displayed segments reflect selected config, not live auth.

```bash
cloud-context                          # show current contexts
cloud-context --save work              # save identifiers (0600 under ~/.config/dotfiles/cloud-contexts/)
cloud-context --load work              # preflight local config, then switch natively
cloud-context --select gcloud|aws|azure # fzf selector (prioritizes 5 most recent)
cloud-context --recent                 # fzf-load one of 5 pre-clear snapshots (.recent-profiles/)
cloud-context --clear [kubectl|gcloud|aws] # clear selections (Azure requires manual `az account clear`)
cloud-context --test [provider|all] [--yes]
cloud-context --test-clear [provider]
cloud-context prompt aws --refresh     # bypass 30s AWS account cache after SSO/role switch
```

`--load` preflights local targets before changing any provider, stops on first failure, and attempts native rollback (retaining an identifier-only recovery snapshot on incomplete rollback). Test mode isolates `KUBECONFIG`, `CLOUDSDK_CONFIG`, AWS env/files, and `AZURE_CONFIG_DIR` under `~/.local/state/dotfiles/cloud-context-test/` per shell session without touching real credentials.

## Verification

| Tier | Trigger | Coverage |
| --- | --- | --- |
| Push/PR CI | Every change | OSV check for pinned tools, Arch CLI preservation, security/static scans, 2 native behavior shards, WSL behavior smoke, selectors, release smoke, Ubuntu 26.04 base + recovery E2E, workspace E2E |
| Extended/heavy Docker E2E | Weekly, manual (`run_heavy_e2e=true`), or grouped-upgrade canary | Two-pass WSL base (24.04/26.04), `failure-resume`, `developer`, `agent`, `cloud`, full WSL, two-pass full native (24.04 & 26.04), rolling perf history |
| Native ARM64 smoke | Monthly (`8th`) or manual (`ubuntu-24.04-arm`) | Cold Ubuntu 26.04 base + live release binary execution (`chezmoi`, `gh`, `eza`, `sops`, `starship`) |
| Native Ubuntu VM | Monthly (`15th`) or manual | Ephemeral Ubuntu 24.04 VM + cold Ubuntu 26.04 container: two passes, backup restore, reapply, login shell, Kitty desktop, fontconfig, `ssh-agent.service` |
| Real WSL2 | Manual, private Windows runner | Disposable imported WSL2 distro using `WSL_E2E_ROOTFS` |

`tests/suites.json` accounts for every test entrypoint (`scripts/ci/run-tests.py` enforces completeness). Default-branch validator images cache by OS/arch/Dockerfile/requirements/ISO week (delete `validators-v1-...` under **Actions > Caches** to force an early rebuild). CI Outcome Classification inspects job-scoped check annotations without altering original workflow conclusions, clearing stale diagnostics when a commit later succeeds.

```bash
# Fast offline Docker suites (never run tests on the host)
./scripts/ci/docker-suite.sh static            # ShellCheck, shfmt, yamllint, ruff, templates, contracts, docs
./scripts/ci/docker-suite.sh workflow-security # actionlint, zizmor --pedantic
./scripts/ci/docker-suite.sh behavior          # unit/fixture contracts + seeded-upgrade migration E2E
./scripts/ci/docker-suite.sh upgrades          # release policy, metadata, updater rollback suites
./scripts/ci/docker-suite.sh workspace         # synthetic agent tmuxp workspace E2E

# Live OSV, release and Arch checks in disposable containers
./scripts/ci/docker-suite.sh advisories
./scripts/ci/docker-suite.sh release
./scripts/ci/omarchy.sh

# Live E2E wrappers (logs + convergence reports retained under artifacts/)
./scripts/ci/e2e.sh base-native
./scripts/ci/e2e.sh full-native-resolute
./scripts/e2e-shell.sh --profile full --ubuntu 26.04 --passes 2
```

Inside `e2e-shell.sh`, `DOTFILES_E2E_STATUS=0` indicates acceptance passed; exit the shell to delete the container. Docker cannot validate GUI, physical devices, or real Windows/WSL2 interop. `behavior` also includes `tests/e2e/test-seeded-upgrade.sh` (synthetic older Neovim/GCM migration, lock recovery, legacy fzf migration, and preserved shell overlays across two passes).

## Repository Map

```text
.chezmoiscripts/       explicit section implementations
.github/e2e/           Docker profile harness
.github/actions/       shared E2E execution, caching, and artifact collection
.github/workflows/     CI, maintenance, native VM, ARM64 smoke, and real WSL workflows
dot_* / private_dot_*  chezmoi-managed configuration templates
profiles/              machine profile definitions
scripts/               orchestrator, recovery, doctor, update helpers
scripts/lib/           internal helpers behind the stable lib.sh interface
scripts/dotfiles/      validated metadata and shared release policies
scripts/ci/            Docker suites, contracts, results, and shared audit reporting
tests/                 contracts, units, fixtures, and E2E drivers
agents.yaml            agent command registry
packages*.yaml         version and ownership manifests
```

## Authoritative Documentation

Accepted ADRs and the current implementation are authoritative. New architectural changes should extend or supersede an ADR.

- [Architecture](architecture.md) · [Reliability](reliability.md) · [Security Model](security-model.md) · [Implemented Improvements](improvements-2026.md)
- [ADRs](adr/README.md) · [Shared Policy and CI Suites](adr/0009-shared-policy-and-ci-suites.md)
- [Tool Inventory](tool-inventory.md) · [Keybindings](keybindings.md) · [Local Review](local-review.md)

## License

GNU General Public License v3.0 — see [LICENSE](../LICENSE). Personal configuration repository: review every setting before applying it to another account or machine.
