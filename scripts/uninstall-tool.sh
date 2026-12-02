#!/usr/bin/env bash
# Remove only paths recorded in the managed-install ledger.

set -euo pipefail
DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

INCLUDE_PACKAGES=false
DRY_RUN=false
TOOL=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --include-packages)
      INCLUDE_PACKAGES=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h | --help)
      printf 'Usage: scripts/uninstall-tool.sh [--dry-run] [--include-packages] <tool>\n'
      exit 0
      ;;
    -*)
      printf 'Unknown option: %s\n' "$1" >&2
      exit 2
      ;;
    *)
      TOOL="$1"
      shift
      ;;
  esac
done
[[ -n "$TOOL" ]] || {
  printf 'A tool name is required\n' >&2
  exit 2
}

STATE_ROOT="${DOTFILES_STATE_DIR:-$HOME/.local/state/dotfiles}"
if [[ "$DRY_RUN" == false ]]; then
  state_operation_lock "$STATE_ROOT"
fi
managed_operation_lock
LEDGER="$STATE_ROOT/installed.tsv"
[[ -f "$LEDGER" ]] || {
  printf 'No managed-install ledger exists\n' >&2
  exit 1
}

safe_target() {
  local target="$1" parent
  [[ -n "$target" && "$target" == /* && "$target" != */ && "$target" != */. && "$target" != */.. ]] || return 1
  [[ "$target" == "$HOME/.local/"* ||
    "$target" == "$HOME/.cargo/"* ||
    "$target" == /usr/local/* ||
    "$target" == "$HOME/.fzf/bin/"* ||
    "$target" == "$HOME/.config/btop/themes/"* ||
    "$target" == "$HOME/.config/kitty/themes/"* ||
    "$target" == "$HOME/.config/lazygit/config.yml" ]] || return 1
  parent="$(realpath -m -- "$(dirname "$target")")" || return 1
  [[ "$parent" == "$(dirname "$target")" ]] || return 1
}

remove_path() {
  local target="$1"
  if ((EUID != 0)) && { [[ "$target" == /usr/local/* || ! -w "$(dirname "$target")" ]] ||
    [[ -d "$target" && ! -L "$target" && (! -w "$target" || ! -O "$target") ]]; }; then
    sudo rm -rf -- "$target"
  else
    rm -rf -- "$target"
  fi
}

remove_unreferenced_stamp() {
  local target="$1"
  [[ "$target" == /* ]] || return 0
  if [[ -f "$LEDGER" ]] &&
    awk -F '\t' -v target="$target" '$4 == target { found = 1 } END { exit !found }' "$LEDGER"; then
    return 0
  fi
  rm -f -- "$(ownership_stamp "$target")"
}

matches="$(awk -F '\t' -v tool="$TOOL" '$1 == tool' "$LEDGER")"
[[ -n "$matches" ]] || {
  printf '%s is not recorded as managed\n' "$TOOL"
  exit 0
}
if [[ "$TOOL" == kitty ]]; then
  matches="$(
    awk -F '\t' -v home="$HOME" '
      ($1 == "kitty" ||
        ($1 == "kitten" && $3 == "symlink" && $4 == home "/.local/bin/kitten") ||
        ($1 == "kitty-launcher" && $3 == "github:kovidgoyal/kitty")) &&
        !seen[$1 SUBSEP $4]++
    ' "$LEDGER"
  )"
fi

# Authorize the complete plan before deleting even a shim or a ledger entry.
declare -A groups=() packages=() roots=() bins=() payloads=() bindings=()
npm_mutated_paths=()
while IFS=$'\t' read -r tool _version owner target _section _installed_at; do
  kind="" package="" pkg=""
  case "$owner" in
    npm:*)
      kind=npm
      package="${owner#npm:}"
      ;;
    npm)
      safe_target "$target" && assert_owned_target "$target" || exit 1
      npm_mutated_paths+=("$target")
      continue
      ;;
    uv:*)
      kind=uv
      package="${owner#uv:}"
      ;;
    uv-python)
      kind=python
      package="${target##*/}"
      ;;
    uv)
      kind=uv
      package="$tool"
      [[ "$tool" != python ]] || {
        kind=python
        package="${target##*/}"
      }
      ;;
    omp:*)
      kind=omp
      package="${owner#omp:}"
      ;;
    uvx | apt) continue ;;
    dpkg | dpkg:*)
      if [[ "$owner" == dpkg:* ]]; then
        pkg="${owner#dpkg:}"
        [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || {
          printf 'Refusing invalid dpkg package name: %s\n' "$pkg" >&2
          exit 1
        }
      elif [[ "$target" != /* ]]; then
        pkg="$target"
        [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || {
          printf 'Refusing invalid dpkg package name: %s\n' "$pkg" >&2
          exit 1
        }
      fi
      if [[ "$INCLUDE_PACKAGES" == true && "$target" == /* ]]; then
        assert_owned_target "$target" || exit 1
        if [[ -e "$target" || -L "$target" ]]; then
          if [[ "$owner" == dpkg:* ]]; then
            if ! dpkg-query -S "$(readlink -f -- "$target")" 2>/dev/null |
              awk -F: -v pkg="$pkg" '$1 == pkg { found = 1 } END { exit !found }'; then
              printf 'Refusing dpkg uninstall: %s is no longer owned by package %s\n' "$target" "$pkg" >&2
              exit 1
            fi
          else
            pkg="$(dpkg-query -S "$(readlink -f -- "$target")" 2>/dev/null | awk -F: 'NR == 1 { print $1 }')"
            [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || {
              printf 'Refusing dpkg uninstall: cannot determine owning package for %s\n' "$target" >&2
              exit 1
            }
          fi
        fi
      fi
      continue
      ;;
    rustup)
      printf 'Refusing partial Rust uninstall: remove toolchains or the manager through rustup\n' >&2
      exit 1
      ;;
    agent-skill:*) [[ "$target" == "$HOME/.agents/skills/$tool" ]] && assert_owned_target "$target" || exit 1 ;;
    *) safe_target "$target" && assert_owned_target "$target" || exit 1 ;;
  esac
  [[ -n "$kind" ]] || continue
  if [[ -z "${groups[$owner]:-}" ]]; then
    manager_scope "$kind" "$package" "$tool" && manager_assert_owned "$owner" || {
      printf 'Refusing uninstall: %s package scope or ownership is unverifiable\n' "$tool" >&2
      exit 1
    }
    [[ -d "$MANAGER_TARGET" ]] || {
      printf 'Package payload is absent: %s\n' "$tool" >&2
      exit 1
    }
    groups[$owner]="$kind" packages[$owner]="$package"
    roots[$owner]="$MANAGER_ROOT" bins[$owner]="$MANAGER_BINS"
    payloads[$owner]="$MANAGER_TARGET"
    bindings[$owner]="$(printf '%s\n' "${MANAGER_PATHS[@]}")"
    if [[ "$kind" == npm ]]; then
      npm_mutated_paths+=("$MANAGER_ROOT" "$MANAGER_TARGET" "${MANAGER_PATHS[@]}")
    fi
  fi
  grep -Fxq -- "$target" <<<"${bindings[$owner]}" || {
    printf 'Refusing ledger destination outside the native package scope\n' >&2
    exit 1
  }
done <<<"$matches"

refresh_node_rows=()
if [[ "$DRY_RUN" == false && ${#npm_mutated_paths[@]} -gt 0 ]]; then
  while IFS=$'\t' read -r n_tool n_ver n_owner n_target n_section _n_at; do
    [[ "$n_owner" == node-dist && "$n_target" == /* && -d "$n_target" ]] || continue
    for mutated in "${npm_mutated_paths[@]}"; do
      if [[ "$mutated" == "$n_target" || "$mutated" == "$n_target/"* ]]; then
        if target_is_owned "$n_target"; then
          refresh_node_rows+=("${n_tool}"$'\t'"${n_ver}"$'\t'"${n_owner}"$'\t'"${n_target}"$'\t'"${n_section}")
        fi
        break
      fi
    done
  done <"$LEDGER"
fi

# A manager owns the package as a unit, even when the ledger lists many commands.
for owner in "${!groups[@]}"; do
  kind="${groups[$owner]}" package="${packages[$owner]}"
  if [[ "$DRY_RUN" == true ]]; then
    case "$kind" in
      npm) printf 'would npm uninstall %s\n' "$package" ;;
      uv) printf 'would uv tool uninstall %s\n' "$package" ;;
      python) printf 'would uv python uninstall %s\n' "$package" ;;
      omp) printf 'would omp plugin uninstall %s\n' "$package" ;;
    esac
    continue
  fi
  case "$kind" in
    npm) run_manager npm uninstall --global --prefix "${roots[$owner]}" --no-audit --no-fund "$package" ;;
    uv) UV_TOOL_DIR="${roots[$owner]}" UV_TOOL_BIN_DIR="${bins[$owner]}" run_manager uv tool uninstall "$package" ;;
    python) UV_PYTHON_INSTALL_DIR="${roots[$owner]}" run_manager uv python uninstall "$package" ;;
    omp)
      run_manager omp plugin uninstall "$package"
      rm -f -- "$(omp_plugin_validation_path "$package")"
      ;;
  esac
  if [[ -e "${payloads[$owner]}" || -L "${payloads[$owner]}" ]]; then
    printf 'Manager left the package installed; receipts preserved for %s\n' "$tool" >&2
    exit 1
  fi
  while IFS= read -r target; do
    # Native managers normally remove these links; clean only verified leftovers.
    [[ ! -L "$target" || -e "$target" ]] || rm -f -- "$target"
  done <<<"${bindings[$owner]}"
done

while IFS=$'\t' read -r tool _version owner target _section _installed_at; do
  case "$owner" in
    uvx)
      printf 'preserved shared UV cache for %s; removing only its ledger entry\n' "$tool"
      ;;
    apt)
      if [[ "$INCLUDE_PACKAGES" == true ]]; then
        if [[ "$DRY_RUN" == true ]]; then
          printf 'would apt remove %s\n' "$target"
        else
          apt_env apt-get remove -y "$target"
        fi
      else
        printf 'preserved apt package %s (use --include-packages to remove)\n' "$target"
        continue
      fi
      ;;
    npm:* | uv-python | uv | uv:* | omp:*) ;;
    agent-skill:*)
      [[ "$target" == "$HOME/.agents/skills/$tool" ]] || {
        printf 'Refusing unsafe agent skill path: %s\n' "$target" >&2
        exit 1
      }
      assert_owned_target "$target"
      if [[ "$DRY_RUN" == true ]]; then
        printf 'would remove %s\n' "$target"
      else
        remove_path "$target"
        printf 'removed %s\n' "$target"
      fi
      ;;
    dpkg | dpkg:*)
      if [[ "$owner" == dpkg:* ]]; then
        pkg="${owner#dpkg:}"
      elif [[ "$target" == /* ]]; then
        pkg="$(dpkg-query -S "$(readlink -f -- "$target")" 2>/dev/null | awk -F: 'NR == 1 { print $1 }')"
        [[ -n "$pkg" ]] || pkg="$tool"
      else
        pkg="$target"
      fi
      if [[ "$INCLUDE_PACKAGES" == true ]]; then
        if [[ "$DRY_RUN" == true ]]; then
          printf 'would apt remove %s\n' "$pkg"
        else
          apt_env apt-get remove -y "$pkg"
        fi
      else
        printf 'preserved dpkg package %s (use --include-packages to remove)\n' "$pkg"
        continue
      fi
      ;;
    *)
      safe_target "$target" || {
        printf 'Refusing unsafe ledger path: %s\n' "$target" >&2
        exit 1
      }
      assert_owned_target "$target"
      if [[ "$owner" == aws-installer && "$target" == /usr/local/aws-cli ]]; then
        for aws_link in /usr/local/bin/aws /usr/local/bin/aws_completer; do
          [[ -L "$aws_link" ]] || continue
          assert_canonical_parent "$aws_link" || exit 1
          resolved_aws="$(readlink -f -- "$aws_link" 2>/dev/null || true)"
          if [[ "$resolved_aws" == /usr/local/aws-cli/* ]]; then
            if [[ "$DRY_RUN" == true ]]; then
              printf 'would remove %s\n' "$aws_link"
            else
              remove_path "$aws_link"
              printf 'removed %s\n' "$aws_link"
            fi
          fi
        done
      fi
      if [[ "$DRY_RUN" == true ]]; then
        printf 'would remove %s\n' "$target"
      else
        remove_path "$target"
        printf 'removed %s\n' "$target"
      fi
      ;;
  esac
  if [[ "$DRY_RUN" == false ]]; then
    forget_install "$tool" "$target"
    remove_unreferenced_stamp "$target"
  fi
done <<<"$matches"

if [[ "$DRY_RUN" == false ]]; then
  for owner in "${!groups[@]}"; do
    while IFS= read -r target; do
      [[ -n "$target" ]] || continue
      remove_unreferenced_stamp "$target"
    done <<<"${bindings[$owner]}"
  done
  for node_row in "${refresh_node_rows[@]}"; do
    IFS=$'\t' read -r n_tool n_ver n_owner n_target n_section <<<"$node_row"
    [[ -d "$n_target" ]] || continue
    DOTFILES_SECTION="$n_section" record_install "$n_tool" "$n_ver" "$n_owner" "$n_target"
  done
fi
