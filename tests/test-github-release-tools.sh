#!/usr/bin/env bash
# Download, checksum, install, and execute every shared GitHub helper shape.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_HOME="$(mktemp -d)"
trap 'rm -rf "$TMP_HOME"' EXIT
export HOME="$TMP_HOME"
export DOTFILES_BIN_DIR="$TMP_HOME/bin"
export DOTFILES_STATE_DIR="$TMP_HOME/state"
export DOTFILES_SOURCE_DIR="$DOTFILES_DIR"
export DOTFILES_AGENT_REGISTRY="$TMP_HOME/.config/dotfiles/agents.yaml"
mkdir -p "$DOTFILES_BIN_DIR"
# Isolate PATH from baked validator tools (such as /usr/local/bin/starship)
# so every release asset is genuinely downloaded, verified, and installed.
export PATH="$DOTFILES_BIN_DIR:/usr/bin:/bin"

# shellcheck source=scripts/lib.sh
source "$DOTFILES_DIR/scripts/lib.sh"

ARCH="$(get_arch)"
# Exercise the terminal section's verified fzf path without its vendor installer.
awk '/^# fzf source/ { block=1 } /^apt_install fd-find/ { exit } block' \
  "$DOTFILES_DIR/.chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl" >"$TMP_HOME/fzf-section.sh"
source "$TMP_HOME/fzf-section.sh"
source "$TMP_HOME/fzf-section.sh"
zsh -dfi -c 'path=("$HOME/.fzf/bin" $path); source "$DOTFILES_SOURCE_DIR/dot_fzf.zsh"; (( $+functions[fzf-history-widget] ))' </dev/null
EZA_SHA="$(package_metadata core eza "sha256_$ARCH")"
OMP_SHA="$(package_metadata ai_tools omp "sha256_$ARCH")"
RTK_SHA="$(package_metadata ai_tools rtk "sha256_$ARCH")"

EZA_VERSION="$(package_version core eza 0.23.4)"
install_github_archive eza \
  "$(package_release_field core eza "$EZA_VERSION" "$ARCH" repo)" \
  "$(package_release_field core eza "$EZA_VERSION" "$ARCH" tag)" \
  "$(package_release_field core eza "$EZA_VERSION" "$ARCH" asset)" ./eza \
  "sha256:$EZA_SHA" \
  'eza --version'

LAZYGIT_VERSION="$(package_version core lazygit 0.63.0)"
install_github_archive lazygit \
  "$(package_release_field core lazygit "$LAZYGIT_VERSION" "$ARCH" repo)" \
  "$(package_release_field core lazygit "$LAZYGIT_VERSION" "$ARCH" tag)" \
  "$(package_release_field core lazygit "$LAZYGIT_VERSION" "$ARCH" asset)" lazygit \
  "$(package_release_field core lazygit "$LAZYGIT_VERSION" "$ARCH" checksum)" \
  'lazygit --version'

LAZYDOCKER_VERSION="$(package_version core lazydocker 0.25.2)"
install_github_archive lazydocker \
  "$(package_release_field core lazydocker "$LAZYDOCKER_VERSION" "$ARCH" repo)" \
  "$(package_release_field core lazydocker "$LAZYDOCKER_VERSION" "$ARCH" tag)" \
  "$(package_release_field core lazydocker "$LAZYDOCKER_VERSION" "$ARCH" asset)" lazydocker \
  "$(package_release_field core lazydocker "$LAZYDOCKER_VERSION" "$ARCH" checksum)" \
  'lazydocker --version'

SOPS_VERSION="$(package_version core sops 3.13.2)"
install_github_binary sops \
  "$(package_release_field core sops "$SOPS_VERSION" "$ARCH" repo)" \
  "$(package_release_field core sops "$SOPS_VERSION" "$ARCH" tag)" \
  "$(package_release_field core sops "$SOPS_VERSION" "$ARCH" asset)" sops \
  "$(package_release_field core sops "$SOPS_VERSION" "$ARCH" checksum)" \
  'sops --version'

