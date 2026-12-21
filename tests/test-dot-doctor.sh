#!/usr/bin/env bash
# Ensure dot doctor can recover the source used by a local/container install.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
SYSTEM_PATH="$PATH"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
export HOME="$TMP_ROOT/home" XDG_CONFIG_HOME="$TMP_ROOT/home/.config"
export XDG_DATA_HOME="$TMP_ROOT/home/.local/share" XDG_STATE_HOME="$TMP_ROOT/home/.local/state"
export DOTFILES_STATE_DIR="$XDG_STATE_HOME/dotfiles"
export DOTFILES_SOURCE_DIR="$TMP_ROOT/source"
export PATH="$TMP_ROOT/bin:$SYSTEM_PATH"
mkdir -p "$DOTFILES_STATE_DIR" "$TMP_ROOT/bin" "$DOTFILES_SOURCE_DIR/.git"
chmod 700 "$DOTFILES_STATE_DIR"
cp -a "$DOTFILES_DIR/scripts" "$DOTFILES_SOURCE_DIR/scripts"
cp -a "$DOTFILES_DIR/.chezmoiscripts" "$DOTFILES_SOURCE_DIR/.chezmoiscripts"
cp "$DOTFILES_DIR/packages.yaml" "$DOTFILES_DIR/packages.meta.yaml" "$DOTFILES_SOURCE_DIR/"
printf '%s\n' "$DOTFILES_SOURCE_DIR" >"$DOTFILES_STATE_DIR/source"
printf '#!/bin/sh\nexit 0\n' >"$DOTFILES_SOURCE_DIR/scripts/validate-neovim.sh"
cat >"$TMP_ROOT/bin/chezmoi" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == source-path ]] && printf '/missing/chezmoi/source\n'
EOF
chmod +x "$TMP_ROOT/bin/chezmoi"

cat >"$TMP_ROOT/bin/gh" <<'EOF'
#!/bin/sh
echo 'Unexpected GitHub invocation' >&2
exit 99
EOF
chmod +x "$TMP_ROOT/bin/gh"
readiness_json="$("$DOTFILES_DIR/scripts/doctor.sh" --readiness --json)"
python3 -c 'import json,sys; data=json.load(sys.stdin); assert data["advisory"] and not data["network_requested"]; assert all(row["access"] == "unverified" for row in data["results"])' <<<"$readiness_json"
if "$DOTFILES_DIR/scripts/doctor.sh" --readiness --acceptance >/dev/null 2>&1; then
  echo 'Advisory readiness bypassed installation acceptance' >&2
  exit 1
fi

HOME="$TMP_ROOT/home" \
  DOTFILES_SOURCE_DIR='' \
  DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
  PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
  "$DOTFILES_DIR/dot_local/bin/executable_dot" doctor --help |
  grep -Fq -- '--strict'

json_output="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections detect --quick --json
)"
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["schema_version"] == 1
assert report["healthy"] is True
assert report["sections"] == ["detect"]
assert report["checks"] >= 5
assert report["warnings"] == 1
' <<<"$json_output"

if HOME="$TMP_ROOT/home" \
  DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
  DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
  PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
  "$DOTFILES_DIR/scripts/doctor.sh" --sections detect --quick --strict >/dev/null; then
  echo "Doctor strict mode accepted a warning" >&2
  exit 1
fi

if "$DOTFILES_DIR/scripts/doctor.sh" --sections detect,unknown --quick >/dev/null 2>&1; then
  echo "Doctor accepted an unknown section" >&2
  exit 1
fi

cat >"$TMP_ROOT/bin/fc-list" <<'EOF'
#!/usr/bin/env bash
printf 'FiraMono Nerd Font\n'
for ((i = 0; i < 10000; i++)); do
  printf 'Unrelated Font %s\n' "$i"
done
EOF
chmod +x "$TMP_ROOT/bin/fc-list"
chmod 755 "$TMP_ROOT/home/.local/state/dotfiles"
exposed_state_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections fonts --quick --json || true
)"
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["healthy"] is False, report
assert any(
    result["name"] == "state-directory-mode"
    and result["state"] == "fail"
    and "755" in result["detail"]
    for result in report["results"]
), report
assert any(
    result["name"] == "nerd-font"
    and result["state"] == "pass"
    and "fontconfig" in result["detail"]
    for result in report["results"]
), report
' <<<"$exposed_state_json"
[[ "$(stat -c '%a' "$TMP_ROOT/home/.local/state/dotfiles")" == 755 ]]
chmod 700 "$TMP_ROOT/home/.local/state/dotfiles"
registered_font_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections fonts --quick --json
)"
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["healthy"] is True
assert any(
    result["name"] == "nerd-font"
    and result["state"] == "pass"
    and "fontconfig" in result["detail"]
    for result in report["results"]
)
' <<<"$registered_font_json"

