#!/usr/bin/env bash
# Exercise the real Go/npm installer blocks with offline runtime fixtures.
set -euo pipefail
DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
export HOME="$temporary/home" DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
export DOTFILES_STATE_DIR="$HOME/state"
mkdir -p "$HOME/.local/bin" "$HOME/go/bin" "$HOME/node/bin"
source "$DOTFILES_DIR/scripts/lib.sh"
printf '#!/bin/sh\necho "go version go1.99.0 linux/amd64"\n' >"$HOME/go/bin/go"
cp "$HOME/go/bin/go" "$HOME/go/bin/gofmt"
chmod +x "$HOME/go/bin/"*
ln -s "$HOME/go/bin/go" "$HOME/.local/bin/go"
export PATH="$HOME/.local/bin:$PATH"
awk '/^GO_VERSION=/ { block = 1 } /^RUST_CHANNEL=/ { exit } block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/go.sh"
source "$temporary/go.sh"
source "$temporary/go.sh"
[[ "$(readlink "$HOME/.local/bin/go")" == "$HOME/go/bin/go" ]]
[[ "$(go version)" == 'go version go1.99.0 linux/amd64' ]]

export NODE_ROOT="$HOME/node" NODE_VERSION=26.0.0
EXPECTED_NPM="$(package_version languages npm 12.0.1)"
export EXPECTED_NPM
printf '#!/bin/sh\necho v26.0.0\n' >"$NODE_ROOT/bin/node"
cat >"$NODE_ROOT/bin/npm" <<'NPM'
#!/bin/sh
root=$(dirname "$0")/..
if [ "$1" = --version ]; then
  cat "$root/npm-version"
else
  printf '%s\n' "$EXPECTED_NPM" >"$root/npm-version"
  if [ "${FAIL_NPM:-0}" = 1 ]; then exit 37; fi
  mkdir -p "$root/lib/node_modules/npm"
fi
NPM
chmod +x "$NODE_ROOT/bin/"*
export PATH="$NODE_ROOT/bin:$PATH"
printf '11.0.0\n' >"$NODE_ROOT/npm-version"
record_install node "$NODE_VERSION" node-dist "$NODE_ROOT"
awk '/^NPM_VERSION=/ { block = 1 } /^for binary in node / { exit } block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/npm.sh"
if FAIL_NPM=1 bash -c 'set -euo pipefail; source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; source "$1"' _ "$temporary/npm.sh"; then
  printf 'failed npm update accepted\n' >&2
  exit 1
