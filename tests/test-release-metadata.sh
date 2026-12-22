#!/usr/bin/env bash
# Repository, tag, asset, and architecture changes must travel together.
set -euo pipefail
DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
mkdir -p "$temporary/source" "$temporary/bin"
tar -C "$DOTFILES_DIR" --exclude-vcs --exclude-vcs-ignores \
  --exclude=artifacts --exclude=__pycache__ --exclude=.ruff_cache --exclude=.pytest_cache \
  --exclude=.codex --exclude=.antigravitycli --exclude=.e2e --exclude=graphify-out -cf - . |
  tar -C "$temporary/source" -xf -
export DOTFILES_SOURCE_DIR="$temporary/source"
/usr/bin/python3 - "$DOTFILES_SOURCE_DIR/packages.meta.yaml" <<'PY'
from pathlib import Path
import sys
import yaml
path = Path(sys.argv[1])
data = yaml.safe_load(path.read_text())
data['core']['github_cli'].update({
    'repo': 'example/review-fixture',
    'tag_template': 'release-{version}-stable',
    'asset_template': 'tool-{version}-{arch}.tar.gz',
    'arch_amd64': 'x64',
    'arch_arm64': 'a64',
})
data['ai_tools']['codex_cli']['url'] = 'https://example.invalid/reviewed-codex.sh'
data['core']['starship']['arch_arm64'] = 'reviewed-arm-target'
data['ai_tools']['antigravity_cli']['url'] = 'https://example.invalid/reviewed-agy.sh'
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY
cat >"$temporary/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"
printf '%s\n' "$url" >>"$MOCK_REQUESTS"
case "$url" in
  https://api.github.com/repos/example/review-fixture/releases/latest)
    printf '{"tag_name":"release-3.0.0-stable"}\n'
    ;;
  'https://api.github.com/repos/example/review-fixture/releases?per_page=100&page=1')
    printf '[{"tag_name":"release-3.0.0-stable"},{"tag_name":"release-2.999.0-stable"},{"tag_name":"release-2.999.1-stable","prerelease":true},{"tag_name":"v2.999.2"}]\n'
    ;;
  https://api.github.com/repos/example/review-fixture/releases/tags/release-2.999.0-stable)
    printf '{"assets":[{"name":"tool-2.999.0-x64.tar.gz","digest":"sha256:%064d"},{"name":"tool-2.999.0-a64.tar.gz","digest":"sha256:%064d"}]}\n' 1 2
    ;;
  *) exit 22 ;;
esac
MOCK
chmod +x "$temporary/bin/curl"
export PATH="$temporary/bin:$PATH" GITHUB_TOKEN=fixture-token
export MOCK_REQUESTS="$temporary/requests"
"$DOTFILES_SOURCE_DIR/scripts/update-packages.sh" --apply core.github_cli \
  --report "$temporary/report.md" >"$temporary/output.log" 2>&1 || {
  cat "$temporary/output.log" >&2
  exit 1
}
grep -Fq '/releases/tags/release-2.999.0-stable' "$MOCK_REQUESTS"
grep -Fq 'example/review-fixture' "$MOCK_REQUESTS"
grep -Fq 'github_cli: "2.999.0"' "$DOTFILES_SOURCE_DIR/packages.yaml"
grep -Fq '0000000000000000000000000000000000000000000000000000000000000002' \
  "$DOTFILES_SOURCE_DIR/packages.meta.yaml"
printf 'One metadata edit controls release discovery and both architecture checksums\n'

# The installer must use the same architecture mapping as upgrade discovery.
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"
for ARCH in amd64 arm64; do
  expected="$(package_release_field core starship "$(package_version core starship)" "$ARCH" asset)"
  install_github_archive() {
    [[ "$4" == "$expected" && "$6" == *"/$expected.sha256" ]]
  }
  for script in .chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl tests/test-github-release-tools.sh; do
    source <(awk '/^STARSHIP_VERSION=/ { block=1 } block { print; if (/starship --version/) exit }' "$DOTFILES_DIR/$script")
  done
done
printf 'Starship install and updater share AMD64/ARM64 release metadata\n'

