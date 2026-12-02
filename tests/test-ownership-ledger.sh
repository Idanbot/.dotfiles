#!/usr/bin/env bash
set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_HOME="$(mktemp -d)"
trap 'rm -rf "$TMP_HOME"' EXIT
export HOME="$TMP_HOME"
export DOTFILES_STATE_DIR="$HOME/state"
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_DIR/scripts/lib.sh"

mkdir -p "$HOME/.local/bin" "$HOME/candidates"
printf '#!/bin/sh\necho fixture\n' >"$HOME/candidates/fdfind"
chmod +x "$HOME/candidates/fdfind"
ln -s "$HOME/candidates/fdfind" "$HOME/.local/bin/fd"
managed_link "$HOME/candidates/fdfind" "$HOME/.local/bin/fd" fd 1.0
PATH="$HOME/candidates:$PATH"
source <(awk '/^if is_installed fdfind; then/ {block=1} block {print} block && /^fi$/ {exit}' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl")
! target_is_owned "$HOME/.local/bin/fd"
bash "$DOTFILES_DIR/scripts/uninstall-tool.sh" fd >/dev/null 2>&1 || true
[[ -L "$HOME/.local/bin/fd" ]]
cp "$HOME/candidates/fdfind" "$HOME/.local/bin/identical"
install_managed_binary "$HOME/candidates/fdfind" identical 1.0 fixture
! target_is_owned "$HOME/.local/bin/identical"
[[ -L "$HOME/.local/bin/fd" && -x "$HOME/.local/bin/identical" ]]

mkdir -p "$HOME/.local/bin"
printf 'one\n' >"$HOME/.local/bin/demo"
record_install demo 1.0 test "$HOME/.local/bin/demo"
record_install demo 1.1 test "$HOME/.local/bin/demo"
[[ "$(wc -l <"$DOTFILES_STATE_DIR/installed.tsv")" -eq 1 ]]
grep -Fq $'demo\t1.1\ttest' "$DOTFILES_STATE_DIR/installed.tsv"
[[ "$(stat -c '%a' "$DOTFILES_STATE_DIR/installed.tsv")" == 600 ]]

record_install gemini 0.50.0 npm:@google/gemini-cli "$HOME/.local/share/npm/gemini"
forget_install gemini
! grep -q '^gemini' "$DOTFILES_STATE_DIR/installed.tsv"

mkdir -p "$HOME/test-bin"
cat >"$HOME/test-bin/uv" <<'EOF'
#!/bin/sh
case "$*" in
  'tool dir') echo "$HOME/.local/share/uv/tools" ;;
  'tool dir --bin') echo "$HOME/.local/bin" ;;
  'python dir') echo "$HOME/.local/share/uv/python" ;;
  'python dir --bin') echo "$HOME/.local/bin" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$HOME/test-bin/uv"
export PATH="$HOME/test-bin:$PATH"
prepare_uv_fixture() {
  local tool="$1" package="$2" root="$HOME/.local/share/uv/tools/$2"
  mkdir -p "$root/bin"
  printf '#!/bin/sh\nexit 0\n' >"$root/bin/$tool"
  chmod +x "$root/bin/$tool"
  ln -s "$root/bin/$tool" "$HOME/.local/bin/$tool"
  printf '[tool]\nrequirements = [{name = "%s"}]\nentrypoints = [{name = "%s", install-path = "%s/.local/bin/%s"}]\n' \
    "$package" "$tool" "$HOME" "$tool" >"$root/uv-receipt.toml"
  record_install "$tool" 1 "uv:$package" "$root"
}

prepare_uv_fixture serena serena-agent
"$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run serena |
  grep -Fq 'would uv tool uninstall serena-agent'
forget_install serena

prepare_uv_fixture graphify graphifyy
"$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run graphify |
  grep -Fq 'would uv tool uninstall graphifyy'
forget_install graphify

mkdir -p "$HOME/.agents/skills/ponytail"
record_install ponytail 4.9.0 agent-skill:DietrichGebert/ponytail "$HOME/.agents/skills/ponytail"
"$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run ponytail |
  grep -Fq "would remove $HOME/.agents/skills/ponytail"
forget_install ponytail

mkdir -p "$HOME/.omp/plugins/node_modules/omp-ponytail-caveman"
printf '{"name":"omp-ponytail-caveman","version":"1.1.26"}\n' \
  >"$HOME/.omp/plugins/node_modules/omp-ponytail-caveman/package.json"
