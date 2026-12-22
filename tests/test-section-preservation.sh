#!/usr/bin/env bash
# Execute installer call sites, not just ownership predicates, with offline tools.
set -euo pipefail
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
export DOTFILES_SOURCE_DIR="$ROOT"
for tool in kubectl graphify yt-dlp git-credential-manager; do
  case "$tool" in
    kubectl) section=05-install-containers-cloud start=KUBECTL_VERSION= end=HELM_VERSION= ;;
    graphify) section=08-install-ai-tools start=GRAPHIFY_VERSION= end=RTK_VERSION= ;;
    yt-dlp) section=09-install-media-tools start=YTDLP_VERSION= end=require_sudo ;;
    git-credential-manager) section=12-configure-system start=GCM_VERSION= end='if is_native' ;;
  esac
  awk -v start="$start" -v end="$end" '
    index($0, start) == 1 { block = 1 }
    index($0, end) == 1 { exit }
    block
  ' "$ROOT/.chezmoiscripts/run_once_$section.sh.tmpl" >"$temporary/$tool.sh"
  for scenario in external modified unverifiable managed-unverifiable distro; do
    [[ "$scenario" != distro || "$tool" == git-credential-manager ]] || continue
    (
      export HOME="$temporary/$tool-$scenario" DOTFILES_SECTION=test
      export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_VERSION_PLAN="$HOME/versions.json"
      mkdir -p "$HOME/.local/bin" "$HOME/external/bin"
      printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
      source "$ROOT/scripts/lib.sh"
      RELEASE_ARCH="$(get_arch)"
      export RELEASE_ARCH
      [[ ! -f "$ROOT/scripts/install-uv-tool.sh" ]] || source "$ROOT/scripts/install-uv-tool.sh"
      target="$HOME/external/bin/$tool"
      if [[ "$scenario" == modified || "$scenario" == managed-unverifiable ]]; then
        target="$HOME/.local/bin/$tool"
      fi
      printf '#!/bin/sh\necho 0.0.1\n' >"$target"
      chmod +x "$target"
      if [[ "$scenario" == modified || "$scenario" == managed-unverifiable ]]; then
        record_install "$tool" 0.0.1 fixture "$target"
      fi
      if [[ "$scenario" == modified ]]; then
        printf '# locally modified\n' >>"$target"
      elif [[ "$scenario" == unverifiable || "$scenario" == managed-unverifiable ]]; then
        printf '#!/bin/sh\nexit 37\n' >"$target"
        # Keep the managed unknown-version binary owned, unlike the modified case.
        if [[ "$scenario" == managed-unverifiable ]]; then
          record_install "$tool" unknown fixture "$target"
        fi
      fi
      export PATH="$HOME/.local/bin:$HOME/external/bin:$PATH"
      if [[ "$scenario" == distro ]]; then
        export DOTFILES_REPLACE_BINARIES=git-credential-manager
        printf '#!/bin/sh\n[ "$1" = -S ] || exit 1\nprintf "gcm: %%s\\n" "$2"\n' >"$HOME/external/bin/dpkg-query"
        chmod +x "$HOME/external/bin/dpkg-query"
        /usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight --source "$ROOT" \
          --sections system --reviewed-baseline --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight.log"
        grep -Fq 'distro: preserve distro package' "$HOME/preflight.log"
        jq -e '.tools["system.git_credential_manager"].decision |
          .backend == "dpkg" and .operation == "preserve" and .evidence.ownership == "distro"' \
          "$DOTFILES_VERSION_PLAN" >/dev/null
      fi
      sudo() {
        printf 'unexpected privileged mutation: %s\n' "$*" >&2
        return 99
      }
      download_verified() {
        printf 'unexpected download for %s/%s\n' "$tool" "$scenario" >&2
        return 99
      }
      install_managed_binary() {
        printf 'unexpected binary replacement\n' >&2
        return 99
      }
      uv() {
        case "$*" in
          'tool dir')
            printf '%s\n' "$HOME/.local/share/uv/tools"
            return
            ;;
          'tool dir --bin')
            printf '%s\n' "$HOME/.local/bin"
            return
            ;;
        esac
        printf 'unexpected uv mutation: %s\n' "$*" >&2
        return 99
      }
      before="$(managed_target_digest "$target")"
      ledger_before="$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")"
      if [[ "$scenario" == distro ]]; then
        source "$temporary/$tool.sh" >"$HOME/section.log"
        grep -Fq 'Preserving git-credential-manager: preserve distro package' "$HOME/section.log"
      else
        source "$temporary/$tool.sh"
      fi
      source "$temporary/$tool.sh"
      [[ "$(managed_target_digest "$target")" == "$before" ]]
      [[ "$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")" == "$ledger_before" ]]
      [[ "$(command -v "$tool")" == "$target" ]]
      [[ "$target" == "$HOME/.local/bin/$tool" || ! -e "$HOME/.local/bin/$tool" ]]
    )
  done