# The smoke check and section must use the same reviewed vendor URL and digest.
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"
export TMP_ROOT="$temporary"
download_verified() {
  printf '%s\n' "$1" >>"$temporary/vendor-urls"
  [[ "$3" =~ ^sha256:[0-9a-f]{64}$ ]]
  if [[ "$2" == */antigravity-install.sh ]]; then
    printf '%s\n' '[[ "$1" == --help ]] || exit 2' 'echo "usage --dir <path>"' >"$2"
  fi
}
source <(sed -n '/^verify_installer()/,$p' "$DOTFILES_DIR/tests/test-mutable-installers.sh")
grep -Fxq 'https://example.invalid/reviewed-codex.sh' "$temporary/vendor-urls"
grep -Fxq 'https://example.invalid/reviewed-agy.sh' "$temporary/vendor-urls"
for tool in codex_cli antigravity_cli; do
  grep -Fq "download_vendor_installer $tool " \
    "$DOTFILES_DIR/.chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl"
done
printf 'Vendor installation and live smoke share metadata URLs and pinned checksums\n'

# Assert amd64 and arm64 resolution across every GitHub-release tool (including fixed ARM64 tokens).
/usr/bin/python3 - "$DOTFILES_DIR" <<'PY'
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]) / "scripts"))
from dotfiles.metadata import load_repository, release_fields

root = Path(sys.argv[1])
versions, metadata = load_repository(root)
font = versions.get("fonts", {}).get("nerd_font", "FiraMono")
checked = []
for section, tools in metadata.items():
    for name, meta in tools.items():
        if not (meta.get("asset_template") or meta.get("asset_template_amd64")):
            continue
        version = versions[section][name]
        for arch in ("amd64", "arm64"):
            expected = release_fields(meta, version, arch, font=font)
            fields_to_check = ["repo", "tag", "arch", "asset", "url"]
            if meta.get("integrity") == "upstream-checksum":
                fields_to_check.append("checksum")
            for field in fields_to_check:
                cli = subprocess.run(
                    [
                        sys.executable,
                        str(root / "scripts/dotfiles/metadata.py"),
                        "release-field",
                        str(root / "packages.meta.yaml"),
                        section,
                        name,
                        version,
                        arch,
                        field,
                        "--packages",
                        str(root / "packages.yaml"),
                    ],
                    capture_output=True,
                    text=True,
                    check=True,
                )
                assert cli.stdout.strip() == expected[field], (section, name, arch, field, cli.stdout, expected)
            checked.append((f"{section}.{name}", arch, expected))

by_id = {(ident, arch): spec for ident, arch, spec in checked}
assert len({ident for ident, _ in by_id}) >= 20, len(by_id)
assert by_id[("core.lazygit", "arm64")]["asset"] == f"lazygit_{versions['core']['lazygit']}_linux_arm64.tar.gz"
assert by_id[("core.lazydocker", "arm64")]["asset"] == f"lazydocker_{versions['core']['lazydocker']}_Linux_arm64.tar.gz"
assert by_id[("cloud.kubectx", "arm64")]["asset"] == f"kubectx_v{versions['cloud']['kubectx']}_linux_arm64.tar.gz"
assert by_id[("cloud.kubens", "arm64")]["asset"] == f"kubens_v{versions['cloud']['kubens']}_linux_arm64.tar.gz"
assert by_id[("media.rmpc", "arm64")]["arch"] == "aarch64"
assert by_id[("media.rmpc", "arm64")]["asset"] == f"rmpc-v{versions['media']['rmpc']}-aarch64-unknown-linux-gnu.tar.gz"

