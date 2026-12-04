#!/usr/bin/env bash
# Verify optional MCP toggles preserve unrelated per-agent configuration.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
MOCK_BIN="$TMP_ROOT/bin"
CALLS="$TMP_ROOT/calls"
mkdir -p "$MOCK_BIN" "$TMP_ROOT/home/.serena"
touch "$CALLS" "$TMP_ROOT/home/.serena/serena_config.yml"

make_mock() {
  local name="$1"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'printf "%%s\\t%%s\\n" %q "$*" >>%q\n' "$name" "$CALLS"
    printf 'exit 0\n'
  } >"$MOCK_BIN/$name"
  chmod +x "$MOCK_BIN/$name"
}

for command_name in codex claude serena context-mode; do
  make_mock "$command_name"
done
# Native mocks expose only their supported list interfaces and retain state.
export NATIVE_STATE="$TMP_ROOT/native"
mkdir -p "$NATIVE_STATE"
for command_name in codex claude; do
  cat >"$MOCK_BIN/$command_name" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
agent="${0##*/}"
printf '%s\t%s\n' "$agent" "$*" >>"$NATIVE_STATE/calls"
case "$2" in
  add)
    for arg in "$@"; do
      case "$arg" in serena | context-mode) touch "$NATIVE_STATE/$agent-$arg"; break ;; esac
    done ;;
  remove)
    [[ "${FAIL_REMOVE:-}" != "$agent" ]] || exit 37
    [[ "${RETAIN_SERVER:-}" != "$agent" ]] || exit 0
    rm -f "$NATIVE_STATE/$agent-$3" ;;
  list)
    [[ "${FAIL_LIST:-}" != "$agent" ]] || exit 38
    if [[ "${MALFORMED_LIST:-}" == "$agent" ]]; then
      printf 'invalid configuration\n'
      exit 0
    fi
    if [[ "${EMPTY_LIST:-}" == "$agent" ]]; then
      if [[ "$agent" == codex ]]; then
        printf '[]\n'
      else
        printf 'No MCP servers configured. Use claude mcp add to add a server.\n'
      fi
      exit 0
    fi
    if [[ "$agent" == codex ]]; then
      [[ "$*" == 'mcp list --json' ]] || exit 2
      printf '['
      separator=''
      for server in keep serena context-mode; do
        if [[ "$server" == keep || -f "$NATIVE_STATE/$agent-$server" ]]; then
          printf '%s{"name":"%s"}' "$separator" "$server"
          separator=,
        fi
      done
      printf ']\n'
    else
      [[ "$*" == 'mcp list' ]] || exit 2
      if [[ "${CLAUDE_UNICODE_HEADER:-0}" == 1 ]]; then
        printf 'Checking MCP server health\u2026\n\n'
      else
        printf 'Checking MCP server health...\n\n'
      fi
      if [[ -n "${CLAUDE_NAMESPACED_LINE:-}" ]]; then
        printf '%b\n' "$CLAUDE_NAMESPACED_LINE"
      fi
      printf 'keep: keep - Connected\n'
      for server in serena context-mode; do
        if [[ -f "$NATIVE_STATE/$agent-$server" ]]; then
          if [[ "${CLAUDE_ANSI_LIST:-0}" == 1 ]]; then
            printf '\033[32m%s\033[0m: command - Connected\n' "$server"
          else
            printf '%s: command - Connected\n' "$server"
          fi
        fi
      done
    fi ;;
esac
EOF
done
ln -s "$(command -v gojq)" "$MOCK_BIN/gojq"

export HOME="$TMP_ROOT/home"
export XDG_CONFIG_HOME="$HOME/.config"
export PATH="$MOCK_BIN:/usr/bin:/bin"
SCRIPT="$DOTFILES_DIR/dot_local/bin/executable_agent-mcp"

mkdir -p \
  "$HOME/.gemini/config" \
  "$XDG_CONFIG_HOME/opencode" \
  "$HOME/.omp/agent"
printf '{"mcpServers":{"keep":{"command":"keep"}}}\n' \
  >"$HOME/.gemini/config/mcp_config.json"
printf '{"theme":"keep","mcp":{"keep":{"type":"local","command":["keep"]}}}\n' \
  >"$XDG_CONFIG_HOME/opencode/opencode.json"