mkdir -p "$TMP_ROOT/home/.local/share/fonts/FiraMono"
printf 'font fixture\n' \
  >"$TMP_ROOT/home/.local/share/fonts/FiraMono/FiraMonoNerdFont-Regular.otf"
cat >"$TMP_ROOT/bin/fc-list" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP_ROOT/bin/fc-list"
font_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections fonts --quick --json
)"
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["healthy"] is True
assert any(
    result["name"] == "nerd-font" and result["state"] == "pass"
    for result in report["results"]
)
' <<<"$font_json"

printf 'broken\trow\n' >"$TMP_ROOT/home/.local/state/dotfiles/installed.tsv"
if HOME="$TMP_ROOT/home" \
  DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
  DOTFILES_STATE_DIR="$TMP_ROOT/home/.local/state/dotfiles" \
  PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
  "$DOTFILES_DIR/scripts/doctor.sh" --sections detect --quick --json >/dev/null; then
  echo "Doctor accepted a malformed install ledger" >&2
  exit 1
fi

rm "$DOTFILES_STATE_DIR/installed.tsv"
doctor() { "$DOTFILES_SOURCE_DIR/scripts/doctor.sh" "$@"; }
assert_sections() {
  /usr/bin/python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["sections"] == sys.argv[1].split(","), report["sections"]
' "$1"
}

# The persisted selection is authoritative, not the machine profile or all tools.
printf 'detect\n' >"$DOTFILES_STATE_DIR/selected-sections"
mkdir -p "$XDG_CONFIG_HOME/dotfiles" "$DOTFILES_STATE_DIR/runs/previous"
printf 'profile=full\n' >"$XDG_CONFIG_HOME/dotfiles/machine.conf"
chmod 600 "$XDG_CONFIG_HOME/dotfiles/machine.conf"
printf '{"status":"success","sections":"fonts"}\n' \
  >"$DOTFILES_STATE_DIR/runs/previous/summary.json"
selection_failures=0
for scenario in persisted override all fallback missing invalid; do
  case "$scenario" in
    persisted)
      doctor --quick --json >"$TMP_ROOT/selection.json" || true
      expected=detect
      ;;
    override)
      doctor --sections fonts --quick --json >"$TMP_ROOT/selection.json" || true
      expected=fonts
      ;;
    all)
      doctor --all --quick --json >"$TMP_ROOT/selection.json" 2>"$TMP_ROOT/selection.err" || true
      expected="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/section-state.py" \
        --source "$DOTFILES_SOURCE_DIR" list | paste -sd, -)"
      ;;
    fallback)
      rm "$DOTFILES_STATE_DIR/selected-sections"
      doctor --quick --json >"$TMP_ROOT/selection.json" || true
      expected=fonts
      ;;
    missing)
      rm "$DOTFILES_STATE_DIR/runs/previous/summary.json"
      exit_code=0
      doctor --quick >"$TMP_ROOT/selection.out" 2>&1 || exit_code=$?
      if [[ "$exit_code" != 2 ]]; then
        printf 'Doctor silently checked all sections without installed selection\n' >&2
        ((selection_failures += 1))
      fi
      if ! grep -Fq -- '--sections' "$TMP_ROOT/selection.out"; then
        printf 'Doctor did not explain missing installed selection\n' >&2
        ((selection_failures += 1))
      fi
      continue
      ;;
    invalid)
      printf 'detect,unknown\n' >"$DOTFILES_STATE_DIR/selected-sections"
      exit_code=0
      doctor --quick >"$TMP_ROOT/selection.out" 2>&1 || exit_code=$?
      if [[ "$exit_code" != 2 ]]; then
        printf 'Doctor accepted invalid persisted selection\n' >&2
        ((selection_failures += 1))
      fi
      continue
      ;;
  esac
  if ! assert_sections "$expected" <"$TMP_ROOT/selection.json"; then
    printf 'Doctor selection regression failed: %s\n' "$scenario" >&2
    ((selection_failures += 1))
  fi
done

mkdir -p "$HOME/.oh-my-zsh"
printf ':\n' >"$HOME/.oh-my-zsh/oh-my-zsh.sh"
startup_failures=0
for scenario in valid fzf-unavailable-widget syntax source quick-syntax; do
  options=(--sections zsh --json)
  expected=fail
  case "$scenario" in
    valid)
      printf ':\n' >"$HOME/.zshrc"
      expected=pass
      ;;
    fzf-unavailable-widget)
      printf ':\n' >"$HOME/.fzf.zsh"
      # shellcheck disable=SC2016
      printf 'source "$HOME/.fzf.zsh"\n' >"$HOME/.zshrc"
      expected=pass
      ;;
    syntax | quick-syntax)
      printf 'if then\nprivate-doctor-sentinel\n' >"$HOME/.zshrc"
      [[ "$scenario" != quick-syntax ]] || options+=(--quick)
      ;;
    source)
      printf 'printf "private-doctor-sentinel\\n"\nprintf "private-doctor-sentinel\\n" >&2\nreturn 23\n' >"$HOME/.zshrc"
      ;;
  esac
  exit_code=0
  doctor "${options[@]}" >"$TMP_ROOT/startup.json" 2>"$TMP_ROOT/startup.err" || exit_code=$?
  if ! /usr/bin/python3 - "$TMP_ROOT/startup.json" "$expected" "$exit_code" "$scenario" <<'PY'; then
