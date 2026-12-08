#!/usr/bin/env bash
# Discover legacy/Deb822 sources and refresh only their scoped, pinned keyrings.
set -euo pipefail
DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR" HOME="$temporary/home"
export DOTFILES_APT_SOURCES_DIR="$temporary/apt"
mkdir -p "$HOME" "$DOTFILES_APT_SOURCES_DIR/sources.list.d"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_DIR/scripts/lib.sh"
calls="$temporary/calls"
sudo() { :; }
gpg() {
  [[ -f "$temporary/current-key" ]] || return 1
  printf 'fpr:::::::::D55C0D1AC78A8D8126CB631CFC9CA96ACA026560:\n'
}
install_apt_key() {
  [[ "$1" == https://apt.releases.hashicorp.com/gpg ]]
  [[ "$3" == D55C0D1AC78A8D8126CB631CFC9CA96ACA026560 ]]
  [[ "${MOCK_KEY_FAILURE:-false}" != true ]] || return 17
  printf 'key %s\n' "$2" >>"$calls"
  touch "$temporary/current-key"
}
apt_env() { printf 'apt %s\n' "$*" >>"$calls"; }
apt_update
[[ "$(wc -l <"$calls")" == 1 ]]
! grep -q '^key ' "$calls"

cat >"$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.list" <<'APT'
# deb [signed-by=/bad/ignored] https://apt.releases.hashicorp.com noble main
deb [arch=amd64 signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com noble main
APT
: >"$calls"
apt_update
[[ "$(head -1 "$calls")" == 'key /usr/share/keyrings/hashicorp-archive-keyring.gpg' ]]
[[ "$(tail -1 "$calls")" == 'apt apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any -qq update' ]]
: >"$calls"
apt_update
[[ "$(wc -l <"$calls")" == 1 ]]

rm "$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.list" "$temporary/current-key"
cat >"$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.sources" <<'APT'
Types: deb
URIs: https://apt.releases.hashicorp.com
Suites: noble
Components: main
Signed-By: /etc/apt/keyrings/hashicorp.gpg

Types: deb
URIs: https://apt.releases.hashicorp.com
Enabled: no
Signed-By: /bad/disabled
APT
: >"$calls"
source_hash="$(sha256sum "$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.sources")"
apt_update
grep -Fxq 'key /etc/apt/keyrings/hashicorp.gpg' "$calls"
[[ "$source_hash" == "$(sha256sum "$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.sources")" ]]
rm "$temporary/current-key"
: >"$calls"
if MOCK_KEY_FAILURE=true apt_update; then
  printf 'Failed signing-key verification was ignored\n' >&2
  exit 1
fi
[[ ! -s "$calls" ]]
sed -i 's@/etc/apt/keyrings/hashicorp.gpg@/etc/apt/keyrings/../trusted.gpg@' \
  "$DOTFILES_APT_SOURCES_DIR/sources.list.d/hashicorp.sources"
if apt_update; then
  printf 'Unsafe signing-key path was accepted\n' >&2
  exit 1
fi
[[ ! -s "$calls" ]]

# Execute the real prerequisite stage against a fixture checkout. Repair must
# precede the first APT refresh and a failed refresh must block package installs.
(
  fixture="$temporary/bootstrap"
  mkdir -p "$fixture/scripts"
  touch "$fixture/scripts/hashicorp-keyrings.py"
  cat >"$fixture/scripts/lib.sh" <<'LIB'
refresh_hashicorp_apt_keys() { printf 'repair\n' >>"$BOOTSTRAP_CALLS"; }
LIB
  awk '/^stage_prerequisites\(\)/ {block = 1} /^prepare_run_plan\(\)/ {exit} block' \
    "$DOTFILES_DIR/scripts/install.sh" >"$temporary/prerequisites.sh"
  # shellcheck disable=SC2034
  LOCAL_SOURCE="$fixture"
  export BOOTSTRAP_CALLS="$temporary/bootstrap-calls"
  sudo() {
    [[ "$1" != -v ]] || return 0
    printf '%s\n' "$*" >>"$BOOTSTRAP_CALLS"
    [[ "$*" != *' update' || "${BOOTSTRAP_APT_FAILURE:-0}" == 0 ]]
  }
  id() { printf '1000\n'; }
  chezmoi() { :; }
  log_skip() { :; }
  source "$temporary/prerequisites.sh"
  stage_prerequisites
  [[ "$(head -1 "$BOOTSTRAP_CALLS")" == repair ]]
  grep -Fq APT::Update::Error-Mode=any "$BOOTSTRAP_CALLS"
  : >"$BOOTSTRAP_CALLS"
  if BOOTSTRAP_APT_FAILURE=1 stage_prerequisites; then
    printf 'Bootstrap ignored failed APT refresh\n' >&2
    exit 1
  fi
  ! grep -q ' install ' "$BOOTSTRAP_CALLS"
)

# Exercise the real install_apt_key implementation for multi-key bundles, normalization, and tmp cleanup.
(
  key_tmp="$temporary/apt-key-tmp"
  mkdir -p "$key_tmp"
  export TMPDIR="$key_tmp"
  dest_dir="$temporary/apt-key-dest"
  mkdir -p "$dest_dir"
  unset -f gpg install_apt_key sudo
  # shellcheck source=scripts/lib/packages.sh
  source "$DOTFILES_DIR/scripts/lib/packages.sh"
  caller_trap_ran="$temporary/caller-trap-ran"
  trap 'touch "$caller_trap_ran"' EXIT

  sudo() {
    if [[ "${FAIL_SUDO_INSTALL:-0}" == 1 ]]; then
      return 1
    fi
    "$@"
  }
  download() {
    if [[ "${FAIL_KEY_DOWNLOAD:-0}" == 1 ]]; then
      return 22
    fi
    printf 'armored-key\n' >"$2"
  }
  gpg() {
    case "${1:-}" in
      --show-keys)
        printf 'fpr:::::::::AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA:\n'
        printf 'fpr:::::::::D55C0D1AC78A8D8126CB631CFC9CA96ACA026560:\n'
        ;;
      --dearmor)
        printf 'dearmored-keyring\n'
        ;;
      *) return 1 ;;
    esac
  }

  # Multi-key bundle matches second fingerprint even with lowercase/spaced expected input.
  install_apt_key https://example.invalid/key.asc "$dest_dir/good.gpg" \
    'd55c 0d1a c78a 8d81 26cb 631c fc9c a96a ca02 6560'
  [[ "$(cat "$dest_dir/good.gpg")" == dearmored-keyring ]]
  [[ -z "$(find "$key_tmp" -mindepth 1 -print)" ]]

  # Mismatch, download failure, and sudo install failure all clean up $tmp and keep no leaks.
  if install_apt_key https://example.invalid/key.asc "$dest_dir/bad.gpg" \
    '0000000000000000000000000000000000000000'; then
    printf 'Mismatched fingerprint was accepted\n' >&2
    exit 1
  fi
  [[ ! -e "$dest_dir/bad.gpg" && -z "$(find "$key_tmp" -mindepth 1 -print)" ]]

  if FAIL_KEY_DOWNLOAD=1 install_apt_key https://example.invalid/key.asc "$dest_dir/dl.gpg" \
    D55C0D1AC78A8D8126CB631CFC9CA96ACA026560; then
    printf 'Download failure succeeded\n' >&2
    exit 1
  fi
  [[ -z "$(find "$key_tmp" -mindepth 1 -print)" ]]

  if FAIL_SUDO_INSTALL=1 install_apt_key https://example.invalid/key.asc "$dest_dir/sudo.gpg" \
    D55C0D1AC78A8D8126CB631CFC9CA96ACA026560; then
    printf 'Sudo install failure succeeded\n' >&2
    exit 1
  fi
  [[ -z "$(find "$key_tmp" -mindepth 1 -print)" ]]
)
[[ -f "$temporary/caller-trap-ran" ]]