printf '{"mcpServers":{"keep":{"command":"keep"}},"disabledServers":[]}\n' \
  >"$HOME/.omp/agent/mcp.json"

"$SCRIPT" enable all --agent codex,claude,agy,opencode,omp >/dev/null

grep -Fq $'codex\tmcp add serena -- serena start-mcp-server --project-from-cwd --context=codex' "$NATIVE_STATE/calls"
grep -Fq $'claude\tmcp add --transport stdio --scope user context-mode -e CONTEXT_MODE_PLATFORM=claude-code -- context-mode' "$NATIVE_STATE/calls"

AGY_CONFIG="$HOME/.gemini/config/mcp_config.json"
OPENCODE_CONFIG="$XDG_CONFIG_HOME/opencode/opencode.json"
OMP_CONFIG="$HOME/.omp/agent/mcp.json"

gojq -e \
  '.mcpServers.keep.command == "keep" and
   .mcpServers.serena.command == "serena" and
   .mcpServers["context-mode"].env.CONTEXT_MODE_PLATFORM == "antigravity-cli"' \
  "$AGY_CONFIG" >/dev/null
gojq -e \
  '.theme == "keep" and
   .mcp.keep.command[0] == "keep" and
   .mcp.serena.enabled == true and
   .mcp["context-mode"].enabled == true' \
  "$OPENCODE_CONFIG" >/dev/null
gojq -e \
  '.mcpServers.keep.command == "keep" and
   .mcpServers.serena.enabled == true and
   .mcpServers["context-mode"].env.CONTEXT_MODE_PLATFORM == "omp"' \
  "$OMP_CONFIG" >/dev/null

: >"$CALLS"
CLAUDE_UNICODE_HEADER=1 "$SCRIPT" disable all --agent codex,claude,agy,opencode,omp >/dev/null
grep -Fq $'codex\tmcp remove serena' "$NATIVE_STATE/calls"
grep -Fq $'claude\tmcp remove context-mode --scope user' "$NATIVE_STATE/calls"
gojq -e \
  '.mcpServers.keep.command == "keep" and
   .mcpServers.serena == null and
   .mcpServers["context-mode"] == null' \
  "$AGY_CONFIG" >/dev/null
gojq -e \
  '.mcp.keep.command[0] == "keep" and
   .mcp.serena.enabled == false and
   .mcp["context-mode"].enabled == false' \
  "$OPENCODE_CONFIG" >/dev/null
gojq -e \
  '.mcpServers.keep.command == "keep" and
   .mcpServers.serena.enabled == false and
   .mcpServers["context-mode"].enabled == false and
   (.disabledServers | index("serena")) != null and
   (.disabledServers | index("context-mode")) != null' \
  "$OMP_CONFIG" >/dev/null

status_output="$("$SCRIPT" status all --agent agy,opencode,omp)"
grep -Eq '^serena[[:space:]]+agy[[:space:]]+disabled$' <<<"$status_output"
status_output="$("$SCRIPT" status --agent agy)"
grep -Eq '^context-mode[[:space:]]+agy[[:space:]]+disabled$' <<<"$status_output"
for args in 'enable' 'enable context-mode' 'disable all'; do
  read -r -a arguments <<<"$args"
  if "$SCRIPT" "${arguments[@]}" >/dev/null 2>&1; then
    printf 'agent-mcp accepted an incomplete request: %s\n' "$args" >&2
    exit 1
  fi
done
other_agents=claude,agy,opencode,omp
other_status="$("$SCRIPT" status context-mode --agent "$other_agents")"
DOTFILES_SOURCE_DIR="$DOTFILES_DIR" bash "$DOTFILES_DIR/scripts/install-agent-addons.sh" context-mode --agent codex >/dev/null
grep -Eq '^context-mode[[:space:]]+codex[[:space:]]+enabled$' <<<"$("$SCRIPT" status context-mode --agent codex)"
[[ "$("$SCRIPT" status context-mode --agent "$other_agents")" == "$other_status" ]]
"$SCRIPT" disable context-mode --agent codex >/dev/null

