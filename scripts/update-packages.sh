#!/usr/bin/env bash
# Audit upstream versions and integrity, then apply explicitly accepted updates.

set -euo pipefail

DOTFILES_SOURCE_DIR="${DOTFILES_SOURCE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PACKAGES_FILE="${DOTFILES_PACKAGES_FILE:-$DOTFILES_SOURCE_DIR/packages.yaml}"
META_FILE="${DOTFILES_META_FILE:-$DOTFILES_SOURCE_DIR/packages.meta.yaml}"
EXTERNALS_FILE="${DOTFILES_EXTERNALS_FILE:-$DOTFILES_SOURCE_DIR/.chezmoiexternal.yaml}"
REPORT="${DOTFILES_UPDATE_REPORT:-$DOTFILES_SOURCE_DIR/.version-update-report}"
MODE=check
APPLY_ALL=false
INCLUDE_MUTABLE_SCRIPTS=false
FAIL_ON_UPDATES=false
REPORT_EXPLICIT=false
TARGETS=()

usage() {
  cat <<'EOF'
Usage:
  scripts/update-packages.sh --check [--report PATH]
  scripts/update-packages.sh --apply-all [--include-mutable-scripts] [--report PATH]
  scripts/update-packages.sh --apply SECTION.TOOL[@VERSION] [...] [--report PATH]

Options:
  --check                     Report available updates without changing files (default).
  --apply-all                 Apply every non-mutable fully verified update in the report.
  --include-mutable-scripts   Include mutable vendor install scripts when using --apply-all.
  --apply TOOL...             Apply named updates; @VERSION pins the reviewed candidate.
  --report PATH               Write the Markdown report to PATH.
  --fail-on-updates           Return exit status 3 when check mode finds updates.
  -h, --help                  Show this help.

All apply modes update packages.yaml, pinned checksums in packages.meta.yaml,
packages.lock, README.md, and docs/tool-inventory.md as one reviewed change set.
EOF
}

die() {
  printf 'update-packages: %s\n' "$*" >&2
  exit 2
}