fi
[[ "$("$NODE_ROOT/bin/npm" --version)" == 11.0.0 ]]
assert_owned_target "$NODE_ROOT"
bash -c 'set -euo pipefail; source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; source "$1"' _ "$temporary/npm.sh"
[[ "$("$NODE_ROOT/bin/npm" --version)" == "$EXPECTED_NPM" ]]
assert_owned_target "$NODE_ROOT"
# Schema-1 run plan must keep an empty preflight npm snapshot (even after Node adds bundled npm to PATH)
# while still blocking mutation when preflight recorded an external npm binary.
(
  export NODE_ROOT="$HOME/node-plan" NODE_VERSION=26.0.0
  export DOTFILES_STATE_DIR="$HOME/node-plan-state"
  mkdir -p "$NODE_ROOT/bin"
  ln -s "$HOME/node/bin/node" "$NODE_ROOT/bin/node"
  cp "$HOME/node/bin/npm" "$NODE_ROOT/bin/npm"
  printf '11.0.0\n' >"$NODE_ROOT/npm-version"
  export PATH="$NODE_ROOT/bin:$PATH"
  record_install node "$NODE_VERSION" node-dist "$NODE_ROOT"
  cat >"$temporary/npm-plan.json" <<JSON
{"schema":1,"tools":{"languages.npm":{"decision":{"schema":1,"operation":"install","target":"$EXPECTED_NPM","reason":"missing on preflight PATH","evidence":{"path":null}}}}}
JSON
  DOTFILES_VERSION_PLAN="$temporary/npm-plan.json" NPM_PREFLIGHT_PATH="/external/npm" \
    bash -c 'set -euo pipefail; source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; source "$1"; [[ "$_PRESERVED" -eq 1 ]]' _ "$temporary/npm.sh"
  [[ "$("$NODE_ROOT/bin/npm" --version)" == 11.0.0 ]]
  DOTFILES_VERSION_PLAN="$temporary/npm-plan.json" NPM_PREFLIGHT_PATH="" \
    bash -c 'set -euo pipefail; source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; source "$1"' _ "$temporary/npm.sh"
  [[ "$("$NODE_ROOT/bin/npm" --version)" == "$EXPECTED_NPM" ]]
  assert_owned_target "$NODE_ROOT"
)
# Execute the real application installers with offline archives and failed probes.
mkdir -p "$temporary/app/bin"
printf '#!/bin/sh\nexit 37\n' >"$temporary/app/bin/nvim"
cp "$temporary/app/bin/nvim" "$temporary/app/bin/kitty"
cp "$temporary/app/bin/nvim" "$temporary/app/bin/kitten"
chmod +x "$temporary/app/bin/"*
tar -czf "$temporary/nvim.tar.gz" -C "$temporary" app
tar -cJf "$temporary/kitty.txz" -C "$temporary/app" .
for application in nvim kitty; do
  if [[ "$application" == nvim ]]; then
    target="$HOME/.local/share/dotfiles/tools/neovim/99.0.0"
    installer="$DOTFILES_DIR/.chezmoiscripts/run_once_07-install-neovim.sh.tmpl"
    archive="$temporary/nvim.tar.gz"
  else
    target="$HOME/.local/kitty.app"
    installer="$DOTFILES_DIR/scripts/install-kitty.sh"
    archive="$temporary/kitty.txz"
  fi
  mkdir -p "$target/bin"
  printf '#!/bin/sh\necho 0.0.0\n' >"$target/bin/$application"
  chmod +x "$target/bin/$application"
  record_install "$application" 0 test "$target"
  # Omit only library loading so the real installer can use fixture downloads.
  sed '/^source .*scripts\/lib.sh/d' "$installer" >"$temporary/installer.sh"
  for failure in probe extraction; do
    (
      package_version() { printf '99.0.0\n'; }
      package_metadata() { printf 'fixture\n'; }
      download_verified() {
        if [[ "$failure" == extraction ]]; then
          printf 'invalid archive\n' >"$2"
        else
          cp "$archive" "$2"
        fi
      }
      export -f package_version package_metadata download_verified
      export failure archive
      if bash -c 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; eval "$1"; script="$2"; set --; source "$script"' _ \
        "$(declare -f package_version package_metadata download_verified)" "$temporary/installer.sh"; then
        printf '%s accepted %s failure\n' "$application" "$failure" >&2
        exit 1
      fi
    )
    [[ "$("$target/bin/$application")" == 0.0.0 ]]
    assert_owned_target "$target"
  done
done

