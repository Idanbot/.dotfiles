#!/usr/bin/env bash
# Execute real installer blocks with offline fixtures: no downloads or defaults changed.
set -euo pipefail
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
export HOME="$temporary/home" DOTFILES_SOURCE_DIR="$ROOT"
export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_VERSION_PLAN="$temporary/versions.json"
mkdir -p "$HOME/.local/bin" "$HOME/external/bin"
printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
for binary in go gofmt rustc cargo node npm npx java javac tsc uv uvx; do
  printf '#!/bin/sh\nprintf "%%s\\n" "99.99.99"\n' >"$HOME/external/bin/$binary"
  chmod +x "$HOME/external/bin/$binary"
  printf '#!/bin/sh\nprintf "%%s\\n" "0.0.1"\n' >"$HOME/.local/bin/$binary"
  chmod +x "$HOME/.local/bin/$binary"
done
(
  export PATH="$HOME/.local/bin:$PATH"
  source "$ROOT/scripts/lib.sh"
  for binary in go gofmt rustc cargo node npm npx java javac tsc uv uvx; do
    record_install "$binary" 0.0.1 fixture "$HOME/.local/bin/$binary"
  done
)
ledger_before="$(sha256sum "$DOTFILES_STATE_DIR/installed.tsv")"
export PATH="$HOME/external/bin:$HOME/.local/bin:$PATH"
# Resolve the real preflight with offline upstream lookup failures. Its active
# paths must survive sourcing the library and executing the real section blocks.
printf '#!/bin/sh\nexit 22\n' >"$HOME/external/bin/curl"
chmod +x "$HOME/external/bin/curl"
/usr/bin/python3 "$ROOT/scripts/install-policy.py" preflight --source "$ROOT" \
  --sections languages --plan "$DOTFILES_VERSION_PLAN" --json >"$temporary/preflight.json"
/usr/bin/python3 - "$temporary/preflight.json" "$HOME/external/bin" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1]))
for tool, command in [("go", "go"), ("rust", "rustc"), ("node", "node"), ("npm", "npm"), ("java", "java")]:
    entry = report["tools"]["languages." + tool]
    assert entry["path"] == sys.argv[2] + "/" + command, entry
    assert entry["current"] == "99.99.99", entry
    assert "preserve" in entry["action"], entry
PY
source "$ROOT/scripts/lib.sh"
(
  require_sudo() { :; }
  dpkg_package_installed() { return 1; }
  apt_update() { printf 'update\n' >>"$HOME/runtime-prerequisites"; }
  apt_install() { printf 'install %s\n' "$*" >>"$HOME/runtime-prerequisites"; }
  source <(awk '/^log_step/ {block=1} /^GO_VERSION=/ {block=0} block' \
    "$ROOT/.chezmoiscripts/run_once_04-install-languages.sh.tmpl")
  [[ "$(cat "$HOME/runtime-prerequisites")" == $'update\ninstall libatomic1' ]]
  dpkg_package_installed() { return 0; }
  apt_update() { exit 99; }
  source <(awk '/^log_step/ {block=1} /^GO_VERSION=/ {block=0} block' \
    "$ROOT/.chezmoiscripts/run_once_04-install-languages.sh.tmpl")
)
for binary in go rustc cargo node npm java tsc uv; do
  [[ "$(command -v "$binary")" == "$HOME/external/bin/$binary" ]] || {
    printf 'Library changed preflight selection for %s\n' "$binary" >&2
    exit 1
  }
done
ARCH="$(get_arch)"
export ARCH
download_verified() {
  printf 'Unexpected download\n' >&2
  return 99
}
require_sudo() { :; }
rustup() {
  printf 'Unexpected rustup mutation\n' >&2
  return 99
}
managed_link() {
  printf 'Unexpected shim replacement\n' >&2
  return 99
}

