#!/usr/bin/env bash
# Verify key-passphrase caching and Cloudflare Access SSH delegation.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT
MOCK_BIN="$TMP_ROOT/bin"
CALLS="$TMP_ROOT/calls"
mkdir -p "$MOCK_BIN" "$TMP_ROOT/home/.ssh"
touch "$CALLS" "$TMP_ROOT/home/.ssh/id_ed25519" "$TMP_ROOT/home/.ssh/id_ed25519.pub"

make_mock() {
  local name="$1"
  shift
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%%s\\t%%s\\n" %q "$*" >>%q\n' "$name" "$CALLS"
    printf '%s\n' "$@"
  } >"$MOCK_BIN/$name"
  chmod +x "$MOCK_BIN/$name"
}

make_mock ssh '
if [[ "${1:-}" == -G ]]; then
  case "${2:-}" in
    rpi4) printf "hostname rpi4-ssh.idanbot.uk\n" ;;
    t420) printf "hostname t420.idanbot.uk\n" ;;
    *) printf "hostname %s\n" "${2:-}" ;;
  esac
  printf "identityfile ~/.ssh/id_ed25519\n"
elif [[ "${SSH_ALWAYS_FAIL:-0}" == 1 ]]; then
  exit 255
fi'
make_mock cloudflared '[[ "${2:-}" != token ]] || printf "opaque-fixture-cache\n"; exit 0'
make_mock ssh-copy-id 'exit 0'
make_mock ssh-add 'exit 0'
make_mock ssh-key-load 'exit 0'
make_mock ssh-keygen '
if [[ "${1:-}" == -y ]]; then
  printf "ssh-ed25519 fixture-public-key\n"
  exit 0