while (($#)); do
  case "$1" in
    --check)
      MODE=check
      shift
      ;;
    --apply-all)
      MODE=apply
      APPLY_ALL=true
      shift
      ;;
    --include-mutable-scripts)
      INCLUDE_MUTABLE_SCRIPTS=true
      shift
      ;;
    --apply)
      MODE=apply
      APPLY_ALL=false
      shift
      while (($#)) && [[ "$1" != --* ]]; do
        TARGETS+=("$1")
        shift
      done
      ((${#TARGETS[@]} > 0)) || die "--apply requires at least one SECTION.TOOL"
      ;;
    --report)
      (($# >= 2)) || die "--report requires a path"
      REPORT="$2"
      REPORT_EXPLICIT=true
      shift 2
      ;;
    --fail-on-updates)
      FAIL_ON_UPDATES=true
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "unknown option or target: $1" ;;
  esac
done

[[ -f "$PACKAGES_FILE" ]] || die "missing package manifest: $PACKAGES_FILE"
[[ -f "$META_FILE" ]] || die "missing package metadata: $META_FILE"

export DOTFILES_PACKAGES_FILE="$PACKAGES_FILE"
export DOTFILES_PACKAGES_META_FILE="$META_FILE"
# shellcheck source=scripts/lib.sh
source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"

if [[ "$REPORT_EXPLICIT" == false && "$REPORT" == "$DOTFILES_SOURCE_DIR/.version-update-report" ]]; then
  REPORT="${DOTFILES_UPDATE_REPORT:-$DOTFILES_SOURCE_DIR/.version-update-report}"
fi
mkdir -p "$(dirname "$REPORT")"

WORK_DIR="$(mktemp -d)"
PLAN="$WORK_DIR/upgrade-plan.tsv"
WARNINGS="$WORK_DIR/warnings"
touch "$PLAN" "$WARNINGS"
trap 'rm -rf "$WORK_DIR"' EXIT

CURL_ARGS=(--proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 180 --retry 3 --retry-all-errors -fsSL)
AWS_CLI_FINGERPRINT="FB5DB77FD5C118B80511ADA8A6310ACC4672475C"
GITHUB_API_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [[ -z "$GITHUB_API_TOKEN" ]] && command -v gh >/dev/null 2>&1; then
  GITHUB_API_TOKEN="$(gh auth token 2>/dev/null || true)"
fi
if [[ -n "$GITHUB_API_TOKEN" ]]; then
  GITHUB_HEADERS=(-H "Authorization: Bearer $GITHUB_API_TOKEN")
else
  GITHUB_HEADERS=()
fi

metadata_value() {
  package_metadata "$1" "$2" "$3"
}

wanted() {
  local id="$1" target target_id
  [[ "$MODE" == check || "$APPLY_ALL" == true ]] && return 0
  for target in "${TARGETS[@]}"; do
    target_id="${target%@*}"
    [[ "$target_id" == "$id" ]] && return 0
  done
  return 1
}

requested_version() {
  local id="$1" target target_id
  for target in "${TARGETS[@]}"; do
    target_id="${target%@*}"
    if [[ "$target_id" == "$id" && "$target" == *@* ]]; then
      printf '%s\n' "${target#*@}"
      return 0
    fi
  done
  return 1
}

warn() {
  printf '%s\n' "$*" >>"$WARNINGS"
  log_warn "$*"
}

# Callers use conditionals, which suppress errexit inside these helpers.
github_release_json() {
  local repo="$1" tag="$2" cache safe_repo safe_tag
  safe_repo="${repo//\//_}"
  safe_tag="${tag//\//_}"
  cache="$WORK_DIR/release-${safe_repo}-${safe_tag}.json"
  if [[ ! -s "$cache" ]]; then
    curl "${CURL_ARGS[@]}" "${GITHUB_HEADERS[@]}" \
      "https://api.github.com/repos/$repo/releases/tags/$tag" >"$cache" || {
      rm -f "$cache"
      return 1
    }
  fi
  printf '%s\n' "$cache"
}

github_latest_version() {
  local repo="$1" template="${2:-}" tag prefix suffix
  [[ -n "$template" ]] || template='v{version}'
  tag="$(curl "${CURL_ARGS[@]}" "${GITHUB_HEADERS[@]}" \
    "https://api.github.com/repos/$repo/releases/latest" | jq -r .tag_name)" || return 1
  prefix="${template%%\{version\}*}"
  suffix="${template#*\{version\}}"
  [[ "$tag" == "$prefix"*"$suffix" ]] || return 1
  tag="${tag#"$prefix"}"
  [[ -z "$suffix" ]] || tag="${tag%"$suffix"}"
  [[ "$tag" =~ ^[0-9]+([.][0-9]+)+([+][0-9]+)?$ ]] || return 1
  printf '%s\n' "$tag"
}

npm_integrity() {
  local package="$1" version="$2" encoded
  encoded="${package//\//%2F}"
  curl "${CURL_ARGS[@]}" "https://registry.npmjs.org/$encoded/$version" |
    jq -er '
      if (.dist.integrity | type == "string" and length > 0) then .dist.integrity
      elif (.dist.shasum | type == "string" and test("^[a-fA-F0-9]{40}$")) then
        "sha1:" + .dist.shasum
      else error("Missing npm release integrity") end'
}

pypi_integrity() {
  local package="$1" version="$2" digest
  digest="$(curl "${CURL_ARGS[@]}" "https://pypi.org/pypi/$package/$version/json" |
    jq -er '[.urls[].digests.sha256] | select(length > 0) |
      if all(.[]; type == "string" and test("^[0-9a-fA-F]{64}$"))
      then sort | join("\n") else error("Missing PyPI SHA256") end' |
    sha256sum | awk '{print $1}')" || return 1
  printf 'pypi-set:%s\n' "$digest"
}

github_asset_spec() {
  /usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/dotfiles/metadata.py" \
    release-spec "$META_FILE" "$PACKAGES_FILE" "$1"
}

render_template() {
  local template="$1" version="$2" arch="$3"
  template="${template//\{version\}/$version}"
  template="${template//\{arch\}/$arch}"
  printf '%s\n' "$template"
}

github_asset_sha() {
  local repo="$1" tag="$2" asset="$3" json digest url tmp
  json="$(github_release_json "$repo" "$tag")" || return 1
  digest="$(jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .digest // empty' "$json")" || return 1
  if [[ "$digest" =~ ^sha256:[0-9a-fA-F]{64}$ ]]; then
    printf '%s\n' "${digest#sha256:}"
    return 0
  fi
  url="$(jq -r --arg asset "$asset" '.assets[] | select(.name == $asset) | .browser_download_url // empty' "$json")" || return 1
  [[ -n "$url" ]] || return 1
  tmp="$WORK_DIR/asset-$(sha256sum <<<"$repo/$tag/$asset" | awk '{print $1}')"
  if [[ ! -s "$tmp" ]]; then
    curl "${CURL_ARGS[@]}" "${GITHUB_HEADERS[@]}" -o "$tmp" "$url" || {
      rm -f "$tmp"
      return 1
    }
  fi
  sha256sum "$tmp" | awk '{print $1}'
}

github_checksums() {
  local id="$1" version="$2" spec repo tag_template asset_template amd_arch arm_arch tag amd_asset arm_asset
  local amd_sha arm_sha
  spec="$(github_asset_spec "$id")" || return 1
  IFS='|' read -r repo tag_template asset_template amd_arch arm_arch <<<"$spec"
  tag="$(render_template "$tag_template" "$version" '')"
  amd_asset="$(render_template "$asset_template" "$version" "$amd_arch")"
  arm_asset="$(render_template "$asset_template" "$version" "$arm_arch")"
  amd_sha="$(github_asset_sha "$repo" "$tag" "$amd_asset")" || return 1
  arm_sha="$(github_asset_sha "$repo" "$tag" "$arm_asset")" || return 1
  printf 'amd64:%s;arm64:%s\n' "$amd_sha" "$arm_sha"
}

pinned_metadata_checksums() {
  local section="$1" key="$2" sha amd arm
  sha="$(metadata_value "$section" "$key" sha256)"
  if [[ -n "$sha" ]]; then
    printf 'sha256:%s\n' "$sha"
    return 0
  fi
  amd="$(metadata_value "$section" "$key" sha256_amd64)"
  arm="$(metadata_value "$section" "$key" sha256_arm64)"
  [[ -n "$amd" && -n "$arm" ]] || return 1
  printf 'amd64:%s;arm64:%s\n' "$amd" "$arm"
}

external_archive_checksum() {
  local repo="$1" tag="$2" tmp
  tmp="$WORK_DIR/archive-$(sha256sum <<<"$repo/$tag" | awk '{print $1}')"
  if [[ ! -s "$tmp" ]]; then
    curl "${CURL_ARGS[@]}" "${GITHUB_HEADERS[@]}" \
      -o "$tmp" "https://codeload.github.com/$repo/tar.gz/refs/tags/$tag" || {
      rm -f "$tmp"
      return 1
    }
  fi
  sha256sum "$tmp" | awk '{print $1}'
}

aws_cli_verified_sha() (
  local version="$1" arch="$2" key_file gpg_home url archive sig fingerprint
  key_file="$DOTFILES_SOURCE_DIR/scripts/keys/aws-cli.asc"
  [[ -f "$key_file" ]] || return 1
  command -v gpg >/dev/null 2>&1 || return 1
  gpg_home="$(mktemp -d "$WORK_DIR/aws-gpg.XXXXXX")"
  trap 'rm -rf -- "$gpg_home"' EXIT
  chmod 700 "$gpg_home"
  gpg --batch --homedir "$gpg_home" --import "$key_file" >/dev/null 2>&1 || return 1
  fingerprint="$(gpg --batch --homedir "$gpg_home" --with-colons --fingerprint |
    awk -F: '$1 == "fpr" { print $10; exit }')"
  [[ "$fingerprint" == "$AWS_CLI_FINGERPRINT" ]] || return 1
  url="https://awscli.amazonaws.com/awscli-exe-linux-${arch}-${version}.zip"
  archive="$gpg_home/awscli.zip"
  sig="$gpg_home/awscli.zip.sig"
  curl "${CURL_ARGS[@]}" -o "$archive" "$url" || return 1
  curl "${CURL_ARGS[@]}" -o "$sig" "$url.sig" || return 1
  gpg --batch --homedir "$gpg_home" --verify "$sig" "$archive" >/dev/null 2>&1 || return 1
  sha256sum "$archive" | awk '{ print $1 }'
)

direct_checksum_supported() {
  case "$1" in
    languages.go | languages.node | languages.java | cloud.kubectl | cloud.helm | cloud.terraform | cloud.aws_cli) return 0 ;;
    *) return 1 ;;
  esac
}

direct_checksums() {
  local id="$1" version="$2" amd arm asset sums base
  case "$id" in
    languages.go)
      sums="$(curl "${CURL_ARGS[@]}" 'https://go.dev/dl/?mode=json&include=all')" || return 1
      amd="$(jq -r --arg asset "go${version}.linux-amd64.tar.gz" '[.[] | .files[] | select(.filename == $asset) | .sha256][0] // empty' <<<"$sums")" || return 1
      arm="$(jq -r --arg asset "go${version}.linux-arm64.tar.gz" '[.[] | .files[] | select(.filename == $asset) | .sha256][0] // empty' <<<"$sums")" || return 1
      ;;
    languages.node)
      sums="$(curl "${CURL_ARGS[@]}" "https://nodejs.org/dist/v${version}/SHASUMS256.txt")" || return 1
      amd="$(checksum_for_asset /dev/stdin "node-v${version}-linux-x64.tar.xz" <<<"$sums")" || return 1
      arm="$(checksum_for_asset /dev/stdin "node-v${version}-linux-arm64.tar.xz" <<<"$sums")" || return 1
      ;;
    languages.java)
      amd="$(curl "${CURL_ARGS[@]}" \
        "https://api.adoptium.net/v3/assets/feature_releases/${version%%.*}/ga?architecture=x64&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os=linux&vendor=eclipse" |
        jq -r --arg release "jdk-$version" \
          '[.[] | select(.release_name == $release)][0].binaries[0].package.checksum // empty')" || return 1
      arm="$(curl "${CURL_ARGS[@]}" \
        "https://api.adoptium.net/v3/assets/feature_releases/${version%%.*}/ga?architecture=aarch64&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os=linux&vendor=eclipse" |
        jq -r --arg release "jdk-$version" \
          '[.[] | select(.release_name == $release)][0].binaries[0].package.checksum // empty')" || return 1
      ;;
    cloud.kubectl)
      amd="$(curl "${CURL_ARGS[@]}" "https://dl.k8s.io/release/v${version}/bin/linux/amd64/kubectl.sha256")" || return 1
      arm="$(curl "${CURL_ARGS[@]}" "https://dl.k8s.io/release/v${version}/bin/linux/arm64/kubectl.sha256")" || return 1
      ;;
    cloud.helm)
      amd="$(curl "${CURL_ARGS[@]}" "https://get.helm.sh/helm-v${version}-linux-amd64.tar.gz.sha256sum" | awk '{print $1}')" || return 1
      arm="$(curl "${CURL_ARGS[@]}" "https://get.helm.sh/helm-v${version}-linux-arm64.tar.gz.sha256sum" | awk '{print $1}')" || return 1
      ;;
    cloud.terraform)
      base="https://releases.hashicorp.com/terraform/${version}"
      sums="$(curl "${CURL_ARGS[@]}" "$base/terraform_${version}_SHA256SUMS")" || return 1
      amd="$(checksum_for_asset /dev/stdin "terraform_${version}_linux_amd64.zip" <<<"$sums")" || return 1
      arm="$(checksum_for_asset /dev/stdin "terraform_${version}_linux_arm64.zip" <<<"$sums")" || return 1
      ;;
    cloud.aws_cli)
      amd="$(aws_cli_verified_sha "$version" x86_64)" || return 1
      arm="$(aws_cli_verified_sha "$version" aarch64)" || return 1
      ;;
    *) return 1 ;;
  esac
  [[ "$amd" =~ ^[0-9a-fA-F]{64}$ && "$arm" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
  printf 'amd64:%s;arm64:%s\n' "$amd" "$arm"
}

integrity_pair() {
  local id="$1" section="$2" key="$3" current="$4" latest="$5" integrity package old new
  integrity="$(metadata_value "$section" "$key" integrity)"
  if [[ "$id" == core.fzf ]]; then
    if old="$(external_archive_checksum junegunn/fzf "v$current")"; then
      old="sha256:$old"
    else
      old=unresolved
    fi
    if new="$(external_archive_checksum junegunn/fzf "v$latest")"; then
      new="sha256:$new"
    else
      new=unresolved
    fi
    printf '%s\t%s\n' "$old" "$new"
    return 0
  fi
  if [[ "$(metadata_value "$section" "$key" owner)" == agent-skill ]]; then
    old="$(pinned_metadata_checksums "$section" "$key")" || old=unresolved
    if new="$(external_archive_checksum "$(metadata_value "$section" "$key" repo)" "v$latest")"; then
      new="sha256:$new"
    else
      new=unresolved
    fi
    printf '%s\t%s\n' "$old" "$new"
    return 0
  fi
  case "$integrity" in
    pinned-sha256)
      old="$(pinned_metadata_checksums "$section" "$key")" || old=unresolved
      if github_asset_spec "$id" >/dev/null 2>&1; then
        new="$(github_checksums "$id" "$latest")" || new=unresolved
      elif [[ "$id" == languages.java || "$id" == cloud.aws_cli ]]; then
        new="$(direct_checksums "$id" "$latest")" || new=unresolved
      else
        new=manual-refresh-required
      fi
      ;;
    npm-registry)
      package="$(metadata_value "$section" "$key" package)"
      old="$(npm_integrity "$package" "$current")" || old=unresolved
      new="$(npm_integrity "$package" "$latest")" || new=unresolved
      ;;
    pypi)
      package="$(metadata_value "$section" "$key" package)"
      old="$(pypi_integrity "$package" "$current")" || old=unresolved
      new="$(pypi_integrity "$package" "$latest")" || new=unresolved
      ;;
    upstream-checksum)
      if github_asset_spec "$id" >/dev/null 2>&1; then
        old="$(github_checksums "$id" "$current")" || old=unresolved
        new="$(github_checksums "$id" "$latest")" || new=unresolved
      elif direct_checksum_supported "$id"; then
        old="$(direct_checksums "$id" "$current")" || old=unresolved
        new="$(direct_checksums "$id" "$latest")" || new=unresolved
      else
        old=upstream-managed
        new=upstream-managed
      fi
      ;;
    *)
      old="$integrity"
      new="$integrity"
      ;;
  esac
  printf '%s\t%s\n' "$old" "$new"
}

