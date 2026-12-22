#!/usr/bin/env bash
# Shared per-destination conflict handling for the bootstrap installer.

# This file is sourced by scripts/install.sh. It intentionally does not enable
# shell options so it can inherit the caller's strict-mode settings.
# shellcheck source=scripts/chezmoi-network.sh
source "$(dirname "${BASH_SOURCE[0]}")/chezmoi-network.sh"
# shellcheck source=scripts/lib/redact.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/redact.sh"

dotfiles_conflict_status_path() {
  local line="$1" path
  line="${line%$'\r'}"
  path="${line:3}"
  path="${path#"${path%%[![:space:]]*}"}"
  printf '%s\n' "$path"
}

dotfiles_conflict_destination_modified() {
  local line="$1" rel target destination_state
  rel="$(dotfiles_conflict_status_path "$line")"
  destination_state="${line:1:1}"
  target="$HOME/$rel"
  [[ "$destination_state" =~ [AMDR] ]] && [[ -f "$target" || -L "$target" ]]
}

dotfiles_conflict_diff() {
  local source="$1" rel="$2" limit="${3:-160}" output status=0 total
  output="$(chezmoi diff --source="$source" "$HOME/$rel" 2>&1)" || status=$?
  if [[ -z "$output" ]]; then
    printf 'diff unavailable (chezmoi exit %s)\n' "$status"
    return 0
  fi

  total="$(wc -l <<<"$output" | tr -d ' ')"
  awk -v limit="$limit" 'NR <= limit' <<<"$output" | redact_sensitive_output
  if ((total > limit)); then
    printf '... %s more diff line(s); run chezmoi diff %s for the full diff\n' \
      "$((total - limit))" "$rel"
  fi
}

dotfiles_conflict_is_mergeable() {
  local rel="$1" target
  target="$HOME/$rel"
  [[ -f "$target" && ! -L "$target" ]] || return 1
  case "$rel" in
    .bash_aliases | .bashrc | .profile | .zshrc | *.sh | *.zsh) ;;
    *)
      return 1
      ;;
  esac
  [[ ! -s "$target" ]] || LC_ALL=C grep -Iq . "$target"
}

dotfiles_conflict_warn() {
  if declare -F log_warn >/dev/null 2>&1; then
    log_warn "$@"
  elif declare -F log_info >/dev/null 2>&1; then
    log_info "$@"
  else
    printf 'WARN %s\n' "$*" >&2
  fi
}

dotfiles_conflict_validate() {
  local rel="$1" candidate="$2"
  case "$rel" in
    .ssh/config | .ssh/config.local)
      if command -v ssh >/dev/null 2>&1; then
        ssh -T -G -F "$candidate" review-validation.invalid >/dev/null
      else
        dotfiles_conflict_warn "Skipping SSH syntax validation for ~/$rel (ssh is not yet installed)"
      fi
      ;;
    .gitconfig | .config/git/config)
      if command -v git >/dev/null 2>&1; then
        git config --file "$candidate" --list >/dev/null
      else
        dotfiles_conflict_warn "Skipping Git config validation for ~/$rel (git is not yet installed)"
      fi
      ;;
    .zshrc | *.zsh)
      if command -v zsh >/dev/null 2>&1; then
        zsh -n "$candidate"
      else
        dotfiles_conflict_warn "Skipping Zsh syntax validation for ~/$rel (zsh is not yet installed)"
      fi
      ;;
    .bash_aliases | .bashrc | .profile | *.sh) bash -n "$candidate" ;;
    *.toml)
      if command -v python3 >/dev/null 2>&1 && python3 -c 'import tomllib' >/dev/null 2>&1; then
        python3 -c 'import pathlib, sys, tomllib; tomllib.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))' "$candidate" >/dev/null
      else
        dotfiles_conflict_warn "Skipping TOML syntax validation for ~/$rel (python3 tomllib unavailable)"
      fi
      ;;
    *.json)
      if command -v jq >/dev/null 2>&1; then
        jq empty "$candidate" >/dev/null
      elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json, pathlib, sys; json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))' "$candidate" >/dev/null
      else
        dotfiles_conflict_warn "Skipping JSON syntax validation for ~/$rel (jq/python3 unavailable)"
      fi
      ;;
    *)
      [[ ! -s "$candidate" ]] || LC_ALL=C grep -Iq . "$candidate"
      ;;
  esac
}