done

# A previously approved GCM update must stop if the executable changes while downloading.
(
  export HOME="$temporary/gcm-drift"
  export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_VERSION_PLAN="$HOME/versions.json"
  export PATH="$HOME/.local/bin:$PATH"
  source "$ROOT/scripts/lib.sh"
  mkdir -p "$HOME/.local/bin"
  target="$HOME/.local/bin/git-credential-manager"
  printf '#!/bin/sh\necho 2.8.0\n' >"$target"
  chmod +x "$target"
  record_install git-credential-manager 2.8.0 fixture "$target"
  /usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight --source "$ROOT" \
    --sections system --reviewed-baseline --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight.log"
  jq -e '.tools["system.git_credential_manager"].decision.operation == "update"' "$DOTFILES_VERSION_PLAN" >/dev/null
  download_verified() {
    printf '# changed during download\n' >>"$target"
    touch "$2"
  }
  sudo() {
    printf 'unexpected privileged mutation: %s\n' "$*" >&2
    return 99
  }
  ledger_before="$(sha256sum "$DOTFILES_STATE_DIR/installed.tsv")"
  source "$temporary/git-credential-manager.sh" >"$HOME/section.log"
  grep -Fq 'upgrade skipped' "$HOME/section.log"
  grep -Fxq '# changed during download' "$target"
  [[ "$(sha256sum "$DOTFILES_STATE_DIR/installed.tsv")" == "$ledger_before" ]]
)

# The shared decision can veto mutation even when live ownership allows it.
for decision_binary in git-credential-manager nvim; do
  (
    export HOME="$temporary/decision-$decision_binary" DOTFILES_STATE_DIR="$temporary/decision-$decision_binary-state"
    export DOTFILES_VERSION_PLAN="$temporary/decision-$decision_binary.json"
    mkdir -p "$HOME/.local/bin"
    export PATH="$HOME/.local/bin:$PATH"
    source "$ROOT/scripts/lib.sh"
    printf '#!/bin/sh\necho 0.0.1\n' >"$HOME/.local/bin/$decision_binary"
    chmod +x "$HOME/.local/bin/$decision_binary"
    record_install "$decision_binary" 0.0.1 fixture "$HOME/.local/bin/$decision_binary"
    id=editor.neovim
    [[ "$decision_binary" != git-credential-manager ]] || id=system.git_credential_manager
    jq -n --arg id "$id" --arg path "$HOME/.local/bin/$decision_binary" \
      '{schema:1,tools:{($id):{decision:{schema:1,operation:"preserve",target:"99.0.0",evidence:{path:$path}}}}}' >"$DOTFILES_VERSION_PLAN"
    before="$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")"
    runtime_is_current "$decision_binary" 99.0.0 0.0.1
    # Stale target/path inputs also fail closed rather than broadening approval.
    runtime_is_current "$decision_binary" 100.0.0 0.0.1
    jq --arg id "$id" '.tools[$id].decision.evidence.path = "/changed/fixture"' \
      "$DOTFILES_VERSION_PLAN" >"$DOTFILES_VERSION_PLAN.tmp"
    mv "$DOTFILES_VERSION_PLAN.tmp" "$DOTFILES_VERSION_PLAN"
    runtime_is_current "$decision_binary" 99.0.0 0.0.1
    [[ "$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")" == "$before" ]]
  )