is_mutable_install_script() {
  [[ "$(metadata_value "$1" "$2" source)" == install_script ]]
}

add_candidate() {
  local section="$1" key="$2" latest="$3" old_integrity="${4:-}" new_integrity="${5:-}"
  local force="${6:-false}" id current integrity pair
  id="$section.$key"
  wanted "$id" || return 0
  current="$(package_version "$section" "$key")"
  latest="${latest#v}"
  [[ -n "$latest" && "$latest" != null ]] || {
    warn "Could not resolve latest version for $id"
    return 0
  }
  if [[ "$force" != true ]] && { version_equals "$current" "$latest" || version_ge "$current" "$latest"; }; then
    return 0
  fi
  if [[ "$force" == true && "$old_integrity" == "$new_integrity" ]]; then
    return 0
  fi
  integrity="$(metadata_value "$section" "$key" integrity)"
  if [[ -z "$old_integrity" || -z "$new_integrity" ]]; then
    pair="$(integrity_pair "$id" "$section" "$key" "$current" "$latest")"
    IFS=$'\t' read -r old_integrity new_integrity <<<"$pair"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$id" "$section" "$key" "$current" "$latest" "$integrity" \
    "$old_integrity -> $new_integrity" >>"$PLAN"
}

audit_github() {
  local section="$1" key="$2" repo="$3" latest template requested
  wanted "$section.$key" || return 0
  requested="$(requested_version "$section.$key" 2>/dev/null || true)"
  if [[ -n "$requested" ]]; then
    if ! latest="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/install-policy.py" candidate \
      --source "$DOTFILES_SOURCE_DIR" --tool "$section.$key" --version "$requested" 2>/dev/null)"; then
      warn "Could not resolve eligible release for $section.$key@$requested"
      return 0
    fi
  else
    template="$(metadata_value "$section" "$key" tag_template 'v{version}')"
    latest="$(github_latest_version "$repo" "$template" 2>/dev/null)" || latest=""
  fi
  add_candidate "$section" "$key" "$latest"
}

