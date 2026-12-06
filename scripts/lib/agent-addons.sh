#!/usr/bin/env bash
# Internal agent add-on helpers; source scripts/lib.sh as the public entry point.

omp_install_package() {
  managed_operation _omp_install_package "$@"
}

# Native OMP mutates a shared dependency tree and manifest as one manager scope.
omp_plugin_transaction() (
  local package="$1" tool="$2" callback="$3" root target validation temporary committed=false changed=false
  shift 3
  root="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}"
  [[ "$(realpath -m -- "$root")" == "$root" &&
  "$(realpath -m -- "$root/node_modules")" == "$root/node_modules" ]] || return 1
  target="$root/node_modules/$package"
  local path
  for path in "$target" "$root/package.json" "$root/bun.lock" "$root/bun.lockb" "$root/package-lock.json"; do
    [[ ! -L "$path" && "$(realpath -m -- "$(dirname "$path")")" == "$(dirname "$path")" ]] || return 1
  done
  validation="$(omp_plugin_validation_path "$package")"
  temporary="$(mktemp -d "$(managed_state_root)/.omp-transaction.XXXXXX")" || return 1
  cleanup_omp() {
    local status="$?" failed=false
    trap '' HUP INT TERM
    if [[ "$changed" == true && "$committed" == false ]]; then
      restore_publication "$temporary/root" "$root" || failed=true
      restore_publication_metadata "$temporary/package" "$target" || failed=true
      restore_publication "$temporary/validation" "$validation" || failed=true
      [[ "$status" != 0 ]] || status=1
    fi
    if [[ "$failed" == true ]]; then
      log_error "OMP recovery incomplete for $tool; retain recovery files at $temporary"
      [[ "$status" != 0 ]] || status=1
      exit "$status"
    fi
    rm -rf -- "$temporary" || status=1
    exit "$status"
  }
  trap cleanup_omp EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  mkdir "$temporary/root" "$temporary/package" "$temporary/validation" || return 1
  snapshot_publication "$temporary/root" "$root" || return 1
  snapshot_publication "$temporary/package" "$target" false || return 1
  snapshot_publication "$temporary/validation" "$validation" || return 1
  changed=true
  "$callback" "$@" || return 1
  committed=true
)

_omp_install_package() {
  local package="$1" version="$2" tool="$3"
  local root manifest installed_version=""
  root="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}"
  manifest="$root/node_modules/$package/package.json"

  if [[ -e "$root/node_modules/$package" || -L "$root/node_modules/$package" ]] &&
    { [[ -L "$root/node_modules/$package" ||
      "$(realpath -m -- "$(dirname "$manifest")")" != "$(dirname "$manifest")" ]] ||
      ! target_is_owned "$root/node_modules/$package"; }; then
    log_warn "Preserving $tool: existing plugin is unowned or modified; compatibility validation requires a reviewed migration"
    ((_PRESERVED++)) || true
    return 0
  fi

  if [[ -f "$manifest" ]]; then
    installed_version="$(jq -r '.version // empty' "$manifest" 2>/dev/null || true)"
  fi
  if version_equals "$installed_version" "$version" && omp_plugin_is_validated "$package"; then
    log_skip "$tool $version already installed in OMP"
    return 0
  fi

  omp_plugin_transaction "$package" "$tool" _omp_install_candidate "$package" "$version" "$tool" || return 1
  ((_INSTALLED++)) || true
}

_omp_install_candidate() {
  local package="$1" version="$2" tool="$3" root manifest spec installed_version
  root="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}"
  manifest="$root/node_modules/$package/package.json"
  spec="$package@$version"
  assert_owned_target "$root/node_modules/$package" || return 1

  local omp_before omp_after
  omp_before="$(managed_target_digest "$(command -v omp)")" || return 1
  log_info "Installing $tool $version for OMP"
  omp plugin install "$spec" || return 1
  omp_after="$(managed_target_digest "$(command -v omp)")" || return 1
  [[ "$omp_before" == "$omp_after" ]] || {
    log_error "OMP changed during plugin validation; retry before certifying compatibility"
    return 1
  }
  [[ -f "$manifest" ]] || {
    log_error "$tool package manifest was not created at $manifest"
    return 1
  }
  installed_version="$(jq -r '.version // empty' "$manifest")" || return 1
  version_equals "$installed_version" "$version" || {
    log_error "$tool expected version $version, found ${installed_version:-unknown}"
    return 1
  }
  record_install "$tool" "$version" "omp:$package" "$root/node_modules/$package" || return 1
  local validation temporary
  validation="$(omp_plugin_validation_path "$package")"
  temporary="$(mktemp "${validation}.XXXXXX")" || return 1
  omp_plugin_signature "$package" >"$temporary" || {
    rm -f "$temporary"
    return 1
  }
  chmod 600 "$temporary" || return 1
  mv -f -- "$temporary" "$validation" || return 1
  log_success "$tool $version installed for OMP"
}

omp_plugin_validation_path() {
  local key
  key="$(printf '%s\n%s' "${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}" "$1" | sha256sum | cut -d' ' -f1)"
  printf '%s/omp-validation-%s.sha256\n' "$(managed_state_root)" "$key"
}

