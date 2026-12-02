#!/usr/bin/env bash
# Install and uninstall share package scopes. Mutable ownership is never cached.

declare -Ag _MANAGER_ROOTS=() _MANAGER_BINS=()

manager_directories() {
  local kind="$1" key root bins
  case "$kind" in
    npm)
      MANAGER_ROOT="$(npm_global_prefix)"
      MANAGER_BINS="$MANAGER_ROOT/bin"
      ;;
    omp)
      MANAGER_ROOT="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}"
      MANAGER_BINS="$HOME/.local/bin"
      ;;
    uv | python)
      key="$kind:$HOME:${XDG_DATA_HOME:-}:${XDG_BIN_HOME:-}:${UV_TOOL_DIR:-}:${UV_TOOL_BIN_DIR:-}:${UV_PYTHON_INSTALL_DIR:-}:${UV_PYTHON_BIN_DIR:-}:$(command -v uv)"
      if [[ -z "${_MANAGER_ROOTS[$key]:-}" ]]; then
        if [[ "$kind" == uv ]]; then
          root="$(uv tool dir)" || return 1
          bins="$(uv tool dir --bin)" || return 1
        else
          root="$(uv python dir)" || return 1
          bins="$(uv python dir --bin)" || return 1
        fi
        _MANAGER_ROOTS[$key]="$root" _MANAGER_BINS[$key]="$bins"
      fi
      MANAGER_ROOT="${_MANAGER_ROOTS[$key]}" MANAGER_BINS="${_MANAGER_BINS[$key]}"
      ;;
    *) return 2 ;;
  esac
}

manager_scope() {
  local kind="$1" package="$2" binary="${3:-}" output
  manager_directories "$kind" || return 1
  output="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/manager-scope.py" \
    "$kind" "$MANAGER_ROOT" "$MANAGER_BINS" "$package" "$binary")" || return 1
  mapfile -t MANAGER_PATHS <<<"$output"
  MANAGER_VERSION="${MANAGER_PATHS[0]}"
  MANAGER_PATHS=("${MANAGER_PATHS[@]:1}")
  MANAGER_TARGET="${MANAGER_PATHS[0]}"
}

manager_assert_owned() {
  local owner="$1" path
  [[ ! -e "$MANAGER_TARGET" ]] || {
    awk -F '\t' -v owner="$owner" -v target="$MANAGER_TARGET" \
      '$3 == owner && $4 == target { found=1 } END { exit !found }' \
      "$(managed_state_root)/installed.tsv" 2>/dev/null || return 1
    target_is_owned "$MANAGER_TARGET" || return 1
  }
  for path in "${MANAGER_PATHS[@]:1}"; do
    # Native bindings derive ownership from the verified receipt/payload. The
    # separately published npm shim must also have its own ownership stamp.
    if [[ "$path" != "$MANAGER_BINS/"* ]]; then
      [[ ! -e "$path" && ! -L "$path" ]] || target_is_owned "$path" || return 1
    fi
  done
}

manager_preserved() {
  local binary="$1" backend="$2" reason="$3" blocked
  if binary_replacement_requested "$binary"; then
    blocked="$(replacement_supported "$binary" "$backend" 2>&1)" || reason+="; $blocked"
  fi
  log_warn "Preserving $binary: $reason"
  ((_PRESERVED++)) || true
}

retire_managed_npm_package() {
  managed_operation _retire_managed_npm_package "$@"
}

