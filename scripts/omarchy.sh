#!/usr/bin/env bash
# Functions for the Omarchy profile in install.sh and the scoped dot command.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  printf 'Run scripts/install.sh --profile omarchy --print-plan from a local checkout.\n' >&2
  exit 2
fi

OMARCHY_SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=scripts/environment.sh
source "$OMARCHY_SOURCE/scripts/environment.sh"
# shellcheck source=scripts/lib/ownership.sh
source "$OMARCHY_SOURCE/scripts/lib/ownership.sh"

omarchy_require_host() {
  local tool
  if ! is_omarchy || [[ "$EUID" == 0 || ! -x /usr/bin/python3 ]]; then
    printf 'Omarchy requires a native x86_64 Arch workstation, an existing Omarchy install, system Python and a regular user.\n' >&2
    return 1
  fi
  for tool in pacman pacman-conf flock sudo; do
    command -v "$tool" >/dev/null || {
      printf 'Omarchy requires %s\n' "$tool" >&2
      return 1
    }
  done
  if [[ "$(realpath -m "$HOME/.local/bin")" != "$HOME/.local/bin" ||
  "$(realpath -m "$STATE_ROOT")" != "$STATE_ROOT" || -L "$STATE_ROOT/omarchy" ]]; then
    printf 'Preserving redirected Omarchy helper or state directories.\n' >&2
    return 1
  fi
}

omarchy_policy() {
  /usr/bin/python3 -I "$OMARCHY_SOURCE/scripts/dotfiles/omarchy.py" "$@"
}

omarchy_helper_plan() {
  local name target active source action
  for name in dot fzf-preview.sh tmux-cheat-sheet; do
    target="$HOME/.local/bin/$name"
    source="$OMARCHY_SOURCE/dot_local/bin/executable_$name"
    [[ -f "$source" && ! -L "$source" ]] || return 1
    active="$(command -v "$name" || true)"
    if [[ -n "$active" && "$active" != "$target" ]] || ! managed_file_can_update "$target"; then
      action=preserve
    elif [[ ! -f "$target" ]]; then
      action=install
    elif ! awk -F '\t' -v path="$target" -v name="$name" \
      '$1 == name && $3 == "omarchy" && $4 == path {found=1} END {exit !found}' "$STATE_ROOT/installed.tsv"; then
      action=preserve
    elif cmp -s -- "$source" "$target" && [[ "$(stat -c %a "$target")" == 700 ]]; then
      action=verified
    else
      action=update
    fi
    printf '%s\t%s\n' "$action" "$name"
  done
}

omarchy_preview() {
  printf 'provider=pacman\nDesktop, shells, editors, SSH, credentials and existing commands are preserved.\n'
  omarchy_policy preview
  omarchy_helper_plan
}

omarchy_packages() {
  local args=(install --plan "$RUN_DIR/plan.json")
  [[ "$CONFLICT_AUTO_APPROVE" != true ]] || args+=(--yes)
  omarchy_policy "${args[@]}"
}

omarchy_helpers() {
  local changes action name status="$RUN_DIR/helpers.status" result
  # Revalidate the checkout before publishing files after a pacman transaction.
  RESUME_REQUEST=validate prepare_run_plan
  changes="$(omarchy_helper_plan)"
  : >"$status"
  while read -r action name; do
    case "$action" in
      update) printf 'MM .local/bin/%s\n' "$name" >>"$status" ;;
      install) printf ' A .local/bin/%s\n' "$name" >>"$status" ;;
      preserve) log_warn "Preserving existing $name" ;;
    esac
  done <<<"$changes"
  [[ -s "$status" ]] || return 0
  result="$("$OMARCHY_SOURCE/scripts/backup.sh" create --status-file "$status" --run-id "$DOTFILES_RUN_ID")"
  BACKUP_ID="$(sed -n 's/^backup_id=//p' <<<"$result")"
  [[ -n "$BACKUP_ID" ]] || return 1
  printf '%s\n' "$BACKUP_ID" >"$RUN_DIR/backup-id"
  while read -r action name; do
    [[ "$action" == install || "$action" == update ]] || continue
    DOTFILES_SECTION=omarchy install_managed_file "$OMARCHY_SOURCE/dot_local/bin/executable_$name" \
      "$HOME/.local/bin/$name" "$name" local omarchy 700
  done <<<"$changes"
}

omarchy_doctor() {
  omarchy_helper_plan | omarchy_policy doctor "$@"
}