# Exercise the complete Neovim section, not only the publication helper.
mkdir -p "$temporary/good-nvim/bin"
printf '#!/bin/sh\necho "NVIM v99.0.0"\n' >"$temporary/good-nvim/bin/nvim"
chmod +x "$temporary/good-nvim/bin/nvim"
tar -czf "$temporary/good-nvim.tar.gz" -C "$temporary" good-nvim
mkdir -p "$temporary/broken-nvim/bin"
printf '#!/bin/sh\nif [ "$1" = --version ]; then echo "NVIM v99.0.0"; else exit 37; fi\n' >"$temporary/broken-nvim/bin/nvim"
chmod +x "$temporary/broken-nvim/bin/nvim"
tar -czf "$temporary/broken-nvim.tar.gz" -C "$temporary" broken-nvim
sed '/^source .*scripts\/lib.sh/d' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_07-install-neovim.sh.tmpl" >"$temporary/neovim.sh"
for scenario in missing legacy modified newer unknown owned approved approved-broken approved-redirected; do
  (
    export HOME="$temporary/neovim-$scenario" DOTFILES_STATE_DIR="$temporary/state-$scenario"
    mkdir -p "$HOME/.local/bin"
    source "$DOTFILES_DIR/scripts/lib.sh"
    printf '#!/bin/sh\necho "NVIM v0.12.4"\n' >"$HOME/.local/bin/nvim"
    chmod +x "$HOME/.local/bin/nvim"
    case "$scenario" in
      legacy)
        record_install nvim 0.12.4 fixture "$HOME/.local/bin/nvim"
        rm "$(ownership_stamp "$HOME/.local/bin/nvim")"
        ;;
      modified)
        record_install nvim 0.12.4 fixture "$HOME/.local/bin/nvim"
        printf '# local edit\n' >>"$HOME/.local/bin/nvim"
        ;;
      newer) sed -i s/0.12.4/100.0.0/ "$HOME/.local/bin/nvim" ;;
      unknown) printf '#!/bin/sh\nexit 37\n' >"$HOME/.local/bin/nvim" ;;
      owned) record_install nvim 0.12.4 fixture "$HOME/.local/bin/nvim" ;;
      approved | approved-broken | approved-redirected) export DOTFILES_REPLACE_BINARIES=nvim ;;
    esac
    if [[ "$scenario" == approved-redirected ]]; then
      mv "$HOME/.local/bin" "$HOME/external-bin"
      ln -s "$HOME/external-bin" "$HOME/.local/bin"
    fi
    cp -p "$HOME/.local/bin/nvim" "$HOME/original"
    [[ "$scenario" != missing ]] || rm "$HOME/.local/bin/nvim"
    export NVIM_FIXTURE="$temporary/good-nvim.tar.gz" NVIM_CALLS="$HOME/downloads"
    [[ "$scenario" != approved-broken ]] || NVIM_FIXTURE="$temporary/broken-nvim.tar.gz"
    package_version() { printf '99.0.0\n'; }
    package_metadata() { printf 'fixture\n'; }
    download_verified() {
      printf 'download\n' >>"$NVIM_CALLS"
      cp "$NVIM_FIXTURE" "$2"
    }
    status=0
    bash -c 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; eval "$1"; source "$2"' _ \
      "$(declare -f package_version package_metadata download_verified)" "$temporary/neovim.sh" >"$HOME/output" 2>&1 || status=$?
    if [[ "$scenario" == approved-broken || "$scenario" == approved-redirected ]]; then
      [[ "$status" -ne 0 ]]
      cmp "$HOME/original" "$HOME/.local/bin/nvim"
      [[ ! -e "$DOTFILES_STATE_DIR/binary-backups" ]]
      exit 0
    fi
    [[ "$status" == 0 ]]
    case "$scenario" in
      missing | owned | approved)
        [[ -f "$NVIM_CALLS" && -L "$HOME/.local/bin/nvim" ]]
        target_is_owned "$HOME/.local/bin/nvim"
        [[ "$(nvim --version)" == 'NVIM v99.0.0' ]]
        bash -c 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; eval "$1"; source "$2"' _ \
          "$(declare -f package_version package_metadata download_verified)" "$temporary/neovim.sh" >>"$HOME/output"
        [[ "$(wc -l <"$NVIM_CALLS")" == 1 ]]
        if [[ "$scenario" == approved ]]; then
          backup="$(find "$DOTFILES_STATE_DIR/binary-backups" -type f -name nvim)"
          cmp "$HOME/original" "$backup"
          [[ "$(stat -c %a "$(dirname "$backup")")" == 700 ]]
        fi
        ;;
      *)
        cmp "$HOME/original" "$HOME/.local/bin/nvim"
        [[ ! -e "$NVIM_CALLS" ]]
        ;;
    esac
  )
done