for spec in 'GO_VERSION=:RUST_CHANNEL=' 'RUST_CHANNEL=:NODE_VERSION=' 'NODE_VERSION=:TYPESCRIPT_VERSION=' 'JAVA_VERSION=:print_summary'; do
  start="${spec%%:*}" end="${spec#*:}"
  awk -v start="$start" -v end="$end" '
    index($0, start) == 1 {block = 1}
    index($0, end) == 1 {exit}
    block
  ' "$ROOT/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/block.sh"
  source "$temporary/block.sh"
done
[[ "$(node --version)" == 99.99.99 && "$(npm --version)" == 99.99.99 ]]
[[ "$(command -v java)" == "$HOME/external/bin/java" ]]
[[ ! -e "$HOME/.local/share/dotfiles/tools/java/current" ]]
[[ "$(sha256sum "$DOTFILES_STATE_DIR/installed.tsv")" == "$ledger_before" ]]
for binary in go gofmt rustc cargo node npm npx java javac tsc uv uvx; do
  [[ "$("$HOME/.local/bin/$binary" --version)" == 0.0.1 ]]
  [[ "$(command -v "$binary")" == "$HOME/external/bin/$binary" ]]
done
DOTFILES_VERSION_PLAN='' runtime_is_current node 26.11.1 'v99.99.99' >"$temporary/newer.log"
grep -Fq 'newer than repository' "$temporary/newer.log"
runtime_is_current node 26.11.1 'v99.99.99' >"$temporary/stale.log"
grep -Fq 'run-plan inputs changed' "$temporary/stale.log"

# Failed probes are not permission to overwrite a runtime, even an owned one.
printf '#!/bin/sh\nexit 37\n' >"$HOME/.local/bin/unknown-runtime"
chmod +x "$HOME/.local/bin/unknown-runtime"
record_install unknown-runtime unknown fixture "$HOME/.local/bin/unknown-runtime"
runtime_is_current unknown-runtime 1.0.0 ''
if DOTFILES_REPLACE_BINARIES=unknown-runtime runtime_is_current unknown-runtime 1.0.0 ''; then
  printf 'Explicit named unknown-version replacement was ignored\n' >&2
  exit 1
fi
DOTFILES_VERSION_PLAN='' DOTFILES_REPLACE_BINARIES=node runtime_is_current node 1.0.0 99.99.99

# An older external executable elsewhere on PATH must not be shadowed.
printf '#!/bin/sh\necho 1.0.0\n' >"$HOME/external/bin/helm"
chmod +x "$HOME/external/bin/helm"
preserve_existing_release_binary helm 1.0.0 >"$temporary/preserve.log"
grep -Fq 'unowned or modified' "$temporary/preserve.log"
[[ ! -e "$HOME/.local/bin/helm" ]]

# A previously managed npm newer than the pin also stays untouched.
NODE_ROOT="$HOME/external"
NODE_VERSION=99.99.99
export NODE_ROOT NODE_VERSION
awk '/^NPM_VERSION=/ {block = 1} /^for binary in node / {exit} block' \
  "$ROOT/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/npm.sh"
source "$temporary/npm.sh"
[[ "$(npm --version)" == 99.99.99 ]]

# APT may update only a package-owned command, and only the frozen upstream version.
unset -f managed_link
version_plan_value() { printf '2.9.0\n'; }
dpkg-query() {
  case "$1" in
    -W) printf '2.9.0-2~noble\n' ;;
    *) printf 'azure-cli: %s\n' "$HOME/external/bin/az" ;;
  esac
}
apt-cache() { printf 'azure-cli | 3.0.0-1~noble | repo\nazure-cli | 2.9.0-2~noble | repo\n'; }
sudo() { printf '%s\n' "$*" >>"$temporary/apt-calls"; }
printf '#!/bin/sh\necho 2.1.0\n' >"$HOME/external/bin/az"
chmod +x "$HOME/external/bin/az"
install_policy_apt az azure-cli cloud.azure_cli 2.1.0
[[ "$_UPGRADED" == 1 ]]
grep -Fq 'apt-get -o Acquire::Retries=3' "$temporary/apt-calls"
grep -Fq 'install azure-cli=2.9.0-2~noble' "$temporary/apt-calls"
grep -Fq $'azure-cli\t2.9.0-2~noble\tapt\tazure-cli' "$DOTFILES_STATE_DIR/installed.tsv"
rm "$temporary/apt-calls"
install_policy_apt az azure-cli cloud.azure_cli 3.0.0
[[ ! -e "$temporary/apt-calls" ]]
dpkg-query() { return 1; }
install_policy_apt az azure-cli cloud.azure_cli 2.1.0
[[ ! -e "$temporary/apt-calls" ]]
dpkg-query() { printf 'azure-cli: /fake\n'; }
apt-cache() { printf 'azure-cli | 3.0.0-1~noble | repo\n'; }
if install_policy_apt az azure-cli cloud.azure_cli 2.1.0; then
  printf 'APT silently crossed the major boundary\n' >&2
  exit 1
