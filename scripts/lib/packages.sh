#!/usr/bin/env bash
# Internal packages helpers; source scripts/lib.sh as the public entry point.

_SUDO_KEEPALIVE_PID=""
_SUDO_PREV_EXIT_TRAP=""
_APT_UPDATED=false

apt_update_stamp() {
  [[ -n "${DOTFILES_RUN_ID:-}" ]] || return 1
  printf '%s/runs/%s/apt-updated\n' "$(managed_state_root)" "$DOTFILES_RUN_ID"
}

command_exists() { command -v "$1" >/dev/null 2>&1; }
is_installed() { command_exists "$1"; }
dpkg_package_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -Fq 'install ok installed'
}

docker_apt_packages() {
  local has_ce=false
  if dpkg_package_installed containerd.io ||
    dpkg_package_installed docker-ce ||
    dpkg_package_installed docker-ce-cli; then
    has_ce=true
  fi

  if is_installed docker; then
    if docker compose version >/dev/null 2>&1; then
      return 0
    fi
    if [[ "$has_ce" == true ]]; then
      printf '%s\n' docker-compose-plugin
    else
      printf '%s\n' docker-compose-v2
    fi
  elif [[ "$has_ce" == true ]]; then
    printf '%s\n' \
      docker-ce docker-ce-cli containerd.io \
      docker-buildx-plugin docker-compose-plugin
  else
    printf '%s\n' docker.io docker-compose-v2
  fi
}

cleanup_sudo_keepalive() {
  if [[ -n "${_SUDO_KEEPALIVE_PID:-}" ]]; then
    kill "$_SUDO_KEEPALIVE_PID" 2>/dev/null || true
    wait "$_SUDO_KEEPALIVE_PID" 2>/dev/null || true
    _SUDO_KEEPALIVE_PID=""
  fi
}

_sudo_extract_exit_trap() {
  local spec="$1"
  eval "set -- $spec"
  if [[ "${3:-}" != *_sudo_exit_handler* ]]; then
    _SUDO_PREV_EXIT_TRAP="${3:-}"
  fi
}

_sudo_capture_exit_trap() {
  local spec
  spec="$(trap -p EXIT || true)"
  [[ -n "$spec" ]] || return 0
  _sudo_extract_exit_trap "$spec"
}

_sudo_exit_handler() {
  local _sudo_exit_status=$?
  set +e
  cleanup_sudo_keepalive
  if [[ -n "${_SUDO_PREV_EXIT_TRAP:-}" ]]; then
    (exit "$_sudo_exit_status")
    eval "$_SUDO_PREV_EXIT_TRAP"
  fi
  exit "$_sudo_exit_status"
}

require_sudo() {
  local parent_pid="${BASHPID:-$$}"
  if ! sudo -n true 2>/dev/null; then
    log_info "Sudo access is required for system packages"
    sudo -v
  fi
  if [[ -z "${_SUDO_KEEPALIVE_PID:-}" ]]; then
    _sudo_capture_exit_trap
    (
      sleep_pid=""
      trap '[[ -z "$sleep_pid" ]] || kill "$sleep_pid" 2>/dev/null || true; exit 0' TERM INT HUP EXIT
      [[ -z "${STATE_OPERATION_FD:-}" ]] || exec {STATE_OPERATION_FD}>&-
      [[ -z "${MANAGED_OPERATION_FD:-}" ]] || exec {MANAGED_OPERATION_FD}>&-
      while kill -0 "$parent_pid" 2>/dev/null; do
        sudo -n true 2>/dev/null || exit 0
        sleep 45 &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || true
        sleep_pid=""
      done
    ) </dev/null >/dev/null 2>&1 8>&- &
    _SUDO_KEEPALIVE_PID=$!
    trap '_sudo_exit_handler' EXIT
  fi
}

apt_env() (
  umask 022
  sudo env \
    DEBIAN_FRONTEND=noninteractive \
    NEEDRESTART_MODE=a \
    UCF_FORCE_CONFFOLD=1 \
    "$@"
)

apt_update() {
  local stamp=""
  refresh_hashicorp_apt_keys || return 1
  apt_env apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any -qq update || return 1
  _APT_UPDATED=true
  if stamp="$(apt_update_stamp)" && [[ -d "$(dirname "$stamp")" ]]; then
    : >"$stamp"
    chmod 600 "$stamp"
  fi
}

