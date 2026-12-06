#!/usr/bin/env bash
# Internal ownership helpers; source scripts/lib.sh as the public entry point.

managed_operation_lock() {
  local root fd
  root="$(managed_state_root)"
  ensure_private_directory "$root"
  if [[ -n "${MANAGED_OPERATION_FD:-}" && "/proc/$BASHPID/fd/$MANAGED_OPERATION_FD" -ef "$root/ownership.lock" ]]; then
    flock -x "$MANAGED_OPERATION_FD"
    return
  fi
  exec {fd}>"$root/ownership.lock" || return 1
  if ! chmod 600 "$root/ownership.lock" || ! flock -x "$fd"; then
    exec {fd}>&-
    unset MANAGED_OPERATION_FD
    return 1
  fi
  MANAGED_OPERATION_FD="$fd"
}

managed_operation() {
  local inherited="${MANAGED_OPERATION_FD:-}" status=0
  local MANAGED_OPERATION_FD="$inherited"
  managed_operation_lock || return 1
  "$@" || status=$?
  if [[ -n "$MANAGED_OPERATION_FD" && "$MANAGED_OPERATION_FD" != "$inherited" ]]; then
    exec {MANAGED_OPERATION_FD}>&-
  fi
  return "$status"
}

managed_target_digest() {
  local target="$1"
  if [[ -L "$target" ]]; then
    printf 'symlink:%s\n' "$(readlink -- "$target")" | sha256sum | awk '{print $1}'
  elif [[ -f "$target" ]]; then
    {
      stat -c '%a' "$target"
      sha256sum <"$target"
    } | sha256sum | awk '{print $1}'
  elif [[ -d "$target" ]]; then
    (
      cd "$target" || exit 1
      find . -printf '%p %y %m %l\0' | sort -z
      find . -type f -print0 | sort -z | xargs -0 -r sha256sum --
    ) | sha256sum | awk '{print $1}'
  else
    printf 'absent\n'
  fi
}

ownership_stamp() {
  printf '%s/ownership/%s.sha256\n' "$(managed_state_root)" "$(printf '%s' "$1" | sha256sum | awk '{print $1}')"
}

target_is_owned() {
  local target="$1" stamp
  stamp="$(ownership_stamp "$target")"
  [[ -f "$stamp" && "$(<"$stamp")" == "$(managed_target_digest "$target")" ]] &&
    awk -F '\t' -v target="$target" '$4 == target { found = 1 } END { exit !found }' \
      "$(managed_state_root)/installed.tsv" 2>/dev/null
}

assert_canonical_parent() {
  local target="$1"
  if [[ "$(realpath -m -- "$(dirname "$target")")" != "$(dirname "$target")" ]]; then
    log_error "Preserving path with redirected or noncanonical ancestors: $target"
    return 1
  fi
}

assert_owned_target() {
  local target="$1"
  assert_canonical_parent "$target" || return 1
  [[ -e "$target" || -L "$target" ]] || return 0
  if ! target_is_owned "$target"; then
    log_error "Preserving unowned or locally modified path: $target; review and move it aside before retrying"
    return 1
  fi
}

publication_directory_id() {
  [[ -d "$1" && "$(realpath -m -- "$1")" == "$1" ]] || return 1
  stat -c '%d:%i' -- "$1"
}

# Bind approval to one parent and destination, not just to a name. The last
# check rehashes owned payloads so in-place edits inside a tree are also seen.
publication_state() {
  local destination="$1" takeover="$2" verified_owned="${3:-false}" parent identity digest stamp
  parent="$(publication_directory_id "$(dirname "$destination")")" || return 1
  if [[ ! -e "$destination" && ! -L "$destination" ]]; then
    [[ "$takeover" == false ]] || return 1
    printf '%s absent\n' "$parent"
    return
  fi
  identity="$(stat -c '%d:%i:%z' -- "$destination")" || return 1
  if [[ "$takeover" == true ]]; then
    [[ -f "$destination" || -L "$destination" ]] || return 1
    digest="$(managed_target_digest "$destination")" || return 1
  else
    if [[ "$verified_owned" != true ]]; then
      assert_owned_target "$destination" || return 1
    fi
    stamp="$(ownership_stamp "$destination")"
    digest="$(<"$stamp")" || return 1
  fi
  printf '%s %s %s\n' "$parent" "$identity" "$digest"
}