for agent in codex claude; do
  touch "$NATIVE_STATE/$agent-serena"
  if FAIL_REMOVE="$agent" "$SCRIPT" disable serena --agent all >"$TMP_ROOT/result" 2>&1; then
    echo 'Removal failure reported success' >&2
    exit 1
  fi
  [[ -f "$NATIVE_STATE/$agent-serena" ]]
  ! grep -Eq "^disabled +serena +$agent$" "$TMP_ROOT/result" || exit 1
  if RETAIN_SERVER="$agent" "$SCRIPT" disable serena --agent "$agent" >"$TMP_ROOT/result" 2>&1; then
    echo 'Retained server reported success' >&2
    exit 1
  fi
  ! grep -Eq '^disabled ' "$TMP_ROOT/result" || exit 1
  rm "$NATIVE_STATE/$agent-serena"
  FAIL_REMOVE="$agent" "$SCRIPT" disable serena --agent "$agent" >/dev/null
  EMPTY_LIST="$agent" FAIL_REMOVE="$agent" "$SCRIPT" disable all --agent "$agent" >/dev/null
  if MALFORMED_LIST="$agent" "$SCRIPT" disable serena --agent "$agent" >/dev/null 2>&1; then
    echo 'Malformed native list reported success' >&2
    exit 1
  fi
  if FAIL_LIST="$agent" FAIL_REMOVE="$agent" "$SCRIPT" disable serena --agent "$agent" >/dev/null 2>&1; then
    echo 'Unverified absence reported success' >&2
    exit 1
  fi
done
if [[ "$(id -u)" != 0 ]]; then
  cp "$AGY_CONFIG" "$TMP_ROOT/readonly-before"
  chmod 400 "$AGY_CONFIG"
  if "$SCRIPT" disable serena --agent agy >"$TMP_ROOT/result" 2>&1; then
    echo 'Read-only configuration reported success' >&2
    exit 1
  fi
  cmp "$AGY_CONFIG" "$TMP_ROOT/readonly-before"
  chmod 600 "$AGY_CONFIG"
fi
printf 'broken json\n' >"$AGY_CONFIG"
cp "$AGY_CONFIG" "$TMP_ROOT/broken-before"
if "$SCRIPT" disable all --agent all >"$TMP_ROOT/result" 2>&1; then
  echo 'Malformed configuration reported success' >&2
  exit 1
fi
cmp "$AGY_CONFIG" "$TMP_ROOT/broken-before"
grep -Eq '^disabled +context-mode +omp$' "$TMP_ROOT/result"

for agent in agy opencode omp; do
  case "$agent" in
    agy) config="$AGY_CONFIG" ;;
    opencode) config="$OPENCODE_CONFIG" ;;
    omp) config="$OMP_CONFIG" ;;
  esac
  printf '{"keep":"fixture"}\n' >"$config"
  chmod 666 "$config"
  "$SCRIPT" enable all --agent "$agent" >/dev/null
  [[ "$(stat -c '%a' "$config")" == 600 ]]
  gojq -e '.keep == "fixture"' "$config" >/dev/null
  signature="$(sha256sum "$config")"
  "$SCRIPT" enable all --agent "$agent" >/dev/null
  [[ "$(sha256sum "$config")" == "$signature" ]]
  "$SCRIPT" disable all --agent "$agent" >/dev/null
  if [[ "$(id -u)" != 0 ]]; then
    signature="$(sha256sum "$config")"
    chmod 400 "$config"
    if "$SCRIPT" enable all --agent "$agent" >/dev/null 2>&1; then exit 1; fi
    [[ "$(sha256sum "$config")" == "$signature" && "$(stat -c '%a' "$config")" == 400 ]]
    chmod 600 "$config"
  fi
  for redirect in file dangling parent dangling-parent directory; do
    (
      directory="$(dirname "$config")"
      cp "$config" "$TMP_ROOT/original-$agent"
      rm "$config"
      case "$redirect" in
        file)
          cp "$TMP_ROOT/original-$agent" "$TMP_ROOT/target-$agent"
          ln -s "$TMP_ROOT/target-$agent" "$config"
          ;;
        dangling) ln -s "$TMP_ROOT/missing-$agent" "$config" ;;
        parent)
          mv "$directory" "$directory.original"
          ln -s "$directory.original" "$directory"
          cp "$TMP_ROOT/original-$agent" "$config"
          ;;
        dangling-parent)
          mv "$directory" "$directory.original"
          ln -s "$TMP_ROOT/missing-parent-$agent" "$directory"
          ;;
        directory) mkdir "$config" ;;
      esac
      for action in enable disable; do
        if "$SCRIPT" "$action" all --agent "$agent" >"$TMP_ROOT/result" 2>&1; then
          printf 'Unsafe MCP destination accepted: %s %s %s\n' "$agent" "$redirect" "$action" >&2
          exit 1
        fi
      done
      case "$redirect" in
        file)
          [[ -L "$config" ]]
          cmp "$TMP_ROOT/original-$agent" "$TMP_ROOT/target-$agent"
          rm "$config"
          ;;
        dangling)
          [[ -L "$config" && ! -e "$TMP_ROOT/missing-$agent" ]]
          rm "$config"
          ;;
        parent | dangling-parent)
          [[ -L "$directory" && ! -e "$TMP_ROOT/missing-parent-$agent" ]]
          [[ "$redirect" != parent ]] || cmp "$TMP_ROOT/original-$agent" "$config"
          rm "$directory"
          mv "$directory.original" "$directory"
          ;;
        directory) rmdir "$config" ;;
      esac
      cp "$TMP_ROOT/original-$agent" "$config"
    )
  done