audit_registry() {
  local section="$1" key="$2" node="$3" latest requested
  local args=(candidate --source "$DOTFILES_SOURCE_DIR" --tool "$section.$key" --node "$node")
  wanted "$section.$key" || return 0
  requested="$(requested_version "$section.$key" 2>/dev/null || true)"
  [[ -z "$requested" ]] || args+=(--version "$requested")
  if ! latest="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/install-policy.py" "${args[@]}" 2>/dev/null)"; then
    warn "Could not resolve eligible release for $section.$key"
    return 0
  fi
  add_candidate "$section" "$key" "$latest"
}

audit_mutable_url() {
  local section="$1" key="$2" url="$3" id old_sha new_sha tmp requested
  id="$section.$key"
  wanted "$id" || return 0
  requested="$(requested_version "$id" 2>/dev/null || true)"
  if [[ -n "$requested" && "$requested" != standalone ]]; then
    warn "Mutable installer $id cannot be pinned to version $requested; omit @VERSION after reviewing script content"
    return 0
  fi
  old_sha="$(metadata_value "$section" "$key" sha256)"
  tmp="$WORK_DIR/content-$(sha256sum <<<"$url" | awk '{print $1}')"
  if ! curl "${CURL_ARGS[@]}" -o "$tmp" "$url"; then
    warn "Could not refresh mutable content checksum for $id"
    return 0
  fi
  new_sha="$(sha256sum "$tmp" | awk '{print $1}')"
  add_candidate "$section" "$key" "$(package_version "$section" "$key")" \
    "sha256:$old_sha" "sha256:$new_sha" true
}