# Exercise cached shell lookups across every release field on both architectures in one shell.
script = "\n".join(
    f'[[ "$(package_release_field {ident.split(".")[0]} {ident.split(".")[1]} "{versions[ident.split(".")[0]][ident.split(".")[1]]}" {arch} {field})" == "{spec[field]}" ]]'
    for (ident, arch), spec in sorted(by_id.items())
    for field in (("repo", "tag", "arch", "asset", "url", "checksum") if "checksum" in spec else ("repo", "tag", "arch", "asset", "url"))
)
res = subprocess.run(
    ["bash", "-euo", "pipefail", "-c", 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"\n' + script],
    env={**os.environ, "DOTFILES_SOURCE_DIR": str(root), "DOTFILES_VERSION_PLAN": ""},
    capture_output=True,
    text=True,
)
assert res.returncode == 0, res.stderr
PY
printf 'Multi-arch GitHub release metadata verified across all %s combinations\n' 'amd64/arm64'

# Mutated metadata tokens must flow through the section installers and smoke test on both arches.
/usr/bin/python3 - "$DOTFILES_SOURCE_DIR/packages.meta.yaml" <<'PY'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
sys.path.insert(0, str(path.parent / "scripts"))
from dotfiles.metadata import load_metadata  # noqa: E402

data = load_metadata(path)
for section, key in (
    ("bootstrap", "chezmoi"),
    ("core", "fzf"),
    ("core", "github_cli"),
    ("core", "lazygit"),
    ("core", "lazydocker"),
    ("core", "trippy"),
    ("languages", "uv"),
    ("history", "atuin"),
    ("editor", "neovim"),
    ("cloud", "kubectx"),
    ("cloud", "kubens"),
    ("cloud", "radar"),
    ("database", "usql"),
    ("terminal", "kitty"),
    ("system", "git_credential_manager"),
    ("ai_tools", "omp"),
    ("ai_tools", "bun"),
    ("ai_tools", "rtk"),
    ("media", "rmpc"),
):
    data[section][key]["arch_amd64"] = "custom-amd"
    data[section][key]["arch_arm64"] = "custom-arm"
path.write_text(yaml.safe_dump(data, sort_keys=False))
PY

export DOTFILES_SOURCE_DIR DOTFILES_PACKAGES_META_FILE="$DOTFILES_SOURCE_DIR/packages.meta.yaml"
export DOTFILES_VERSION_PLAN=""
for test_arch in amd64 arm64; do
  token="custom-amd"
  [[ "$test_arch" != arm64 ]] || token="custom-arm"
  (
    export HOME="$temporary/flow-$test_arch"
    export DOTFILES_STATE_DIR="$HOME/state" DOTFILES_BIN_DIR="$HOME/bin"
    mkdir -p "$HOME/.local/bin" "$HOME/.fzf/bin" "$HOME/.local/kitty.app" "$HOME/.omp/plugins/node_modules/omp-ponytail-caveman"
    printf '{"name":"omp-ponytail-caveman","version":"0.3.4"}\n' >"$HOME/.omp/plugins/node_modules/omp-ponytail-caveman/package.json"
    source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"
    ARCH="$test_arch"
    export ARCH
    get_arch() { printf '%s\n' "$test_arch"; }
    require_sudo() { :; }
    sudo() { :; }
    apt_update() { :; }
    apt_install() { :; }
    is_installed() { return 1; }
    is_wsl() { return 1; }
    is_native() { return 1; }
    runtime_is_current() { return 1; }
    check_runtime_candidate() { :; }
    observe_version() { return 1; }
    tldr() { :; }
    dpkg_package_installed() { return 0; }
    install_uv_tool() { :; }
    install_github_archive() { printf 'archive %s %s %s %s\n' "$1" "$4" "$5" "$6" >>"$HOME/calls"; }
    install_github_binary() { printf 'binary %s %s %s\n' "$1" "$4" "$6" >>"$HOME/calls"; }
    download_verified() { printf 'download %s %s\n' "$1" "$3" >>"$HOME/calls"; }
    tar() {
      local dest=""
      while (($#)); do
        case "$1" in
          -C)
            dest="$2"
            shift 2
            ;;
          *) shift ;;
        esac
      done
      if [[ -n "$dest" ]]; then
        mkdir -p "$dest/app/bin" "$dest/bin"
        touch "$dest/fzf" "$dest/rmpc"
      fi
    }
    unzip() { :; }
    fc-cache() { :; }
    bounded_probe() { printf '99.0.0\n'; }
    install_managed_binary() { printf 'bin %s %s %s\n' "$2" "$1" "$4" >>"$HOME/calls"; }
    install_managed_app() { printf 'app %s %s\n' "$3" "$5" >>"$HOME/calls"; }
    install_kitty_launcher() { :; }
    record_install() { :; }
    managed_link() { :; }
    managed_target_digest() { printf 'fixed\n'; }
    omp() { printf 'omp-ponytail-caveman@0.3.4\n'; }

    for spec in \
      ".chezmoiscripts/run_once_before_01-install-core-packages.sh.tmpl:ARCH=:print_summary" \
      ".chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl:# fzf source:apt_install fd-find" \
      ".chezmoiscripts/run_once_before_03-install-terminal-tools.sh.tmpl:LAZYGIT_VERSION=:TEALDEER_VERSION=" \
      ".chezmoiscripts/run_once_04b-install-history.sh.tmpl:ATUIN_VERSION=:log_info" \
      ".chezmoiscripts/run_once_05-install-containers-cloud.sh.tmpl:KUBECTX_VERSION=:KUBECOLOR_VERSION=" \
      ".chezmoiscripts/run_once_08-install-ai-tools.sh.tmpl:OMP_VERSION=:# RTK is installed" \
      ".chezmoiscripts/run_once_09-install-media-tools.sh.tmpl:RMPC_VERSION=:print_summary" \
      ".chezmoiscripts/run_once_10-install-fonts.sh.tmpl:  tmpdir=:  mkdir -p"; do
      IFS=':' read -r rel start end <<<"$spec"
      awk -v s="$start" -v e="$end" 'index($0,s)==1{b=1} b && index($0,e)==1{exit} b' \
        "$DOTFILES_DIR/$rel" >"$HOME/slice.sh"
      [[ -s "$HOME/slice.sh" ]]
      if [[ "$rel" == *10-install-fonts* ]]; then
        # shellcheck disable=SC2034
        FONT_NAME=FiraMono
        # shellcheck disable=SC2034
        FONT_VERSION=3.5.1
      fi
      source "$HOME/slice.sh"
      [[ "$rel" != *10-install-fonts* ]] || rm -rf "$tmpdir"
    done

    # Also exercise uv (04), python-installer.sh, neovim (07), gcm (12), install-kitty.sh, and install-chezmoi.sh.
    awk '/^  UV_REPO=/ {b=1} b && /^  rm -rf/ {exit} b' \
      "$DOTFILES_DIR/.chezmoiscripts/run_once_04-install-languages.sh.tmpl" >"$HOME/uv-slice.sh"
    [[ -s "$HOME/uv-slice.sh" ]]
    UV_VERSION="$(package_version languages uv)"
    source "$HOME/uv-slice.sh"
    rm -rf "$tmpdir"

    awk '/^  uv_arch=/ {b=1} b {print; if (/^  uv_command=/) exit}' \
      "$DOTFILES_DIR/scripts/python-installer.sh" >"$HOME/pyuv-slice.sh"
    [[ -s "$HOME/pyuv-slice.sh" ]]
    uv_temp="$(mktemp -d)"
    temporary="$uv_temp"
    # shellcheck disable=SC2034
    uv_version="$UV_VERSION"
    uv_command=""
    source "$HOME/pyuv-slice.sh"
    [[ "$uv_command" == "$uv_temp/uv-${token}-unknown-linux-gnu/uv" ]]
    rm -rf "$uv_temp"

    awk '/^  NVIM_REPO=/ {b=1} b {print; if (/^  install_managed_app/) exit}' \
      "$DOTFILES_DIR/.chezmoiscripts/run_once_07-install-neovim.sh.tmpl" >"$HOME/nvim-slice.sh"
    [[ -s "$HOME/nvim-slice.sh" ]]
    # shellcheck disable=SC2034
    NVIM_VERSION="$(package_version editor neovim)"
    # shellcheck disable=SC2034
    NVIM_HOST_ARCH="$test_arch"
    # shellcheck disable=SC2034
    NVIM_SHA="$(package_metadata editor neovim "sha256_$test_arch")"
    # shellcheck disable=SC2034
    NVIM_ROOT="$HOME/nvim-root"
    tmpdir="$(mktemp -d)"
    source "$HOME/nvim-slice.sh"
    rm -rf "$tmpdir"

    awk '/^  GCM_HOST_ARCH=/ {b=1} b && /^  download_verified/ {b=2} b {print} b==2 && /"\$asset"$/ {exit}' \
      "$DOTFILES_DIR/.chezmoiscripts/run_once_12-configure-system.sh.tmpl" >"$HOME/gcm-slice.sh"
    [[ -s "$HOME/gcm-slice.sh" ]]
    GCM_VERSION="$(package_version system git_credential_manager)"
    source "$HOME/gcm-slice.sh"
    rm -rf "$tmpdir"

    KITTY_VERSION="$(package_version terminal kitty)"
    VERSION="$KITTY_VERSION"
    # shellcheck disable=SC2034
    CHECKSUM="$(package_metadata terminal kitty "sha256_$test_arch")"
    # shellcheck disable=SC2034
    TARGET="$HOME/.local/kitty.app"
    # Truncate right after download_verified so we don't need real xz/binaries.
    awk '/^REPO=/ {b=1} b {print; if (/download_verified/) exit}' \
      "$DOTFILES_DIR/scripts/install-kitty.sh" >"$HOME/kitty-slice.sh"
    [[ -s "$HOME/kitty-slice.sh" ]]
    source "$HOME/kitty-slice.sh"
    rm -rf "$STAGING"

    awk '/^ARCH=/ {b=1} b {print; if (/download_verified/) exit}' \
      "$DOTFILES_DIR/scripts/install-chezmoi.sh" >"$HOME/chezmoi-slice.sh"
    [[ -s "$HOME/chezmoi-slice.sh" ]]
    VERSION="$(package_version bootstrap chezmoi)"
    source "$HOME/chezmoi-slice.sh"
    rm -rf "$tmpdir"

    mv "$HOME/calls" "$HOME/section-calls"
    for spec in \
      "tests/test-github-release-tools.sh:LAZYGIT_VERSION=:SOPS_VERSION=" \
      "tests/test-github-release-tools.sh:KUBECTX_VERSION=:KUBECOLOR_VERSION="; do
      IFS=':' read -r rel start end <<<"$spec"
      awk -v s="$start" -v e="$end" 'index($0,s)==1{b=1} b && index($0,e)==1{exit} b' \
        "$DOTFILES_DIR/$rel" >"$HOME/smoke-slice.sh"
      [[ -s "$HOME/smoke-slice.sh" ]]
      source "$HOME/smoke-slice.sh"
    done
    grep -Fq "lazygit_${LAZYGIT_VERSION}_linux_${token}.tar.gz" "$HOME/calls"
    grep -Fq "lazydocker_${LAZYDOCKER_VERSION}_Linux_${token}.tar.gz" "$HOME/calls"
    grep -Fq "kubectx_v${KUBECTX_VERSION}_linux_${token}.tar.gz" "$HOME/calls"
    grep -Fq "kubens_v${KUBENS_VERSION}_linux_${token}.tar.gz" "$HOME/calls"

    grep -Fq "tool-${GH_VERSION}-${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "gh_${GH_VERSION#v}_linux_${token}/bin/gh" "$HOME/section-calls"
    grep -Fq "lazygit_${LAZYGIT_VERSION}_linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "lazydocker_${LAZYDOCKER_VERSION}_Linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "archive atuin atuin-${token}-unknown-linux-gnu.tar.gz atuin-${token}-unknown-linux-gnu/atuin" "$HOME/section-calls"
    grep -Fq "kubectx_v${KUBECTX_VERSION}_linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "kubens_v${KUBENS_VERSION}_linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "omp-linux-${token}" "$HOME/section-calls"
    grep -Fq "archive bun bun-linux-${token}.zip bun-linux-${token}/bun" "$HOME/section-calls"
    grep -Fq "rtk-${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "rmpc-v${RMPC_VERSION}-${token}-unknown-linux-gnu.tar.gz" "$HOME/section-calls"
    grep -Fq "fzf-${FZF_VERSION}-linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "fzf_${FZF_VERSION}_checksums.txt" "$HOME/section-calls"
    grep -Fq "FiraMono.zip" "$HOME/section-calls"
    grep -Fq "SHA-256.txt" "$HOME/section-calls"
    grep -Fq "uv-${token}-unknown-linux-gnu.tar.gz" "$HOME/section-calls"
    grep -Fq "uv-${token}-unknown-linux-gnu/uv" "$HOME/section-calls"
    grep -Fq "nvim-linux-${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "gcm-linux-${token}-${GCM_VERSION}.deb" "$HOME/section-calls"
    grep -Fq "kitty-${KITTY_VERSION}-${token}.txz" "$HOME/section-calls"
    grep -Fq "chezmoi_${VERSION}_linux_${token}.tar.gz" "$HOME/section-calls"
    grep -Fq "chezmoi_${VERSION}_checksums.txt" "$HOME/section-calls"
  )
done
printf 'Section installers propagated mutated amd64/arm64 release metadata cleanly\n'
