#!/usr/bin/env bash
# An APT virtual package can resolve successfully without a dpkg version.
set -euo pipefail
root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export HOME="$fixture" DOTFILES_STATE_DIR="$fixture/state" DOTFILES_SECTION=core
export DOTFILES_SOURCE_DIR="$root"
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

mkdir -p "$fixture/apt" "$fixture/state/runs/apt-order-fixture"
export DOTFILES_APT_SOURCES_DIR="$fixture/apt" DOTFILES_RUN_ID="apt-order-fixture"
APT_CALLS="$fixture/apt-calls"
: >"$APT_CALLS"
apt_env() {
  [[ "$1" == apt-get ]] || return 1
  local action="${*: -1}"
  if [[ " $* " == *" update"* ]]; then
    printf 'update\n' >>"$APT_CALLS"
  else
    printf 'install:%s\n' "$action" >>"$APT_CALLS"
  fi
}
installed_set=""
dpkg_package_installed() { [[ " $installed_set " == *" $1 "* ]]; }
sudo() { "$@"; }
dpkg-query() {
  case "$2:$3" in
    '-f=${Version}:virtual-dns') return 0 ;;
    '-f=${Version}:unverified-dns')
      printf '1.0\n'
      return 1
      ;;
    '-f=${Version}:bind9-dnsutils') printf '1:9.20.24-1\n' ;;
    '-f=${Version}:zsh') printf '5.9-6\n' ;;
    *) return 1 ;;
  esac
}

apt_install virtual-dns unverified-dns bind9-dnsutils
[[ "$(<"$APT_CALLS")" == $'update\ninstall:bind9-dnsutils' ]]
ledger="$DOTFILES_STATE_DIR/installed.tsv"
if [[ "$(cut -f1-5 "$ledger")" != $'bind9-dnsutils\t1:9.20.24-1\tapt\tbind9-dnsutils\tcore' ]]; then
  printf 'APT receipts must describe concrete installed packages with a version\n' >&2
  exit 1
fi

# Already-updated run skips redundant apt_update; already-installed skips apt_update too.
: >"$APT_CALLS"
apt_install zsh
[[ "$(<"$APT_CALLS")" == 'install:zsh' ]]

# Reconciling a repo source invalidates cached update state so the next install updates first.
reconcile_apt_source "$fixture/apt/custom.sources" "Types: deb"
: >"$APT_CALLS"
installed_set="zsh"
apt_install zsh
[[ ! -s "$APT_CALLS" ]]
installed_set=""
apt_install zsh
[[ "$(<"$APT_CALLS")" == $'update\ninstall:zsh' ]]
printf 'APT receipt test passed\n'
