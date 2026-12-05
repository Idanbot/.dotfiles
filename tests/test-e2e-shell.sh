#!/usr/bin/env bash
# Validate the manual Docker E2E shell wrapper without starting Docker.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
WRAPPER="$DOTFILES_DIR/scripts/e2e-shell.sh"

assert_contains() {
  local description="$1"
  local output="$2"
  local expected="$3"
  grep -Fq -- "$expected" <<<"$output" || {
    printf 'missing %s: %s\noutput: %s\n' "$description" "$expected" "$output" >&2
    exit 1
  }
}

assert_fails() {
  local description="$1"
  shift
  if "$WRAPPER" "$@" >/dev/null 2>&1; then
    printf 'expected failure: %s\n' "$description" >&2
    exit 1
  fi
}

default_command="$($WRAPPER --print-command)"
assert_contains "default full profile" "$default_command" "E2E_PROFILE=full"
assert_contains "default native platform" "$default_command" "DOTFILES_WSL=false"
assert_contains "default Ubuntu 24.04 expected platform" "$default_command" "E2E_EXPECT_PLATFORM=ubuntu-24.04-native"
assert_contains "default 24.04 compose profile" "$default_command" "--profile full"
assert_contains "default single pass" "$default_command" "E2E_PASSES=1"
assert_contains "default image build" "$default_command" "--build"
assert_contains "ephemeral container" "$default_command" "--rm"

custom_command="$($WRAPPER --profile agent --platform wsl --passes 2 --no-build --print-command)"
assert_contains "custom agent profile" "$custom_command" "E2E_PROFILE=agent"
assert_contains "simulated WSL platform" "$custom_command" "DOTFILES_WSL=true"
assert_contains "custom Ubuntu 24.04 WSL expected platform" "$custom_command" "E2E_EXPECT_PLATFORM=ubuntu-24.04-wsl"
assert_contains "custom pass count" "$custom_command" "E2E_PASSES=2"
if grep -Eq '(^|[[:space:]])--build([[:space:]]|$)' <<<"$custom_command"; then
  printf 'no-build command still contains --build: %s\n' "$custom_command" >&2
  exit 1
fi

resolute_command="$($WRAPPER --ubuntu 26.04 --print-command)"
assert_contains "resolute compose profile" "$resolute_command" "--profile full-native-resolute"
assert_contains "resolute compose service" "$resolute_command" "full-native-resolute bash"
assert_contains "resolute expected platform" "$resolute_command" "E2E_EXPECT_PLATFORM=ubuntu-26.04-native"

resolute_wsl_command="$($WRAPPER --ubuntu=26.04 --platform wsl --profile cloud --print-command)"
assert_contains "resolute wsl compose service" "$resolute_wsl_command" "full-native-resolute bash"
assert_contains "resolute wsl flag" "$resolute_wsl_command" "DOTFILES_WSL=true"
assert_contains "resolute wsl profile" "$resolute_wsl_command" "E2E_PROFILE=cloud"
assert_contains "resolute wsl expected platform" "$resolute_wsl_command" "E2E_EXPECT_PLATFORM=ubuntu-26.04-wsl"

assert_fails "unknown profile" --profile unknown --print-command
assert_fails "unknown platform" --platform windows --print-command
assert_fails "unsupported ubuntu version" --ubuntu 22.04 --print-command
assert_fails "missing ubuntu option value" --ubuntu
assert_fails "zero passes" --passes 0 --print-command
assert_fails "missing option value" --profile

"$WRAPPER" --help | grep -Fq 'DOTFILES_E2E_STATUS'
"$WRAPPER" --help | grep -Fq -- '--ubuntu'

printf 'Manual Docker E2E shell wrapper test passed\n'