# Real uv publication records both the environment and command, converges, and
# refuses a directory modified before acquiring the mutation lock.
(
  export HOME="$temporary/uv-home" DOTFILES_STATE_DIR="$temporary/uv-state"
  export DOTFILES_VERSION_PLAN="$temporary/uv-versions.json"
  printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
  mkdir -p "$HOME/.local/bin"
  export PATH="$HOME/.local/bin:$PATH"
  source "$DOTFILES_DIR/scripts/install-uv-tool.sh"
  export UV_FIXTURE_VERSION=1.0.0 UV_FIXTURE_CALLS="$temporary/uv-calls"
  uv() {
    if [[ "$*" == 'tool dir' ]]; then
      printf '%s\n' "$HOME/.local/share/uv/tools"
      return
    fi
    if [[ "$*" == 'tool dir --bin' ]]; then
      printf '%s\n' "$HOME/.local/bin"
      return
    fi
    printf '%s\n' "$*" >>"$UV_FIXTURE_CALLS"
    local root="$HOME/.local/share/uv/tools/fixture-package"
    mkdir -p "$root/bin"
    printf '#!/bin/sh\necho %s\n' "$UV_FIXTURE_VERSION" >"$root/bin/fixture-cli"
    chmod +x "$root/bin/fixture-cli"
    ln -sfn "$root/bin/fixture-cli" "$HOME/.local/bin/fixture-cli"
    printf '[tool]\nrequirements = [{name = "fixture-package"}]\nentrypoints = [{name = "fixture-cli", install-path = "%s/.local/bin/fixture-cli"}]\n' \
      "$HOME" >"$root/uv-receipt.toml"
  }
  install_uv_tool fixture-cli fixture-package "$UV_FIXTURE_VERSION"
  assert_owned_target "$HOME/.local/share/uv/tools/fixture-package"
  assert_owned_target "$HOME/.local/bin/fixture-cli"
  before="$(managed_target_digest "$HOME/.local/share/uv/tools/fixture-package")"
  install_uv_tool fixture-cli fixture-package "$UV_FIXTURE_VERSION"
  [[ "$(wc -l <"$UV_FIXTURE_CALLS")" == 1 ]]
  [[ "$(managed_target_digest "$HOME/.local/share/uv/tools/fixture-package")" == "$before" ]]
  UV_FIXTURE_VERSION=1.0.1
  install_uv_tool fixture-cli fixture-package "$UV_FIXTURE_VERSION" 3.13
  [[ "$(fixture-cli --version)" == 1.0.1 ]]
  [[ "$(wc -l <"$UV_FIXTURE_CALLS")" == 2 ]]
  managed_operation_lock() {
    printf 'local edit during lock acquisition\n' >"$HOME/.local/share/uv/tools/fixture-package/modified"
  }
  install_uv_tool fixture-cli fixture-package 1.0.2
  [[ "$(wc -l <"$UV_FIXTURE_CALLS")" == 2 ]]
  [[ -f "$HOME/.local/share/uv/tools/fixture-package/modified" ]]
  [[ "$(fixture-cli --version)" == 1.0.1 ]]
)
# A legacy activation pointer must be rejected before Java downloads or publication.
awk '/^JAVA_VERSION=/ {block=1} /^print_summary/ {exit} block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/java.sh"
for approval in '' java; do
  (
    export HOME="$temporary/java-${approval:-default}" DOTFILES_STATE_DIR="$temporary/java-state-${approval:-default}"
    export DOTFILES_REPLACE_BINARIES="$approval"
    export DOTFILES_VERSION_PLAN="$temporary/java-versions.json"
    printf '{"tools":{}}\n' >"$DOTFILES_VERSION_PLAN"
    mkdir -p "$HOME/.local/bin" "$HOME/.local/share/dotfiles/tools/java/old/bin"
    root="$HOME/.local/share/dotfiles/tools/java"
    printf '#!/bin/sh\necho "openjdk version 25.0.3" >&2\n' >"$root/old/bin/java"
    chmod +x "$root/old/bin/java"
    ln -s "$root/old" "$root/current"
    ln -s "$root/current/bin/java" "$HOME/.local/bin/java"
    export PATH="$HOME/.local/bin:$PATH"
    source "$DOTFILES_DIR/scripts/lib.sh"
    record_install java 25.0.3 symlink "$HOME/.local/bin/java"
    ARCH="$(get_arch)"
    export ARCH
    package_version() { printf '25.0.5+1\n'; }
    package_metadata() {
      printf 'unexpected metadata after refused migration\n' >&2
      return 99
    }
    download_verified() {
      printf 'unexpected Java download\n' >&2
      return 99
    }
    before="$(managed_target_digest "$root")"
    source "$temporary/java.sh"
    source "$temporary/java.sh"
    [[ "$(managed_target_digest "$root")" == "$before" && $_PRESERVED == 2 && $_FAILED == 0 ]]
    [[ ! -e "$root/25.0.5+1" ]]
  )
done

