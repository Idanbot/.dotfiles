#!/usr/bin/env bash
# Update chezmoi external refs and their SHA256 pins as one transaction.

set -euo pipefail

DOTFILES_DIR="${DOTFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MODE=check
case "${1:-}" in
  --apply) MODE=apply ;;
  --check | '') MODE=check ;;
  -h | --help)
    printf 'Usage: scripts/update-externals.sh [--check|--apply]\n'
    exit 0
    ;;
  *)
    printf 'Unknown option: %s\n' "$1" >&2
    exit 2
    ;;
esac

SOURCE="$DOTFILES_DIR/.chezmoiexternal.yaml"
PACKAGES_FILE="$DOTFILES_DIR/packages.yaml"
[[ -f "$SOURCE" ]] || {
  printf 'Missing externals manifest: %s\n' "$SOURCE" >&2
  exit 1
}
[[ -f "$PACKAGES_FILE" ]] || {
  printf 'Missing package manifest: %s\n' "$PACKAGES_FILE" >&2
  exit 1
}

WORK_DIR="$(mktemp -d)"
WORK_EXTERNALS="$WORK_DIR/.chezmoiexternal.yaml"
WORK_PACKAGES="$WORK_DIR/packages.yaml"
cp "$SOURCE" "$WORK_EXTERNALS"
cp "$PACKAGES_FILE" "$WORK_PACKAGES"
trap 'rm -rf "$WORK_DIR"' EXIT

CURL_ARGS=(--proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 180 --retry 3 --retry-all-errors -fsSL)
GITHUB_API_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [[ -n "$GITHUB_API_TOKEN" ]]; then
  API_HEADERS=(-H "Authorization: Bearer $GITHUB_API_TOKEN")
else
  API_HEADERS=()
fi

latest_release() {
  local repo="$1" api_json="$WORK_DIR/api-release.json"
  curl "${CURL_ARGS[@]}" "${API_HEADERS[@]}" \
    "https://api.github.com/repos/$repo/releases/latest" >"$api_json" || return 1
  /usr/bin/python3 -B - "$api_json" <<'PY'
import json
import re
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
if not isinstance(data, dict) or data.get("draft") or data.get("prerelease"):
    raise SystemExit(1)
tag = data.get("tag_name")
if (
    not isinstance(tag, str)
    or ".." in tag
    or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}", tag)
):
    raise SystemExit(1)
print(tag)
PY
}

latest_commit() {
  local repo="$1" repo_json="$WORK_DIR/api-repo.json" commit_json="$WORK_DIR/api-commit.json" branch_encoded
  curl "${CURL_ARGS[@]}" "${API_HEADERS[@]}" \
    "https://api.github.com/repos/$repo" >"$repo_json" || return 1
  branch_encoded="$(
    /usr/bin/python3 -B - "$repo_json" <<'PY'
import json
import sys
from pathlib import Path
from urllib.parse import quote

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
branch = data.get("default_branch") if isinstance(data, dict) else None
if (
    not isinstance(branch, str)
    or not branch
    or len(branch) > 255
    or ".." in branch
    or any(ord(ch) <= 32 or ch in "?#\\~" for ch in branch)
):
    raise SystemExit(1)
print(quote(branch, safe=""))
PY
  )" || return 1
  curl "${CURL_ARGS[@]}" "${API_HEADERS[@]}" \
    "https://api.github.com/repos/$repo/commits/$branch_encoded" >"$commit_json" || return 1
  /usr/bin/python3 -B - "$commit_json" <<'PY'
import json
import re
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
sha = data.get("sha") if isinstance(data, dict) else None
if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
    raise SystemExit(1)
print(sha)
PY
}

set_yaml_scalars() {
  /usr/bin/python3 -B - "$@" <<'PY'
import json
import os
import sys
import tempfile
from pathlib import Path

import yaml


def scalar_node(document, keys):
    node = yaml.compose(document, Loader=yaml.BaseLoader)
    for key in keys:
        if not isinstance(node, yaml.MappingNode):
            raise ValueError(f"Expected mapping before {'.'.join(keys)}")
        matches = [value for name, value in node.value if name.value == key]
        if len(matches) != 1:
            raise ValueError(f"Missing or duplicate YAML key: {'.'.join(keys)}")
        node = matches[0]
    if not isinstance(node, yaml.ScalarNode):
        raise ValueError(f"Expected scalar at {'.'.join(keys)}")
    return node


path = Path(sys.argv[1])
document = path.read_text(encoding="utf-8")
edits = []
for raw_spec in sys.argv[2:]:
    keys_json, value, quote_flag = raw_spec.split("\t", 2)
    node = scalar_node(document, json.loads(keys_json))
    replacement = json.dumps(value) if quote_flag == "true" or node.style else value
    edits.append((node.start_mark.index, node.end_mark.index, replacement))
edits.sort(reverse=True)
previous = len(document) + 1
for start, end, replacement in edits:
    if end >= previous:
        raise ValueError("Overlapping YAML updates")
    document = document[:start] + replacement + document[end:]
    previous = start
yaml.safe_load(document)
fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(document)
    os.chmod(temporary, path.stat().st_mode & 0o777)
    os.replace(temporary, path)
finally:
    Path(temporary).unlink(missing_ok=True)
PY
}