# Under caller umask 077, reconcile_apt_source and apt_env must still publish readable APT artifacts/packages.
(
  umask 077
  apt_tmp="$temporary/umask-tmp"
  apt_root="$temporary/umask-apt/nested"
  mkdir -p "$apt_tmp"
  export TMPDIR="$apt_tmp"
  unset -f apt_env sudo
  # shellcheck source=scripts/lib/packages.sh
  source "$DOTFILES_DIR/scripts/lib/packages.sh"
  sudo() { "$@"; }

  dest="$apt_root/sources.list.d/hashicorp.sources"
  content=$'Types: deb\nURIs: https://apt.releases.hashicorp.com\nSuites: noble\nComponents: main\nSigned-By: /etc/apt/keyrings/hashicorp.gpg'
  reconcile_apt_source "$dest" "$content"
  [[ "$(stat -c '%a' "$(dirname "$dest")")" == 755 ]]
  [[ "$(stat -c '%a' "$dest")" == 644 ]]
  [[ -z "$(find "$apt_tmp" -mindepth 1 -print)" ]]

  chmod 600 "$dest"
  reconcile_apt_source "$dest" "$content"
  [[ "$(stat -c '%a' "$dest")" == 644 ]]
  [[ "$(/usr/bin/python3 "$DOTFILES_DIR/scripts/hashicorp-keyrings.py" "$apt_root")" == /etc/apt/keyrings/hashicorp.gpg ]]

  [[ "$(apt_env sh -c 'umask')" == 0022 ]]
  [[ "$(umask)" == 0077 ]]

  sudo() {
    [[ "${1:-}" != install || "$*" != *0644* ]] || return 1
    "$@"
  }
  if reconcile_apt_source "$dest" "$content"; then
    printf 'reconcile_apt_source ignored sudo install failure\n' >&2
    exit 1
  fi
  [[ -z "$(find "$apt_tmp" -mindepth 1 -print)" ]]
)

# check_apt_codename must not false-pass when *.list is absent or any source file is unreadable.
(
  codename_dir="$temporary/codename-sources"
  mkdir -p "$codename_dir"
  awk '/^check_apt_codename\(\)/,/^}/' "$DOTFILES_DIR/tests/e2e/test-install.sh" >"$temporary/codename.sh"
  # shellcheck source=/dev/null
  source "$temporary/codename.sh"

  printf 'Types: deb\nSuites: resolute\nComponents: main\n' >"$codename_dir/ubuntu.sources"
  check_apt_codename resolute noble "$codename_dir"

  printf 'Types: deb\nSuites: noble\nComponents: main\n' >"$codename_dir/azure-cli.sources"
  if check_apt_codename resolute noble "$codename_dir"; then
    printf 'check_apt_codename missed wrong codename when *.list is absent\n' >&2
    exit 1
  fi

  printf 'Types: deb\nSuites: resolute\nComponents: main\n' >"$codename_dir/azure-cli.sources"
  chmod 000 "$codename_dir/azure-cli.sources"
  if check_apt_codename resolute noble "$codename_dir"; then
    chmod 644 "$codename_dir/azure-cli.sources"
    printf 'check_apt_codename accepted unreadable APT source file\n' >&2
    exit 1
  fi
  chmod 644 "$codename_dir/azure-cli.sources"
)
printf 'Scoped APT key repair tests passed\n'
