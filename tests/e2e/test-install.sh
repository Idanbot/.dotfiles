#!/usr/bin/env bash
# Execute the same installer path used by the public one-liner and retain rich diagnostics.

set -Eeuo pipefail

# shellcheck source=/dotfiles/scripts/performance-format.sh
source /dotfiles/scripts/performance-format.sh
# shellcheck source=/dotfiles/scripts/lib.sh
source /dotfiles/scripts/lib.sh

PROFILE="${E2E_PROFILE:-base}"
PASSES="${E2E_PASSES:-2}"
INSTALL_PROFILE_ARGS=(--profile "$PROFILE")
[[ "$PROFILE" != full ]] || INSTALL_PROFILE_ARGS=(--full)
ARTIFACT_DIR="/artifacts/${PROFILE}-${DOTFILES_WSL:-false}${E2E_EXPECT_PLATFORM:+-$E2E_EXPECT_PLATFORM}"
STATE_DIR="$HOME/.local/state/dotfiles"
CURRENT_PASS=0
if [[ "${DOTFILES_WSL:-false}" == true ]]; then
  PLATFORM=wsl
else
  PLATFORM=native
fi
mkdir -p "$ARTIFACT_DIR"
mkdir -p "$STATE_DIR"
chmod 755 "$STATE_DIR"
mkdir -p "$HOME/.config/dotfiles"
printf 'history-sentinel\n' >"$HOME/.zsh_history"
printf '# e2e-local-sentinel\n' >"$HOME/.config/dotfiles/local.zsh"
printf '# e2e-bash-sentinel\n' >"$HOME/.config/dotfiles/local.bash"
printf 'bash-history-sentinel\n' >"$HOME/.bash_history"
printf '# e2e-tmux-sentinel\n' >"$HOME/.config/dotfiles/local.tmux.conf"
mkdir -p "$HOME/.config/git" "$HOME/.ssh"
printf '# e2e-git-sentinel\n' >"$HOME/.config/git/config.local"
printf '# e2e-ssh-sentinel\n' >"$HOME/.ssh/config.local"
PRESERVED_PATHS=("$HOME/.zsh_history" "$HOME/.bash_history" "$HOME/.config/dotfiles/local.zsh"
  "$HOME/.config/dotfiles/local.bash" "$HOME/.config/dotfiles/local.tmux.conf"
  "$HOME/.config/git/config.local" "$HOME/.ssh/config.local")
chmod 600 "${PRESERVED_PATHS[@]}"
sha256sum "${PRESERVED_PATHS[@]}" >"$ARTIFACT_DIR/preserved-before.sha256"

collect_observability() {
  mkdir -p "$ARTIFACT_DIR/state"
  [[ ! -d "$STATE_DIR/logs" ]] || cp -a "$STATE_DIR/logs" "$ARTIFACT_DIR/state/"
  [[ ! -d "$STATE_DIR/runs" ]] || cp -a "$STATE_DIR/runs" "$ARTIFACT_DIR/state/"
  [[ ! -f "$STATE_DIR/installed.tsv" ]] || cp "$STATE_DIR/installed.tsv" "$ARTIFACT_DIR/state/"
}

collect_diagnostics() {
  local status="$1"
  {
    printf 'exit=%s\nprofile=%s\nwsl=%s\n' "$status" "$PROFILE" "${DOTFILES_WSL:-auto}"
    printf '\nDisk:\n'
    df -h
    printf '\nMemory:\n'
    free -h || true
    printf '\nProcesses:\n'
    ps aux || true
    printf '\nAPT sources:\n'
    find /etc/apt -maxdepth 2 -type f -print -exec sed -n '1,80p' {} \; 2>/dev/null || true
    printf '\nHome files:\n'
    find "$HOME" -maxdepth 4 -printf '%M %u:%g %p\n' 2>/dev/null | sort || true
    printf '\nRun summaries:\n'
    find "$STATE_DIR/runs" -name summary.json -exec sh -c 'echo ===$1===; cat "$1"' _ {} \; 2>/dev/null || true
  } >"$ARTIFACT_DIR/diagnostics.txt"
  collect_observability
  # CI artifacts contain only synthetic test-home data and must be readable by
  # the host runner even when the container and runner use different UIDs.
  chmod -R u=rwX,go=rX "$ARTIFACT_DIR"
}