fi
key=""
while (($#)); do
  if [[ "$1" == -f ]]; then
    key="$2"
    break
  fi
  shift
done
[[ -n "$key" ]]
mkdir -p "$(dirname "$key")"
printf "fixture-private-key\n" >"$key"
printf "ssh-ed25519 fixture-public-key\n" >"$key.pub"'

export HOME="$TMP_ROOT/home"
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
export PATH="$MOCK_BIN:/usr/bin:/bin"
export SSH_AUTH_SOCK="$TMP_ROOT/agent.socket"
touch "$SSH_AUTH_SOCK"

CLOUDFLARE_SSH="$DOTFILES_DIR/dot_local/bin/executable_cloudflare-ssh"
SSH_KEY_LOAD="$DOTFILES_DIR/dot_local/bin/executable_ssh-key-load"

"$CLOUDFLARE_SSH" login rpi4
grep -Fq $'cloudflared\taccess token --app https://rpi4-ssh.idanbot.uk' "$CALLS"

: >"$CALLS"
if "$CLOUDFLARE_SSH" proxy rpi4-ssh.idanbot.uk >/dev/null 2>&1; then
  printf 'FD-pass proxy accepted a non-socket stdout\n' >&2
  exit 1
fi
[[ ! -s "$CALLS" ]]

: >"$CALLS"
if SSH_ALWAYS_FAIL=1 "$CLOUDFLARE_SSH" connect rpi4 -v; then
  printf 'cloudflare-ssh connect masked an SSH transport failure\n' >&2
  exit 1
else
  [[ "$?" -eq 255 ]]
fi
! grep -Fq $'cloudflared\taccess login' "$CALLS"
[[ "$(grep -Fc $'ssh\trpi4 -v' "$CALLS")" -eq 1 ]]

: >"$CALLS"
"$CLOUDFLARE_SSH" connect rpi4 -v
! grep -Fq $'cloudflared\taccess login' "$CALLS"
[[ "$(grep -Fc $'ssh\trpi4 -v' "$CALLS")" -eq 1 ]]

: >"$CALLS"
"$CLOUDFLARE_SSH" setup rpi4 --yes
grep -Fq $'ssh-key-load\t--key '"$HOME"$'/.ssh/id_ed25519' "$CALLS"
grep -Fq $'cloudflared\taccess token --app https://rpi4-ssh.idanbot.uk' "$CALLS"
grep -Fq $'ssh-copy-id\t-i '"$HOME"$'/.ssh/id_ed25519.pub rpi4' "$CALLS"
grep -Fq $'ssh\t-i '"$HOME"$'/.ssh/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 rpi4 true' "$CALLS"
! grep -Fq $'ssh-keygen\t' "$CALLS"

: >"$CALLS"
new_key="$HOME/.ssh/fresh_ed25519"
"$CLOUDFLARE_SSH" setup t420 --key "$new_key" --yes
grep -Fq $'ssh-keygen\t-t ed25519 -a 100 -f '"$new_key" "$CALLS"
grep -Fq $'ssh-key-load\t--key '"$new_key" "$CALLS"
grep -Fq $'cloudflared\taccess token --app https://t420.idanbot.uk' "$CALLS"
grep -Fq $'ssh-copy-id\t-i '"$new_key"$'.pub t420' "$CALLS"
grep -Fq $'ssh\t-i '"$new_key"$' -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 t420 true' "$CALLS"
[[ "$(stat -c '%a' "$new_key")" == 600 ]]
[[ "$(stat -c '%a' "$new_key.pub")" == 644 ]]

# Custom --key outside ~/.ssh must never chmod its parent directory (HOME or shared dirs).
chmod 755 "$HOME"
tilde='~'
"$CLOUDFLARE_SSH" setup rpi4 --key "$tilde/outside_ed25519" --yes
[[ "$(stat -c '%a' "$HOME")" == 755 ]]
[[ "$(stat -c '%a' "$HOME/outside_ed25519")" == 600 ]]
rm -f "$HOME/outside_ed25519" "$HOME/outside_ed25519.pub"

mkdir -p "$TMP_ROOT/shared-dir"
chmod 755 "$TMP_ROOT/shared-dir"
"$CLOUDFLARE_SSH" setup rpi4 --key "$TMP_ROOT/shared-dir/sub_ed25519" --yes
[[ "$(stat -c '%a' "$TMP_ROOT/shared-dir")" == 755 ]]
[[ "$(stat -c '%a' "$TMP_ROOT/shared-dir/sub_ed25519")" == 600 ]]

# Subdirectories under ~/.ssh and ~/.ssh itself are still hardened to 700.
chmod 755 "$HOME/.ssh"
"$CLOUDFLARE_SSH" setup rpi4 --key "$HOME/.ssh/nested/nested_ed25519" --yes
[[ "$(stat -c '%a' "$HOME/.ssh")" == 700 ]]
[[ "$(stat -c '%a' "$HOME/.ssh/nested")" == 700 ]]
rm -rf "$HOME/.ssh/nested"

: >"$CALLS"
"$CLOUDFLARE_SSH" install-key rpi4
grep -Fq $'ssh-copy-id\t-i '"$HOME"$'/.ssh/id_ed25519.pub rpi4' "$CALLS"

: >"$CALLS"
"$SSH_KEY_LOAD" --lifetime 2h
grep -Fq $'ssh-add\t-t 2h '"$HOME"$'/.ssh/id_ed25519' "$CALLS"

: >"$CALLS"
"$SSH_KEY_LOAD" --list
grep -Fq $'ssh-add\t-l' "$CALLS"

: >"$CALLS"
"$SSH_KEY_LOAD" --clear
grep -Fq $'ssh-add\t-D' "$CALLS"

SSH_CONFIG="$DOTFILES_DIR/private_dot_ssh/private_config.tmpl"
grep -Fq 'AddKeysToAgent 8h' "$SSH_CONFIG"
grep -Fq 'ControlPath ~/.ssh/cm-%C' "$SSH_CONFIG"
grep -Fq 'ProxyCommand "$HOME/.local/bin/cloudflare-ssh" proxy "%h" "%n"' "$SSH_CONFIG"
grep -Fq 'Host rpi4 t420' "$SSH_CONFIG"
grep -Fq 'ProxyUseFdpass yes' "$SSH_CONFIG"
grep -Fq 'PreferredAuthentications publickey,password' "$SSH_CONFIG"
grep -Fq 'PasswordAuthentication yes' "$SSH_CONFIG"
grep -Fq 'KbdInteractiveAuthentication no' "$SSH_CONFIG"
grep -Fq 'ConnectTimeout 15' "$SSH_CONFIG"
! grep -Eq '^[[:space:]]*IdentityFile[[:space:]]' "$SSH_CONFIG"
! grep -Eqi 'password[[:space:]]*=' "$SSH_CONFIG"
[[ ! -e "$HOME/.cloudflared" ]]
[[ ! -e "$HOME/.ssh/known_hosts" ]]
if find "$HOME" -type f \
  -not -path "$HOME/.ssh/id_ed25519" \
  -not -path "$HOME/.ssh/id_ed25519.pub" \
  -not -path "$HOME/.ssh/fresh_ed25519" \
  -not -path "$HOME/.ssh/fresh_ed25519.pub" \
  -exec grep -Eqi 'private[_-]?key|access[_-]?token|client_secret|password=' {} \; \
  -print -quit | grep -q .; then
  printf 'SSH/Cloudflare fixture leaked credential-like content\n' >&2
  exit 1
fi

printf 'SSH access test passed\n'
