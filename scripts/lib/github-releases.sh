#!/usr/bin/env bash
# Internal GitHub release helpers; source scripts/lib.sh as the public entry point.

github_asset_name() {
  local template="$1" tag="$2" arch="$3" version
  version="$(version_without_v "$tag")"
  template="${template//\{tag\}/$tag}"
  template="${template//\{version\}/$version}"
  template="${template//\{arch\}/$arch}"
  printf '%s\n' "$template"
}

binary_replacement_requested() {
  [[ ",${DOTFILES_REPLACE_BINARIES:-}," == *",$1,"* ]]
}

replacement_supported() {
  PYTHONPATH="$DOTFILES_SOURCE_DIR/scripts${PYTHONPATH:+:$PYTHONPATH}" \
    /usr/bin/python3 -B -m dotfiles.replacements "$1" "${2:-auto}"
}

preserve_existing_release_binary() {
  local binary="$1" current="$2" target="${DOTFILES_BIN_DIR:-$HOME/.local/bin}/$1"
  if command_exists "$binary" && [[ -z "$(extract_version "$current" || true)" ]] &&
    ! binary_replacement_requested "$binary"; then
    log_warn "Preserving existing $binary with an unknown or timed-out version"
    ((_PRESERVED++)) || true
    return 0
  fi
  if ! runtime_activation_ready "$binary"; then
    log_warn "Preserving $binary: activation pointer is unowned or modified; manual migration required before an upgrade"
    ((_PRESERVED++)) || true
    return 0
  fi
  # Policy-managed runs must not shadow an executable owned by another installer.
  if [[ -n "${DOTFILES_VERSION_PLAN:-}" ]] && command_exists "$binary"; then
    target="$(command -v "$binary")"
    if [[ "$binary" == aws ]] && target_is_owned /usr/local/aws-cli; then
      return 1
    fi
    if [[ ! -f "$target" || ! -x "$target" ]]; then
      log_warn "Preserving unowned $binary at $target; update skipped"
      ((_PRESERVED++)) || true
      return 0
    fi
  fi
  [[ -e "$target" || -L "$target" ]] || return 1
  target_is_owned "$target" && return 1
  local package
  package="$(dpkg-query -S "$(readlink -f -- "$target")" 2>/dev/null | head -1 || true)"
  if [[ -n "$package" ]]; then
    log_warn "Preserving package-managed $binary at $target (${package%%: /*}); repository version is advisory"
    log_info "Update $binary through its package manager; binary replacement is not appropriate for this path"
    ((_PRESERVED++)) || true
    return 0
  fi
  if binary_replacement_requested "$binary"; then
    if replacement_supported "$binary" 2>/dev/null; then
      return 1
    fi
    log_warn "Preserving $binary: named takeover is unsupported for this backend; manual migration required"
    ((_PRESERVED++)) || true
    return 0
  fi
  [[ -f "$target" && -x "$target" ]] || return 1
  [[ -n "${DOTFILES_VERSION_PLAN:-}" || -n "$(extract_version "$current")" ]] || return 1
  local reason='unowned or modified'
  if [[ -f "$(managed_state_root)/installed.tsv" ]] &&
    awk -F '\t' -v target="$target" '$4 == target { found = 1 } END { exit !found }' "$(managed_state_root)/installed.tsv" &&
    [[ ! -f "$(ownership_stamp "$target")" ]]; then
    reason='legacy installation without an ownership stamp'
  fi
  log_warn "Preserving existing $binary (${current%%$'\n'*}) at $target; upgrade skipped: $reason"
  if replacement_supported "$binary" 2>/dev/null; then
    log_info "To back it up and replace only this binary, rerun with DOTFILES_REPLACE_BINARIES=$binary"
  else
    log_info "Named takeover is unsupported for $binary's backend; review a manual migration"
  fi
  ((_PRESERVED++)) || true
  return 0
}

_publish_github_release() (
  local outcome_file="$1" mode="$2" binary="$3" repo="$4" tag="$5" asset="$6" target_item="$7" checksum_url="$8" version_command="$9"
  local tmpdir download_path candidate
  tmpdir="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$tmpdir"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  if [[ "$mode" == archive ]]; then
    download_path="$tmpdir/$asset"
    candidate="$tmpdir/$target_item"
  else
    download_path="$tmpdir/$target_item"
    candidate="$download_path"
  fi
  log_info "Installing $binary from $repo $tag"
  download_verified \
    "https://github.com/${repo}/releases/download/${tag}/${asset}" \
    "$download_path" "$checksum_url" "$asset" || return 1
  if [[ "$mode" == archive ]]; then
    case "$download_path" in
      *.zip)
        unzip -q "$download_path" -d "$tmpdir" || return 1
        ;;
      *)
        tar -xf "$download_path" -C "$tmpdir" "$target_item" || return 1
        ;;
    esac
  fi
  DOTFILES_BINARY_RESULT_FILE="$outcome_file" \
    install_managed_binary "$candidate" "$binary" "${tag#v}" "github:$repo" "$version_command" || return 1
)

_install_github_release() {
  local mode="$1" binary="$2" repo="$3" requested_version="$4" asset_template="$5" target_template="$6" checksum_template="$7"
  local version_command="${8:-$binary --version}" tag target_version arch asset target_item checksum_url current
  local outcome_file outcome publish_status=0

  tag="$(resolve_tool_version "$repo" "$requested_version")"
  target_version="${tag#bun-}"
  target_version="${target_version#v}"
  decision_blocks_mutation "$binary" "$(tool_id_for_binary "$binary")" "$target_version" && return 0
  local -a probe
  read -r -a probe <<<"$version_command"
  current="$(observe_version "${probe[@]}" || true)"
  if is_installed "$binary" && version_ge "$current" "$tag"; then
    log_skip "$binary $tag already installed or newer"
    return 0
  fi

  preserve_existing_release_binary "$binary" "$current" && return 0

  arch="$(get_arch)"
  asset="$(github_asset_name "$asset_template" "$tag" "$arch")"
  target_item="$(github_asset_name "$target_template" "$tag" "$arch")"
  checksum_url="$(github_asset_name "$checksum_template" "$tag" "$arch")"
  outcome_file="$(mktemp)" || return 1
  if _publish_github_release "$outcome_file" "$mode" "$binary" "$repo" "$tag" "$asset" "$target_item" "$checksum_url" "$version_command"; then
    if [[ -s "$outcome_file" ]]; then
      outcome="$(<"$outcome_file")"
    else
      outcome=installed
    fi
    rm -f -- "$outcome_file"
  else
    publish_status=$?
    rm -f -- "$outcome_file"
    return "$publish_status"
  fi
  case "$outcome" in
    preserved)
      ((_PRESERVED++)) || true
      ;;
    unchanged)
      log_skip "$binary $tag already installed"
      ;;
    *)
      log_success "$binary $tag installed"
      if [[ -n "$current" ]]; then
        ((_UPGRADED++)) || true
      else
        ((_INSTALLED++)) || true
      fi
      ;;
  esac
}

install_github_archive() {
  _install_github_release archive "$@"
}

install_github_binary() {
  _install_github_release binary "$@"
}