record_install ponytail-caveman 1.1.26 omp:omp-ponytail-caveman \
  "$HOME/.omp/plugins/node_modules/omp-ponytail-caveman"
"$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run ponytail-caveman |
  grep -Fq 'would omp plugin uninstall omp-ponytail-caveman'
forget_install ponytail-caveman

demo_stamp="$(ownership_stamp "$HOME/.local/bin/demo")"
[[ -f "$demo_stamp" ]]
"$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run demo | grep -Fq 'would remove'
"$DOTFILES_DIR/scripts/uninstall-tool.sh" demo >/dev/null
[[ ! -e "$HOME/.local/bin/demo" && ! -e "$demo_stamp" ]]
! grep -q '^demo' "$DOTFILES_STATE_DIR/installed.tsv"

record_install distro 1 apt distro-package
"$DOTFILES_DIR/scripts/uninstall-tool.sh" distro >/dev/null
grep -q '^distro' "$DOTFILES_STATE_DIR/installed.tsv"
record_install python 3.14.6 uv-python 3.14.6
if "$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run python; then
  printf 'Legacy version-only Python receipt authorized removal\n' >&2
  exit 1
fi

printf '#!/bin/sh\nprintf "1.0\\n"\n' >"$HOME/good"
printf '#!/bin/sh\nexit 37\n' >"$HOME/bad"
install -m 755 "$HOME/good" "$HOME/.local/bin/self-demo"
managed_link "$HOME/.local/bin/self-demo" "$HOME/.local/bin/self-demo" self-demo 1
[[ ! -L "$HOME/.local/bin/self-demo" ]]
[[ "$("$HOME/.local/bin/self-demo")" == 1.0 ]]
install_managed_binary "$HOME/good" managed-demo 1 test 'managed-demo --version'
original="$(sha256sum "$HOME/.local/bin/managed-demo")"
if install_managed_binary "$HOME/bad" managed-demo 2 test 'managed-demo --version'; then
  printf 'bad binary smoke was ignored\n' >&2
  exit 1
fi
[[ "$(sha256sum "$HOME/.local/bin/managed-demo")" == "$original" ]]
(
  mv() {
    if [[ "${*: -1}" == "$DOTFILES_STATE_DIR/installed.tsv" ]]; then
      return 1
    fi
    command mv "$@"
  }
  if install_managed_binary "$HOME/bad" managed-demo 2 test; then
    printf 'ledger failure accepted replacement\n' >&2
    exit 1
  fi
)
[[ "$(sha256sum "$HOME/.local/bin/managed-demo")" == "$original" ]]
assert_owned_target "$HOME/.local/bin/managed-demo"
printf 'user modified\n' >"$HOME/.local/bin/managed-demo"
if install_managed_binary "$HOME/good" managed-demo 3 test; then
  printf 'local modification overwritten\n' >&2
  exit 1
fi
if "$DOTFILES_DIR/scripts/uninstall-tool.sh" managed-demo >/dev/null 2>&1; then
  printf 'modified tool removed\n' >&2
  exit 1
fi
grep -Fxq 'user modified' "$HOME/.local/bin/managed-demo"
printf 'unowned\n' >"$HOME/.local/bin/unowned"
if managed_link "$HOME/good" "$HOME/.local/bin/unowned" demo 1; then
  printf 'unowned link destination replaced\n' >&2
  exit 1
fi
grep -Fxq unowned "$HOME/.local/bin/unowned"

mkdir -p "$HOME/tree-source/bin"
install -m 755 "$HOME/good" "$HOME/tree-source/bin/probe"
install_managed_tree "$HOME/tree-source" "$HOME/.local/tree" tree 1 test bin/probe
install -m 755 "$HOME/bad" "$HOME/tree-source/bin/probe"
if install_managed_tree "$HOME/tree-source" "$HOME/.local/tree" tree 2 test bin/probe; then
  printf 'failed tree smoke replaced the runtime\n' >&2
  exit 1
fi
[[ "$("$HOME/.local/tree/bin/probe")" == 1.0 ]]
mkdir -p "$HOME/.local/owned-parent"
printf 'keep\n' >"$HOME/.local/owned-parent/tool"
record_install redirected 1 test "$HOME/.local/owned-parent/tool"
mv "$HOME/.local/owned-parent" "$HOME/relocated-parent"
ln -s "$HOME/relocated-parent" "$HOME/.local/owned-parent"
if "$DOTFILES_DIR/scripts/uninstall-tool.sh" redirected >/dev/null 2>&1; then
  printf 'redirected ancestor allowed removal\n' >&2
  exit 1