assert_publication_state() {
  local destination="$1" takeover="$2" authorized="$3" current
  if ! current="$(publication_state "$destination" "$takeover")" || [[ "$current" != "$authorized" ]]; then
    log_error "Destination changed before publication: $destination; preserving current contents"
    return 1
  fi
}

assert_publication_stage() {
  if [[ "$(publication_directory_id "$1")" != "$2" ]]; then
    log_error "Staging path changed before publication: $1"
    return 1
  fi
}

# File assets may be created or replaced only at canonical, verified destinations.
managed_file_can_update() {
  local destination="$1"
  [[ "$destination" == /* && ! -L "$destination" &&
    "$(realpath -m -- "$(dirname "$destination")")" == "$(dirname "$destination")" ]] || return 1
  [[ ! -e "$destination" ]] || { [[ -f "$destination" ]] && target_is_owned "$destination"; }
}

install_managed_file() (
  local source="$1" destination="$2" tool="$3" version="$4" owner="$5" mode="${6:-600}" temporary
  local authorized stage_id
  local changed=false committed=false
  [[ "$mode" =~ ^[0-7]{3,4}$ && -f "$source" && ! -L "$source" ]] || return 1
  mode="$(printf '%o' "$((8#$mode))")"
  managed_operation_lock || return 1
  managed_file_can_update "$destination" || {
    log_error "File destination changed or is protected: $destination"
    return 1
  }
  if [[ -f "$destination" && "$(stat -c '%a' "$destination")" == "$mode" ]] &&
    cmp -s -- "$source" "$destination" &&
    awk -F '\t' -v tool="$tool" -v version="$version" -v owner="$owner" -v path="$destination" \
      '$1 == tool && $2 == version && $3 == owner && $4 == path { found=1 } END { exit !found }' \
      "$(managed_state_root)/installed.tsv"; then
    return 0
  fi
  mkdir -p "$(dirname "$destination")" || return 1
  authorized="$(publication_state "$destination" false true)" || return 1
  temporary="$(mktemp -d "$(dirname "$destination")/.dotfiles-file.XXXXXX")" || return 1
  stage_id="$(publication_directory_id "$temporary")" || return 1
  trap 'cleanup_publication "$?" "$temporary" "$destination" "$changed" "$committed" "$stage_id"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  install -m "$mode" -- "$source" "$temporary/new" || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  snapshot_publication "$temporary" "$destination" || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  assert_publication_state "$destination" false "$authorized" || return 1
  changed=true
  mv -Tf -- "$temporary/new" "$destination" || return 1
  record_install "$tool" "$version" "$owner" "$destination" || return 1
  committed=true
)

# Snapshot only this destination's records; rollback must retain unrelated writes.
snapshot_publication() (
  local temporary="$1" destination="$2" root stamp ledger_fd
  if [[ "${3:-true}" == true && (-e "$destination" || -L "$destination") ]]; then
    cp -a --reflink=auto -- "$destination" "$temporary/previous" || return 1
  fi
  root="$(managed_state_root)"
  exec {ledger_fd}>"$root/ledger.lock"
  flock -x "$ledger_fd" || return 1
  stamp="$(ownership_stamp "$destination")"
  [[ ! -f "$stamp" ]] || cp -p -- "$stamp" "$temporary/stamp" || return 1
  : >"$temporary/records"
  [[ ! -f "$root/installed.tsv" ]] ||
    awk -F '\t' -v target="$destination" '$4 == target' "$root/installed.tsv" >"$temporary/records"
)

restore_publication_metadata() (
  local temporary="$1" destination="$2" root stamp ledger_fd restore_dir
  root="$(managed_state_root)"
  ensure_private_directory "$root" || return 1
  exec {ledger_fd}>"$root/ledger.lock"
  flock -x "$ledger_fd" || return 1
  restore_dir="$(mktemp -d "$root/.restore-metadata.XXXXXX")" || return 1
  trap 'rm -rf -- "$restore_dir"' EXIT
  stamp="$(ownership_stamp "$destination")"
  if [[ -f "$temporary/stamp" ]]; then
    ensure_private_directory "$(dirname "$stamp")" || return 1
    cp -p -- "$temporary/stamp" "$restore_dir/stamp-restore" || return 1
    mv -Tf -- "$restore_dir/stamp-restore" "$stamp" || return 1
  else
    rm -f -- "$stamp" || return 1
  fi
  : >"$restore_dir/ledger-restore"
  if [[ -f "$root/installed.tsv" ]]; then
    awk -F '\t' -v target="$destination" '$4 != target' "$root/installed.tsv" >"$restore_dir/ledger-restore" || return 1
  fi
  cat "$temporary/records" >>"$restore_dir/ledger-restore" || return 1
  chmod 600 "$restore_dir/ledger-restore" || return 1
  mv -Tf -- "$restore_dir/ledger-restore" "$root/installed.tsv"
)

restore_publication() {
  local temporary="$1" destination="$2" failed=false
  rm -rf -- "$destination" || failed=true
  if [[ -e "$temporary/previous" || -L "$temporary/previous" ]]; then
    cp -a --reflink=auto -- "$temporary/previous" "$destination" || failed=true
  fi
  restore_publication_metadata "$temporary" "$destination" || failed=true
  [[ "$failed" == false ]]
}

cleanup_publication() {
  local status="$1" temporary="$2" destination="$3" changed="$4" committed="$5" rollback_failed=false
  trap '' HUP INT TERM
  if [[ -n "${6:-}" && "$(publication_directory_id "$temporary")" != "$6" ]]; then
    log_error "Staging directory moved or was replaced; recovery files left in the original directory" || true
    exit 1
  fi
  if [[ "$changed" == true && "$committed" == false ]]; then
    restore_publication "$temporary" "$destination" || rollback_failed=true
    [[ "$status" != 0 ]] || status=1
  fi
  if [[ "$rollback_failed" == true ]]; then
    log_error "Recovery files retained at $temporary; rollback incomplete for $destination" || true
    log_error "Keep previous, stamp, and records together; restore the payload and ownership metadata before retrying" || true
    [[ "$status" != 0 ]] || status=1
  else
    rm -rf -- "$temporary" || status=1
  fi
  exit "$status"
}

install_managed_binary() (
  local src="$1" binary="$2" version="${3:-unknown}" owner="${4:-managed-binary}"
  local bin_dir="${DOTFILES_BIN_DIR:-$HOME/.local/bin}" dest temporary backup="" takeover=false
  local changed=false committed=false unchanged=false verified_owned=false authorized stage_id
  local -a smoke
  managed_operation_lock || return 1
  dest="$bin_dir/$binary"
  assert_canonical_parent "$dest" || return 1
  mkdir -p "$bin_dir" || return 1
  if [[ -f "$dest" && -x "$dest" && ! -L "$dest" ]] && cmp -s "$src" "$dest"; then
    if target_is_owned "$dest"; then
      unchanged=true
      verified_owned=true
    elif ! binary_replacement_requested "$binary"; then
      log_warn "Preserving identical external $binary without adopting ownership"
      [[ -z "${DOTFILES_BINARY_RESULT_FILE:-}" ]] || printf 'preserved\n' >"$DOTFILES_BINARY_RESULT_FILE"
      return 0
    fi
  fi
  if [[ "$unchanged" == true ]]; then
    :
  elif binary_replacement_requested "$binary" && [[ -f "$dest" || -L "$dest" ]] &&
    ! target_is_owned "$dest"; then
    [[ "$(realpath -m -- "$bin_dir")" == "$bin_dir" ]] || return 1
    takeover=true
  fi
  authorized="$(publication_state "$dest" "$takeover" "$verified_owned")" || return 1
  temporary="$(mktemp -d "$bin_dir/.dotfiles-binary.XXXXXX")" || return 1
  stage_id="$(publication_directory_id "$temporary")" || return 1
  trap 'cleanup_publication "$?" "$temporary" "$dest" "$changed" "$committed" "$stage_id"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  install -m 0755 "$src" "$temporary/new" || return 1
  [[ -s "$temporary/new" ]] || return 1
  if [[ -n "${5:-}" ]]; then
    read -r -a smoke <<<"$5"
    smoke[0]="$temporary/new"
    bounded_probe "${smoke[@]}" >/dev/null 2>&1 || return 1
  fi
  assert_publication_stage "$temporary" "$stage_id" || return 1
  snapshot_publication "$temporary" "$dest" || return 1
  if [[ "$takeover" == true ]]; then
    assert_publication_stage "$temporary" "$stage_id" || return 1
    assert_publication_state "$dest" true "$authorized" || return 1
    backup="$(managed_state_root)/binary-backups/$(date -u '+%Y%m%dT%H%M%S%NZ')-$binary"
    ensure_private_directory "$backup" || return 1
    cp -a -- "$temporary/previous" "$backup/$binary" || return 1
    log_warn "Backed up existing $binary to $backup/$binary before approved replacement"
  fi
  assert_publication_stage "$temporary" "$stage_id" || return 1
  assert_publication_state "$dest" "$takeover" "$authorized" || return 1
  changed=true
  [[ "$unchanged" == true ]] || mv -Tf -- "$temporary/new" "$dest" || return 1
  record_install "$binary" "$version" "$owner" "$dest" || return 1
  committed=true
  if [[ -n "${DOTFILES_BINARY_RESULT_FILE:-}" ]]; then
    if [[ "$unchanged" == true ]]; then
      printf 'unchanged\n' >"$DOTFILES_BINARY_RESULT_FILE"
    else
      printf 'installed\n' >"$DOTFILES_BINARY_RESULT_FILE"
    fi
  fi
)

install_managed_tree() (
  local source="$1" destination="$2" tool="$3" version="$4" owner="$5" probe="$6" temporary
  local changed=false committed=false authorized stage_id
  shift 6
  managed_operation_lock || return 1
  assert_canonical_parent "$destination" || return 1
  mkdir -p "$(dirname "$destination")" || return 1
  authorized="$(publication_state "$destination" false)" || return 1
  temporary="$(mktemp -d "$(dirname "$destination")/.dotfiles-tree.XXXXXX")" || return 1
  stage_id="$(publication_directory_id "$temporary")" || return 1
  trap 'cleanup_publication "$?" "$temporary" "$destination" "$changed" "$committed" "$stage_id"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  cp -a -- "$source" "$temporary/new" || return 1
  [[ "$probe" == - ]] || bounded_probe "$temporary/new/$probe" "$@" >/dev/null 2>&1 || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  snapshot_publication "$temporary" "$destination" || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  assert_publication_state "$destination" false "$authorized" || return 1
  changed=true
  rm -rf -- "$destination" || return 1
  mv -T -- "$temporary/new" "$destination" || return 1
  record_install "$tool" "$version" "$owner" "$destination" || return 1
  committed=true
)

# Publish an application and its command links as one rollback-capable operation.
# The probe is a shell function taking the staged application root.
install_managed_app() (
  local source="$1" destination="$2" tool="$3" version="$4" owner="$5" probe="$6"
  shift 6
  local temporary root path stamp index name backup stage_id takeover verified_owned committed=false changed=false ledger_fd
  local -a paths=("$destination") names=("$tool")
  local -a takeovers=() states=() approvals=()
  managed_operation_lock || return 1
  root="$(managed_state_root)"
  for name in "$@"; do
    paths+=("$HOME/.local/bin/$name")
    names+=("$name")
  done
  for path in "${paths[@]}"; do
    assert_canonical_parent "$path" || return 1
  done
  mkdir -p "$(dirname "$destination")" "$HOME/.local/bin" || return 1
  for index in "${!paths[@]}"; do
    path="${paths[$index]}"
    takeover=false
    verified_owned=false
    if [[ "$path" == "$HOME/.local/bin/"* ]] && binary_replacement_requested "$tool" &&
      [[ -f "$path" || -L "$path" ]]; then
      if target_is_owned "$path"; then
        verified_owned=true
      else
        takeover=true
        takeovers+=("$index")
      fi
    fi
    approvals[$index]="$takeover"
    states[$index]="$(publication_state "$path" "$takeover" "$verified_owned")" || return 1
  done
  temporary="$(mktemp -d "$(dirname "$destination")/.dotfiles-app.XXXXXX")" || return 1
  stage_id="$(publication_directory_id "$temporary")" || return 1
  cleanup_app() {
    local status="$?" rollback_failed=false restore_dir=""
    trap '' HUP INT TERM
    if [[ "$(publication_directory_id "$temporary")" != "$stage_id" ]]; then
      log_error "Staging directory moved or was replaced; recovery files left in the original directory" || true
      exit 1
    fi
    if [[ "$changed" == true && "$committed" == false ]]; then
      for index in "${!paths[@]}"; do
        path="${paths[$index]}"
        rm -rf -- "$path" || rollback_failed=true
        if [[ -e "$temporary/old-$index" || -L "$temporary/old-$index" ]]; then
          cp -a --reflink=auto -- "$temporary/old-$index" "$path" || rollback_failed=true
        fi
        stamp="$(ownership_stamp "$path")"
        if [[ -f "$temporary/stamp-$index" ]]; then
          ensure_private_directory "$(dirname "$stamp")" || rollback_failed=true
        else
          rm -f -- "$stamp" || rollback_failed=true
        fi
      done
      if ! {
        exec {ledger_fd}>"$root/ledger.lock" &&
          flock -x "$ledger_fd" &&
          restore_dir="$(mktemp -d "$root/.restore-app-metadata.XXXXXX")"
      }; then
        rollback_failed=true
      else
        for index in "${!paths[@]}"; do
          path="${paths[$index]}"
          stamp="$(ownership_stamp "$path")"
          if [[ -f "$temporary/stamp-$index" ]]; then
            cp -p -- "$temporary/stamp-$index" "$restore_dir/stamp-restore" &&
              mv -Tf -- "$restore_dir/stamp-restore" "$stamp" || rollback_failed=true
          fi
        done
        : >"$restore_dir/ledger-restore"
        if [[ -f "$root/installed.tsv" ]]; then
          awk -F '\t' 'NR == FNR { paths[$0] = 1; next } !($4 in paths)' \
            "$temporary/paths" "$root/installed.tsv" >"$restore_dir/ledger-restore" || rollback_failed=true
        fi
        cat "$temporary/records" >>"$restore_dir/ledger-restore" || rollback_failed=true
        chmod 600 "$restore_dir/ledger-restore" || rollback_failed=true
        mv -Tf -- "$restore_dir/ledger-restore" "$root/installed.tsv" || rollback_failed=true
        rm -rf -- "$restore_dir" || true
        exec {ledger_fd}>&-
      fi
      [[ "$status" != 0 ]] || status=1
    fi
    if [[ "$rollback_failed" == true ]]; then
      log_error "Recovery files retained at $temporary; rollback incomplete for $destination" || true
      [[ "$status" != 0 ]] || status=1
      exit "$status"
    fi
    rm -rf -- "$temporary" || status=1
    exit "$status"
  }
  trap cleanup_app EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  cp -a -- "$source" "$temporary/new" || return 1
  "$probe" "$temporary/new" || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  printf '%s\n' "${paths[@]}" >"$temporary/paths"
  touch "$temporary/records"
  for index in "${!paths[@]}"; do
    path="${paths[$index]}"
    if [[ -e "$path" || -L "$path" ]]; then
      cp -a -- "$path" "$temporary/old-$index" || return 1
    fi
    stamp="$(ownership_stamp "$path")"
    [[ ! -f "$stamp" ]] || cp -p "$stamp" "$temporary/stamp-$index" || return 1
    if [[ -f "$root/installed.tsv" ]]; then
      awk -F '\t' -v path="$path" '$4 == path' "$root/installed.tsv" >>"$temporary/records"
    fi
  done
  if ((${#takeovers[@]})); then
    assert_publication_stage "$temporary" "$stage_id" || return 1
    for index in "${takeovers[@]}"; do
      assert_publication_state "${paths[$index]}" true "${states[$index]}" || return 1
    done
    backup="$root/binary-backups/$(date -u '+%Y%m%dT%H%M%S%NZ')-$tool"
    ensure_private_directory "$backup" || return 1
    for index in "${takeovers[@]}"; do
      cp -a -- "$temporary/old-$index" "$backup/${names[$index]}" || return 1
    done
    log_warn "Backed up approved $tool command paths to $backup before replacement"
  fi
  assert_publication_stage "$temporary" "$stage_id" || return 1
  for index in "${!paths[@]}"; do
    assert_publication_state "${paths[$index]}" "${approvals[$index]}" "${states[$index]}" || return 1
  done
  changed=true
  rm -rf -- "$destination" || return 1
  mv -T -- "$temporary/new" "$destination" || return 1
  for index in "${!paths[@]}"; do
    [[ "$index" != 0 ]] || continue
    ln -s "$destination/bin/${names[$index]}" "$temporary/link-$index" || return 1
    mv -Tf -- "$temporary/link-$index" "${paths[$index]}" || return 1
  done
  "$probe" "$destination" || return 1
  record_install "$tool" "$version" "$owner" "$destination" || return 1
  for index in "${!paths[@]}"; do
    [[ "$index" != 0 ]] || continue
    record_install "${names[$index]}" "$version" symlink "${paths[$index]}" || return 1
  done
  committed=true
)

managed_state_root() {
  printf '%s\n' "${DOTFILES_STATE_DIR:-$HOME/.local/state/dotfiles}"
}

ensure_private_directory() {
  local directory="$1"
  umask 077
  mkdir -p "$directory"
  chmod 700 "$directory"
}

record_install() (
  local tool="$1" version="$2" owner="$3" target="$4"
  local ledger root temporary stamp signature ledger_fd stamp_tmp="" old_stamp=""
  root="$(managed_state_root)"
  ledger="$root/installed.tsv"
  ensure_private_directory "$root"
  exec {ledger_fd}>"$root/ledger.lock"
  chmod 600 "$root/ledger.lock"
  flock -x "$ledger_fd" || return 1
  temporary="$(mktemp "$root/.installed.XXXXXX")" || return 1
  trap 'rm -f -- "$temporary"; [[ -z "$stamp_tmp" ]] || rm -f -- "$stamp_tmp"; [[ -z "$old_stamp" ]] || rm -f -- "$old_stamp"' EXIT
  touch "$ledger"
  awk -F '\t' -v tool="$tool" -v target="$target" \
    '!( $1 == tool && $4 == target )' "$ledger" >"$temporary" || return 1
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$tool" "$version" "$owner" "$target" "${DOTFILES_SECTION:-unknown}" \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$temporary" || return 1
  if [[ "$target" == /* && (-e "$target" || -L "$target") ]]; then
    stamp="$(ownership_stamp "$target")"
    mkdir -p "$(dirname "$stamp")" || return 1
    chmod 700 "$(dirname "$stamp")" || return 1
    signature="$(managed_target_digest "$target")" || return 1
    stamp_tmp="$(mktemp "${stamp}.XXXXXX")" || return 1
    printf '%s\n' "$signature" >"$stamp_tmp" || return 1
    if [[ -f "$stamp" ]]; then
      old_stamp="$(mktemp "${stamp}.previous.XXXXXX")" || return 1
      cp -p -- "$stamp" "$old_stamp" || return 1
    fi
    mv -Tf -- "$stamp_tmp" "$stamp" || return 1
  fi
  if ! mv -Tf -- "$temporary" "$ledger"; then
    if [[ -n "$old_stamp" ]]; then
      mv -Tf -- "$old_stamp" "$stamp"
    elif [[ -n "$stamp_tmp" ]]; then
      rm -f -- "$stamp"
    fi
    return 1
  fi
)

forget_install() (
  local tool="$1" ledger temporary ledger_fd root
  root="$(managed_state_root)"
  ledger="$(managed_state_root)/installed.tsv"
  [[ -f "$ledger" ]] || return 0
  exec {ledger_fd}>"$root/ledger.lock"
  flock -x "$ledger_fd" || return 1
  temporary="$(mktemp "$root/.installed.XXXXXX")" || return 1
  trap 'rm -f -- "$temporary"' EXIT
  awk -F '\t' -v tool="$tool" -v target="${2:-}" '$1 != tool || (target != "" && $4 != target)' "$ledger" >"$temporary" || return 1
  mv "$temporary" "$ledger" || return 1
  chmod 600 "$ledger"
)

managed_link() (
  local target="$1" link="$2" tool="$3" version="$4"
  local temporary backup changed=false committed=false unchanged=false verified_owned=false takeover=false authorized stage_id
  managed_operation_lock || return 1
  assert_canonical_parent "$link" || return 1
  if [[ -f "$link" && -x "$link" && ! -L "$link" && "$(realpath -m -- "$target")" == "$(realpath -m -- "$link")" ]]; then
    log_skip "Preserving existing executable at $link; no self-link needed"
    return 0
  fi
  if [[ -L "$link" && "$(readlink "$link")" == "$target" ]]; then
    if target_is_owned "$link"; then
      unchanged=true
      verified_owned=true
    elif ! binary_replacement_requested "$tool"; then
      log_warn "Preserving matching external link at $link without adopting ownership"
      return 0
    fi
  fi
  if [[ "$unchanged" == true ]]; then
    :
  elif binary_replacement_requested "$tool" && [[ -f "$link" || -L "$link" ]] && ! target_is_owned "$link"; then
    [[ "$link" == "$HOME/.local/bin/"* && "$(realpath -m -- "$(dirname "$link")")" == "$(dirname "$link")" ]] || return 1
    [[ -x "$target" ]] || return 1
    takeover=true
  fi
  mkdir -p "$(dirname "$link")" || return 1
  authorized="$(publication_state "$link" "$takeover" "$verified_owned")" || return 1
  temporary="$(mktemp -d "$(dirname "$link")/.dotfiles-link.XXXXXX")" || return 1
  stage_id="$(publication_directory_id "$temporary")" || return 1
  trap 'cleanup_publication "$?" "$temporary" "$link" "$changed" "$committed" "$stage_id"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  ln -s -- "$target" "$temporary/new" || return 1
  assert_publication_stage "$temporary" "$stage_id" || return 1
  snapshot_publication "$temporary" "$link" || return 1
  if [[ "$takeover" == true ]]; then
    assert_publication_stage "$temporary" "$stage_id" || return 1
    assert_publication_state "$link" true "$authorized" || return 1
    backup="$(managed_state_root)/binary-backups/$(date -u '+%Y%m%dT%H%M%S%NZ')-$tool"
    ensure_private_directory "$backup" || return 1
    cp -a -- "$temporary/previous" "$backup/$(basename "$link")" || return 1
    log_warn "Backed up approved $tool command path to $backup before replacement"
  fi
  assert_publication_stage "$temporary" "$stage_id" || return 1
  assert_publication_state "$link" "$takeover" "$authorized" || return 1
  changed=true
  [[ "$unchanged" == true ]] || mv -Tf -- "$temporary/new" "$link" || return 1
  record_install "$tool" "$version" symlink "$link" || return 1
  committed=true
)