apt_update_once() {
  local stamp=""
  [[ "${_APT_UPDATED:-false}" == true ]] && return 0
  if stamp="$(apt_update_stamp)" && [[ -f "$stamp" ]]; then
    _APT_UPDATED=true
    return 0
  fi
  apt_update
}

refresh_hashicorp_apt_keys() {
  local keyrings keyring fingerprints
  local expected=D55C0D1AC78A8D8126CB631CFC9CA96ACA026560
  keyrings="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/hashicorp-keyrings.py" \
    "${DOTFILES_APT_SOURCES_DIR:-/etc/apt}")" || return 1
  [[ -n "$keyrings" ]] || return 0
  command_exists gpg || {
    log_error 'HashiCorp APT key repair requires gnupg; install it from Ubuntu first'
    return 1
  }
  while IFS= read -r keyring; do
    [[ ! -L "$keyring" && "$(realpath -m -- "$(dirname "$keyring")")" == "$(dirname "$keyring")" ]] || {
      log_error "Preserving redirected HashiCorp keyring: $keyring"
      return 1
    }
    fingerprints="$(gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }' || true)"
    if grep -Fxq "$expected" <<<"$fingerprints"; then
      continue
    fi
    log_info "Refreshing HashiCorp's scoped APT signing key: $keyring"
    sudo install -d -m 0755 "$(dirname "$keyring")" || return 1
    install_apt_key https://apt.releases.hashicorp.com/gpg "$keyring" "$expected" || return 1
  done <<<"$keyrings"
}