TEALDEER_VERSION="$(package_version core tealdeer 1.8.1)"
install_github_binary tldr \
  "$(package_release_field core tealdeer "$TEALDEER_VERSION" "$ARCH" repo)" \
  "$(package_release_field core tealdeer "$TEALDEER_VERSION" "$ARCH" tag)" \
  "$(package_release_field core tealdeer "$TEALDEER_VERSION" "$ARCH" asset)" tldr \
  "$(package_release_field core tealdeer "$TEALDEER_VERSION" "$ARCH" checksum)" \
  'tldr --version'

STARSHIP_VERSION="$(package_version core starship 1.26.0)"
STARSHIP_REPO="$(package_release_field core starship "$STARSHIP_VERSION" "$ARCH" repo)"
STARSHIP_TAG="$(package_release_field core starship "$STARSHIP_VERSION" "$ARCH" tag)"
STARSHIP_ASSET="$(package_release_field core starship "$STARSHIP_VERSION" "$ARCH" asset)"
STARSHIP_CHECKSUM="$(package_release_field core starship "$STARSHIP_VERSION" "$ARCH" checksum)"
install_github_archive starship "$STARSHIP_REPO" "$STARSHIP_TAG" \
  "$STARSHIP_ASSET" starship \
  "$STARSHIP_CHECKSUM" \
  'starship --version'

CURLIE_VERSION="$(package_version core curlie 1.8.2)"
install_github_archive curlie \
  "$(package_release_field core curlie "$CURLIE_VERSION" "$ARCH" repo)" \
  "$(package_release_field core curlie "$CURLIE_VERSION" "$ARCH" tag)" \
  "$(package_release_field core curlie "$CURLIE_VERSION" "$ARCH" asset)" curlie \
  "$(package_release_field core curlie "$CURLIE_VERSION" "$ARCH" checksum)" \
  'curlie version'

KUBECTL_VERSION="$(package_version cloud kubectl 1.36.3)"
KUBECTL_URL="https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl"
download_verified "$KUBECTL_URL" "$TMP_HOME/kubectl" "$KUBECTL_URL.sha256" kubectl
install_managed_binary "$TMP_HOME/kubectl" kubectl "$KUBECTL_VERSION" dl.k8s.io
KUBECTL_OUTPUT="$("$DOTFILES_BIN_DIR/kubectl" version --client)"
grep -Fq "v$KUBECTL_VERSION" <<<"$KUBECTL_OUTPUT"

HELM_VERSION="$(package_version cloud helm 4.2.3)"
HELM_ASSET="helm-v${HELM_VERSION}-linux-${ARCH}.tar.gz"
HELM_URL="https://get.helm.sh/$HELM_ASSET"
download_verified "$HELM_URL" "$TMP_HOME/$HELM_ASSET" "$HELM_URL.sha256sum" "$HELM_ASSET"
tar -xzf "$TMP_HOME/$HELM_ASSET" -C "$TMP_HOME"
install_managed_binary "$TMP_HOME/linux-${ARCH}/helm" helm "$HELM_VERSION" get.helm.sh
HELM_OUTPUT="$("$DOTFILES_BIN_DIR/helm" version --short)"
grep -Fq "v$HELM_VERSION" <<<"$HELM_OUTPUT"

S5CMD_VERSION="$(package_version cloud s5cmd 2.3.0)"
install_github_archive s5cmd \
  "$(package_release_field cloud s5cmd "$S5CMD_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud s5cmd "$S5CMD_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud s5cmd "$S5CMD_VERSION" "$ARCH" asset)" s5cmd \
  "$(package_release_field cloud s5cmd "$S5CMD_VERSION" "$ARCH" checksum)" \
  's5cmd version'

HELMFILE_VERSION="$(package_version cloud helmfile 1.7.1)"
install_github_archive helmfile \
  "$(package_release_field cloud helmfile "$HELMFILE_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud helmfile "$HELMFILE_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud helmfile "$HELMFILE_VERSION" "$ARCH" asset)" helmfile \
  "$(package_release_field cloud helmfile "$HELMFILE_VERSION" "$ARCH" checksum)" \
  'helmfile --version'