update_entry() {
  local target="$1" repo="$2" ref_type="$3" ref url tmp sha fzf_version
  if [[ "$ref_type" == commit ]]; then
    ref="$(latest_commit "$repo")"
    url="https://codeload.github.com/$repo/tar.gz/$ref"
  else
    ref="$(latest_release "$repo")"
    url="https://codeload.github.com/$repo/tar.gz/refs/tags/$ref"
  fi
  [[ -n "$ref" ]] || {
    printf 'Could not resolve %s\n' "$repo" >&2
    return 1
  }
  tmp="$WORK_DIR/archive.tar.gz"
  curl "${CURL_ARGS[@]}" -o "$tmp" "$url" || {
    rm -f "$tmp"
    return 1
  }
  sha="$(sha256sum "$tmp" | awk '{print $1}')"
  rm -f "$tmp"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || {
    printf 'Invalid archive digest for %s\n' "$target" >&2
    return 1
  }

  set_yaml_scalars "$WORK_EXTERNALS" \
    "$(printf '["%s","url"]\t%s\ttrue' "$target" "$url")" \
    "$(printf '["%s","checksum","sha256"]\t%s\ttrue' "$target" "$sha")"

  if [[ "$target" == .fzf ]]; then
    fzf_version="${ref#v}"
    if [[ ! "$fzf_version" =~ ^[0-9]+([.][0-9]+)+$ ]]; then
      printf 'Invalid fzf release version: %s\n' "$ref" >&2
      return 1
    fi
    set_yaml_scalars "$WORK_PACKAGES" \
      "$(printf '["core","fzf"]\t%s\ttrue' "$fzf_version")"
  fi

  printf '%s -> %s\n' "$target" "$ref"
}

update_entry .oh-my-zsh ohmyzsh/ohmyzsh commit
update_entry .oh-my-zsh/custom/plugins/zsh-autosuggestions zsh-users/zsh-autosuggestions release
update_entry .oh-my-zsh/custom/plugins/zsh-syntax-highlighting zsh-users/zsh-syntax-highlighting release
update_entry .oh-my-zsh/custom/plugins/fzf-tab Aloxaf/fzf-tab release
update_entry .oh-my-zsh/custom/plugins/you-should-use MichaelAquilina/zsh-you-should-use release
update_entry .tmux/plugins/tpm tmux-plugins/tpm release
update_entry .tmux/plugins/tmux-prefix-highlight tmux-plugins/tmux-prefix-highlight commit
update_entry .tmux/plugins/tmux-resurrect tmux-plugins/tmux-resurrect commit
update_entry .tmux/plugins/tmux-continuum tmux-plugins/tmux-continuum commit
update_entry .tmux/plugins/tmux-battery tmux-plugins/tmux-battery commit
update_entry .fzf junegunn/fzf release

externals_changed=false
packages_changed=false
cmp -s "$SOURCE" "$WORK_EXTERNALS" || externals_changed=true
cmp -s "$PACKAGES_FILE" "$WORK_PACKAGES" || packages_changed=true

if [[ "$externals_changed" == false && "$packages_changed" == false ]]; then
  printf 'External pins are current\n'
  exit 0
fi

if [[ "$MODE" != apply ]]; then
  [[ "$externals_changed" == false ]] || diff -u "$SOURCE" "$WORK_EXTERNALS" || true
  [[ "$packages_changed" == false ]] || diff -u "$PACKAGES_FILE" "$WORK_PACKAGES" || true
  exit 3
fi

atomic_install_file() {
  local src="$1" dest="$2" temp
  temp="$(mktemp "${dest}.tmp.XXXXXX")"
  if ! cp "$src" "$temp" || ! chmod --reference="$dest" "$temp" || ! mv -f "$temp" "$dest"; then
    rm -f "$temp"
    return 1
  fi
}

backup_dir="$WORK_DIR/backup"
mkdir -p "$backup_dir/docs"
for rel in .chezmoiexternal.yaml packages.yaml packages.lock docs/tool-inventory.md README.md; do
  if [[ -f "$DOTFILES_DIR/$rel" ]]; then
    cp "$DOTFILES_DIR/$rel" "$backup_dir/$rel"
  fi
done

restore_backup() {
  local rel
  for rel in .chezmoiexternal.yaml packages.yaml packages.lock docs/tool-inventory.md README.md; do
    if [[ -f "$backup_dir/$rel" ]]; then
      atomic_install_file "$backup_dir/$rel" "$DOTFILES_DIR/$rel" || cp "$backup_dir/$rel" "$DOTFILES_DIR/$rel" || true
    fi
  done
}

if ! atomic_install_file "$WORK_EXTERNALS" "$SOURCE"; then
  restore_backup
  exit 1
fi

if [[ "$packages_changed" == true ]]; then
  export DOTFILES_DIR
  if ! atomic_install_file "$WORK_PACKAGES" "$PACKAGES_FILE" ||
    ! "$DOTFILES_DIR/scripts/generate-package-lock.sh" ||
    ! "$DOTFILES_DIR/scripts/generate-tool-inventory.sh"; then
    restore_backup
    exit 1
  fi
fi

printf 'Updated external refs and checksums\n'