done

# A failed filter/publication must preserve existing content and leave no staging.
for operation in filter chmod rename; do
  printf '{"keep":"fixture"}\n' >"$AGY_CONFIG"
  chmod 600 "$AGY_CONFIG"
  cp "$AGY_CONFIG" "$TMP_ROOT/before-failure"
  (
    case "$operation" in
      filter)
        rm "$MOCK_BIN/gojq"
        printf '#!/bin/sh\nif [ "$1" = -e ]; then exec /usr/bin/gojq "$@"; fi\nexit 9\n' >"$MOCK_BIN/gojq"
        chmod +x "$MOCK_BIN/gojq"
        ;;
      chmod | rename)
        command_name='chmod'
        [[ "$operation" != rename ]] || command_name='mv'
        printf '#!/bin/sh\nexit 9\n' >"$MOCK_BIN/$command_name"
        /bin/chmod +x "$MOCK_BIN/$command_name"
        ;;
    esac
    if "$SCRIPT" enable serena --agent agy >/dev/null 2>&1; then exit 1; fi
  )
  cmp "$AGY_CONFIG" "$TMP_ROOT/before-failure"
  [[ -z "$(find "$(dirname "$AGY_CONFIG")" -maxdepth 1 -name '*.tmp.*' -print)" ]]
  rm -f "$MOCK_BIN/gojq" "$MOCK_BIN/chmod" "$MOCK_BIN/mv"
  ln -s "$(PATH=/usr/bin:/bin command -v gojq)" "$MOCK_BIN/gojq"
done

rm "$AGY_CONFIG"
printf '#!/bin/sh\nexit 9\n' >"$MOCK_BIN/mv"
chmod +x "$MOCK_BIN/mv"
if "$SCRIPT" enable serena --agent agy >/dev/null 2>&1; then exit 1; fi
[[ ! -e "$AGY_CONFIG" && -z "$(find "$(dirname "$AGY_CONFIG")" -name '*.tmp.*' -print)" ]]
rm "$MOCK_BIN/mv"
printf '{"mcpServers":"FIXTURE_SENSITIVE_VALUE"}\n' >"$AGY_CONFIG"
if "$SCRIPT" enable serena --agent agy >"$TMP_ROOT/result" 2>&1; then exit 1; fi
! grep -q FIXTURE_SENSITIVE_VALUE "$TMP_ROOT/result"

printf '{"mcpServers":{"keep":{"command":"keep"}}}\n' >"$AGY_CONFIG"
printf '{"theme":"keep","mcp":{"keep":{"type":"local","command":["keep"]}}}\n' >"$OPENCODE_CONFIG"
printf '{"mcpServers":{"keep":{"command":"keep"}},"disabledServers":[]}\n' >"$OMP_CONFIG"