fi
[[ ! -e "$temporary/apt-calls" ]]

# Distro ownership never recommends the binary replacement override.
dpkg-query() { printf 'fixture-package: /fake\n'; }
DOTFILES_REPLACE_BINARIES=helm preserve_existing_release_binary helm 1.0.0 >"$temporary/distro.log"
grep -Fq 'package-managed helm' "$temporary/distro.log"
! grep -Fq 'DOTFILES_REPLACE_BINARIES=' "$temporary/distro.log"
# A failed package operation is neither successful nor an upgrade outcome.
dpkg-query() { printf 'azure-cli: /fake\n'; }
apt-cache() { printf 'azure-cli | 2.9.0-2~noble | repo\n'; }
sudo() { return 37; }
upgraded_before="$_UPGRADED"
status=0
install_policy_apt az azure-cli cloud.azure_cli 2.1.0 || status=$?
[[ "$status" == 37 && "$_UPGRADED" == "$upgraded_before" ]]
unset -f dpkg-query

# Real AWS verifier rejects signature failures and accepts only the pinned key.
unset -f download_verified
mkdir -m 700 "$temporary/keyring"
download() { printf 'payload\n' >"$2"; }
export AWS_VERIFY_CALLS="$temporary/aws-verify-calls"
gpg() {
  case "$*" in
    *--fingerprint*) printf 'fpr:::::::::%s:\n' "${AWS_TEST_FINGERPRINT:-FB5DB77FD5C118B80511ADA8A6310ACC4672475C}" ;;
    *--verify*)
      printf 'verify\n' >>"$AWS_VERIFY_CALLS"
      return "${AWS_VERIFY_STATUS:-0}"
      ;;
  esac
}
GPG_BINARY=/usr/bin/gpg
"$GPG_BINARY" --batch --homedir "$temporary/keyring" --show-keys --with-colons "$ROOT/scripts/keys/aws-cli.asc" |
  grep -Fq FB5DB77FD5C118B80511ADA8A6310ACC4672475C
if AWS_VERIFY_STATUS=1 download_aws_signed https://awscli.amazonaws.com/fixture.zip "$temporary/aws.zip"; then
  printf 'Bad AWS signature accepted\n' >&2
  exit 1
fi
[[ ! -e "$temporary/aws.zip" ]]
download_aws_signed https://awscli.amazonaws.com/fixture.zip "$temporary/aws.zip"
[[ -s "$temporary/aws.zip" && -s "${DOTFILES_VERSION_PLAN%.json}-aws.sha256" ]]
download_aws_signed https://awscli.amazonaws.com/fixture.zip "$temporary/aws-resume.zip"
[[ -s "$temporary/aws-resume.zip" ]]
[[ "$(wc -l <"$AWS_VERIFY_CALLS")" == 3 ]]
printf '%064d\n' 0 >"${DOTFILES_VERSION_PLAN%.json}-aws.sha256"
if download_aws_signed https://awscli.amazonaws.com/fixture.zip "$temporary/changed.zip"; then
  printf 'Changed AWS resume payload accepted\n' >&2
  exit 1