done

# A command introduced after the initial decision must not be shadowed at commit.
(
  export HOME="$temporary/kubectl-race" DOTFILES_STATE_DIR="$temporary/kubectl-race-state"
  export DOTFILES_VERSION_PLAN="$temporary/kubectl-race-versions.json"
  printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
  mkdir -p "$HOME/.local/bin" "$HOME/external/bin"
  source "$ROOT/scripts/lib.sh"
  export PATH="$HOME/.local/bin:$HOME/external/bin:$PATH"
  RELEASE_ARCH="$(get_arch)"
  export RELEASE_ARCH
  download_verified() {
    printf '#!/bin/sh\necho 0.0.1\n' >"$HOME/external/bin/kubectl"
    chmod +x "$HOME/external/bin/kubectl"
    cp "$HOME/external/bin/kubectl" "$2"
  }
  install_managed_binary() {
    printf 'kubectl shadowed a late external command\n' >&2
    return 99
  }
  source "$temporary/kubectl.sh"
  [[ "$(command -v kubectl)" == "$HOME/external/bin/kubectl" ]]
  [[ ! -e "$HOME/.local/bin/kubectl" && ! -e "$DOTFILES_STATE_DIR/installed.tsv" ]]
)

# Schema-1 decisions must govern every backend, not only GCM and Neovim.
(
  export HOME="$temporary/all-backends" DOTFILES_STATE_DIR="$temporary/all-backends-state"
  export DOTFILES_VERSION_PLAN="$temporary/all-backends-plan.json"
  mkdir -p "$HOME/.local/bin" "$HOME/.cargo/bin" "$HOME/.local/kitty.app/bin" "$HOME/.fzf/bin"
  export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.fzf/bin:$PATH"
  source "$ROOT/scripts/lib.sh"
  source "$ROOT/scripts/install-uv-tool.sh"

  for cmd in kubectl go node rustc cargo rmpc cloudflared aws eza gh sops bun claude graphify az kitty fzf; do
    case "$cmd" in
      kitty) target_path="$HOME/.local/kitty.app/bin/kitty" ;;
      fzf) target_path="$HOME/.fzf/bin/fzf" ;;
      *) target_path="$HOME/.local/bin/$cmd" ;;
    esac
    printf '#!/bin/sh\necho 0.0.1\n' >"$target_path"
    chmod +x "$target_path"
  done
  ln -s "$HOME/.local/kitty.app/bin/kitty" "$HOME/.local/bin/kitty"

  build_plan() {
    local op="$1" entry_target="$2" decision_target="$3" path_override="${4:-}"
    /usr/bin/python3 - "$DOTFILES_VERSION_PLAN" "$HOME" "$op" "$entry_target" "$decision_target" "$path_override" <<'PY'
import json
import os
from pathlib import Path
import sys
import tempfile

out, home, op, entry_target, decision_target, override = sys.argv[1:]
mapping = {
    "cloud.kubectl": f"{home}/.local/bin/kubectl",
    "languages.go": f"{home}/.local/bin/go",
    "languages.node": f"{home}/.local/bin/node",
    "languages.rust": f"{home}/.local/bin/rustc",
    "media.rmpc": f"{home}/.local/bin/rmpc",
    "cloud.cloudflared": f"{home}/.local/bin/cloudflared",
    "cloud.aws_cli": f"{home}/.local/bin/aws",
    "core.eza": f"{home}/.local/bin/eza",
    "core.github_cli": f"{home}/.local/bin/gh",
    "core.sops": f"{home}/.local/bin/sops",
    "ai_tools.bun": f"{home}/.local/bin/bun",
    "ai_tools.claude_cli": f"{home}/.local/bin/claude",
    "ai_tools.graphify": f"{home}/.local/bin/graphify",
    "cloud.azure_cli": f"{home}/.local/bin/az",
    "terminal.kitty": f"{home}/.local/bin/kitty",
    "core.fzf": f"{home}/.fzf/bin/fzf",
}
tools = {}
for ident, path in mapping.items():
    tools[ident] = {
        "target": entry_target,
        "decision": {
            "schema": 1,
            "operation": op,
            "target": decision_target,
            "reason": f"fixture {op} policy",
            "evidence": {"path": override or path},
        },
    }
out_path = Path(out)
fd, tmp = tempfile.mkstemp(dir=out_path.parent)
with os.fdopen(fd, "w") as handle:
    json.dump({"schema": 1, "tools": tools}, handle)
os.replace(tmp, out_path)
PY
  }

  download_verified() {
    printf 'unexpected download_verified: %s\n' "$*" >&2
    return 99
  }
  npm() {
    printf 'unexpected npm call: %s\n' "$*" >&2
    return 99
  }
  run_manager() {
    printf 'unexpected run_manager call: %s\n' "$*" >&2
    return 99
  }
  uv() {
    case "$*" in
      'tool dir')
        printf '%s\n' "$HOME/.local/share/uv/tools"
        return
        ;;
      'tool dir --bin')
        printf '%s\n' "$HOME/.local/bin"
        return
        ;;
    esac
    printf 'unexpected uv call: %s\n' "$*" >&2
    return 99
  }
  apt-cache() {
    printf 'unexpected apt-cache call: %s\n' "$*" >&2
    return 99
  }
  sudo() {
    printf 'unexpected sudo call: %s\n' "$*" >&2
    return 99
  }

  awk '/^# fzf source/ { block=1 } /^apt_install fd-find/ { exit } block' \
    "$ROOT/.chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl" >"$temporary/fzf.sh"
  awk '/^RUST_CHANNEL=/ { block=1 } /^NODE_VERSION=/ { exit } block' \
    "$ROOT/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/rust.sh"
  rust_mutation_blocker() {
    printf 'unexpected rust_mutation_blocker after decision veto\n' >&2
    return 99
  }

  for scenario in preserve noop stale-target stale-path; do
    op="preserve"
    entry_target="99.0.0"
    decision_target="99.0.0"
    override=""
    expected_msg="fixture preserve policy"
    case "$scenario" in
      preserve)
        op="preserve"
        expected_msg="fixture preserve policy"
        ;;
      noop)
        op="noop"
        expected_msg="run-plan no-op"
        ;;
      stale-target)
        op="update"
        decision_target="98.0.0"
        expected_msg="run-plan inputs changed"
        ;;
      stale-path)
        op="update"
        override="/changed/fixture/bin"
        expected_msg="run-plan inputs changed"
        ;;
    esac
    build_plan "$op" "$entry_target" "$decision_target" "$override"

    for runtime in kubectl go node rmpc cloudflared aws; do
      runtime_is_current "$runtime" 99.0.0 0.0.1 >"$temporary/$scenario-$runtime.log" 2>&1
    done
    install_github_archive eza eza-community/eza v99.0.0 asset ./eza fixture 'echo 0.0.1' >"$temporary/$scenario-eza.log" 2>&1
    install_github_archive gh cli/cli v99.0.0 asset gh fixture 'echo 0.0.1' >"$temporary/$scenario-gh.log" 2>&1
    install_github_binary sops getsops/sops v99.0.0 asset sops fixture 'echo 0.0.1' >"$temporary/$scenario-sops.log" 2>&1
    install_github_archive bun oven-sh/bun bun-v99.0.0 asset bun fixture 'echo 0.0.1' >"$temporary/$scenario-bun.log" 2>&1
    npm_install_global '@anthropic-ai/claude-code' 99.0.0 claude >"$temporary/$scenario-claude.log" 2>&1
    install_uv_tool graphify graphifyy 99.0.0 >"$temporary/$scenario-graphify.log" 2>&1
    install_policy_apt az azure-cli cloud.azure_cli 0.0.1 >"$temporary/$scenario-az.log" 2>&1
    source "$temporary/fzf.sh" >"$temporary/$scenario-fzf.log" 2>&1
    source "$temporary/rust.sh" >"$temporary/$scenario-rust.log" 2>&1
    DOTFILES_SOURCE_DIR="$ROOT" bash "$ROOT/scripts/install-kitty.sh" >"$temporary/$scenario-kitty.log" 2>&1

    for tool in kubectl go node rmpc cloudflared aws eza gh sops bun claude graphify az fzf rust kitty; do
      grep -Fq "$expected_msg" "$temporary/$scenario-$tool.log" || {
        printf 'Missing %s in %s-%s.log:\n' "$expected_msg" "$scenario" "$tool" >&2
        cat "$temporary/$scenario-$tool.log" >&2
        exit 1
      }
    done
  done
)

