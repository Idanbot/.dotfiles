#!/usr/bin/env bash
set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
INSTALL="$DOTFILES_DIR/scripts/install.sh"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT

for profile in minimal base developer agent cloud full; do
  file="$DOTFILES_DIR/profiles/$profile.conf"
  [[ -f "$file" ]]
  grep -Fxq "name=$profile" "$file"
  sections="$(sed -n 's/^sections=//p' "$file")"
  output="$($INSTALL --profile "$profile" --print-plan)"
  grep -Fxq "profile=$profile" <<<"$output"
  grep -Fxq "sections=$sections" <<<"$output"
  standalone="$(cd "$temporary" && HOME="$temporary" DOTFILES_SOURCE_OVERRIDE='' bash -s -- --profile "$profile" --print-plan <"$INSTALL")"
  [[ "$standalone" == "$output" ]]
done

[[ "$("$INSTALL" --full --print-plan)" == "$("$INSTALL" --profile full --print-plan)" ]]

full_count="$(tr ',' '\n' < <(sed -n 's/^sections=//p' "$DOTFILES_DIR/profiles/full.conf") | wc -l)"
[[ "$full_count" -eq 17 ]]

# --profile minimal acceptance passes with only detect+core commands (without terminal tools).
min_home="$temporary/min-home"
min_state="$temporary/min-state"
core_bin="$temporary/core-bin"
posix_bin="$temporary/posix-bin"
mkdir -p "$min_home/.git" "$min_state" "$core_bin" "$posix_bin"
chmod 700 "$min_state"
for tool in chezmoi git gh bwrap curl wget jq yq make unzip zoxide direnv delta hyperfine duf; do
  printf '#!/bin/sh\nexit 0\n' >"$core_bin/$tool"
  chmod 755 "$core_bin/$tool"
done
for util in awk basename bash cat chmod cut date dirname find grep head mkdir mktemp paste printf python3 readlink rm sed stat tr touch wc; do
  util_path="$(command -v "$util" || true)"
  [[ -n "$util_path" ]] && ln -sf "$util_path" "$posix_bin/$util"
done
min_doctor_json="$(
  HOME="$min_home" \
    DOTFILES_STATE_DIR="$min_state" \
    DOTFILES_SOURCE_DIR="$DOTFILES_DIR" \
    PATH="$core_bin:$posix_bin" \
    "$DOTFILES_DIR/scripts/doctor.sh" --acceptance --sections detect,core --quick --json
)"
/usr/bin/python3 - "$min_doctor_json" <<'PY'
import json
import sys

report = json.loads(sys.argv[1])
assert report["healthy"] is True, report
assert report["failures"] == 0, report
names = {item["name"]: item["state"] for item in report["results"]}
assert names.get("bwrap") == "pass", names
for terminal_tool in ("rg", "fdfind", "batcat", "btop"):
    assert terminal_tool not in names, (terminal_tool, names)
PY

printf 'Profile test passed\n'