import json
import sys

report = json.load(open(sys.argv[1]))
expected, code, scenario = sys.argv[2:]
fzf = [item["state"] for item in report["results"] if item["name"] == "zsh-fzf-history"]
assert fzf == (["warn"] if scenario == "fzf-unavailable-widget" else []), report
checks = [item for item in report["results"] if item["name"] in {"zsh-syntax", "zsh-startup"}]
assert checks, report
if expected == "pass":
    assert code == "0" and report["healthy"] is True, report
    assert all(item["state"] == "pass" for item in checks), checks
else:
    assert code == "1" and report["healthy"] is False, report
    assert any(item["state"] == "fail" for item in checks), checks
PY
    printf 'Doctor startup regression failed: %s\n' "$scenario" >&2
    ((startup_failures += 1))
  fi
  if grep -Fq private-doctor-sentinel "$TMP_ROOT/startup.json" "$TMP_ROOT/startup.err"; then
    printf 'Doctor exposed startup output: %s\n' "$scenario" >&2
    ((startup_failures += 1))
  fi
done
[[ "$selection_failures" == 0 && "$startup_failures" == 0 ]]

# Doctor must validate schema-1 decisions across all supported backends, not only gcm/nvim.
PLAN_FILE="$TMP_ROOT/multi-backend-plan.json"
/usr/bin/python3 - "$PLAN_FILE" <<'PY'
import json
import sys

tools = {
    "core.github_cli": ("binary", "2.103.3", "install", "missing", None, "", "install"),
    "cloud.kubectl": ("binary", "1.37.2", "update verified", "verified-dotfiles", "/mock/kubectl", "1.37.1", "update"),
    "cloud.azure_cli": ("apt", "distro", "update via signed APT", "apt", "/usr/bin/az", "2.60.0", "update"),
    "languages.go": ("archive", "1.27.3", "skip; preserve equal/newer", "unchanged", "/mock/go", "1.27.3", "noop"),
    "ai_tools.claude_cli": ("npm", "2.1.319", "skip; preserve unowned", "unowned", "/mock/claude", "2.1.0", "preserve"),
    "ai_tools.graphify": ("uv", "0.9.104", "install", "missing", None, "", "install"),
    "editor.neovim": ("archive", "0.12.6", "skip; preserve equal/newer", "unchanged", "/mock/nvim", "0.12.6", "noop"),
    "system.git_credential_manager": ("dpkg", "3.0.2", "preserve distro", "distro", "/usr/bin/git-credential-manager", "3.0.0", "preserve"),
}
payload = {"schema": 1, "tools": {}}
for ident, (backend, target, action, ownership, path, current, op) in tools.items():
    payload["tools"][ident] = {
        "id": ident,
        "target": target,
        "action": action,
        "ownership": ownership,
        "path": path,
        "current": current,
        "decision": {
            "schema": 1,
            "operation": op,
            "reason": action,
            "backend": backend,
            "target": target,
            "integrity": "pinned-sha256",
            "evidence": {"ownership": ownership, "path": path, "version": current},
        },
    }
with open(sys.argv[1], "w") as handle:
    json.dump(payload, handle)
PY
valid_plan_json="$(
  DOTFILES_VERSION_PLAN="$PLAN_FILE" \
    "$DOTFILES_SOURCE_DIR/scripts/doctor.sh" --sections detect --quick --json
)"
/usr/bin/python3 - "$valid_plan_json" <<'PY'
import json
import sys

report = json.loads(sys.argv[1])
assert report["healthy"] is True, report
assert any(
    item["name"] == "install-decisions"
    and item["state"] == "pass"
    and "8 tools" in item["detail"]
    for item in report["results"]
), report
PY
for mutation in \
  '.tools["cloud.kubectl"].decision.target = "9.9.9"' \
  'del(.tools["ai_tools.claude_cli"].decision)' \
  '.tools["cloud.azure_cli"].decision.operation = "bogus"' \
  '.tools["languages.go"].decision.evidence.path = "/other/go"'; do
  jq "$mutation" "$PLAN_FILE" >"$TMP_ROOT/bad-plan.json"
  bad_json="$(
    DOTFILES_VERSION_PLAN="$TMP_ROOT/bad-plan.json" \
      "$DOTFILES_SOURCE_DIR/scripts/doctor.sh" --sections detect --quick --json || true
  )"
  /usr/bin/python3 - "$bad_json" "$mutation" <<'PY'