# A dpkg-installed GCM self-upgrades cleanly on subsequent runs without being misclassified as unowned distro.
(
  export HOME="$temporary/gcm-self-upgrade" DOTFILES_SECTION=system
  export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_VERSION_PLAN="$HOME/versions.json"
  mkdir -p "$HOME/external/bin"
  export PATH="$HOME/external/bin:$PATH"
  source "$ROOT/scripts/lib.sh"
  GCM_TARGET_VERSION="$(package_version system git_credential_manager)"
  export GCM_TARGET_VERSION HOME
  printf '#!/bin/sh\necho gcm\n' >"$HOME/external/bin/dpkg-deb"
  printf '#!/bin/sh\n[ "$1" = -S ] || exit 1\nprintf "gcm: %%s\\n" "$2"\n' >"$HOME/external/bin/dpkg-query"
  chmod +x "$HOME/external/bin/dpkg-deb" "$HOME/external/bin/dpkg-query"
  sudo() {
    printf '%s\n' "$*" >>"$HOME/dpkg-calls"
    if [[ "$1 $2" == 'dpkg -i' ]]; then
      printf '#!/bin/sh\necho "%s"\n' "$GCM_TARGET_VERSION" >"$HOME/external/bin/git-credential-manager"
      chmod +x "$HOME/external/bin/git-credential-manager"
    fi
  }
  download_verified() {
    printf 'deb-fixture\n' >"$2"
  }
  : >"$HOME/dpkg-calls"
  printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
  source "$temporary/git-credential-manager.sh" >"$HOME/pass1.log"
  [[ "$(wc -l <"$HOME/dpkg-calls")" == 1 ]]
  target_is_owned "$HOME/external/bin/git-credential-manager"
  grep -Fq $'\tdpkg:gcm\t'"$HOME/external/bin/git-credential-manager" "$DOTFILES_STATE_DIR/installed.tsv"

  # Simulate an older owned GCM install and confirm preflight + section self-upgrade it.
  printf '#!/bin/sh\necho 1.0.0\n' >"$HOME/external/bin/git-credential-manager"
  chmod +x "$HOME/external/bin/git-credential-manager"
  record_install git-credential-manager 1.0.0 dpkg:gcm "$HOME/external/bin/git-credential-manager"
  /usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight --source "$ROOT" \
    --sections system --reviewed-baseline --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight-upgrade.log"
  jq -e '.tools["system.git_credential_manager"].decision |
    .backend == "dpkg" and .operation == "update" and .evidence.ownership == "verified-dotfiles"' \
    "$DOTFILES_VERSION_PLAN" >/dev/null
  source "$temporary/git-credential-manager.sh" >"$HOME/pass2.log"
  [[ "$(wc -l <"$HOME/dpkg-calls")" == 2 ]]
  [[ "$("$HOME/external/bin/git-credential-manager")" == "$GCM_TARGET_VERSION" ]]
  target_is_owned "$HOME/external/bin/git-credential-manager"

  /usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight --source "$ROOT" \
    --sections system --reviewed-baseline --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight-noop.log"
  jq -e '.tools["system.git_credential_manager"].decision.operation == "noop"' \
    "$DOTFILES_VERSION_PLAN" >/dev/null
  source "$temporary/git-credential-manager.sh" >"$HOME/pass3.log"
  [[ "$(wc -l <"$HOME/dpkg-calls")" == 2 ]]
)