# enable all --agent all continues across remaining agents when codex is absent.
(
  NO_CODEX_BIN="$TMP_ROOT/no-codex-bin"
  mkdir -p "$NO_CODEX_BIN"
  for cmd in claude serena context-mode gojq; do
    ln -s "$MOCK_BIN/$cmd" "$NO_CODEX_BIN/$cmd"
  done
  "$SCRIPT" disable all --agent all >/dev/null
  if PATH="$NO_CODEX_BIN:/usr/bin:/bin" "$SCRIPT" enable all --agent all >"$TMP_ROOT/enable-partial" 2>&1; then
    echo 'Missing codex unexpectedly succeeded during enable all' >&2
    exit 1
  fi
  for target_agent in claude agy opencode omp; do
    grep -Eq "^enabled +serena +$target_agent$" "$TMP_ROOT/enable-partial"
    grep -Eq "^enabled +context-mode +$target_agent$" "$TMP_ROOT/enable-partial"
  done
  gojq -e '.mcp.serena.enabled == true and .mcp["context-mode"].enabled == true' "$OPENCODE_CONFIG" >/dev/null
  "$SCRIPT" disable all --agent claude,agy,opencode,omp >/dev/null
)

# Trailing slashes in XDG_CONFIG_HOME succeed while redirected parents stay rejected.
for trailing in "$XDG_CONFIG_HOME/" "$XDG_CONFIG_HOME///"; do
  XDG_CONFIG_HOME="$trailing" "$SCRIPT" enable serena --agent opencode >/dev/null
  XDG_CONFIG_HOME="$trailing" "$SCRIPT" status serena --agent opencode | grep -Eq '^serena[[:space:]]+opencode[[:space:]]+enabled$'
  XDG_CONFIG_HOME="$trailing" "$SCRIPT" disable serena --agent opencode >/dev/null
done
ln -s "$XDG_CONFIG_HOME" "$TMP_ROOT/xdg-symlink"
if XDG_CONFIG_HOME="$TMP_ROOT/xdg-symlink/" "$SCRIPT" enable serena --agent opencode >/dev/null 2>&1; then
  echo 'Symlinked XDG_CONFIG_HOME with trailing slash accepted' >&2
  exit 1
fi
rm "$TMP_ROOT/xdg-symlink"

# Claude native_absent parses ANSI-colored and plugin-namespaced entries safely.
CLAUDE_NAMESPACED_LINE='\033[36mplugin:context7:context7\033[0m: npx -y ctx - Connected' \
  "$SCRIPT" disable serena --agent claude >/dev/null
touch "$NATIVE_STATE/claude-serena"
if CLAUDE_ANSI_LIST=1 RETAIN_SERVER=claude "$SCRIPT" disable serena --agent claude >/dev/null 2>&1; then
  echo 'ANSI-colored retained claude server reported absent' >&2
  exit 1
fi
rm -f "$NATIVE_STATE/claude-serena"

# Run the real AI section with inert installers and synthetic agent homes.
/usr/bin/python3 - "$DOTFILES_DIR" "$TMP_ROOT" <<'PY'
import os
from pathlib import Path
import subprocess
import sys

root, temporary = map(Path, sys.argv[1:])
fixture = temporary / "bootstrap"
(fixture / "scripts").mkdir(parents=True)
library = r'''set -euo pipefail
record() { printf '%s\n' "$*" >>"$BOOTSTRAP_CALLS"; }
log_step() { :; }
log_info() { :; }
log_skip() { :; }
log_success() { :; }
log_warn() { :; }
log_error() { printf '%s\n' "$*" >&2; exit 99; }
activate_node_paths() { :; }
is_installed() { command -v "$1" >/dev/null 2>&1; }
npm_global_prefix() { printf '%s/npm\n' "$HOME"; }
forget_install() { :; }
package_version() { printf '1.0.0\n'; }
package_metadata() { printf 'fixture\n'; }
package_release_field() { printf 'fixture.tar.gz\n'; }
get_arch() { printf 'amd64\n'; }
set_json_boolean_preserving() { :; }
npm_install_global() { record "npm-package $*"; }
retire_managed_npm_package() { record "retire-npm $*"; }
install_github_binary() { record "binary $*"; }
install_github_archive() { record "archive $*"; }
install_github_agent_skill() { record "skill $*"; }
omp_install_package() { record "omp-package $*"; }
remove_retired_omp_optimizer() { record "retire-omp $*"; }
assert_canonical_parent() { :; }
managed_state_root() { printf '%s\n' "${DOTFILES_STATE_DIR:-$HOME/.local/state/dotfiles}"; }
state_operation_lock() { :; }
managed_operation_lock() { :; }
extract_version() { printf '%s\n' "${1:-}"; }
record_install() { :; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
print_summary() { :; }
'''
helpers = (root / "scripts/lib/runtimes.sh").read_text()
library += helpers[helpers.index("bounded_probe() {"):helpers.index("install_github_archive() {")]
(fixture / "scripts/lib.sh").write_text(library)
(fixture / "scripts/install-uv-tool.sh").write_text(
    'install_uv_tool() { record "uv-package $*"; }\n'
)
paths = (".codex/config.toml", ".claude.json", ".cursor/mcp.json",
         ".gemini/config/mcp_config.json", ".config/opencode/opencode.json",
         ".omp/agent/mcp.json", ".omp/plugins/package.json",
         ".agents/skills/ponytail/SKILL.md", ".agents/skills/caveman/SKILL.md",
         ".agents/skills/graphify/SKILL.md")
