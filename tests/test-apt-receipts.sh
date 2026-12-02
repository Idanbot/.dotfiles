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

# install_policy_apt records receipts and enforces ownership even without DOTFILES_VERSION_PLAN.
(
  unset DOTFILES_VERSION_PLAN
  mkdir -p "$fixture/policy-bin"
  export PATH="$fixture/policy-bin:$PATH"
  policy_calls="$fixture/policy-calls"
  : >"$policy_calls"
  apt_env() {
    printf '%s\n' "$*" >>"$policy_calls"
    if [[ "$*" == *'install policy-az'* ]]; then
      printf '#!/bin/sh\necho 2.9.0\n' >"$fixture/policy-bin/policy-az"
      chmod +x "$fixture/policy-bin/policy-az"
    fi
  }
  dpkg-query() {
    case "$*" in
      *-W*policy-az) printf '2.9.0-1~noble\n' ;;
      *-W*no-version-pkg) return 0 ;;
      *-S*) return 1 ;;
      *) return 1 ;;
    esac
  }
  install_policy_apt policy-az policy-az cloud.azure_cli ""
  grep -Fq 'Acquire::Retries=3' "$policy_calls"
  grep -Fq 'install policy-az' "$policy_calls"
  grep -Fq $'policy-az\t2.9.0-1~noble\tapt\tpolicy-az\tcore' "$ledger"

  # Unowned binary without DOTFILES_VERSION_PLAN must be preserved rather than overwritten.
  : >"$policy_calls"
  printf '#!/bin/sh\necho 1.0.0\n' >"$fixture/policy-bin/unowned-az"
  chmod +x "$fixture/policy-bin/unowned-az"
  before_preserved="$_PRESERVED"
  install_policy_apt unowned-az policy-az cloud.azure_cli 1.0.0
  [[ ! -s "$policy_calls" ]]
  [[ "$_PRESERVED" -eq $((before_preserved + 1)) ]]

  # Empty dpkg-query -W version skips writing a receipt.
  install_policy_apt missing-ver no-version-pkg cloud.azure_cli ""
  ! grep -q '^no-version-pkg' "$ledger"
)
printf 'APT receipt test passed\n'
