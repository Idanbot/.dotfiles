#!/usr/bin/env bash
# Internal runtimes helpers; source scripts/lib.sh as the public entry point.

runtime_activation_ready() {
  [[ "$1" == java ]] || return 0
  local pointer="$HOME/.local/share/dotfiles/tools/java/current"
  [[ -e "$pointer" || -L "$pointer" ]] || return 0
  [[ "$(realpath -m -- "$(dirname "$pointer")")" == "$(dirname "$pointer")" ]] && target_is_owned "$pointer"
}

java_runtime_version() {
  awk '$1 == "java.runtime.version" && $2 == "=" && NF == 3 {
    sub(/-LTS$/, "", $3)
    print $3
    matches++
  } END { if (matches != 1) exit 1 }'
}

# A missing candidate can be installed. Only an unchanged, exact managed
# payload may be reused; do not execute a candidate before verifying its tree.
check_runtime_candidate() {
  local root="$1" tool="$2" expected="$3" executable="$1/bin/$2" actual
  if [[ "$(realpath -m -- "$root")" != "$root" || -L "$root" ]]; then
    log_error "Preserving redirected $tool candidate path: $root"
    return 1
  fi
  [[ -e "$root" ]] || return 0
  assert_owned_target "$root" || return 1
  if [[ ! -d "$root" || ! -f "$executable" || ! -x "$executable" ||
    "$(realpath -m -- "$executable")" != "$executable" ]]; then
    log_error "Preserving $tool candidate without a canonical executable: $root"
    return 1
  fi
  case "$tool" in
    node)
      actual="$(bounded_probe "$executable" --version 2>/dev/null)" || actual=
      actual="${actual#v}"
      ;;
    java)
      actual="$(bounded_probe "$executable" -XshowSettings:properties -version 2>&1 |
        java_runtime_version)" || actual=
      ;;
    *) return 1 ;;
  esac
  if [[ "$actual" != "$expected" ]]; then
    log_error "Preserving $tool candidate at $root: could not verify exact version $expected; review or move it aside before retrying"
    return 1
  fi
}

rust_host_triple() {
  case "$(get_arch)" in
    amd64) printf 'x86_64-unknown-linux-gnu\n' ;;
    arm64) printf 'aarch64-unknown-linux-gnu\n' ;;
    *) return 1 ;;
  esac
}