_retire_managed_npm_package() {
  local binary="$1" package="$2"
  if ! manager_scope npm "$package" "$binary"; then
    manager_preserved "$binary" npm 'retired package scope or command bindings are unverifiable'
    return 0
  fi
  if [[ ! -d "$MANAGER_TARGET" ]]; then
    if [[ -f "$(managed_state_root)/installed.tsv" ]] &&
      awk -F '\t' -v tool="$binary" '$1 == tool { found=1 } END { exit !found }' "$(managed_state_root)/installed.tsv"; then
      manager_preserved "$binary" npm 'retired payload is absent; receipts retained for manual review'
    else
      log_skip "Retired $binary is not installed"
    fi
    return 0
  fi
  if ! manager_assert_owned "npm:$package"; then
    manager_preserved "$binary" npm 'retired package is unowned, legacy, or locally modified'
    return 0
  fi
  log_info "Removing verified retired $binary package"
  # Share the held descriptor with the authorized uninstall entrypoint.
  MANAGED_OPERATION_FD="$MANAGED_OPERATION_FD" \
    bash "$DOTFILES_SOURCE_DIR/scripts/uninstall-tool.sh" "$binary" || return 1
  log_success "Retired $binary package removed"
}

manager_is_current() {
  local binary="$1" version="$2" active current="$MANAGER_VERSION"
  active="$(command -v "$binary" || true)"
  decision_blocks_mutation "$binary" "$(tool_id_for_binary "$binary")" "$version" "$active" && return 0
  [[ -n "$active" ]] || return 1
  if [[ -z "$current" || ! -e "$MANAGER_BINS/$binary" || ! "$active" -ef "$MANAGER_BINS/$binary" ]]; then
    current="$(timeout 5 "$binary" --version 2>/dev/null || true)"
  fi
  if [[ ! -e "$MANAGER_BINS/$binary" || ! "$active" -ef "$MANAGER_BINS/$binary" ]] ||
    version_ge "$current" "$version" || [[ -z "$current" ]]; then
    runtime_is_current "$binary" "$version" "$current"
    return
  fi
  return 1
}

_bin_entry_state() {
  local path="$1"
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    printf 'absent\n'
    return 0
  fi
  if [[ -L "$path" ]]; then
    printf 'symlink:%s:%s\n' "$(stat -c '%d:%i:%y:%z' -- "$path")" "$(readlink -- "$path")"
  else
    printf 'entry:%s\n' "$(stat -c '%F:%d:%i:%s:%y:%z' -- "$path")"
  fi
}