fi
[[ ! -e "$temporary/changed.zip" ]]
if AWS_TEST_FINGERPRINT=0000000000000000000000000000000000000000 \
  download_aws_signed https://awscli.amazonaws.com/fixture.zip "$temporary/wrong-key.zip"; then
  printf 'Wrong AWS signing key accepted\n' >&2
  exit 1
fi
[[ ! -e "$temporary/wrong-key.zip" ]]

# The live harness must assert resolved rolling versions, not old baselines.
latest_run="$temporary/expected-versions.json"
export latest_run
printf '{"tools":{"cloud.helm":{"target":"4.3.1"}}}\n' >"$latest_run"
awk '/^manifest_version\(\)/ {block = 1} /^assert_version_contains\(\)/ {exit} block' \
  "$ROOT/tests/e2e/test-install.sh" >"$temporary/e2e-versions.sh"
source "$temporary/e2e-versions.sh"
[[ "$(manifest_version cloud helm)" == 4.3.1 ]]
[[ "$(manifest_version cloud kubectl)" == "$(yq -r .cloud.kubectl "$ROOT/packages.yaml")" ]]
awk '/^assert_version_at_least\(\)/ {block = 1} /^if \[\[ ",\$selected_sections/ {exit} block' \
  "$ROOT/tests/e2e/test-install.sh" >"$temporary/e2e-minimum.sh"
source "$temporary/e2e-minimum.sh"
assert_version_at_least Node 90.0.0 node --version
if (assert_version_at_least Node 100.0.0 node --version); then
  printf 'Live harness accepted a below-minimum runtime\n' >&2
  exit 1
fi

# The second run may fall back to its baseline after earlier rolling discovery.
printf '{"tools":{"core.github_cli":{"target":"2.103.3"}}}\n' >"$latest_run"
awk '/^if \[\[ ",\$selected_sections," == \*,core,\* \]\]; then/ {block = 1} block {print} block && /^fi$/ {exit}' \
  "$ROOT/tests/e2e/test-install.sh" >"$temporary/e2e-core.sh"
[[ -s "$temporary/e2e-core.sh" ]]
gh() { printf 'gh version %s\n' "$gh_version"; }
(
  export selected_sections=core
  gh_version=2.105.0
  source "$temporary/e2e-core.sh"
)
if (
  export selected_sections=core
  gh_version=2.102.0
  source "$temporary/e2e-core.sh"
); then
  printf 'Live harness accepted a GitHub CLI below its resolved target\n' >&2
  exit 1
fi
unset -f gh

cat >"$HOME/.local/bin/probe-fixture" <<'EOF'
#!/bin/sh
echo call >> "$HOME/probe-calls"
echo 1.0.0
EOF
chmod +x "$HOME/.local/bin/probe-fixture"
[[ "$(observe_version "$HOME/.local/bin/probe-fixture")" == 1.0.0 ]]
[[ "$(observe_version "$HOME/.local/bin/probe-fixture")" == 1.0.0 ]]
[[ "$(wc -l <"$HOME/probe-calls")" == 1 ]]
printf '\necho 2.0.0\n' >>"$HOME/.local/bin/probe-fixture"
observe_version "$HOME/.local/bin/probe-fixture" >/dev/null
[[ "$(wc -l <"$HOME/probe-calls")" == 2 ]]
cat >"$HOME/.local/bin/hang-fixture" <<'EOF'
#!/bin/sh
sleep 30 &
echo $! > "$HOME/probe-child"
wait
EOF
chmod +x "$HOME/.local/bin/hang-fixture"
record_install hang-fixture 1.0 fixture "$HOME/.local/bin/hang-fixture"
before="$(sha256sum "$HOME/.local/bin/hang-fixture")"
install_github_binary hang-fixture fixture/repo v2.0.0 fixture fixture sha256:unused
[[ "$(sha256sum "$HOME/.local/bin/hang-fixture")" == "$before" ]]
child="$(cat "$HOME/probe-child")"
if [[ -r "/proc/$child/stat" ]]; then
  [[ "$(awk '{print $3}' "/proc/$child/stat")" == Z ]]
fi
printf 'Runtime preservation, bounded probes, cache invalidation, and signed download tests passed\n'