apt_install() {
  local packages=("$@") to_install=() pkg version
  for pkg in "${packages[@]}"; do
    if dpkg_package_installed "$pkg"; then
      log_skip "$pkg (apt) already installed"
    else
      to_install+=("$pkg")
    fi
  done

  if [[ ${#to_install[@]} -eq 0 ]]; then
    return 0
  fi

  apt_update_once || return 1
  log_info "Installing apt packages: ${to_install[*]}"
  apt_env apt-get \
    -o Acquire::Retries=3 \
    -o Dpkg::Options::=--force-confold \
    -y --no-install-recommends install "${to_install[@]}"
  for pkg in "${to_install[@]}"; do
    if ! version="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null)" || [[ -z "$version" ]]; then
      log_warn "APT resolved $pkg without a concrete installed version; not recording a receipt"
      continue
    fi
    log_success "$pkg installed"
    record_install "$pkg" "$version" apt "$pkg"
    ((_INSTALLED++)) || true
  done
}

has_libicu_runtime() {
  compgen -G '/usr/lib/*/libicuuc.so.*' >/dev/null 2>&1 ||
    compgen -G '/lib/*/libicuuc.so.*' >/dev/null 2>&1 ||
    PATH="$PATH:/sbin:/usr/sbin" ldconfig -p 2>/dev/null | grep -Fq 'libicuuc.so.'
}

ensure_libicu_runtime() {
  has_libicu_runtime && return 0
  apt_update_once || return 1
  local icu_pkg=""
  icu_pkg="$(apt-cache pkgnames libicu 2>/dev/null | grep -E '^libicu[0-9]+$' | sort -V | tail -1 || true)"
  if [[ -z "$icu_pkg" ]]; then
    log_error "Could not resolve an Ubuntu libicu runtime package"
    return 1
  fi
  apt_install "$icu_pkg"
}

reconcile_apt_source() {
  local destination="$1" content="$2" obsolete stamp="" tmp
  shift 2
  sudo install -d -m 0755 "$(dirname "$destination")" || return 1
  tmp="$(mktemp)" || return 1
  if ! printf '%s\n' "$content" >"$tmp" ||
    ! sudo install -m 0644 "$tmp" "$destination"; then
    rm -f -- "$tmp"
    return 1
  fi
  rm -f -- "$tmp"
  for obsolete in "$@"; do
    [[ "$obsolete" == "$destination" ]] || sudo rm -f "$obsolete"
  done
  _APT_UPDATED=false
  if stamp="$(apt_update_stamp)"; then
    rm -f -- "$stamp"
  fi
}

install_apt_key() {
  local url="$1" destination="$2" expected_fingerprint="$3"
  local armored actual tmp expected fingerprints
  expected="${expected_fingerprint// /}"
  expected="${expected^^}"
  if [[ ! "$expected" =~ ^[0-9A-F]{40}$ ]]; then
    log_error "Invalid APT signing key fingerprint declaration for $url"
    return 1
  fi
  tmp="$(mktemp -d)" || return 1
  armored="$tmp/key.asc"
  if ! download "$url" "$armored"; then
    rm -rf -- "$tmp"
    return 1
  fi
  fingerprints="$(gpg --show-keys --with-colons "$armored" 2>/dev/null | awk -F: '$1 == "fpr" { print toupper($10) }' || true)"
  if ! actual="$(grep -Fx -m 1 -- "$expected" <<<"$fingerprints")" || [[ -z "$actual" ]]; then
    rm -rf -- "$tmp"
    log_error "APT signing key fingerprint mismatch for $url"
    return 1
  fi
  if ! gpg --dearmor <"$armored" >"$tmp/key.gpg" ||
    ! sudo install -m 0644 "$tmp/key.gpg" "$destination"; then
    rm -rf -- "$tmp"
    log_error "Failed to install verified APT signing key for $url"
    return 1
  fi
  rm -rf -- "$tmp"
  log_success "Verified APT signing key ${actual: -16}"
}

install_if_missing() {
  local cmd="$1"
  shift
  if is_installed "$cmd"; then
    log_skip "$cmd already installed"
    return 0
  fi
  log_info "Installing $cmd"
  if "$@"; then
    log_success "$cmd installed"
    ((_INSTALLED++)) || true
  else
    log_error "Failed to install $cmd"
    return 1
  fi
}

declare -Ag _PKG_VERSIONS=()
declare -Ag _PKG_META=()
declare -Ag _PKG_BIN_TO_ID=()
declare -Ag _PLAN_FIELDS=()
declare -Ag _PLAN_HAS_DECISION=()
declare -Ag _PLAN_DEC_SCHEMA=()
declare -Ag _PLAN_DEC_OP=()
declare -Ag _PLAN_DEC_TARGET=()
declare -Ag _PLAN_DEC_PATH_KIND=()
declare -Ag _PLAN_DEC_PATH=()
declare -Ag _PLAN_DEC_REASON=()
_PKG_CACHE_KEY=""
_PKG_LAST_KEY=""
_PLAN_SCHEMA=""
_PLAN_INVALID="0"

_packages_reset_cache() {
  _PKG_CACHE_KEY=""
  _PKG_VERSIONS=()
  _PKG_META=()
  _PKG_BIN_TO_ID=()
  _PLAN_SCHEMA=""
  _PLAN_INVALID="0"
  _PLAN_FIELDS=()
  _PLAN_HAS_DECISION=()
  _PLAN_DEC_SCHEMA=()
  _PLAN_DEC_OP=()
  _PLAN_DEC_TARGET=()
  _PLAN_DEC_PATH_KIND=()
  _PLAN_DEC_PATH=()
  _PLAN_DEC_REASON=()
}

_packages_cache_file_safe() {
  local path="$1" parent mode
  [[ -n "$path" && "$path" == /* && ! -L "$path" && -f "$path" && -O "$path" && -r "$path" ]] || return 1
  parent="$(dirname -- "$path")" || return 1
  [[ "$(realpath -m -- "$parent" 2>/dev/null || true)" == "$parent" ]] || return 1
  mode="$(stat -c '%a' -- "$path" 2>/dev/null)" || return 1
  (((8#$mode & 8#077) == 0))
}

_packages_cache_key() {
  local manifest="${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}"
  local metadata="${DOTFILES_PACKAGES_META_FILE:-$DOTFILES_SOURCE_DIR/packages.meta.yaml}"
  local plan="${DOTFILES_VERSION_PLAN:-}"
  local sig_m="missing" sig_d="missing" sig_p="unset"
  if [[ -e "$manifest" ]]; then
    sig_m="$(stat -Lc '%d:%i:%s:%y:%z' -- "$manifest" 2>/dev/null || printf 'stat-err')"
  elif [[ -L "$manifest" ]]; then
    sig_m="broken-symlink"
  fi
  if [[ -e "$metadata" ]]; then
    sig_d="$(stat -Lc '%d:%i:%s:%y:%z' -- "$metadata" 2>/dev/null || printf 'stat-err')"
  elif [[ -L "$metadata" ]]; then
    sig_d="broken-symlink"
  fi
  if [[ -n "$plan" ]]; then
    if [[ -e "$plan" ]]; then
      sig_p="$(stat -Lc '%d:%i:%s:%y:%z' -- "$plan" 2>/dev/null || printf 'stat-err')"
    elif [[ -L "$plan" ]]; then
      sig_p="broken-symlink"
    else
      sig_p="missing"
    fi
  fi
  _PKG_LAST_KEY="${manifest}=${sig_m}|${metadata}=${sig_d}|${plan}=${sig_p}"
}

_packages_parse_cache() {
  local tag f1 f2 f3 f4 f5
  _packages_reset_cache
  while IFS=$'\x1f' read -r tag f1 f2 f3 f4 f5; do
    [[ -n "$tag" ]] || continue
    case "$tag" in
      K) _PKG_CACHE_KEY="$f1" ;;
      V) _PKG_VERSIONS["$f1"]="$f2" ;;
      M) _PKG_META["$f1"]="$f2" ;;
      B) _PKG_BIN_TO_ID["$f1"]="$f2" ;;
      PI) _PLAN_INVALID="$f1" ;;
      PS) _PLAN_SCHEMA="$f1" ;;
      PF) _PLAN_FIELDS["$f1"]="$f2" ;;
      PD)
        _PLAN_HAS_DECISION["$f1"]=1
        _PLAN_DEC_SCHEMA["$f1"]="$f2"
        _PLAN_DEC_OP["$f1"]="$f3"
        _PLAN_DEC_TARGET["$f1"]="$f4"
        _PLAN_DEC_PATH_KIND["$f1"]="$f5"
        ;;
      PDP) _PLAN_DEC_PATH["$f1"]="$f2" ;;
      PDR) _PLAN_DEC_REASON["$f1"]="$f2" ;;
    esac
  done
}

_packages_ensure_cache() {
  local manifest="${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}"
  local metadata="${DOTFILES_PACKAGES_META_FILE:-$DOTFILES_SOURCE_DIR/packages.meta.yaml}"
  local plan="${DOTFILES_VERSION_PLAN:-}"
  local key raw
  local -a args=()
  _packages_cache_key
  key="$_PKG_LAST_KEY"
  [[ "$_PKG_CACHE_KEY" == "$key" ]] && return 0

  if [[ -n "${DOTFILES_METADATA_CACHE:-}" ]] && _packages_cache_file_safe "$DOTFILES_METADATA_CACHE"; then
    _packages_parse_cache <"$DOTFILES_METADATA_CACHE"
    [[ "$_PKG_CACHE_KEY" == "$key" ]] && return 0
  fi

  if [[ ! -f "$manifest" && ! -f "$metadata" && -z "$plan" ]]; then
    _packages_reset_cache
    _PKG_CACHE_KEY="$key"
    return 0
  fi

  args=(shell-cache --cache-key "$key")
  [[ ! -f "$manifest" ]] || args+=(--packages "$manifest")
  [[ ! -f "$metadata" ]] || args+=(--metadata "$metadata")
  [[ -z "$plan" ]] || args+=(--plan "$plan")
  raw="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/dotfiles/metadata.py" "${args[@]}")" || {
    _packages_reset_cache
    return 1
  }
  _packages_parse_cache <<<"$raw"
}

packages_write_cache() {
  local destination="$1" parent tmp key raw
  local manifest="${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}"
  local metadata="${DOTFILES_PACKAGES_META_FILE:-$DOTFILES_SOURCE_DIR/packages.meta.yaml}"
  local plan="${DOTFILES_VERSION_PLAN:-}"
  local -a args=()
  [[ -n "$destination" && "$destination" == /* && ! -L "$destination" ]] || return 1
  parent="$(dirname -- "$destination")" || return 1
  mkdir -p -- "$parent" || return 1
  [[ "$(realpath -m -- "$parent" 2>/dev/null || true)" == "$parent" ]] || return 1

  _packages_cache_key
  key="$_PKG_LAST_KEY"
  if _packages_cache_file_safe "$destination"; then
    _packages_parse_cache <"$destination"
    [[ "$_PKG_CACHE_KEY" != "$key" ]] || return 0
  fi

  args=(shell-cache --cache-key "$key")
  [[ ! -f "$manifest" ]] || args+=(--packages "$manifest")
  [[ ! -f "$metadata" ]] || args+=(--metadata "$metadata")
  [[ -z "$plan" ]] || args+=(--plan "$plan")
  raw="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/dotfiles/metadata.py" "${args[@]}")" || return 1
  tmp="$(mktemp "${destination}.XXXXXX")" || return 1
  if ! printf '%s\n' "$raw" >"$tmp" || ! chmod 600 "$tmp" || ! mv -Tf -- "$tmp" "$destination"; then
    rm -f -- "$tmp"
    return 1
  fi
  _packages_parse_cache <<<"$raw"
}

version_plan_value() {
  local key="$1.$2"
  [[ -n "${DOTFILES_VERSION_PLAN:-}" ]] || return 0
  _packages_ensure_cache 2>/dev/null || return 0
  printf '%s\n' "${_PLAN_FIELDS["$key"]:-}"
}

version_plan_decision() {
  local tool="$1" target="$2" active_path="${3:-}"
  if [[ -z "${DOTFILES_VERSION_PLAN:-}" ]]; then
    printf 'live-check\n'
    return 0
  fi
  if ! _packages_ensure_cache 2>/dev/null; then
    printf 'preserve-stale\n'
    return 0
  fi
  if [[ "${_PLAN_INVALID:-0}" == 1 ]]; then
    printf 'preserve-stale\n'
    return 0
  fi
  if [[ -z "${_PLAN_HAS_DECISION[$tool]:-}" ]]; then
    printf 'live-check\n'
    return 0
  fi
  local p_schema="${_PLAN_SCHEMA:-}" d_schema="${_PLAN_DEC_SCHEMA[$tool]:-}"
  local op="${_PLAN_DEC_OP[$tool]:-}" dec_target="${_PLAN_DEC_TARGET[$tool]:-}"
  local path_kind="${_PLAN_DEC_PATH_KIND[$tool]:-}" dec_path="${_PLAN_DEC_PATH[$tool]:-}"
  local reason="${_PLAN_DEC_REASON[$tool]:-preservation requested by run plan}"
  if [[ "$p_schema" != 1 || "$d_schema" != 1 ]]; then
    printf 'preserve-stale\n'
    return 0
  fi
  case "$op" in
    preserve | noop | install | update) ;;
    *)
      printf 'preserve-stale\n'
      return 0
      ;;
  esac
  if [[ "$dec_target" != "$target" ]]; then
    printf 'preserve-stale\n'
    return 0
  fi
  case "$path_kind" in
    null)
      [[ -z "$active_path" ]] || {
        printf 'preserve-stale\n'
        return 0
      }
      ;;
    str)
      [[ "$dec_path" == "$active_path" ]] || {
        printf 'preserve-stale\n'
        return 0
      }
      ;;
    *)
      printf 'preserve-stale\n'
      return 0
      ;;
  esac
  printf '%s\t%s\n' "$op" "$reason"
}

tool_id_for_binary() {
  local binary="$1"
  _packages_ensure_cache 2>/dev/null || return 0
  printf '%s\n' "${_PKG_BIN_TO_ID[$binary]:-}"
}

decision_blocks_mutation() {
  local binary="$1" id="$2" target="$3" active_path
  [[ -n "${DOTFILES_VERSION_PLAN:-}" && -n "$id" ]] || return 1
  if (($# >= 4)); then
    active_path="$4"
  else
    active_path="$(command -v "$binary" 2>/dev/null || true)"
  fi
  local decision reason
  decision="$(version_plan_decision "$id" "$target" "$active_path")" || decision=preserve-stale
  IFS=$'\t' read -r decision reason <<<"$decision"
  case "$decision" in
    noop)
      log_skip "$binary: run-plan no-op; keeping the active installation"
      return 0
      ;;
    preserve | preserve-stale)
      [[ "$decision" != preserve-stale ]] || reason='run-plan inputs changed; start a new run to review them'
      log_warn "Preserving $binary: $reason"
      ((_PRESERVED++)) || true
      return 0
      ;;
    install | update | live-check)
      return 1
      ;;
    *)
      log_warn "Preserving $binary: run-plan decision invalid; start a new run to review them"
      ((_PRESERVED++)) || true
      return 0
      ;;
  esac
}

install_policy_apt() {
  local binary="$1" package="$2" id="$3" current="$4" target versions candidate install_spec installed_version
  target="$(version_plan_value "$id" target)"
  if [[ -n "$target" ]]; then
    decision_blocks_mutation "$binary" "$id" "$target" && return 0
  fi
  if command_exists "$binary"; then
    if [[ -n "$target" ]] && version_ge "$current" "$target"; then
      log_skip "$binary $(extract_version "$current") is at or above run target $target"
      return 0
    fi
    if ! dpkg-query -S "$(readlink -f -- "$(command -v "$binary")")" 2>/dev/null |
      awk -F: -v pkg="$package" '$1 == pkg { found = 1 } END { exit !found }'; then
      log_warn "Preserving unowned $binary at $(command -v "$binary"); update skipped"
      ((_PRESERVED++)) || true
      return 0
    fi
  fi
  if [[ -z "$target" ]]; then
    install_spec="$package"
  else
    versions="$(apt-cache madison "$package")"
    candidate="$(awk -F '|' -v target="$target" '
      { gsub(/^[ \t]+|[ \t]+$/, "", $2)
        if ($2 == target || index($2, target "-") == 1) {print $2; exit} }
    ' <<<"$versions")"
    [[ -n "$candidate" ]] || {
      log_error "$package $target is not yet available from its signed APT repository; retry after publication"
      return 1
    }
    install_spec="$package=$candidate"
  fi
  apt_env apt-get \
    -o Acquire::Retries=3 \
    -o Dpkg::Options::=--force-confold \
    -y --no-install-recommends install "$install_spec" || return $?
  if installed_version="$(dpkg-query -W -f='${Version}' "$package" 2>/dev/null)" && [[ -n "$installed_version" ]]; then
    record_install "$package" "$installed_version" apt "$package"
  else
    log_warn "APT resolved $package without a concrete installed version; not recording a receipt"
  fi
  if [[ -n "$current" ]]; then
    ((_UPGRADED++)) || true
    if [[ -n "$target" ]]; then
      log_success "$binary upgraded to $target via signed APT repository"
    else
      log_success "$binary upgraded via signed APT repository"
    fi
  else
    ((_INSTALLED++)) || true
    if [[ -n "$target" ]]; then
      log_success "$binary installed at $target via signed APT repository"
    else
      log_success "$binary installed via signed APT repository"
    fi
  fi
}

package_version() {
  local section="$1" key="$2" default="${3:-}" manifest resolved
  if [[ -n "${DOTFILES_VERSION_PLAN:-}" ]]; then
    resolved="$(version_plan_value "$section.$key" target)"
    if [[ -n "$resolved" ]]; then
      printf '%s\n' "$resolved"
      return
    fi
  fi
  manifest="${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}"
  [[ -f "$manifest" ]] || {
    printf '%s\n' "$default"
    return 0
  }
  _packages_ensure_cache || return 1
  local cache_key="$section.$key"
  resolved="${_PKG_VERSIONS["$cache_key"]:-}"
  if [[ -n "$resolved" ]]; then
    printf '%s\n' "$resolved"
  else
    printf '%s\n' "$default"
  fi
}

package_metadata() {
  local section="$1" key="$2" field="$3" default="${4:-}" metadata resolved cache_key
  if [[ -n "${DOTFILES_VERSION_PLAN:-}" && "$field" == sha256_* ]]; then
    resolved="$(version_plan_value "$section.$key" integrity)"
    if [[ "$resolved" == sha256:* ]]; then
      printf '%s\n' "${resolved#sha256:}"
      return
    fi
  fi
  metadata="${DOTFILES_PACKAGES_META_FILE:-$DOTFILES_SOURCE_DIR/packages.meta.yaml}"
  [[ -f "$metadata" ]] || {
    printf '%s\n' "$default"
    return 0
  }
  _packages_ensure_cache || return 1
  cache_key="$section.$key.$field"
  resolved="${_PKG_META["$cache_key"]:-}"
  if [[ -n "$resolved" ]]; then
    printf '%s\n' "$resolved"
  else
    printf '%s\n' "$default"
  fi
}

section_manifest_hash() {
  /usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/dotfiles/metadata.py" \
    section-hash "${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}" "$1"
}

package_release_field() {
  if (($# != 5)); then
    printf 'usage: package_release_field SECTION TOOL VERSION ARCH FIELD\n' >&2
    return 1
  fi
  local section="$1" tool="$2" version="${3#v}" arch="$4" field="$5"
  case "$arch" in
    amd64 | arm64) ;;
    *)
      printf 'Unsupported release architecture: %s\n' "$arch" >&2
      return 1
      ;;
  esac
  case "$field" in
    repo | tag | arch | asset | url | checksum) ;;
    *)
      printf 'Unsupported release field: %s\n' "$field" >&2
      return 1
      ;;
  esac
  _packages_ensure_cache || return 1
  local prefix="${section}.${tool}" meta_key
  meta_key="${prefix}.repo"
  local repo="${_PKG_META["$meta_key"]:-}"
  if [[ -z "$repo" ]]; then
    printf "Invalid release metadata: 'repo'\n" >&2
    return 1
  fi
  meta_key="${prefix}.arch_${arch}"
  local release_arch="${_PKG_META["$meta_key"]:-$arch}"
  meta_key="${prefix}.tag_template"
  local tag_template="${_PKG_META["$meta_key"]:-}"
  [[ -n "$tag_template" ]] || tag_template='v{version}'
  local arch_asset_key="${prefix}.asset_template_${arch}"
  local generic_asset_key="${prefix}.asset_template"
  local asset_template="${_PKG_META["$arch_asset_key"]:-${_PKG_META["$generic_asset_key"]:-}}"
  if [[ -z "$asset_template" ]]; then
    printf 'Missing release asset template\n' >&2
    return 1
  fi
  local font_key='fonts.nerd_font'
  local font="${DOTFILES_NERD_FONT:-${_PKG_VERSIONS["$font_key"]:-FiraMono}}"
  local tag="$tag_template"
  tag="${tag//\{version\}/$version}"
  tag="${tag//\{arch\}/$release_arch}"
  tag="${tag//\{release_arch\}/$release_arch}"
  tag="${tag//\{repo\}/$repo}"
  tag="${tag//\{font\}/$font}"
  if [[ "$tag" == *'{'* || "$tag" == *'}'* ]]; then
    printf 'Invalid release metadata: unexpanded tag placeholder\n' >&2
    return 1
  fi
  local asset="$asset_template"
  asset="${asset//\{version\}/$version}"
  asset="${asset//\{arch\}/$release_arch}"
  asset="${asset//\{release_arch\}/$release_arch}"
  asset="${asset//\{repo\}/$repo}"
  asset="${asset//\{tag\}/$tag}"
  asset="${asset//\{font\}/$font}"
  if [[ "$asset" == *'{'* || "$asset" == *'}'* ]]; then
    printf 'Invalid release metadata: unexpanded asset placeholder\n' >&2
    return 1
  fi
  local checksum=""
  if [[ "$field" == checksum ]]; then
    meta_key="${prefix}.checksum_template"
    checksum="${_PKG_META["$meta_key"]:-}"
    if [[ -z "$checksum" ]]; then
      printf 'Missing release checksum template\n' >&2
      return 1
    fi
    checksum="${checksum//\{version\}/$version}"
    checksum="${checksum//\{arch\}/$release_arch}"
    checksum="${checksum//\{release_arch\}/$release_arch}"
    checksum="${checksum//\{repo\}/$repo}"
    checksum="${checksum//\{tag\}/$tag}"
    checksum="${checksum//\{asset\}/$asset}"
    checksum="${checksum//\{font\}/$font}"
    if [[ "$checksum" == *'{'* || "$checksum" == *'}'* ]]; then
      printf 'Invalid release metadata: unexpanded checksum placeholder\n' >&2
      return 1
    fi
  fi
  case "$field" in
    repo) printf '%s\n' "$repo" ;;
    tag) printf '%s\n' "$tag" ;;
    arch) printf '%s\n' "$release_arch" ;;
    asset) printf '%s\n' "$asset" ;;
    url) printf 'https://github.com/%s/releases/download/%s/%s\n' "$repo" "$tag" "$asset" ;;
    checksum) printf '%s\n' "$checksum" ;;
  esac
}