import json
import sys

report = json.loads(sys.argv[1])
assert report["healthy"] is False, (sys.argv[2], report)
assert any(
    item["name"] == "install-decisions" and item["state"] == "fail"
    for item in report["results"]
), (sys.argv[2], report)
PY
done

# A live server using the old shared name must survive both probe outcomes.
(
  export TMUX_TMPDIR="$TMP_ROOT"
  unset TMUX
  tmux -L dotfiles-doctor -f /dev/null new-session -d -s sentinel 'sleep 60'
  trap 'tmux -L dotfiles-doctor kill-server 2>/dev/null || true' EXIT
  printf 'run-shell "touch %s"\n' "$TMP_ROOT/unwanted" >"$HOME/.tmux.conf"
  doctor --sections tmux --json >"$TMP_ROOT/probe.json" || true
  jq -e '.results[] | select(.name=="tmux-config" and (.detail | contains("accepted")))' "$TMP_ROOT/probe.json" >/dev/null
  [[ ! -e "$TMP_ROOT/unwanted" ]]
  printf 'not-a-valid-tmux-command\n' >"$HOME/.tmux.conf"
  doctor --sections tmux --json >"$TMP_ROOT/probe.json" || true
  jq -e '.results[] | select(.name=="tmux-config" and .state=="fail")' "$TMP_ROOT/probe.json" >/dev/null
  tmux -L dotfiles-doctor has-session -t sentinel
)
(
  source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"
  for tool in good edited missing legacy redirected; do
    printf 'original\n' >"$HOME/$tool"
    record_install "$tool" 1 test "$HOME/$tool"
  done
  record_install package 1 test "manager:fixture"
  rm -f "$HOME/missing" "$(ownership_stamp "$HOME/legacy")"
  printf 'changed\n' >"$HOME/edited"
  mv "$(ownership_stamp "$HOME/redirected")" "$TMP_ROOT/stamp"
  ln -s "$TMP_ROOT/stamp" "$(ownership_stamp "$HOME/redirected")"
  before="$(managed_target_digest "$DOTFILES_STATE_DIR")"
  if doctor --sections detect --json --ownership >"$TMP_ROOT/ownership.json"; then exit 1; fi
  [[ "$(managed_target_digest "$DOTFILES_STATE_DIR")" == "$before" ]]
  jq -e '[.results[].name | select(startswith("ownership-"))] | sort ==
    ["ownership-missing","ownership-modified","ownership-unsafe","ownership-unverifiable","ownership-verified"]' \
    "$TMP_ROOT/ownership.json" >/dev/null
)
rm -f "$DOTFILES_STATE_DIR/installed.tsv"

# Missing $STATE_ROOT must remain absent (doctor.sh stays strictly read-only).
missing_state_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$TMP_ROOT/missing-state" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections detect --quick --json
)"
[[ ! -e "$TMP_ROOT/missing-state" ]]
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert any(
    item["name"] == "state-directory" and item["state"] == "warn"
    for item in report["results"]
), report
' <<<"$missing_state_json"

# Missing ~/.tmux.conf without --quick must fail cleanly and still emit valid --json.
rm -f "$HOME/.tmux.conf"
tmux_exit=0
missing_tmux_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$DOTFILES_STATE_DIR" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections tmux --json
)" || tmux_exit=$?
[[ "$tmux_exit" == 1 ]]
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["healthy"] is False, report
assert any(
    item["name"] == "tmux-config" and item["state"] == "fail"
    for item in report["results"]
), report
' <<<"$missing_tmux_json"

# Secret boundary check detects files nested deeper than maxdepth 2.
mkdir -p "$TMP_ROOT/source/a/b/c"
touch "$TMP_ROOT/source/a/b/c/key.txt"
nested_secret_json="$(
  HOME="$TMP_ROOT/home" \
    DOTFILES_SOURCE_DIR="$TMP_ROOT/source" \
    DOTFILES_STATE_DIR="$DOTFILES_STATE_DIR" \
    PATH="$TMP_ROOT/bin:$SYSTEM_PATH" \
    "$DOTFILES_DIR/scripts/doctor.sh" --sections detect --quick --json || true
)"
rm -rf "$TMP_ROOT/source/a"
python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["healthy"] is False, report
assert any(
    item["name"] == "secret-boundary" and item["state"] == "fail"
    for item in report["results"]
), report
' <<<"$nested_secret_json"

printf 'Dot doctor source recovery test passed\n'
