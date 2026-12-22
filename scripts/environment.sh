#!/usr/bin/env bash
# Shared platform detection for bootstrap, section scripts, tests, and doctor.

dotfiles_os_id() {
  local release_file="${DOTFILES_OS_RELEASE_FILE:-/etc/os-release}"
  if [[ -r "$release_file" ]]; then
    (
      # shellcheck source=/dev/null
      source "$release_file"
      printf '%s\n' "${ID:-unknown}"
    )
  else
    printf 'unknown\n'
  fi
}

dotfiles_os_version() {
  local release_file="${DOTFILES_OS_RELEASE_FILE:-/etc/os-release}"
  if [[ -r "$release_file" ]]; then
    (
      # shellcheck source=/dev/null
      source "$release_file"
      printf '%s\n' "${VERSION_ID:-unknown}"
    )
  else
    printf 'unknown\n'
  fi
}

is_wsl() {
  case "${DOTFILES_WSL:-auto}" in
    true | 1 | yes) return 0 ;;
    false | 0 | no) return 1 ;;
    auto) ;;
    *)
      printf 'Invalid DOTFILES_WSL value: %s\n' "$DOTFILES_WSL" >&2
      return 2
      ;;
  esac

  [[ -n "${WSL_DISTRO_NAME:-}" ]] ||
    grep -qi microsoft /proc/sys/kernel/osrelease /proc/version 2>/dev/null
}

is_native() {
  ! is_wsl
}

is_ci() {
  [[ "${DOTFILES_CI:-false}" == "true" || "${CI:-false}" == "true" ]]
}

get_arch() {
  case "$(uname -m)" in
    x86_64) printf 'amd64\n' ;;
    aarch64 | arm64) printf 'arm64\n' ;;
    armv7l) printf 'armhf\n' ;;
    *) uname -m ;;
  esac
}

is_omarchy() {
  local root="${OMARCHY_PATH:-$HOME/.local/share/omarchy}"
  case "${DOTFILES_WSL:-auto}" in
    auto | false | 0 | no) ;;
    *) return 1 ;;
  esac
  [[ "$(dotfiles_os_id)" == arch && "$(uname -m)" == x86_64 && -z "${WSL_DISTRO_NAME:-}" &&
  -s "$root/version" && -x "$root/bin/omarchy-version" ]] &&
    ! grep -qi microsoft /proc/sys/kernel/osrelease /proc/version 2>/dev/null &&
    ! is_wsl
}

get_platform() {
  if is_omarchy; then
    printf 'arch-omarchy-native\n'
    return
  fi
  if is_wsl; then
    printf '%s-%s-wsl\n' "$(dotfiles_os_id)" "$(dotfiles_os_version)"
  else
    printf '%s-%s-native\n' "$(dotfiles_os_id)" "$(dotfiles_os_version)"
  fi
}

terminal_supports_color() {
  [[ -z "${NO_COLOR:-}" ]] || return 1
  [[ "${TERM:-}" != "dumb" ]] || return 1

  case "${DOTFILES_COLOR:-auto}" in
    always) return 0 ;;
    never) return 1 ;;
    auto) ;;
    *)
      printf 'Invalid DOTFILES_COLOR value: %s\n' "$DOTFILES_COLOR" >&2
      return 2
      ;;
  esac

  [[ -t 1 ]] && return 0
  # Windows Terminal preserves ANSI support for WSL even when a process wrapper
  # makes tty detection unavailable.
  is_wsl && [[ -n "${WT_SESSION:-}" ]]
}

assert_supported_platform() {
  [[ "$(dotfiles_os_id)" != arch ]] || return 1
  [[ "${DOTFILES_ALLOW_UNSUPPORTED:-0}" == "1" ]] && return 0
  [[ "$(dotfiles_os_id)" == "ubuntu" ]] || return 1
  case "$(dotfiles_os_version)" in
    24.04 | 26.04) return 0 ;;
    *) return 1 ;;
  esac
}