finalize_e2e() {
  local status="$?"
  collect_diagnostics "$status" || true
  /dotfiles/scripts/e2e-report.sh \
    --artifacts "$ARTIFACT_DIR" \
    --state "$STATE_DIR" \
    --status "$status" \
    --profile "$PROFILE" \
    --platform "$PLATFORM" \
    --passes "$PASSES" \
    --current-pass "$CURRENT_PASS" || true
  exit "$status"
}
trap finalize_e2e EXIT

expect() {
  local message="$1"
  shift
  if ! "$@"; then
    printf 'E2E pass %s: %s\n' "$CURRENT_PASS" "$message" >&2
    return 1
  fi
}

check_ubuntu_os_release() {
  local expected_version="$1" expected_codename="$2"
  (
    . /etc/os-release
    [[ "${ID:-}" == ubuntu &&
      "${VERSION_ID:-}" == "$expected_version" &&
      "${VERSION_CODENAME:-}" == "$expected_codename" ]]
  )
}

check_apt_codename() {
  local expected_codename="$1" wrong_codename="$2"
  local sources_dir="${3:-/etc/apt/sources.list.d}"
  if [[ -f "$sources_dir/ubuntu.sources" ]]; then
    [[ -r "$sources_dir/ubuntu.sources" ]] || return 1
    grep -Eq "^Suites:.*\\b${expected_codename}\\b" "$sources_dir/ubuntu.sources" || return 1
  fi
  (
    shopt -s nullglob
    local -a files=("$sources_dir"/*.list "$sources_dir"/*.sources)
    local file
    ((${#files[@]} > 0)) || exit 0
    for file in "${files[@]}"; do
      [[ -r "$file" ]] || exit 1
    done
    awk -v wrong="$wrong_codename" '
      /^[[:space:]]*#/ { next }
      $0 ~ ("(^|[^[:alnum:]_-])" wrong "($|[^[:alnum:]_-])") { found = 1 }
      END { exit(found ? 10 : 0) }
    ' "${files[@]}"
  )
}

check_cloud_apt_sources() {
  local expected_codename="$1"
  [[ ! -e /etc/apt/sources.list.d/azure-cli.list ]] &&
    [[ -f /etc/apt/sources.list.d/azure-cli.sources ]] &&
    grep -Fxq "Suites: $expected_codename" /etc/apt/sources.list.d/azure-cli.sources &&
    grep -Fxq 'Signed-By: /etc/apt/keyrings/microsoft.gpg' /etc/apt/sources.list.d/azure-cli.sources &&
    [[ -f /usr/share/keyrings/cloud.google.gpg ]] &&
    [[ -f /etc/apt/sources.list.d/google-cloud-sdk.list ]] &&
    grep -Fq 'signed-by=/usr/share/keyrings/cloud.google.gpg' /etc/apt/sources.list.d/google-cloud-sdk.list &&
    grep -Fq 'cloud-sdk main' /etc/apt/sources.list.d/google-cloud-sdk.list
}

printf 'profile=%s\nwsl=%s\npasses=%s\n' "$PROFILE" "${DOTFILES_WSL:-auto}" "$PASSES" >"$ARTIFACT_DIR/context.txt"
env | sed -E 's/((TOKEN|PASSWORD|SECRET|KEY)=).*/\1[REDACTED]/I' | sort >"$ARTIFACT_DIR/environment.txt"
printf 'phase\telapsed_ms\telapsed_seconds\telapsed_human\n' >"$ARTIFACT_DIR/install-timings.tsv"

for pass in $(seq 1 "$PASSES"); do
  CURRENT_PASS="$pass"
  printf '\n===== E2E %s pass %s/%s =====\n' "$PROFILE" "$pass" "$PASSES"
  pass_started="$(date +%s%N)"
  DOTFILES_LOG_FILE="$ARTIFACT_DIR/bootstrap-pass-${pass}.log" \
    /dotfiles/scripts/install.sh \
    --source /dotfiles \
    "${INSTALL_PROFILE_ARGS[@]}" \
    --conflict-policy backup \
    --yes
  expect 'Installer changed a preserved file' sha256sum --check --quiet "$ARTIFACT_DIR/preserved-before.sha256"
  for preserved_path in "${PRESERVED_PATHS[@]}"; do
    expect "Expected mode 600 on ${preserved_path#"$HOME"/}" test "$(stat -c '%a' "$preserved_path")" = 600
  done

  latest_run="$(find "$STATE_DIR/runs" -mindepth 2 -maxdepth 2 -name versions.json -printf '%T@ %p\n' | sort -nr | head -1 | cut -d' ' -f2-)"
  expect 'Run version plan is missing or empty' test -s "$latest_run"
  expect 'Expected mode 600 on the version plan' test "$(stat -c '%a' "$latest_run")" = 600
  if [[ -n "${E2E_EXPECT_PLATFORM:-}" ]]; then
    expect 'Run plan has an unexpected platform or profile' jq -e --arg platform "$E2E_EXPECT_PLATFORM" --arg profile "$PROFILE" \
      '.platform == $platform and .profile == $profile' "${latest_run%/*}/plan.json" >/dev/null
    if [[ "$E2E_EXPECT_PLATFORM" =~ ^ubuntu-(24\.04|26\.04)- ]]; then
      expected_version="${BASH_REMATCH[1]}"
      if [[ "$expected_version" == 26.04 ]]; then
        expected_codename=resolute
        wrong_codename=noble
      else
        expected_codename=noble
        wrong_codename=resolute
      fi
      expect "OS release must match Ubuntu $expected_version ($expected_codename)" \
        check_ubuntu_os_release "$expected_version" "$expected_codename"
      expect "APT sources must use $expected_codename without $wrong_codename leftovers" \
        check_apt_codename "$expected_codename" "$wrong_codename"
      plan_sections="$(jq -r '.sections' "${latest_run%/*}/plan.json")"
      if [[ ",$plan_sections," == *,cloud,* ]]; then
        expect "Cloud APT repositories must use signed $expected_codename definitions" \
          check_cloud_apt_sources "$expected_codename"
      fi
    fi
  fi
  expect 'Invalid version plan schema' jq -e '.schema == 1 and (.tools | type == "object")' "$latest_run" >/dev/null
  expect 'Preflight checkpoint is missing' test -f "${latest_run%/*}/checkpoints/preflight.done"
  expect 'Update warnings report is missing' test -f "${latest_run%/*}/update-warnings.json"
  expect 'kubectl must remain on the repository policy' jq -e \
    'all(.tools[]; if .id == "cloud.kubectl" then .policy == "repo-minimum" else true end)' "$latest_run" >/dev/null
  pass_ended="$(date +%s%N)"
  pass_elapsed_ms="$(((pass_ended - pass_started) / 1000000))"
  printf '%s\t%s\t%s\t%s\n' "$pass" "$pass_elapsed_ms" \
    "$(duration_ms_to_seconds "$pass_elapsed_ms")" \
    "$(format_duration_ms "$pass_elapsed_ms")" \
    >>"$ARTIFACT_DIR/install-timings.tsv"
  printf '[E2E] %s pass %s completed in %s\n' "$PROFILE" "$pass" \
    "$(format_duration_ms "$pass_elapsed_ms")"
  jq empty "$STATE_DIR/runs"/*/summary.json
  expect 'Could not snapshot managed state for convergence' /usr/bin/python3 /dotfiles/scripts/convergence.py snapshot \
    --home "$HOME" --state "$STATE_DIR" --source /dotfiles \
    --output "$ARTIFACT_DIR/convergence-pass-$pass.json"
  if ((pass == PASSES)); then
    expect 'Final managed configuration differs from the source' jq -e '.config_diff == ""' \
      "$ARTIFACT_DIR/convergence-pass-$pass.json" >/dev/null
  fi
  if ((pass > 1)); then
    /usr/bin/python3 /dotfiles/scripts/convergence.py compare \
      "$ARTIFACT_DIR/convergence-pass-$((pass - 1)).json" \
      "$ARTIFACT_DIR/convergence-pass-$pass.json" \
      >"$ARTIFACT_DIR/convergence-pass-$pass.txt" 2>&1 || {
      cat "$ARTIFACT_DIR/convergence-pass-$pass.txt" >&2
      exit 1
    }
  fi
done

latest_summary="$(find "$STATE_DIR/runs" -name summary.json -printf '%T@ %p\n' | sort -nr | head -1 | cut -d' ' -f2-)"
jq -e '
  .status == "success" and
  .duration_seconds >= 0 and
  .duration_ms >= 0 and
  (.duration_human | (type == "string" and length > 0))
' "$latest_summary" >/dev/null

ledger="$STATE_DIR/installed.tsv"
[[ -f "$ledger" ]] || {
  printf 'Managed-install ledger is missing\n' >&2
  exit 1
}
[[ "$(stat -c '%a' "$ledger")" == 600 ]] || {
  printf 'Ledger mode is not 600\n' >&2
  exit 1
}
[[ "$(stat -c '%a' "$STATE_DIR")" == 700 ]] || {
  printf 'State directory mode is not 700\n' >&2
  exit 1
}

for leaked_metadata in "$HOME/artifacts" "$HOME/docs"; do
  [[ ! -e "$leaked_metadata" ]] || {
    printf 'Repository metadata leaked into the target home: %s\n' "$leaked_metadata" >&2
    exit 1
  }
done

grep -Fxq 'history-sentinel' "$HOME/.zsh_history"
grep -Fxq '# e2e-local-sentinel' "$HOME/.config/dotfiles/local.zsh"
grep -Fxq 'bash-history-sentinel' "$HOME/.bash_history"
grep -Fxq '# e2e-tmux-sentinel' "$HOME/.config/dotfiles/local.tmux.conf"
grep -Fxq '# e2e-git-sentinel' "$HOME/.config/git/config.local"
grep -Fxq '# e2e-ssh-sentinel' "$HOME/.ssh/config.local"
[[ "$(stat -c '%a' "$HOME/.config/dotfiles/local.zsh")" == 600 ]]

selected_sections="$(jq -r .sections "$latest_summary")"

manifest_version() {
  local target
  target="$(jq -r --arg id "$1.$2" '.tools[$id].target // empty' "$latest_run")"
  if [[ -n "$target" ]]; then
    printf '%s\n' "$target"
  else
    yq -r ".$1.$2" "${DOTFILES_SOURCE_DIR:-/dotfiles}/packages.yaml"
  fi
}

assert_version_contains() {
  local label="$1" expected="$2"
  shift 2
  local actual
  command -v "$1" >/dev/null 2>&1 || {
    printf '%s command is unavailable after installation: %s (PATH=%s)\n' \
      "$label" "$1" "$PATH" >&2
    exit 1
  }
  actual="$("$@" 2>&1)"
  [[ "$actual" == *"$expected"* ]] || {
    printf '%s version mismatch: expected %s, got %s\n' "$label" "$expected" "$actual" >&2
    exit 1
  }
}

assert_version_at_least() {
  local label="$1" expected="$2" actual
  shift 2
  actual="$("$@" 2>&1)"
  version_ge "$actual" "$expected" || {
    printf '%s version below minimum: expected >= %s, got %s\n' "$label" "$expected" "$actual" >&2
    exit 1
  }
}

if [[ ",$selected_sections," == *,core,* ]]; then
  assert_version_at_least GitHub-CLI "$(manifest_version core github_cli)" gh --version
fi

if [[ ",$selected_sections," == *,terminal,* ]]; then
  assert_version_contains curlie "$(manifest_version core curlie)" curlie version
  assert_version_contains ast-grep "$(manifest_version core ast_grep)" ast-grep --version
  assert_version_contains gitleaks "$(manifest_version core gitleaks)" gitleaks version
  printf '{"ready":true}\n' | gojq -e '.ready == true' >/dev/null
  [[ "$(printf 'pigz-smoke\n' | pigz | pigz -d)" == pigz-smoke ]]
  [[ "$(printf 'zstd-smoke\n' | zstd -q | zstd -dq)" == zstd-smoke ]]
fi

if [[ ",$selected_sections," == *,languages,* ]]; then
  assert_version_at_least Go "$(manifest_version languages go)" go version
  assert_version_at_least Rust "$(manifest_version languages rust)" rustc --version
  assert_version_at_least Cargo "$(manifest_version languages cargo)" cargo --version
  assert_version_at_least Node "$(manifest_version languages node)" node --version
  assert_version_at_least npm "$(manifest_version languages npm)" npm --version
  assert_version_at_least TypeScript "$(manifest_version languages typescript)" tsc --version
  python_path="$(uv python find "$(manifest_version languages python)" 2>/dev/null || command -v python3)"
  assert_version_at_least Python "$(manifest_version languages python)" "$python_path" --version
  assert_version_at_least Java "$(manifest_version languages java | cut -d+ -f1)" java -version
  /usr/bin/python3 /dotfiles/tests/e2e/test-manager-transactions.py
fi

if [[ ",$selected_sections," == *,cloud,* ]]; then
  assert_version_contains kubectl "$(manifest_version cloud kubectl)" kubectl version --client
  assert_version_at_least Helm "$(manifest_version cloud helm)" helm version --short
  assert_version_at_least Terraform "$(manifest_version cloud terraform)" terraform version
  assert_version_contains k9s "$(manifest_version cloud k9s)" k9s version
  assert_version_at_least AWS "$(manifest_version cloud aws_cli)" aws --version
  assert_version_at_least cloudflared "$(manifest_version cloud cloudflared)" cloudflared --version
  assert_version_contains s5cmd "$(manifest_version cloud s5cmd)" s5cmd version
  kcat -V >/dev/null
  assert_version_contains stern "$(manifest_version cloud stern)" stern --version
  assert_version_contains helmfile "$(manifest_version cloud helmfile)" helmfile --version
  assert_version_contains kubectx "$(manifest_version cloud kubectx)" kubectx --version
  assert_version_contains kubens "$(manifest_version cloud kubens)" kubens --version
  assert_version_contains kubecolor "$(manifest_version cloud kubecolor)" kubecolor --kubecolor-version
  assert_version_contains Radar "$(manifest_version cloud radar)" kubectl-radar --version
  command -v radar >/dev/null
  radar --version >/dev/null
  pgloader --version >/dev/null
  command -v gcloud >/dev/null
  command -v az >/dev/null
  command -v cloudflare-ssh >/dev/null
  cloudflare-ssh --help >/dev/null
  /dotfiles/tests/test-cloud-context-starship.sh /dotfiles
fi

if [[ ",$selected_sections," == *,ai,* ]]; then
  for agent in claude codex agy opencode omp; do
    command -v "$agent" >/dev/null
    "$agent" --version >/dev/null
  done
  assert_version_at_least Bun "$(manifest_version ai_tools bun)" bun --version
  for server in serena context-mode; do
    if command -v "$server" >/dev/null 2>&1; then
      printf 'Optional MCP runtime installed by default: %s\n' "$server" >&2
      exit 1
    fi
  done
  assert_version_contains Graphify "$(manifest_version ai_tools graphify)" graphify --version
  assert_version_contains RTK "$(manifest_version ai_tools rtk)" rtk --version
  grep -A2 '^\[telemetry\]' "$HOME/.config/rtk/config.toml" |
    grep -Eq '^enabled[[:space:]]*=[[:space:]]*false$'
  [[ "$(jq -r '.enableTelemetry' "$HOME/.gemini/antigravity-cli/settings.json")" == false ]]
  [[ ! -e "$HOME/.claude/settings.json" ]] ||
    ! grep -Fq 'rtk-hook' "$HOME/.claude/settings.json"
  RTK_TELEMETRY_DISABLED=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 DISABLE_BUG_COMMAND=1 \
    DO_NOT_TRACK=1 OTEL_SDK_DISABLED=true CHECKPOINT_DISABLE=1 dot-privacy >/dev/null
  for skill in graphify ponytail caveman; do
    [[ ! -e "$HOME/.agents/skills/$skill" ]]
  done
  [[ ! -e "$HOME/.omp/plugins/node_modules/omp-ponytail-caveman" ]]
  [[ ! -e "$HOME/.omp/plugins/node_modules/@xynogen/pix-optimizer" ]]
  [[ ! -e "$HOME/graphify-out" ]]
  command -v agent-mcp >/dev/null
  mcp_status="$(agent-mcp status all)"
  if grep -Eq '[[:space:]]enabled$' <<<"$mcp_status"; then
    printf 'Optional MCP server was enabled without explicit user action:\n%s\n' "$mcp_status" >&2
    exit 1
  fi

  canonical_instructions="$HOME/.config/agents/AGENTS.md"
  [[ -f "$canonical_instructions" ]]
  for agent_instructions in \
    "$HOME/.codex/AGENTS.md" \
    "$HOME/.claude/CLAUDE.md" \
    "$HOME/.gemini/GEMINI.md" \
    "$HOME/.config/opencode/AGENTS.md" \
    "$HOME/.omp/agent/AGENTS.md"; do
    [[ -L "$agent_instructions" ]]
    [[ "$(readlink -f "$agent_instructions")" == "$(readlink -f "$canonical_instructions")" ]]
  done
  ! command -v gemini >/dev/null 2>&1
fi

if [[ "${DOTFILES_WSL:-false}" == true ]]; then
  [[ ! -e "$HOME/.config/kitty" ]] || {
    printf 'Native-only Kitty config was applied in WSL mode\n' >&2
    exit 1
  }
elif [[ ",$selected_sections," == *,desktop,* ]]; then
  [[ -f "$HOME/.config/kitty/kitty.conf" ]]
  kitty_version="$(
    awk '
      /^terminal:$/ { inside = 1; next }
      inside && $1 == "kitty:" {
        gsub(/["'\''"]/, "", $2)
        print $2
        exit
      }
    ' /dotfiles/packages.yaml
  )"
  kitty --version | grep -Fq "kitty $kitty_version "
  grep -Fq 'tab_bar_edge left' "$HOME/.config/kitty/kitty.conf"
else
  [[ -f "$HOME/.config/kitty/kitty.conf" ]]
  ! command -v kitty >/dev/null 2>&1
fi

if [[ ",$selected_sections," == *,system,* ]]; then
  command -v git-credential-dotfiles >/dev/null
  mapfile -t credential_helpers < <(git config --global --get-all credential.helper)
  [[ "${credential_helpers[*]}" == ' dotfiles' ]]
  mapfile -t github_credential_helpers < <(
    git config --global --get-all credential.https://github.com.helper
  )
  [[ "${github_credential_helpers[*]}" == ' !gh auth git-credential' ]]
  mapfile -t gist_credential_helpers < <(
    git config --global --get-all credential.https://gist.github.com.helper
  )
  [[ "${gist_credential_helpers[*]}" == ' !gh auth git-credential' ]]
  command -v ssh-key-load >/dev/null
  ssh-key-load --help >/dev/null
  grep -Fq 'AddKeysToAgent 8h' "$HOME/.ssh/config"
  test -f "$HOME/.config/dotfiles/cloudflare_ssh.py"
  grep -Fq 'ProxyCommand "$HOME/.local/bin/cloudflare-ssh" proxy "%h" "%n"' "$HOME/.ssh/config"
  grep -Fq 'ProxyUseFdpass yes' "$HOME/.ssh/config"
  grep -Fq 'PreferredAuthentications publickey,password' "$HOME/.ssh/config"
  ! grep -Eq '^[[:space:]]*IdentityFile[[:space:]]' "$HOME/.ssh/config"
  grep -Fq 'PasswordAuthentication yes' "$HOME/.ssh/config"
fi

dot doctor --quick --sections "$selected_sections" >/dev/null
dot tools refresh >/dev/null
[[ "$(stat -c '%a' "$STATE_DIR/catalog.json")" == 600 ]]
dot tools --available --json | /usr/bin/python3 -c \
  'import json,sys; entries=json.load(sys.stdin); assert any(e["id"] == "database.usql" for e in entries); assert any(e["category"] == "languages" for e in entries)'
dot catalog show database.usql | grep -Fq postgresql

for log in "$ARTIFACT_DIR"/bootstrap-pass-*.log; do
  [[ "$(stat -c '%a' "$log")" == 600 ]] || {
    printf 'Log mode is not 600: %s\n' "$log" >&2
    exit 1
  }
  if LC_ALL=C grep -q $'\033' "$log"; then
    printf 'Persisted log contains ANSI escapes: %s\n' "$log" >&2
    exit 1
  fi
done

DOTFILES_PERFORMANCE_REPORT_ONLY=true \
  /dotfiles/tests/test-shell-performance.sh "$ARTIFACT_DIR/zsh-startup.json"
/dotfiles/scripts/performance-report.sh "$ARTIFACT_DIR"

find "$STATE_DIR/logs" -name '*.jsonl' -exec sh -c 'while IFS= read -r line; do printf "%s" "$line" | jq -e . >/dev/null; done < "$1"' _ {} \;
collect_diagnostics 0
/dotfiles/scripts/e2e-report.sh \
  --artifacts "$ARTIFACT_DIR" \
  --state "$STATE_DIR" \
  --status 0 \
  --profile "$PROFILE" \
  --platform "$PLATFORM" \
  --passes "$PASSES" \
  --current-pass "$CURRENT_PASS"
trap - EXIT
printf 'E2E profile %s passed (%s installation pass(es))\n' "$PROFILE" "$PASSES"