fi
grep -Fxq keep "$HOME/relocated-parent/tool"
managed_link "$HOME/good" "$HOME/.local/bin/review-link" review-link 1
(
  record_install() { return 1; }
  if managed_link "$HOME/bad" "$HOME/.local/bin/review-link" review-link 2; then
    exit 1
  fi
  [[ "$(readlink "$HOME/.local/bin/review-link")" == "$HOME/good" ]]
)
forget_install review-link
if managed_link "$HOME/bad" "$HOME/.local/bin/review-link" review-link 2; then
  printf 'stale ownership stamp allowed replacement\n' >&2
  exit 1
fi
for index in {1..12}; do
  record_install "parallel-$index" 1 apt "package-$index" &
done
wait
[[ "$(grep -c '^parallel-' "$DOTFILES_STATE_DIR/installed.tsv")" == 12 ]]

# Legacy uvx ledger entries must never remove shared cache data, at either root.
for cache in "$HOME/.cache/uv/archive-v0" "$HOME/.local/share/uv/archive-v0"; do
  mkdir -p "$cache/other-tool"
  printf 'keep\n' >"$cache/other-tool/sentinel"
  record_install tmuxp 1 uvx "$cache"
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" --dry-run tmuxp
  grep -q '^tmuxp' "$DOTFILES_STATE_DIR/installed.tsv"
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" tmuxp
  grep -Fxq keep "$cache/other-tool/sentinel"
  ! grep -q '^tmuxp' "$DOTFILES_STATE_DIR/installed.tsv"
done

# Exercise the real Radar shorthand block, including dangling and modified links.
sed -n '/^RADAR_LINK=/,/^fi$/p' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_05-install-containers-cloud.sh.tmpl" >"$HOME/radar-block"
export RADAR_VERSION=1
for target in /bin/true "$HOME/missing"; do
  ln -sfn "$target" "$HOME/.local/bin/radar"
  source "$HOME/radar-block"
  [[ "$(readlink "$HOME/.local/bin/radar")" == "$target" ]]
done
record_install radar 0 symlink "$HOME/.local/bin/radar"
ln -sfn /bin/false "$HOME/.local/bin/radar"
source "$HOME/radar-block"
[[ "$(readlink "$HOME/.local/bin/radar")" == /bin/false ]]
record_install radar 0 symlink "$HOME/.local/bin/radar"
source "$HOME/radar-block"
[[ "$(readlink "$HOME/.local/bin/radar")" == "$HOME/.local/bin/kubectl-radar" ]]

mkdir -p "$HOME/app-source/bin"
install -m 755 "$HOME/good" "$HOME/app-source/bin/app-test"
app_probe() { "$1/bin/app-test"; }
install_managed_app "$HOME/app-source" "$HOME/.local/app-test" app-test 1 test app_probe app-test
ledger_before="$(cat "$DOTFILES_STATE_DIR/installed.tsv")"
for failure in probe link ledger partial-ledger; do
  (
    case "$failure" in
      probe) app_probe() { return 37; } ;;
      link)
        mv() {
          [[ "${*: -1}" != "$HOME/.local/bin/app-test" ]] || return 1
          command mv "$@"
        }
        ;;
      ledger) record_install() { return 1; } ;;
      partial-ledger)
        eval "$(declare -f record_install | sed '1s/record_install/original_record_install/')"
        record_install() {
          [[ "$4" != "$HOME/.local/bin/app-test" ]] || return 1
          original_record_install "$@"
        }
        ;;
    esac
    if install_managed_app "$HOME/app-source" "$HOME/.local/app-test" app-test 2 test app_probe app-test; then
      printf 'application accepted %s failure\n' "$failure" >&2
      exit 1
    fi
  )
  [[ "$(cat "$DOTFILES_STATE_DIR/installed.tsv")" == "$ledger_before" ]]
  [[ "$("$HOME/.local/bin/app-test")" == 1.0 ]]
  assert_owned_target "$HOME/.local/app-test"
  assert_owned_target "$HOME/.local/bin/app-test"
done
printf 'local edit\n' >"$HOME/.local/app-test/sentinel"
if install_managed_app "$HOME/app-source" "$HOME/.local/app-test" app-test 2 test app_probe app-test; then
  exit 1
fi
grep -Fxq 'local edit' "$HOME/.local/app-test/sentinel"

