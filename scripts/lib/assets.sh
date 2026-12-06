#!/usr/bin/env bash
# Internal asset and desktop file helpers; source scripts/lib.sh as the public entry point.

json_boolean_destination_safe() {
  local target="$1" directory
  directory="$(dirname "$target")" || return 1
  [[ "$target" == /* && ! -L "$target" && (! -e "$target" || -f "$target") &&
    "$(realpath -m -- "$directory")" == "$directory" ]]
}

set_json_boolean_preserving() (
  local target="$1" key="$2" value="$3" directory tmp
  umask 077
  [[ "$value" == true || "$value" == false ]] || return 2
  json_boolean_destination_safe "$target" || return 1
  if [[ -e "$target" ]]; then
    [[ -w "$target" ]] || return 1
    jq -e 'type == "object"' "$target" >/dev/null 2>&1 || return 1
  fi

  directory="$(dirname "$target")" || return 1
  mkdir -p -- "$directory" || return 1
  tmp="$(mktemp "${target}.XXXXXX")" || return 1
  trap 'rm -f -- "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -e "$target" ]]; then
    jq --arg key "$key" --argjson value "$value" '.[$key] = $value' \
      "$target" >"$tmp" 2>/dev/null || return 1
  else
    jq -n --arg key "$key" --argjson value "$value" '{($key): $value}' >"$tmp" 2>/dev/null || return 1
  fi
  jq -e 'type == "object"' "$tmp" >/dev/null 2>&1 || return 1
  chmod 600 "$tmp" || return 1
  json_boolean_destination_safe "$target" || return 1
  mv -Tf -- "$tmp" "$target" || return 1
)

nerd_font_files_present() {
  local name="$1" directory="${2:-$HOME/.local/share/fonts/$1}"
  [[ -d "$directory" ]] || return 1
  find "$directory" -maxdepth 1 -type f -size +0 \
    \( -iname "${name}NerdFont*.otf" -o -iname "${name}NerdFont*.ttf" \) \
    -print -quit 2>/dev/null | grep -q .
}

nerd_font_registered() {
  local name="$1"
  command_exists fc-list &&
    fc-list 2>/dev/null | grep -Fi "${name} Nerd Font" >/dev/null
}

install_verified_file() {
  managed_operation _install_verified_file "$@"
}

_install_verified_file() {
  local url="$1" destination="$2" checksum="$3" tool="$4" version="$5" owner="$6"
  if ! managed_file_can_update "$destination"; then
    log_warn "Preserving $tool: file is unowned, modified, nonregular, or redirected; manual migration required"
    ((_PRESERVED++)) || true
    return 0
  fi
  if [[ -f "$destination" ]] && sha256_matches "$destination" "$checksum"; then
    log_skip "$tool already verified"
    return 0
  fi
  _publish_verified_file "$url" "$destination" "$checksum" "$tool" "$version" "$owner" || return 1
  ((_INSTALLED++)) || true
  log_success "$tool installed"
}

_publish_verified_file() (
  local url="$1" destination="$2" checksum="$3" tool="$4" version="$5" owner="$6" temporary
  temporary="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$temporary"' EXIT
  download_verified "$url" "$temporary/candidate" "sha256:$checksum" "${destination##*/}" || return 1
  install_managed_file "$temporary/candidate" "$destination" "$tool" "$version" "$owner" 600
)

install_kitty_launcher() {
  managed_operation _install_kitty_launcher "$@"
}

_install_kitty_launcher() {
  local application="$1" name="$2" version="$3" source destination
  [[ "$name" == kitty.desktop || "$name" == kitty-open.desktop ]] || return 2
  source="$application/share/applications/$name"
  destination="$HOME/.local/share/applications/$name"
  [[ -f "$source" ]] || return 0
  if ! managed_file_can_update "$destination"; then
    log_warn "Preserving $name: desktop launcher is unowned, modified, nonregular, or redirected"
    ((_PRESERVED++)) || true
    return 0
  fi
  _publish_kitty_launcher "$source" "$destination" "$application" "$version"
}

_publish_kitty_launcher() (
  local source="$1" destination="$2" application="$3" version="$4" temporary
  temporary="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$temporary"' EXIT
  /usr/bin/python3 - "$source" "$temporary/candidate" "$application" <<'PY' || return 1
import configparser
from pathlib import Path
import sys

source, output, application = sys.argv[1:]
config = configparser.ConfigParser(interpolation=None, strict=False)
config.optionxform = str
with open(source) as stream:
    config.read_file(stream)
binary = str(Path(application) / "bin/kitty").replace("%", "%%")
for char in ("\\", '"', "`", "$"):
    binary = binary.replace(char, "\\" + char)
for section in config.values():
    command = section.get("Exec", "")
    if command == "kitty" or command.startswith("kitty "):
        section["Exec"] = '"' + binary + '"' + command[len("kitty"):]
    if section.get("TryExec") == "kitty":
        section["TryExec"] = str(Path(application) / "bin/kitty")
    if section.get("Icon") == "kitty":
        section["Icon"] = str(Path(application) / "share/icons/hicolor/256x256/apps/kitty.png")
with open(output, "w") as stream:
    config.write(stream)
PY
  install_managed_file "$temporary/candidate" "$destination" kitty-launcher "$version" github:kovidgoyal/kitty 644
)