for existing in (False, True):
    home = fixture / ("existing-home" if existing else "fresh-home")
    binary = home / "bin"
    binary.mkdir(parents=True)
    calls = home / "calls"
    calls.touch()
    for name in ("npm", "claude", "codex", "agy", "opencode", "omp", "graphify",
                 "rtk", "agent-mcp", "serena", "context-mode"):
        command = binary / name
        if name == "graphify":
            command.write_text(
                '#!/bin/bash\n'
                'if [[ "${1:-}" == --version ]]; then echo 1.0.0; exit 0; fi\n'
                'printf "%s %s\\n" "${0##*/}" "$*" >>"$BOOTSTRAP_CALLS"\n'
                'mkdir -p "$HOME/.agents/skills/graphify"\n'
                'printf "# Graphify\\n" >"$HOME/.agents/skills/graphify/SKILL.md"\n'
            )
        else:
            command.write_text('#!/bin/bash\nprintf "%s %s\\n" "${0##*/}" "$*" >>"$BOOTSTRAP_CALLS"\n')
        command.chmod(0o755)
    if existing:
        for name in paths:
            path = home / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('SYNTHETIC_UNRELATED_CONFIG\n')
    before = {name: (home / name).read_bytes() if (home / name).exists() else None for name in paths}
    result = subprocess.run(
        ["bash", str(root / ".chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl")],
        env={**os.environ, "HOME": str(home), "DOTFILES_SOURCE_DIR": str(fixture),
             "PATH": f"{binary}:/usr/bin:/bin", "BOOTSTRAP_CALLS": str(calls)},
        capture_output=True, text=True, timeout=10,
    )
    assert result.returncode == 0, result.stderr
    observations = calls.read_text()
    assert "serena" not in observations and "context-mode" not in observations, observations
    assert " mcp " not in observations and "agent-mcp " not in observations, observations
    for unwanted in ("omp-package ", "retire-omp ", "skill ", "graphify install"):
        assert unwanted not in observations, observations
    for name, previous in before.items():
        current = (home / name).read_bytes() if (home / name).exists() else None
        assert current == previous, name
    calls.write_text("")
    env = {**os.environ, "HOME": str(home), "DOTFILES_SOURCE_DIR": str(fixture),
           "PATH": f"{binary}:/usr/bin:/bin", "BOOTSTRAP_CALLS": str(calls)}
    installer = ["bash", str(root / "scripts/install-agent-addons.sh")]
    for args in (["ponytail"], ["ponytail", "--agent", "codex"],
                 ["omp-ponytail-caveman", "--agent", "claude"]):
        rejected = subprocess.run(installer + args, env=env, capture_output=True, timeout=10)
        assert rejected.returncode == 2 and not calls.read_text(), args
    for name, agent in (("ponytail", "all"), ("caveman", "all"),
                        ("omp-ponytail-caveman", "omp"), ("graphify", "all")):
        opted_in = subprocess.run(installer + [name, "--agent", agent], env=env,
                                  capture_output=True, text=True, timeout=10)
        assert opted_in.returncode == 0, opted_in.stderr
    observed = calls.read_text().splitlines()
    expected = ["skill ponytail DietrichGebert/ponytail 1.0.0 fixture",
                "skill caveman juliusbrussee/caveman 1.0.0 fixture",
                "omp-package omp-ponytail-caveman 1.0.0 ponytail-caveman"]
    if not existing:
        expected.append("graphify install --platform agents")
    assert observed == expected, observed
print("Default AI installation preserves add-ons; opt-in requires a supported target")
PY

printf 'Agent MCP manager test passed\n'