# Verify uninstall-tool.sh supports fzf, themes, dpkg packages, kitty launchers, aws-cli sudo, npm-in-node, and graphify.
mkdir -p "$HOME/.fzf/bin" "$HOME/.config/btop/themes" "$HOME/.config/kitty/themes" "$HOME/.config/lazygit"
printf '#!/bin/sh\necho 0.60.0\n' >"$HOME/.fzf/bin/fzf"
chmod +x "$HOME/.fzf/bin/fzf"
record_install fzf 0.60.0 github:junegunn/fzf "$HOME/.fzf/bin/fzf"
printf 'btop\n' >"$HOME/.config/btop/themes/catppuccin_mocha.theme"
record_install btop-theme c1 github:catppuccin/btop "$HOME/.config/btop/themes/catppuccin_mocha.theme"
printf 'kitty\n' >"$HOME/.config/kitty/themes/catppuccin_mocha.conf"
record_install kitty-theme c2 github:catppuccin/kitty "$HOME/.config/kitty/themes/catppuccin_mocha.conf"
printf 'gui: {}\n' >"$HOME/.config/lazygit/config.yml"
record_install lazygit-theme local dotfiles "$HOME/.config/lazygit/config.yml"
for tool_target in \
  "fzf:$HOME/.fzf/bin/fzf" \
  "btop-theme:$HOME/.config/btop/themes/catppuccin_mocha.theme" \
  "kitty-theme:$HOME/.config/kitty/themes/catppuccin_mocha.conf" \
  "lazygit-theme:$HOME/.config/lazygit/config.yml"; do
  u_tool="${tool_target%%:*}"
  u_path="${tool_target#*:}"
  u_stamp="$(ownership_stamp "$u_path")"
  [[ -f "$u_stamp" ]]
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" "$u_tool" >/dev/null
  [[ ! -e "$u_path" && ! -e "$u_stamp" ]]
  ! grep -q "^$u_tool	" "$DOTFILES_STATE_DIR/installed.tsv"
done

# dpkg:cloudflared preserves by default, enforces ownership, and cleans receipt+stamp with --include-packages.
(
  mkdir -p "$HOME/cf-bin" "$HOME/cf-mocks"
  cf_bin="$HOME/cf-bin/cloudflared"
  printf '#!/bin/sh\necho 2026.7.3\n' >"$cf_bin"
  chmod +x "$cf_bin"
  record_install cloudflared 2026.7.3 dpkg:cloudflared "$cf_bin"
  cat >"$HOME/cf-mocks/dpkg-query" <<'EOF'
#!/usr/bin/env bash
printf 'cloudflared: %s\n' "$2"
EOF
  cat >"$HOME/cf-mocks/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HOME/cf-sudo-calls"
if [[ "$*" == *'apt-get remove -y cloudflared'* ]]; then
  rm -f "$HOME/cf-bin/cloudflared"
fi
EOF
  chmod +x "$HOME/cf-mocks/dpkg-query" "$HOME/cf-mocks/sudo"
  PATH="$HOME/cf-mocks:$PATH"
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" cloudflared | grep -Fq 'preserved dpkg package cloudflared'
  [[ -e "$cf_bin" && ! -e "$HOME/cf-sudo-calls" ]]
  printf '# local mod\n' >>"$cf_bin"
  if "$DOTFILES_DIR/scripts/uninstall-tool.sh" --include-packages cloudflared >/dev/null 2>&1; then
    printf 'Modified cloudflared was uninstalled\n' >&2
    exit 1
  fi
  [[ ! -e "$HOME/cf-sudo-calls" ]]
  record_install cloudflared 2026.7.3 dpkg:cloudflared "$cf_bin"
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" --include-packages --dry-run cloudflared |
    grep -Fq 'would apt remove cloudflared'
  [[ ! -e "$HOME/cf-sudo-calls" ]]
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" --include-packages cloudflared >/dev/null
  grep -Fq 'apt-get remove -y cloudflared' "$HOME/cf-sudo-calls"
  [[ ! -e "$cf_bin" && ! -e "$(ownership_stamp "$cf_bin")" ]]
  ! grep -q '^cloudflared	' "$DOTFILES_STATE_DIR/installed.tsv"
)