load_fixture() {
  local id latest old_integrity new_integrity force section key accepted_version
  while IFS=$'\t' read -r id latest old_integrity new_integrity force; do
    [[ -n "$id" && "${id:0:1}" != '#' ]] || continue
    section="${id%%.*}"
    key="${id#*.}"
    [[ "$section" != "$key" ]] || die "invalid fixture tool id: $id"
    if accepted_version="$(requested_version "$id")"; then
      [[ "${accepted_version#v}" == "${latest#v}" ]] || continue
    fi
    add_candidate "$section" "$key" "$latest" "$old_integrity" "$new_integrity" "${force:-false}"
  done <"$DOTFILES_UPGRADE_FIXTURE"
}

run_live_audit() {
  local latest section key source reference node proposed_node requested targets="$WORK_DIR/audit-targets.tsv"
  local -a args=()
  node="$(package_version languages node)"
  PYTHONPATH="$DOTFILES_SOURCE_DIR/scripts${PYTHONPATH:+:$PYTHONPATH}" \
    /usr/bin/python3 -B - "$PACKAGES_FILE" "$META_FILE" "$DOTFILES_SOURCE_DIR/scripts/update-policy.json" >"$targets" <<'PYTARGETS'
import sys
from dotfiles.metadata import load_metadata, load_versions
from dotfiles.releases import upgrade_route, update_rules

versions = load_versions(sys.argv[1])
metadata = load_metadata(sys.argv[2])
rules = update_rules(sys.argv[3])
targets = []
for section, tools in versions.items():
    for key, pin in tools.items():
        ident = f"{section}.{key}"
        meta = metadata.get(section, {}).get(key, {})
        source, reference = upgrade_route(ident, pin, meta, rules.get(ident, "stable"))
        targets.append((section, key, source, reference))
# npm eligibility depends on the selected Node proposal, not YAML ordering.
for target in sorted(targets, key=lambda item: item[:2] != ("languages", "node")):
    print("\t".join(target))
PYTARGETS
  while IFS=$'\t' read -r section key source reference; do
    wanted "$section.$key" || continue
    case "$source" in
      github) audit_github "$section" "$key" "$reference" ;;
      npm | pypi) audit_registry "$section" "$key" "$node" ;;
      install_script) audit_mutable_url "$section" "$key" "$reference" ;;
      manual) warn "No automatic upgrade route for $section.$key; review its source manually" ;;
      candidate)
        requested="$(requested_version "$section.$key" 2>/dev/null || true)"
        args=(candidate --source "$DOTFILES_SOURCE_DIR" --tool "$section.$key")
        [[ -z "$requested" ]] || args+=(--version "$requested")
        if ! latest="$(/usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/install-policy.py" \
          "${args[@]}" 2>/dev/null)"; then
          warn "Could not resolve eligible release for $section.$key${requested:+@$requested}"
          continue
        fi
        add_candidate "$section" "$key" "$latest"
        if [[ "$section.$key" == languages.node ]]; then
          proposed_node="$(awk -F '\t' '$1 == "languages.node" { print $5; exit }' "$PLAN")"
          [[ -z "$proposed_node" ]] || node="$proposed_node"
        fi
        ;;
    esac
  done <"$targets"
}