manager_transaction() (
  local callback="$1" kind="$2" package="$3" binary="$4" version="$5" temporary path index committed=false
  local entry entry_name pre_name
  local -a paths=("${MANAGER_PATHS[@]}")
  local -A saved=() previous_digests=() accepted=() preexisting_state=()
  for path in "${paths[@]}"; do saved["$path"]=true; done
  for path in "${paths[@]:1}"; do
    previous_digests["$path"]="$(managed_target_digest "$path")" || return 1
  done
  temporary="$(mktemp -d "$(managed_state_root)/.manager-transaction.XXXXXX")" || return 1
  printf '%s\n' "${paths[@]}" >"$temporary/targets"
  local bins="$MANAGER_BINS" target="$MANAGER_TARGET"
  if [[ -d "$bins" ]]; then
    find "$bins" -mindepth 1 -maxdepth 1 -printf '%f\n' >"$temporary/bin-before"
    mkdir -p "$temporary/bin-preexisting" || return 1
    while IFS= read -r -d '' entry; do
      entry_name="${entry##*/}"
      [[ -z "${saved[$entry]:-}" ]] || continue
      preexisting_state["$entry_name"]="$(_bin_entry_state "$entry")" || return 1
      cp -a --reflink=auto -- "$entry" "$temporary/bin-preexisting/$entry_name" || return 1
    done < <(find "$bins" -mindepth 1 -maxdepth 1 -print0)
  else
    : >"$temporary/bin-before"
  fi
  cleanup_manager() {
    local code="$?" failed=false current pre_name
    trap '' HUP INT TERM
    if [[ "$committed" == false ]]; then
      if current="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/manager-scope.py" \
        "$kind" "$MANAGER_ROOT" "$bins" "$package" --links-only)"; then
        while IFS= read -r path; do
          [[ -n "$path" ]] || continue
          if ! grep -Fxq -- "${path##*/}" "$temporary/bin-before"; then
            rm -f -- "$path" || failed=true
          fi
        done < <(printf '%s\n' "$current" | tail -n +3)
      else
        failed=true
      fi
      for index in "${!paths[@]}"; do
        restore_publication "$temporary/$index" "${paths[$index]}" || failed=true
      done
      for pre_name in "${!preexisting_state[@]}"; do
        if [[ "$(_bin_entry_state "$bins/$pre_name")" != "${preexisting_state[$pre_name]}" ]]; then
          rm -rf -- "${bins:?}/${pre_name:?}" || failed=true
          if [[ -e "$temporary/bin-preexisting/$pre_name" || -L "$temporary/bin-preexisting/$pre_name" ]]; then
            cp -a --reflink=auto -- "$temporary/bin-preexisting/$pre_name" "$bins/$pre_name" || failed=true
          fi
        fi
      done
      [[ "$code" != 0 ]] || code=1
      if [[ "$failed" == true ]]; then
        log_error "Recovery files retained at $temporary; package rollback incomplete"
        exit "$code"
      fi
    fi
    rm -rf -- "$temporary" || code=1
    exit "$code"
  }
  for index in "${!paths[@]}"; do
    mkdir "$temporary/$index" || return 1
    snapshot_publication "$temporary/$index" "${paths[$index]}" || {
      rm -rf -- "$temporary"
      return 1
    }
  done
  trap cleanup_manager EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  "$callback" || return 1
  for pre_name in "${!preexisting_state[@]}"; do
    if [[ "$(_bin_entry_state "$bins/$pre_name")" != "${preexisting_state[$pre_name]}" ]]; then
      log_error "Refusing package install that modified existing command: $bins/$pre_name"
      return 1
    fi
  done
  manager_scope "$kind" "$package" "$binary" || return 1
  if [[ ! -x "$bins/$binary" ]] || { [[ -n "$MANAGER_VERSION" ]] && ! version_equals "$MANAGER_VERSION" "$version"; }; then
    log_error "$binary failed its installed package version check"
    return 1
  fi
  for path in "${MANAGER_PATHS[@]:1}"; do
    if [[ -z "${saved[$path]:-}" ]]; then
      if grep -Fxq -- "${path##*/}" "$temporary/bin-before"; then
        log_error "Refusing package install with colliding command: $path"
        return 1
      fi
      index="${#paths[@]}"
      paths+=("$path")
      printf '%s\n' "$path" >>"$temporary/targets"
      mkdir "$temporary/$index" || return 1
      snapshot_publication "$temporary/$index" "$path" false || return 1
    fi
  done
  if [[ "$kind" == npm ]]; then
    managed_link "$bins/$binary" "$HOME/.local/bin/$binary" "$binary" "$version" || return 1
  fi
  record_install "$binary" "$version" "$kind:$package" "$target" || return 1
  for path in "${MANAGER_PATHS[@]:1}"; do
    [[ "$kind" != npm || "$path" != "$HOME/.local/bin/$binary" ]] || continue
    record_install "$binary" "$version" "$kind:$package" "$path" || return 1
  done
  for path in "${MANAGER_PATHS[@]}"; do accepted["$path"]=true; done
  for path in "${!previous_digests[@]}"; do
    [[ -z "${accepted[$path]:-}" ]] || continue
    local other_owner=false
    if awk -F '\t' -v tool="$binary" -v target="$path" '$1 != tool && $4 == target { found=1 } END { exit !found }' \
      "$(managed_state_root)/installed.tsv"; then other_owner=true; fi
    if [[ "$other_owner" == false && (-e "$path" || -L "$path") ]]; then
      if [[ "$(managed_target_digest "$path")" == "${previous_digests[$path]}" &&
      (-L "$path" || -f "$path") ]]; then
        rm -f -- "$path" || return 1
      else
        log_warn "Preserving replaced retired command: $path"
      fi
    fi
    forget_install "$binary" "$path" || return 1
    if [[ "$other_owner" == false ]]; then rm -f -- "$(ownership_stamp "$path")" || return 1; fi
  done
  committed=true
)
