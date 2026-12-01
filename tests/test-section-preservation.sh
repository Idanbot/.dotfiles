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
printf 'Actual-section external, modified, and unverifiable preservation passed\n'