# Edit a copy, with the managed version as a reference; never change source state.
dotfiles_publish_merge() {
  local candidate="$1" rel="$2"
  if [[ -n "${rollback_dir:-}" ]]; then
    dotfiles_write_journal merge "$candidate" "$rel"
  else
    mv -Tf -- "$candidate" "$HOME/$rel"
  fi
}

dotfiles_conflict_review_merge() (
  local source="$1" rel="$2" target temporary answer tty_fd
  local -a editor
  target="$HOME/$rel"
  [[ -f "$target" && ! -L "$target" ]] || return 2
  temporary="$(mktemp -d "$(dirname "$target")/.dotfiles-review.XXXXXX")" || return 1
  trap 'rm -rf -- "$temporary"' EXIT
  cp -p -- "$target" "$temporary/candidate" || return 1
  chezmoi cat --source="$source" "$target" >"$temporary/managed-reference" || return 1
  chmod 600 "$temporary/managed-reference" || return 1
  read -r -a editor <<<"${VISUAL:-${EDITOR:-vi}}"
  ((${#editor[@]})) || editor=(vi)
  log_info 'Review the candidate against managed-reference; only the candidate will be applied'
  if { exec {tty_fd}<>/dev/tty; } 2>/dev/null; then
    exec {tty_fd}>&-
    "${editor[@]}" "$temporary/candidate" "$temporary/managed-reference" </dev/tty >/dev/tty 2>&1 || return 1
  else
    "${editor[@]}" "$temporary/candidate" "$temporary/managed-reference" </dev/null >/dev/null 2>&1 || return 1
  fi
  dotfiles_conflict_validate "$rel" "$temporary/candidate" || return 1
  read_user 'Apply reviewed candidate? [y/N]: ' answer || return 1
  [[ "$answer" == y || "$answer" == Y ]] || return 3
  chmod --reference="$target" "$temporary/candidate" || return 1
  dotfiles_publish_merge "$temporary/candidate" "$rel" || return 1
)

dotfiles_conflict_merge_append() (
  local source="$1" rel="$2" target
  local managed_file local_file merged_file managed_hash start_marker end_marker
  target="$HOME/$rel"

  dotfiles_conflict_is_mergeable "$rel" || return 2

  managed_file="$(mktemp)" || return 1
  local_file="$(mktemp)" || {
    rm -f "$managed_file"
    return 1
  }
  merged_file="$(mktemp "$(dirname "$target")/.dotfiles-merge.XXXXXX")" || {
    rm -f "$managed_file" "$local_file"
    return 1
  }
  trap 'rm -f "$managed_file" "$local_file" "$merged_file"' EXIT

  if ! chezmoi cat --source="$source" "$target" >"$managed_file"; then
    return 1
  fi
  [[ ! -s "$managed_file" ]] || LC_ALL=C grep -Iq . "$managed_file" || return 2

  managed_hash="$(sha256sum "$managed_file" | awk '{print $1}')"
  start_marker="# >>> dotfiles merged local content sha256=$managed_hash >>>"
  end_marker='# <<< dotfiles merged local content <<<'

  if grep -Fqx "$start_marker" "$target" && grep -Fqx "$end_marker" "$target"; then
    return 3
  fi

  if grep -Fq '# >>> dotfiles merged local content sha256=' "$target" &&
    grep -Fqx "$end_marker" "$target"; then
    awk '
      /^# >>> dotfiles merged local content sha256=/ { inside = 1; found_start = 1; next }
      /^# <<< dotfiles merged local content <<</ { inside = 0; found_end = 1; next }
      inside || found_end { print }
      END { if (!found_start || !found_end) exit 1 }
    ' "$target" >"$local_file" || return 1
  else
    cp -p -- "$target" "$local_file" || return 1
  fi

  cat "$managed_file" >"$merged_file" || return 1
  if [[ -s "$managed_file" ]] &&
    [[ "$(tail -c 1 "$managed_file" | od -An -t x1 | tr -d '[:space:]')" != 0a ]]; then
    printf '\n' >>"$merged_file" || return 1
  fi
  printf '%s\n' "$start_marker" >>"$merged_file" || return 1
  cat "$local_file" >>"$merged_file" || return 1
  if [[ -s "$local_file" ]] &&
    [[ "$(tail -c 1 "$local_file" | od -An -t x1 | tr -d '[:space:]')" != 0a ]]; then
    printf '\n' >>"$merged_file" || return 1
  fi
  printf '%s\n' "$end_marker" >>"$merged_file" || return 1
  dotfiles_conflict_validate "$rel" "$merged_file" || return 1
  chmod --reference="$target" "$merged_file" || return 1
  dotfiles_publish_merge "$merged_file" "$rel" || return 1
  rm -f "$managed_file" "$local_file"
)

dotfiles_conflict_show_diff() {
  local source="$1" rel="$2" limit="${3:-40}" tty_fd
  # Destination content can contain secrets. Never send diffs through tee or
  # event logging, even when the user explicitly requests a preview.
  if { exec {tty_fd}>/dev/tty; } 2>/dev/null; then
    dotfiles_conflict_diff "$source" "$rel" "$limit" >&"$tty_fd"
    exec {tty_fd}>&-
  else
    log_info "Diff omitted without a controlling terminal; review with: chezmoi diff -- '$HOME/$rel'"
  fi
}

dotfiles_conflict_preview() {
  local source="$1" rel="$2"
  case "$rel" in
    .config/dotfiles/* | .local/bin/* | .config/agents/AGENTS.md | .config/rtk/config.toml)
      log_info "Managed helper/data update: ~/$rel (press d to inspect the diff)"
      ;;
    *) dotfiles_conflict_show_diff "$source" "$rel" "${CONFLICT_DIFF_LINES:-40}" ;;
  esac
}

dotfiles_conflict_prompt() {
  local source="$1" rel="$2" choice target
  target="$HOME/$rel"
  DOTFILES_CONFLICT_ACTION=""

  if [[ "${CONFLICT_AUTO_APPROVE:-false}" == true ]]; then
    DOTFILES_CONFLICT_ACTION=replace
    return 0
  fi
  while :; do
    printf '\nConflict: ~/%s differs from the managed version\n' "$rel" >&2
    printf '  [s]kip/do nothing  [r]eplace  [m]erge/append  [a]ll replace\n' >&2
    printf '  [e]dit/review merge  [k]eep all  [d]iff again  [q]uit\n' >&2
    if ! read_user 'Choice [s]: ' choice; then
      log_error "Conflict resolution cancelled: no usable terminal input"
      log_info "Rerun with --yes to replace after backup, or --conflict-policy skip|abort"
      DOTFILES_CONFLICT_ACTION=quit
      return 0
    fi
    case "${choice:-s}" in
      s | skip | nothing | do-nothing)
        DOTFILES_CONFLICT_ACTION=skip
        return 0
        ;;
      r | replace | overwrite)
        DOTFILES_CONFLICT_ACTION=replace
        return 0
        ;;
      m | merge | append)
        if dotfiles_conflict_is_mergeable "$rel" &&
          [[ -f "$target" && ! -L "$target" ]]; then
          DOTFILES_CONFLICT_ACTION=merge
          return 0
        fi
        log_warn "Append is limited to shell files; use edit/review for SSH, Git, or other configuration"
        ;;
      e | edit | review)
        DOTFILES_CONFLICT_ACTION=review
        return 0
        ;;
      a | all | all-replace | all-overwrite)
        DOTFILES_CONFLICT_ACTION=replace-all
        return 0
        ;;
      k | all-skip | skip-all | keep-all)
        DOTFILES_CONFLICT_ACTION=skip-all
        return 0
        ;;
      d | diff)
        dotfiles_conflict_show_diff "$source" "$rel" "${CONFLICT_DIFF_LINES:-160}"
        ;;
      q | quit | exit)
        DOTFILES_CONFLICT_ACTION=quit
        return 0
        ;;
      *)
        log_warn "Unknown conflict choice: $choice"
        ;;
    esac
  done
}

dotfiles_write_journal() {
  local operation="$1"
  shift
  /usr/bin/python3 "$CHEZMOI_SOURCE/scripts/dotfiles/rollback.py" "$operation" "$rollback_dir" \
    "${DOTFILES_STATE_DIR:-$HOME/.local/state/dotfiles}/backups/$BACKUP_ID" "$@"
}

dotfiles_config_apply() {
  local status=0
  if [[ -z "${rollback_dir:-}" ]]; then
    chezmoi_with_retry apply "$@"
    return $?
  fi
  dotfiles_write_journal begin "$CHEZMOI_SOURCE" "$@" || return 1
  chezmoi_with_retry apply "$@" || status=$?
  # A failed command can still have published some of its targets.
  dotfiles_write_journal finish "$CHEZMOI_SOURCE" || return 1
  return "$status"
}

dotfiles_apply_selected_conflicts() {
  local -a apply_targets=() protected_targets=() external_roots=() external_targets=() blocked_externals=() selected=() directory_targets=()
  local -A is_external=()
  local line rel action all_action="" merge_status target destination_state
  local external ancestor has_parent blocked covered external_output
  local external_index=0 had_conflict=false
  local skip_config=false

  if [[ "${DOTFILES_CONFLICT_POLICY:-backup}" == skip ]]; then
    # Never fall through to the unrestricted fast path, even on a clean status.
    skip_config=true
    had_conflict=true
    all_action=skip
  elif [[ "${CONFLICT_AUTO_APPROVE:-false}" == true ]]; then
    all_action=replace
    log_info "Non-interactive conflict mode: replacing pending destinations after backup"
  fi

  while IFS= read -r line <&3; do
    line="${line%$'\r'}"
    [[ -n "$line" ]] || continue
    rel="${line:3}"
    rel="${rel#"${rel%%[![:space:]]*}"}"
    [[ -n "$rel" ]] || continue
    target="$HOME/$rel"

    # Chezmoi reports parent directories as well as their files. Applying a
    # parent would bypass a user's decision for a skipped child, so directory
    # entries are handled by --include=dirs below and never applied directly.
    if [[ -d "$target" && ! -L "$target" ]]; then
      continue
    fi

    action=replace
    destination_state="${line:1:1}"
    if [[ ("$destination_state" =~ [AMDR] || "$skip_config" == true) && (-e "$target" || -L "$target") ]]; then
      had_conflict=true
      if [[ "$all_action" == replace || "$all_action" == skip ]]; then
        action="$all_action"
      else
        log_warn "Existing destination differs: ~/$rel"
        dotfiles_conflict_preview "$CHEZMOI_SOURCE" "$rel"
        dotfiles_conflict_prompt "$CHEZMOI_SOURCE" "$rel"
        action="$DOTFILES_CONFLICT_ACTION"
      fi
      log_info "Conflict decision: ~/$rel -> $action"
    fi
    case "$action" in
      replace)
        apply_targets+=("$HOME/$rel")
        ;;
      replace-all)
        all_action=replace
        apply_targets+=("$HOME/$rel")
        ;;
      skip)
        protected_targets+=("$HOME/$rel")
        log_skip "Preserving ~/$rel"
        ;;
      skip-all)
        protected_targets+=("$HOME/$rel")
        all_action=skip
        log_skip "Preserving ~/$rel and later conflicts"
        ;;
      merge | review)
        protected_targets+=("$HOME/$rel")
        local merge_function=dotfiles_conflict_merge_append
        [[ "$action" == review ]] && merge_function=dotfiles_conflict_review_merge
        if "$merge_function" "$CHEZMOI_SOURCE" "$rel"; then
          log_success "Validated merge applied to ~/$rel"
        else
          merge_status=$?
          if [[ "$merge_status" -eq 3 ]]; then
            log_skip "Preserved $HOME/$rel (unchanged merge or review declined)"
          else
            log_error "Unable to validate or apply merge for ~/$rel"
            return 1
          fi
        fi
        ;;
      quit)
        log_warn "Conflict resolution cancelled before configuration apply"
        return 130
        ;;
      *)
        log_error "Unknown conflict action: $action"
        return 2
        ;;
    esac
  done 3<<<"$CHEZMOI_STATUS_OUTPUT"

  if [[ "$had_conflict" == false ]]; then
    if ! dotfiles_config_apply --source="$CHEZMOI_SOURCE" --exclude=scripts --force --no-tty; then
      return 1
    fi
    return 0
  fi

  external_output="$(chezmoi_with_retry managed --source="$CHEZMOI_SOURCE" --include=externals --path-style=absolute --no-tty)" || return 1
  while IFS= read -r external; do
    [[ -n "$external" ]] || continue
    is_external["$external"]=1
  done <<<"$external_output"

  if ((${#is_external[@]} > 0)); then
    for external in "${!is_external[@]}"; do
      ancestor="$external"
      has_parent=false
      while [[ "$ancestor" == */* ]]; do
        ancestor="${ancestor%/*}"
        [[ -n "$ancestor" ]] || break
        if [[ -n "${is_external[$ancestor]+present}" ]]; then
          has_parent=true
          break
        fi
      done
      [[ "$has_parent" == true ]] || external_roots+=("$external")
    done
    if ((${#external_roots[@]} > 0)); then
      mapfile -t external_roots < <(printf '%s\n' "${external_roots[@]}" | LC_ALL=C sort)
    fi
  fi

  for external in "${external_roots[@]}"; do
    blocked=false
    if ((${#protected_targets[@]} > 0)); then
      for target in "${protected_targets[@]}"; do
        if [[ "$target" == "$external" || "$target" == "$external/"* || "$external" == "$target/"* ]]; then
          blocked=true
          break
        fi
      done
    fi
    if [[ "$blocked" == true ]]; then
      blocked_externals+=("$external")
      log_skip "Preserving external subtree containing reviewed or skipped destinations: $external"
    else
      external_targets+=("$external")
    fi
  done

  if ((${#is_external[@]} > 0)); then
    for target in "${apply_targets[@]}"; do
      ancestor="$target"
      covered=false
      while :; do
        if [[ -n "${is_external[$ancestor]+present}" ]]; then
          covered=true
          break
        fi
        [[ "$ancestor" == */* ]] || break
        ancestor="${ancestor%/*}"
        [[ -n "$ancestor" ]] || break
      done
      [[ "$covered" == true ]] || selected+=("$target")
    done
    apply_targets=("${selected[@]}")
  fi

  external_output="$(chezmoi_with_retry managed --source="$CHEZMOI_SOURCE" --include=dirs --path-style=absolute --no-tty)" || return 1
  while IFS= read -r external; do
    [[ -n "$external" ]] || continue
    blocked=false
    if ((${#is_external[@]} > 0)); then
      ancestor="$external"
      while :; do
        if [[ -n "${is_external[$ancestor]+present}" ]]; then
          blocked=true
          break
        fi
        [[ "$ancestor" == */* ]] || break
        ancestor="${ancestor%/*}"
        [[ -n "$ancestor" ]] || break
      done
    fi
    if [[ "$blocked" == false && ${#protected_targets[@]} -gt 0 ]]; then
      for target in "${protected_targets[@]}"; do
        if [[ "$external" == "$target" || "$external" == "$target/"* ]]; then
          blocked=true
          break
        fi
      done
    fi
    [[ "$blocked" == true ]] || directory_targets+=("$external")
  done <<<"$external_output"

  if ((${#directory_targets[@]} > 0)); then
    log_info "Applying ${#directory_targets[@]} managed directory(ies)"
    dotfiles_config_apply --source="$CHEZMOI_SOURCE" --include=dirs --recursive=false --force --no-tty "${directory_targets[@]}" || return 1
  fi
  # Archives must precede managed overlays, including unchanged overlay files.
  if ((${#external_targets[@]} > 0)); then
    for external in "${external_targets[@]}"; do
      external_index=$((external_index + 1))
      if [[ "$external" == "$HOME/"* ]]; then
        log_info "Applying external archive ($external_index/${#external_targets[@]}): ~/${external#"$HOME"/}"
      else
        log_info "Applying external archive ($external_index/${#external_targets[@]}): $external"
      fi
      dotfiles_config_apply --source="$CHEZMOI_SOURCE" --include=externals --force --no-tty "$external" || return 1
      if [[ "$skip_config" != true ]]; then
        dotfiles_config_apply --source="$CHEZMOI_SOURCE" --exclude=scripts,externals --force --no-tty "$external" || return 1
      fi
    done
  fi
  if [[ "$skip_config" == true ]]; then
    return 0
  fi
  if [[ ${#apply_targets[@]} -gt 0 ]]; then
    log_info "Applying ${#apply_targets[@]} selected managed file(s)"
    if ! dotfiles_config_apply --source="$CHEZMOI_SOURCE" --exclude=scripts,externals --force --no-tty "${apply_targets[@]}"; then
      return 1
    fi
  else
    log_info "No managed files selected for replacement"
  fi
}