KUBECTX_VERSION="$(package_version cloud kubectx 0.11.0)"
install_github_archive kubectx \
  "$(package_release_field cloud kubectx "$KUBECTX_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud kubectx "$KUBECTX_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud kubectx "$KUBECTX_VERSION" "$ARCH" asset)" kubectx \
  "$(package_release_field cloud kubectx "$KUBECTX_VERSION" "$ARCH" checksum)" \
  'kubectx --version'

KUBENS_VERSION="$(package_version cloud kubens 0.11.0)"
install_github_archive kubens \
  "$(package_release_field cloud kubens "$KUBENS_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud kubens "$KUBENS_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud kubens "$KUBENS_VERSION" "$ARCH" asset)" kubens \
  "$(package_release_field cloud kubens "$KUBENS_VERSION" "$ARCH" checksum)" \
  'kubens --version'

KUBECOLOR_VERSION="$(package_version cloud kubecolor 0.6.0)"
install_github_archive kubecolor \
  "$(package_release_field cloud kubecolor "$KUBECOLOR_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud kubecolor "$KUBECOLOR_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud kubecolor "$KUBECOLOR_VERSION" "$ARCH" asset)" kubecolor \
  "$(package_release_field cloud kubecolor "$KUBECOLOR_VERSION" "$ARCH" checksum)" \
  'kubecolor --kubecolor-version'

RADAR_SHA="$(package_metadata cloud radar "sha256_$ARCH")"
RADAR_VERSION="$(package_version cloud radar 1.12.2)"
install_github_archive kubectl-radar \
  "$(package_release_field cloud radar "$RADAR_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud radar "$RADAR_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud radar "$RADAR_VERSION" "$ARCH" asset)" kubectl-radar \
  "sha256:$RADAR_SHA" 'kubectl-radar --version'
managed_link "$DOTFILES_BIN_DIR/kubectl-radar" "$DOTFILES_BIN_DIR/radar" radar "$RADAR_VERSION"

STERN_VERSION="$(package_version cloud stern 1.34.0)"
install_github_archive stern \
  "$(package_release_field cloud stern "$STERN_VERSION" "$ARCH" repo)" \
  "$(package_release_field cloud stern "$STERN_VERSION" "$ARCH" tag)" \
  "$(package_release_field cloud stern "$STERN_VERSION" "$ARCH" asset)" stern \
  "$(package_release_field cloud stern "$STERN_VERSION" "$ARCH" checksum)" \
  'stern --version'

OMP_VERSION="$(package_version ai_tools omp 18.0.5)"
install_github_binary omp \
  "$(package_release_field ai_tools omp "$OMP_VERSION" "$ARCH" repo)" \
  "$(package_release_field ai_tools omp "$OMP_VERSION" "$ARCH" tag)" \
  "$(package_release_field ai_tools omp "$OMP_VERSION" "$ARCH" asset)" omp \
  "sha256:$OMP_SHA" 'omp --version'

BUN_VERSION="$(package_version ai_tools bun 1.4.0)"
BUN_ARCH="$(package_release_field ai_tools bun "$BUN_VERSION" "$ARCH" arch)"
install_github_archive bun \
  "$(package_release_field ai_tools bun "$BUN_VERSION" "$ARCH" repo)" \
  "$(package_release_field ai_tools bun "$BUN_VERSION" "$ARCH" tag)" \
  "$(package_release_field ai_tools bun "$BUN_VERSION" "$ARCH" asset)" \
  "bun-linux-$BUN_ARCH/bun" \
  "sha256:$(package_metadata ai_tools bun "sha256_$ARCH")" 'bun --version'