# cloudflared dpkg install handles apt-get -f fallback, post-install verification, and drift protection.
awk '/^CLOUDFLARED_VERSION=/ { block = 1 } /^STERN_VERSION=/ { exit } block' \
  "$ROOT/.chezmoiscripts/run_once_05-install-containers-cloud.sh.tmpl" >"$temporary/cloudflared.sh"
(
  export HOME="$temporary/cloudflared-dpkg" DOTFILES_SECTION=cloud
  export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_VERSION_PLAN="$HOME/versions.json"
  mkdir -p "$HOME/external/bin"
  export PATH="$HOME/external/bin:$PATH"
  source "$ROOT/scripts/lib.sh"
  ARCH="$(get_arch)"
  export ARCH
  CF_TARGET_VERSION="$(package_version cloud cloudflared)"
  export CF_TARGET_VERSION
  printf '#!/bin/sh\necho cloudflared\n' >"$HOME/external/bin/dpkg-deb"
  printf '#!/bin/sh\n[ "$1" = -S ] || exit 1\nprintf "cloudflared: %%s\\n" "$2"\n' >"$HOME/external/bin/dpkg-query"
  chmod +x "$HOME/external/bin/dpkg-deb" "$HOME/external/bin/dpkg-query"
  sudo() {
    printf 'sudo:%s\n' "$*" >>"$HOME/cf-calls"
    if [[ "$1 $2" == 'dpkg -i' ]]; then
      return 1
    fi
  }
  apt_env() {
    printf 'apt:%s\n' "$*" >>"$HOME/cf-calls"
    printf '#!/bin/sh\necho "cloudflared version %s (built 2026-01-01)"\n' "$CF_TARGET_VERSION" \
      >"$HOME/external/bin/cloudflared"
    chmod +x "$HOME/external/bin/cloudflared"
  }
  download_verified() { printf 'deb\n' >"$2"; }
  : >"$HOME/cf-calls"
  printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
  source "$temporary/cloudflared.sh" >"$HOME/cf-install.log"
  grep -Fq 'apt:apt-get -f -y install' "$HOME/cf-calls"
  target_is_owned "$HOME/external/bin/cloudflared"
  grep -Fq $'\tdpkg:cloudflared\t'"$HOME/external/bin/cloudflared" "$DOTFILES_STATE_DIR/installed.tsv"

  # Failing post-install version verification must abort without writing a receipt.
  rm -f "$HOME/external/bin/cloudflared"
  forget_install cloudflared "$HOME/external/bin/cloudflared"
  apt_env() {
    printf '#!/bin/sh\necho "cloudflared version 0.0.1"\n' >"$HOME/external/bin/cloudflared"
    chmod +x "$HOME/external/bin/cloudflared"
  }
  if (source "$temporary/cloudflared.sh" >"$HOME/cf-bad.log" 2>&1); then
    printf 'cloudflared accepted below-target dpkg installation\n' >&2
    exit 1
  fi
  ! grep -q '^cloudflared' "$DOTFILES_STATE_DIR/installed.tsv"
)