if [[ -n "${DOTFILES_UPGRADE_FIXTURE:-}" ]]; then
  [[ -f "$DOTFILES_UPGRADE_FIXTURE" ]] || die "missing upgrade fixture: $DOTFILES_UPGRADE_FIXTURE"
  load_fixture
else
  run_live_audit
fi

format_integrity_delta() {
  local combined="$1" old new old_part new_part label
  old="${combined%% -> *}"
  new="${combined#* -> }"
  if [[ "$old" == *';'* && "$new" == *';'* ]]; then
    old_part="${old%%;*}"
    new_part="${new%%;*}"
    label="${old_part%%:*}"
    printf '<code>%s: %s -> %s</code><br>' "$label" "${old_part#*:}" "${new_part#*:}"
    old_part="${old#*;}"
    new_part="${new#*;}"
    label="${old_part%%:*}"
    printf '<code>%s: %s -> %s</code>' "$label" "${old_part#*:}" "${new_part#*:}"
  else
    printf '<code>%s -> %s</code>' "$old" "$new"
  fi
}

write_report() {
  local generated id section key current latest integrity delta count has_mutable=false
  generated="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  count="$(wc -l <"$PLAN")"
  {
    printf '# Dotfiles Upgrade Report\n\n'
    printf 'Generated: `%s`  \n' "$generated"
    printf 'Available updates: **%s**\n\n' "$count"
    if ((count > 0)); then
      while IFS=$'\t' read -r id section key current latest integrity delta; do
        if is_mutable_install_script "$section" "$key"; then
          printf '> **Installer review required for `%s`**. Fresh installs requiring these changed bytes will stop at verification. Inspect the upstream change before updating the pin.\n\n' "$id"
        fi
      done <"$PLAN"
      printf '| Tool | Version | Integrity | Checksum / integrity delta |\n'
      printf '| --- | --- | --- | --- |\n'
      while IFS=$'\t' read -r id section key current latest integrity delta; do
        printf '| `%s` | `%s` -> `%s` | `%s` | %s |\n' \
          "$id" "$current" "$latest" "$integrity" "$(format_integrity_delta "$delta")"
      done <"$PLAN"
      printf '\n## Accept Updates\n\n'
      printf 'Review this report, then run one of:\n\n'
      printf '```bash\n./scripts/update-packages.sh --apply-all\n'
      while IFS=$'\t' read -r id section key current latest integrity delta; do
        if is_mutable_install_script "$section" "$key"; then
          has_mutable=true
          printf './scripts/update-packages.sh --apply %s\n' "$id"
        else
          printf './scripts/update-packages.sh --apply %s@%s\n' "$id" "$latest"
        fi
      done <"$PLAN"
      printf '```\n\n'
      if [[ "$has_mutable" == true ]]; then
        printf 'Mutable vendor install scripts (`source: install_script`) are excluded from `--apply-all` by default; inspect upstream script changes and apply explicitly with `--apply SECTION.TOOL` or `--apply-all --include-mutable-scripts`.\n\n'
      fi
      printf 'Review the resulting diff, run Docker verification, then commit and push the accepted manifest changes.\n'
    elif [[ -s "$WARNINGS" ]]; then
      printf 'No updates were fully resolved. Review the warnings before treating the repository as current.\n'
    else
      printf 'All audited versions and checksums are current.\n'
    fi
    if [[ -s "$WARNINGS" ]]; then
      printf '\n## Warnings\n\n'
      while IFS= read -r warning; do
        printf -- '- %s\n' "$warning"
      done <"$WARNINGS"
    fi
  } >"$REPORT"
}