omp_plugin_signature() {
  local executable root
  executable="$(command -v omp)" || return 1
  [[ -f "$executable" ]] || return 1
  root="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}/node_modules"
  [[ -f "$root/$1/package.json" ]] || return 1
  printf '%s\n%s\n%s\n' "$(readlink -f "$executable")" \
    "$(managed_target_digest "$executable")" "$(managed_target_digest "$root")" | sha256sum | cut -d' ' -f1
}

omp_plugin_is_validated() {
  local receipt signature
  receipt="$(omp_plugin_validation_path "$1")"
  [[ -f "$receipt" && ! -L "$receipt" ]] || return 1
  signature="$(omp_plugin_signature "$1")" || return 1
  [[ "$(<"$receipt")" == "$signature" ]]
}

remove_retired_omp_optimizer() {
  managed_operation omp_plugin_transaction @xynogen/pix-optimizer pix-optimizer _remove_retired_omp_optimizer
}

_remove_retired_omp_optimizer() {
  local root="${DOTFILES_OMP_PLUGIN_ROOT:-$HOME/.omp/plugins}"
  local package=@xynogen/pix-optimizer
  [[ "$(realpath -m -- "$root")" == "$root" &&
  "$(realpath -m -- "$root/node_modules")" == "$root/node_modules" ]] || {
    log_error "Preserving redirected OMP plugin directory; review before removing Pix Optimizer"
    return 1
  }
  local declared
  declared="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/omp-settings.py" "$root/package.json" --has-retired)" || return 1
  if [[ "$declared" == true || -e "$root/node_modules/$package" || -L "$root/node_modules/$package" ]]; then
    log_info "Removing retired Pix Optimizer through OMP"
    omp plugin uninstall "$package" || return 1
    [[ ! -e "$root/node_modules/$package" && ! -L "$root/node_modules/$package" ]] || {
      log_error "OMP did not remove Pix Optimizer; retry its native uninstall"
      return 1
    }
  fi
  declared="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/omp-settings.py" "$root/package.json" --has-retired)" || return 1
  [[ "$declared" == false ]] || {
    log_error "OMP still declares Pix Optimizer; retirement was not completed"
    return 1
  }
  # Remove only the compatibility override previously introduced by bootstrap.
  /usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/omp-settings.py" \
    "$root/package.json" >/dev/null || return 1
  forget_install pix-optimizer
}

install_github_agent_skill() {
  managed_operation _install_github_agent_skill "$@"
}

_install_github_agent_skill() {
  local skill="$1" repo="$2" version="$3" expected_sha="$4"
  local destination="$HOME/.agents/skills/$skill" installed_version=""
  if [[ "$(realpath -m -- "$(dirname "$destination")")" != "$(dirname "$destination")" ]]; then
    log_warn "Preserving existing or redirected $skill skill destination; manual migration required"
    ((_PRESERVED++)) || true
    return 0
  fi
  if [[ -e "$destination" || -L "$destination" ]]; then
    if [[ -d "$destination" && ! -L "$destination" ]] && target_is_owned "$destination"; then
      if [[ -r "$(managed_state_root)/installed.tsv" ]]; then
        installed_version="$(
          awk -F '\t' -v skill="$skill" -v owner="agent-skill:$repo" -v target="$destination" \
            '$1 == skill && $3 == owner && $4 == target { print $2; exit }' \
            "$(managed_state_root)/installed.tsv"
        )"
      fi
      if [[ -n "$installed_version" ]] && version_ge "$installed_version" "$version"; then
        log_skip "$skill agent skill $installed_version already installed or newer"
        return 0
      fi
      _publish_github_agent_skill "$skill" "$repo" "$version" "$expected_sha" || return 1
      ((_UPGRADED++)) || true
      log_success "$skill agent skill upgraded to $version"
      return 0
    fi
    log_warn "Preserving existing or redirected $skill skill destination; manual migration required"
    ((_PRESERVED++)) || true
    return 0
  fi

  _publish_github_agent_skill "$skill" "$repo" "$version" "$expected_sha" || return 1
  ((_INSTALLED++)) || true
  log_success "$skill agent skill $version installed"
}

_publish_github_agent_skill() (
  local skill="$1" repo="$2" version="$3" expected_sha="$4"
  local destination="$HOME/.agents/skills/$skill" tmpdir archive source
  tmpdir="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$tmpdir"' EXIT
  archive="$tmpdir/source.tar.gz"
  log_info "Installing $skill agent skill $version"
  download_verified \
    "https://codeload.github.com/$repo/tar.gz/refs/tags/v$version" \
    "$archive" "sha256:$expected_sha" "$skill-v$version.tar.gz" || return 1
  mkdir -p "$tmpdir/source" || return 1
  tar -xzf "$archive" -C "$tmpdir/source" --strip-components=1 || return 1
  source="$tmpdir/source/skills/$skill"
  [[ -f "$source/SKILL.md" ]] || {
    rm -rf "$tmpdir"
    log_error "$skill archive does not contain skills/$skill/SKILL.md"
    return 1
  }
  [[ ! -e "$destination" || -d "$destination" ]] || {
    rm -rf "$tmpdir"
    log_error "$skill destination exists and is not a directory: $destination"
    return 1
  }
  install_managed_tree "$source" "$destination" "$skill" "$version" "agent-skill:$repo" - || return 1
)