# run_once_04 must not prepend ~/.local/bin mid-section ahead of an earlier
# system/external bin directory, keeping python3/java resolution aligned with preflight.
awk '/^UV_VERSION=/ {block=1} /^print_summary/ {exit} block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$temporary/uv-python-java.sh"
(
  export HOME="$temporary/lang-path-order"
  export DOTFILES_STATE_DIR="$HOME/state"
  export DOTFILES_VERSION_PLAN="$HOME/versions.json"
  mkdir -p "$HOME/sys/bin" "$HOME/.local/bin"
  printf '#!/bin/sh\necho "uv 99.0.0"\n' >"$HOME/.local/bin/uv"
  printf '#!/bin/sh\necho "Python 99.0.0"\n' >"$HOME/sys/bin/python3"
  printf '#!/bin/sh\necho "Python 3.0.0"\n' >"$HOME/.local/bin/python3"
  printf '#!/bin/sh\necho "openjdk version 99.0.0" >&2\n' >"$HOME/sys/bin/java"
  printf '#!/bin/sh\necho "openjdk version 17.0.0" >&2\n' >"$HOME/.local/bin/java"
  chmod +x "$HOME/sys/bin/"* "$HOME/.local/bin/"*
  export PATH="$HOME/sys/bin:/usr/bin:/bin"
  /usr/bin/python3 "$DOTFILES_DIR/scripts/install-policy.py" preflight \
    --source "$DOTFILES_DIR" --sections languages --reviewed-baseline \
    --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight.log"
  source "$DOTFILES_DIR/scripts/lib.sh"
  ARCH="$(get_arch)"
  export ARCH
  source "$temporary/uv-python-java.sh" >"$HOME/section.log"
  [[ "$(command -v python3)" == "$HOME/sys/bin/python3" ]]
  [[ "$(command -v java)" == "$HOME/sys/bin/java" ]]
  [[ "$_PRESERVED" -eq 0 ]]
  ! grep -Fq 'run-plan inputs changed' "$HOME/section.log"
)

# run_once_08 must not prepend ~/.local/bin after installing codex/agy, keeping
# downstream command resolution aligned with preflight when /usr/bin-like dirs precede ~/.local/bin.
awk '/^CODEX_PATH=/ {block=1} /^AGY_SETTINGS=/ {exit} block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl" >"$temporary/codex-agy.sh"
(
  export HOME="$temporary/ai-path-order"
  export DOTFILES_STATE_DIR="$HOME/state"
  export DOTFILES_VERSION_PLAN="$HOME/versions.json"
  mkdir -p "$HOME/sys/bin" "$HOME/.local/bin"
  printf '#!/bin/sh\necho "rtk 99.0.0"\n' >"$HOME/sys/bin/rtk"
  printf '#!/bin/sh\necho "rtk 0.1.0"\n' >"$HOME/.local/bin/rtk"
  chmod +x "$HOME/sys/bin/rtk" "$HOME/.local/bin/rtk"
  export PATH="$HOME/sys/bin:/usr/bin:/bin"
  /usr/bin/python3 "$DOTFILES_DIR/scripts/install-policy.py" preflight \
    --source "$DOTFILES_DIR" --sections ai --reviewed-baseline \
    --plan "$DOTFILES_VERSION_PLAN" >"$HOME/preflight.log"
  source "$DOTFILES_DIR/scripts/lib.sh"
  download_vendor_installer() {
    case "$1" in
      codex_cli)
        cat >"$2" <<'SH'
#!/bin/sh
printf '#!/bin/sh\necho "codex 1.0.0"\n' >"$HOME/.local/bin/codex"
chmod +x "$HOME/.local/bin/codex"
SH
        ;;
      antigravity_cli)
        cat >"$2" <<'SH'
#!/bin/sh
dir="$2"
printf '#!/bin/sh\necho "agy 1.0.0"\n' >"$dir/agy"
chmod +x "$dir/agy"
SH
        ;;
    esac
  }
  source "$temporary/codex-agy.sh" >"$HOME/section.log"
  [[ -x "$HOME/.local/bin/codex" && -x "$HOME/.local/bin/agy" ]]
  [[ "$(command -v rtk)" == "$HOME/sys/bin/rtk" ]]
  rtk_target="$(jq -r '.tools["ai_tools.rtk"].decision.target' "$DOTFILES_VERSION_PLAN")"
  [[ "$(version_plan_decision ai_tools.rtk "$rtk_target" "$(command -v rtk)")" != preserve-stale ]]
)
printf 'Runtime staging test passed\n'
