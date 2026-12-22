#!/usr/bin/env bash
# Check both Linux runtime targets even when CI runs on only one architecture.
set -euo pipefail
root="${1:-/dotfiles}"
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT
export HOME="$temporary" DOTFILES_SOURCE_DIR="$root"
# shellcheck source=scripts/lib.sh
source "$root/scripts/lib.sh"

uv_version="$(package_version languages uv)"
python_version="$(package_version languages python)"
host="$(get_arch)"
asset="$(package_release_field languages uv "$uv_version" "$host" asset)"
url="$(package_release_field languages uv "$uv_version" "$host" url)"
checksum="$(package_release_field languages uv "$uv_version" "$host" checksum)"
download_verified "$url" "$temporary/uv.tar.gz" "$checksum" "$asset"
tar -xzf "$temporary/uv.tar.gz" -C "$temporary" "${asset%.tar.gz}/uv"
uv="$temporary/${asset%.tar.gz}/uv"
[[ "$("$uv" --version)" == "uv $uv_version"* ]]
"$uv" python list --all-platforms --all-arches --all-versions --only-downloads "$python_version" >"$temporary/catalog"
for arch in x86_64 aarch64; do
  grep -Fq "cpython-$python_version-linux-$arch-gnu " "$temporary/catalog" || {
    printf 'uv %s lacks CPython %s for Linux %s glibc\n' "$uv_version" "$python_version" "$arch" >&2
    exit 1
  }
done
printf 'Pinned uv can fetch the pinned Python for both architectures\n'

go_version="$(package_version languages go)"
download "$(package_metadata languages go checksum_template)" "$temporary/index.json"
for arch in amd64 arm64; do
  asset="go${go_version}.linux-${arch}.tar.gz"
  digest="$(go_checksum_from_index "$temporary/index.json" "$asset")"
  download_verified "https://go.dev/dl/$asset" "$temporary/$asset" "sha256:$digest" "$asset"
  tar -xOzf "$temporary/$asset" go/VERSION >"$temporary/version"
  grep -Fxq "go$go_version" "$temporary/version"
done
printf 'Both Linux Go archives match the release index and pinned version\n'