# run_once_07 must refuse unowned, locally modified, or redirected $NVIM_ROOT without probing or linking.
awk '/^NVIM_VERSION=/ { block = 1 } /^print_summary/ { exit } block' \
  "$ROOT/.chezmoiscripts/run_once_07-install-neovim.sh.tmpl" >"$temporary/nvim-root-check.sh"
for nvim_case in unowned modified symlink; do
  (
    export HOME="$temporary/nvim-case-$nvim_case"
    export DOTFILES_STATE_DIR="$HOME/state"
    mkdir -p "$HOME/.local/bin" "$HOME/other"
    source "$ROOT/scripts/lib.sh"
    NVIM_TARGET_VERSION="$(package_version editor neovim 0.12.4)"
    root_dir="$HOME/.local/share/dotfiles/tools/neovim/$NVIM_TARGET_VERSION"
    if [[ "$nvim_case" == symlink ]]; then
      mkdir -p "$(dirname "$root_dir")"
      ln -s "$HOME/other" "$root_dir"
    else
      mkdir -p "$root_dir/bin"
      printf '#!/bin/sh\necho "NVIM v%s"\n' "$NVIM_TARGET_VERSION" >"$root_dir/bin/nvim"
      chmod +x "$root_dir/bin/nvim"
      if [[ "$nvim_case" == modified ]]; then
        record_install nvim "$NVIM_TARGET_VERSION" github:neovim/neovim "$root_dir"
        printf '# user edit\n' >>"$root_dir/bin/nvim"
      fi
    fi
    observe_version() { return 1; }
    bounded_probe() {
      printf 'unexpected-probe\n' >>"$HOME/probe-calls"
      return 0
    }
    download_verified() {
      printf 'unexpected-download\n' >&2
      return 99
    }
    managed_link() {
      printf 'unexpected-link\n' >&2
      return 99
    }
    if (source "$temporary/nvim-root-check.sh" >"$HOME/nvim.log" 2>&1); then
      printf 'run_once_07 accepted %s NVIM_ROOT\n' "$nvim_case" >&2
      exit 1
    fi
    [[ ! -e "$HOME/probe-calls" ]]
    [[ ! -e "$HOME/.local/bin/nvim" ]]
  )