# aws-cli removal escalates via sudo for /usr/local/aws-cli and clears the stamp.
(
  mkdir -p "$HOME/aws-mocks"
  cat >"$HOME/aws-mocks/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HOME/aws-sudo-calls"
EOF
  chmod +x "$HOME/aws-mocks/sudo"
  PATH="$HOME/aws-mocks:$PATH"
  record_install aws 2.36.7 aws-installer /usr/local/aws-cli
  # Non-existent /usr/local/aws-cli still triggers sudo rm -rf escalation cleanly in fixture.
  "$DOTFILES_DIR/scripts/uninstall-tool.sh" aws >/dev/null
  grep -Fxq 'rm -rf -- /usr/local/aws-cli' "$HOME/aws-sudo-calls"
  ! grep -q '^aws	' "$DOTFILES_STATE_DIR/installed.tsv"
)

# kitty uninstall removes app tree, kitty+kitten links, desktop launchers, receipts, and stamps.
mkdir -p "$HOME/kitty-src/bin" "$HOME/.local/share/applications"
install -m 755 "$HOME/good" "$HOME/kitty-src/bin/kitty"
install -m 755 "$HOME/good" "$HOME/kitty-src/bin/kitten"
kitty_test_probe() { "$1/bin/kitty" && "$1/bin/kitten"; }
install_managed_app "$HOME/kitty-src" "$HOME/.local/kitty.app" kitty 1.0 github:kovidgoyal/kitty kitty_test_probe kitty kitten
printf '[Desktop Entry]\nName=Kitty\n' >"$HOME/kitty.desktop.src"
install_managed_file "$HOME/kitty.desktop.src" "$HOME/.local/share/applications/kitty.desktop" kitty-launcher 1.0 github:kovidgoyal/kitty 644
install_managed_file "$HOME/kitty.desktop.src" "$HOME/.local/share/applications/kitty-open.desktop" kitty-launcher 1.0 github:kovidgoyal/kitty 644
"$DOTFILES_DIR/scripts/uninstall-tool.sh" kitty >/dev/null
for kitty_path in \
  "$HOME/.local/kitty.app" \
  "$HOME/.local/bin/kitty" \
  "$HOME/.local/bin/kitten" \
  "$HOME/.local/share/applications/kitty.desktop" \
  "$HOME/.local/share/applications/kitty-open.desktop"; do
  [[ ! -e "$kitty_path" && ! -L "$kitty_path" && ! -e "$(ownership_stamp "$kitty_path")" ]]
done
! grep -Eq '^(kitty|kitten|kitty-launcher)	' "$DOTFILES_STATE_DIR/installed.tsv"

# Uninstalling npm inside an owned node-dist tree refreshes the Node digest.
node_root="$HOME/.local/share/dotfiles/tools/node/26.0.0"
mkdir -p "$node_root/bin" "$node_root/lib/node_modules/npm"
printf '#!/bin/sh\necho v26.0.0\n' >"$node_root/bin/node"
printf 'npm\n' >"$node_root/lib/node_modules/npm/index.js"
chmod +x "$node_root/bin/node"
record_install node 26.0.0 node-dist "$node_root"
record_install npm 12.0.0 npm "$node_root/lib/node_modules/npm"
"$DOTFILES_DIR/scripts/uninstall-tool.sh" npm >/dev/null
[[ ! -e "$node_root/lib/node_modules/npm" && ! -e "$(ownership_stamp "$node_root/lib/node_modules/npm")" ]]
target_is_owned "$node_root"

# install-agent-addons.sh graphify records receipt+stamp and uninstalls cleanly.
mkdir -p "$HOME/graphify-bin"
cat >"$HOME/graphify-bin/graphify" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then
  echo 1.2.3
  exit 0
fi
mkdir -p "$HOME/.agents/skills/graphify"
printf '# Graphify skill\n' >"$HOME/.agents/skills/graphify/SKILL.md"
EOF
chmod +x "$HOME/graphify-bin/graphify"
PATH="$HOME/graphify-bin:$PATH" bash "$DOTFILES_DIR/scripts/install-agent-addons.sh" graphify --agent all
target_is_owned "$HOME/.agents/skills/graphify"
grep -Fq $'graphify\t1.2.3\tagent-skill:graphify\t'"$HOME/.agents/skills/graphify" \
  "$DOTFILES_STATE_DIR/installed.tsv"
"$DOTFILES_DIR/scripts/uninstall-tool.sh" graphify >/dev/null
[[ ! -e "$HOME/.agents/skills/graphify" && ! -e "$(ownership_stamp "$HOME/.agents/skills/graphify")" ]]
! grep -q '^graphify	' "$DOTFILES_STATE_DIR/installed.tsv"

printf 'Ownership ledger test passed\n'