write_report
cat "$REPORT"

apply_plan() {
  local selected="$WORK_DIR/selected.tsv" target found backup
  local id section key current latest integrity delta
  : >"$selected"
  if [[ "$APPLY_ALL" == true ]]; then
    while IFS=$'\t' read -r id section key current latest integrity delta; do
      if [[ " -> $delta -> " == *" -> unresolved -> "* ||
        " -> $delta -> " == *" -> manual-refresh-required -> "* ]]; then
        warn "Skipping $id $current -> $latest: integrity metadata is unresolved; review and select only after verifying checksum"
        continue
      fi
      if [[ "$INCLUDE_MUTABLE_SCRIPTS" != true ]] && is_mutable_install_script "$section" "$key"; then
        warn "Skipping $id: mutable vendor install script requires manual review; inspect upstream script and run --apply $id or --apply-all --include-mutable-scripts"
        continue
      fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$id" "$section" "$key" "$current" "$latest" "$integrity" "$delta" >>"$selected"
    done <"$PLAN"
    write_report
  else
    for target in "${TARGETS[@]}"; do
      target="${target%@*}"
      found="$(awk -F '\t' -v target="$target" '$1 == target { print; exit }' "$PLAN")"
      [[ -n "$found" ]] || die "no available, fully resolved update for $target"
      printf '%s\n' "$found" >>"$selected"
    done
  fi
  [[ -s "$selected" ]] || {
    log_skip "No package updates to apply"
    return 0
  }
  if awk -F '\t' '$7 ~ /(^| -> )(unresolved|manual-refresh-required)($| -> )/ { found = 1 } END { exit !found }' \
    "$selected"; then
    die "selected updates contain unresolved checksums"
  fi

  backup="$WORK_DIR/backup"
  mkdir -p "$backup/docs" "$backup/scripts"
  cp "$PACKAGES_FILE" "$backup/packages.yaml"
  cp "$META_FILE" "$backup/packages.meta.yaml"
  cp "$EXTERNALS_FILE" "$backup/.chezmoiexternal.yaml"
  cp "$DOTFILES_SOURCE_DIR/packages.lock" "$backup/packages.lock"
  cp "$DOTFILES_SOURCE_DIR/docs/tool-inventory.md" "$backup/docs/tool-inventory.md"
  cp "$DOTFILES_SOURCE_DIR/README.md" "$backup/README.md"
  cp "$DOTFILES_SOURCE_DIR/scripts/install.sh" "$backup/scripts/install.sh"
  cp "$DOTFILES_SOURCE_DIR/scripts/install-chezmoi.sh" "$backup/scripts/install-chezmoi.sh"

  if ! /usr/bin/python3 "$DOTFILES_SOURCE_DIR/scripts/apply-package-plan.py" \
    "$PACKAGES_FILE" "$META_FILE" "$EXTERNALS_FILE" "$selected" \
    --install-script "$DOTFILES_SOURCE_DIR/scripts/install.sh" \
    --install-chezmoi-script "$DOTFILES_SOURCE_DIR/scripts/install-chezmoi.sh"; then
    cp "$backup/packages.yaml" "$PACKAGES_FILE"
    cp "$backup/packages.meta.yaml" "$META_FILE"
    cp "$backup/.chezmoiexternal.yaml" "$EXTERNALS_FILE"
    cp "$backup/scripts/install.sh" "$DOTFILES_SOURCE_DIR/scripts/install.sh"
    cp "$backup/scripts/install-chezmoi.sh" "$DOTFILES_SOURCE_DIR/scripts/install-chezmoi.sh"
    return 1
  fi

  if ! "$DOTFILES_SOURCE_DIR/scripts/generate-package-lock.sh" ||
    ! "$DOTFILES_SOURCE_DIR/scripts/generate-tool-inventory.sh"; then
    cp "$backup/packages.yaml" "$PACKAGES_FILE"
    cp "$backup/packages.meta.yaml" "$META_FILE"
    cp "$backup/.chezmoiexternal.yaml" "$EXTERNALS_FILE"
    cp "$backup/packages.lock" "$DOTFILES_SOURCE_DIR/packages.lock"
    cp "$backup/docs/tool-inventory.md" "$DOTFILES_SOURCE_DIR/docs/tool-inventory.md"
    cp "$backup/README.md" "$DOTFILES_SOURCE_DIR/README.md"
    cp "$backup/scripts/install.sh" "$DOTFILES_SOURCE_DIR/scripts/install.sh"
    cp "$backup/scripts/install-chezmoi.sh" "$DOTFILES_SOURCE_DIR/scripts/install-chezmoi.sh"
    return 1
  fi
  log_success "Applied $(wc -l <"$selected") verified package update(s)"
}

UPDATES="$(wc -l <"$PLAN")"
if [[ "$MODE" == apply ]]; then
  apply_plan
elif [[ "$FAIL_ON_UPDATES" == true && "$UPDATES" -gt 0 ]]; then
  exit 3
fi