done

# Preflight under minimal caller PATH=/usr/bin:/bin must warn about ~/.local/bin
# while still resolving fallback runtime paths identically to scripts/lib.sh so
# schema-1 decisions do not falsely fail with preserve-stale.
(
  export HOME="$temporary/minimal-path-home"
  export DOTFILES_STATE_DIR="$HOME/state"
  export DOTFILES_VERSION_PLAN="$HOME/versions.json"
  export DOTFILES_NPM_PREFIX="$HOME/.local/share/npm"
  mkdir -p "$HOME/.local/bin" "$HOME/.cargo/bin" "$DOTFILES_NPM_PREFIX/bin"
  printf '#!/bin/sh\necho "uv 0.0.1"\n' >"$HOME/.local/bin/uv"
  printf '#!/bin/sh\necho "rustc 1.0.0"\n' >"$HOME/.cargo/bin/rustc"
  printf '#!/bin/sh\necho "Version 1.0.0"\n' >"$DOTFILES_NPM_PREFIX/bin/tsc"
  chmod +x "$HOME/.local/bin/uv" "$HOME/.cargo/bin/rustc" "$DOTFILES_NPM_PREFIX/bin/tsc"
  PATH=/usr/bin:/bin /usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight \
    --source "$ROOT" --sections languages --reviewed-baseline \
    --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight.log"
  # shellcheck disable=SC2088
  grep -Fq '~/.local/bin is absent from PATH' "$HOME/preflight.log"
  jq -e --arg uv "$HOME/.local/bin/uv" --arg rustc "$HOME/.cargo/bin/rustc" --arg tsc "$DOTFILES_NPM_PREFIX/bin/tsc" '
    .tools["languages.uv"].decision.evidence.path == $uv and
    .tools["languages.rust"].decision.evidence.path == $rustc and
    .tools["languages.typescript"].decision.evidence.path == $tsc
  ' "$DOTFILES_VERSION_PLAN" >/dev/null
  PATH=/usr/bin:/bin bash -c '
    set -euo pipefail
    source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"
    for pair in "uv:languages.uv" "rustc:languages.rust" "tsc:languages.typescript"; do
      bin="${pair%%:*}"
      id="${pair#*:}"
      target="$(jq -r --arg id "$id" ".tools[\$id].decision.target" "$DOTFILES_VERSION_PLAN")"
      active="$(command -v "$bin" 2>/dev/null || true)"
      decision="$(version_plan_decision "$id" "$target" "$active")"
      [[ "$decision" != preserve-stale ]]
    done
  '
)
printf 'Actual-section external, modified, and unverifiable preservation passed\n'