rust_active_default() {
  local active
  active="$(RUSTUP_AUTO_INSTALL=0 bounded_probe "$HOME/.cargo/bin/rustup" show active-toolchain 2>/dev/null)" ||
    return 1
  [[ "$active" =~ ^([0-9]+\.[0-9]+\.[0-9]+-(x86_64|aarch64)-unknown-linux-gnu)\ \(default\)$ ]] ||
    return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# An empty result authorizes a fresh install or an upgrade of a verified scope.
rust_mutation_blocker() {
  local target="$1" current="$2" manager="$HOME/.cargo/bin/rustup" root="$HOME/.rustup"
  local binary path default triple destination
  if (($# == 4)) && [[ "$(command -v "$3" || true)" != "$4" ]]; then
    printf 'active Rust executable changed during preflight; manual Rust migration required\n'
    return
  fi
  if [[ "${CARGO_HOME:-$HOME/.cargo}" != "$HOME/.cargo" ||
    "${RUSTUP_HOME:-$root}" != "$root" || -n "${RUSTUP_TOOLCHAIN:-}" ]]; then
    printf 'custom Rust scope or toolchain override; manual Rust migration required\n'
    return
  fi
  for path in "$HOME/.cargo" "$HOME/.cargo/bin" "$root" "$root/toolchains" \
    "$root/downloads" "$root/tmp" "$root/update-hashes"; do
    if [[ "$(realpath -m -- "$path")" != "$path" || (-e "$path" && ! -d "$path") ]]; then
      printf 'redirected or invalid Rust scope; manual Rust migration required\n'
      return
    fi
  done
  if ! command_exists rustup && ! command_exists rustc && ! command_exists cargo &&
    [[ ! -e "$HOME/.cargo" && ! -e "$root" ]]; then
    return 0
  fi
  path="$(command -v rustup || true)"
  if [[ ! "$current" =~ [0-9]+\.[0-9]+\.[0-9]+ ||
    "$path" != /* || ! "$path" -ef "$manager" ||
    ! -x "$manager" || -L "$manager" ]] || ! target_is_owned "$manager"; then
    printf 'unowned or unverifiable Rust manager; manual Rust migration required\n'
    return
  fi
  for binary in rustc cargo; do
    path="$(command -v "$binary" || true)"
    if [[ "$path" != /* || ! "$path" -ef "$manager" ]]; then
      printf 'external Rust/Cargo executable; manual Rust migration required\n'
      return
    fi
  done
  if [[ ! -f "$root/settings.toml" || -L "$root/settings.toml" ]] ||
    ! target_is_owned "$root/settings.toml" || ! default="$(rust_active_default)"; then
    printf 'Rust default or settings are unowned, changed, or overridden; manual Rust migration required\n'
    return
  fi
  path="$root/toolchains/$default"
  if [[ ! -d "$path" || -L "$path" ]] || ! target_is_owned "$path"; then
    printf 'active Rust toolchain is unowned or modified; manual Rust migration required\n'
    return
  fi
  triple="$(rust_host_triple)" || return 1
  destination="$root/toolchains/$target-$triple"
  path="$root/update-hashes/$target-$triple"
  if [[ -L "$path" || -L "$destination" ]] ||
    { [[ -e "$destination" ]] && { [[ ! -d "$destination" ]] || ! target_is_owned "$destination"; }; } ||
    { [[ ! -d "$destination" && -e "$path" ]]; }; then
    printf 'requested Rust toolchain is unowned or modified; manual Rust migration required\n'
  fi
  return 0
}

runtime_is_current() {
  local binary="$1" target="$2" current="$3"
  local decision_id=""
  decision_id="$(tool_id_for_binary "$binary")"
  decision_blocks_mutation "$binary" "$decision_id" "$target" && return 0
  if command_exists "$binary" && [[ -z "$(extract_version "$current" || true)" ]]; then
    if binary_replacement_requested "$binary" && replacement_supported "$binary" 2>/dev/null && runtime_activation_ready "$binary"; then
      return 1
    fi
    log_warn "Preserving existing $binary with an unknown version; update skipped (unsupported named takeovers require manual migration)"
    ((_PRESERVED++)) || true
    return 0
  fi
  if command_exists "$binary" && version_ge "$current" "$target"; then
    if version_equals "$current" "$target"; then
      log_skip "$binary $(extract_version "$current") matches repository $target"
    else
      log_skip "$binary $(extract_version "$current") is newer than repository $target; preserving current runtime"
    fi
    return 0
  fi
  preserve_existing_release_binary "$binary" "$current"
}

npm_global_prefix() {
  printf '%s\n' "${DOTFILES_NPM_PREFIX:-$HOME/.local/share/npm}"
}

append_runtime_paths() {
  local directory
  for directory in "$@"; do
    case ":$PATH:" in
      *":$directory:"*) ;;
      *) PATH="${PATH:+$PATH:}$directory" ;;
    esac
  done
  export PATH
}

activate_node_paths() {
  local prefix
  prefix="$(npm_global_prefix)"
  append_runtime_paths "$HOME/.local/bin" "$prefix/bin"
}

npm_install_global() {
  managed_operation _npm_install_global "$@"
}

_npm_install_global() {
  local package="$1" version="$2" binary="$3" allow_scripts="${4:-}"
  activate_node_paths
  decision_blocks_mutation "$binary" "$(tool_id_for_binary "$binary")" "$version" "$(command -v "$binary" 2>/dev/null || true)" && return 0
  if ! manager_scope npm "$package" "$binary"; then
    manager_preserved "$binary" npm 'package scope or command bindings could not be verified'
    return 0
  fi
  manager_is_current "$binary" "$version" && return 0
  if ! manager_assert_owned "npm:$package"; then
    manager_preserved "$binary" npm 'package or published command is unowned or locally modified'
    return 0
  fi
  manager_transaction _npm_install_candidate npm "$package" "$binary" "$version" || return 1
  log_success "$binary $version installed"
  ((_INSTALLED++)) || true
}

_npm_install_candidate() {
  local -a arguments=(install --global --prefix "$MANAGER_ROOT" --no-audit --no-fund)
  [[ -z "$allow_scripts" ]] || arguments+=("--allow-scripts=$allow_scripts")
  run_manager npm "${arguments[@]}" "$package@$version"
}
