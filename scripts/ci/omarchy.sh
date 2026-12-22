#!/usr/bin/env bash
# Exercise a signed pacman transaction in a disposable Arch container.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image=archlinux:base@sha256:41533ff3bb032b592d715e3b9cb77853bb2135778af096eb618cec6e80eac08c
docker run --init --rm -v "$root:/dotfiles:ro" -w /dotfiles "$image" \
  timeout --kill-after=15 720 bash -euc '
    # Provision a fully updated test base. Only the throwaway fixture updates the OS.
    pacman -Syu --needed --noconfirm --noprogressbar sudo python git > /tmp/provision.log || {
      tail -n 20 /tmp/provision.log
      exit 1
    }
    useradd --create-home --shell /bin/bash fixture
    printf "fixture ALL=(root) NOPASSWD: /usr/bin/pacman -S --needed --noconfirm -- *\n" >/etc/sudoers.d/fixture
    chmod 440 /etc/sudoers.d/fixture
    sudo -H -u fixture bash tests/e2e/test-omarchy.sh
  '