"$DOTFILES_SOURCE_DIR/scripts/install-agent-addons.sh" ponytail --agent all
"$DOTFILES_SOURCE_DIR/scripts/install-agent-addons.sh" caveman --agent all
PONYTAIL_CAVEMAN_VERSION="$(package_version ai_tools ponytail_caveman 0.3.4)"
skill_digest="$(managed_target_digest "$HOME/.agents/skills")"
"$DOTFILES_SOURCE_DIR/scripts/install-agent-addons.sh" omp-ponytail-caveman --agent omp
[[ "$(managed_target_digest "$HOME/.agents/skills")" == "$skill_digest" ]]
[[ "$(jq -r .version "$HOME/.omp/plugins/node_modules/omp-ponytail-caveman/package.json")" == "$PONYTAIL_CAVEMAN_VERSION" ]]
omp plugin list | grep -Fq "omp-ponytail-caveman@$PONYTAIL_CAVEMAN_VERSION"

RTK_VERSION="$(package_version ai_tools rtk 0.45.0)"
install_github_archive rtk \
  "$(package_release_field ai_tools rtk "$RTK_VERSION" "$ARCH" repo)" \
  "$(package_release_field ai_tools rtk "$RTK_VERSION" "$ARCH" tag)" \
  "$(package_release_field ai_tools rtk "$RTK_VERSION" "$ARCH" asset)" rtk \
  "sha256:$RTK_SHA" 'rtk --version'

AST_GREP_VERSION="$(package_version core ast_grep 0.45.0)"
install_github_archive ast-grep \
  "$(package_release_field core ast_grep "$AST_GREP_VERSION" "$ARCH" repo)" \
  "$(package_release_field core ast_grep "$AST_GREP_VERSION" "$ARCH" tag)" \
  "$(package_release_field core ast_grep "$AST_GREP_VERSION" "$ARCH" asset)" ast-grep \
  "sha256:$(package_metadata core ast_grep "sha256_$ARCH")" \
  'ast-grep --version'

GITLEAKS_VERSION="$(package_version core gitleaks 8.30.1)"
install_github_archive gitleaks \
  "$(package_release_field core gitleaks "$GITLEAKS_VERSION" "$ARCH" repo)" \
  "$(package_release_field core gitleaks "$GITLEAKS_VERSION" "$ARCH" tag)" \
  "$(package_release_field core gitleaks "$GITLEAKS_VERSION" "$ARCH" asset)" gitleaks \
  "sha256:$(package_metadata core gitleaks "sha256_$ARCH")" \
  'gitleaks version'

for binary in \
  eza lazygit lazydocker sops tldr starship curlie helmfile kubectx kubens stern \
  kubectl-radar omp bun rtk ast-grep gitleaks; do
  "$DOTFILES_BIN_DIR/$binary" --version >/dev/null
done
s5cmd version >/dev/null
kubecolor --kubecolor-version >/dev/null
"$DOTFILES_BIN_DIR/radar" --version >/dev/null

[[ "$(wc -l <"$DOTFILES_STATE_DIR/installed.tsv")" -ge 20 ]]

# Validate real upstream desktop-entry parsing and managed theme convergence.
DOTFILES_WSL=false bash "$DOTFILES_DIR/scripts/install-kitty.sh"
DOTFILES_WSL=false bash "$DOTFILES_DIR/.chezmoiscripts/run_once_13-apply-catppuccin-theme.sh.tmpl"
for target in \
  "$HOME/.local/share/applications/kitty.desktop" \
  "$HOME/.config/btop/themes/catppuccin_mocha.theme" \
  "$HOME/.config/lazygit/config.yml"; do
  target_is_owned "$target"
done
[[ ! -e "$HOME/.config/kitty/themes/catppuccin_mocha.conf" ]]
asset_receipts="$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")"
DOTFILES_WSL=false bash "$DOTFILES_DIR/scripts/install-kitty.sh"
DOTFILES_WSL=false bash "$DOTFILES_DIR/.chezmoiscripts/run_once_13-apply-catppuccin-theme.sh.tmpl"
[[ "$(managed_target_digest "$DOTFILES_STATE_DIR/installed.tsv")" == "$asset_receipts" ]]

printf 'GitHub release tool smoke passed\n'
