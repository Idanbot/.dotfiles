#!/usr/bin/python3
"""Read-only installation preflight and per-run stable release resolution."""

import argparse
import concurrent.futures
import contextlib
import datetime
import functools
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

# Importing the shared probe must not dirty a writable source checkout.
sys.dont_write_bytecode = True
import catalog as software  # noqa: E402
from dotfiles import releases  # noqa: E402
from dotfiles.metadata import load_metadata, load_repository, load_versions  # noqa: E402
from dotfiles.platforms import ubuntu_label  # noqa: E402
from dotfiles.replacements import replacement_blocker  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
ROLLING = {"core.github_cli", "cloud.aws_cli", "cloud.gcloud", "cloud.helm",
           "cloud.terraform", "cloud.azure_cli", "cloud.cloudflared"}
AWS_FINGERPRINT = "FB5DB77FD5C118B80511ADA8A6310ACC4672475C"


version = releases.version
order = releases.order
stable = releases.stable
release_version = releases.release_version
node_engine_matches = releases.node_engine_matches


@functools.lru_cache(maxsize=256)
def fetch(url):
    args = ["curl", "--proto", "=https", "--tlsv1.2", "-fsSL",
            "--connect-timeout", "10", "--max-time", "30", "--retry", "2"]
    token = os.environ.get("GH_TOKEN", os.environ.get("GITHUB_TOKEN", ""))
    if url.startswith("https://api.github.com/") and token:
        args += ["-H", f"Authorization: Bearer {token}"]
    try:
        result = subprocess.run([*args, url], capture_output=True, timeout=100)
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError(f"Cannot resolve {url}; network request failed or timed out") from None
    if result.returncode:
        # Never echo headers, tokens, or arbitrary server output into logs.
        raise ValueError(f"Cannot resolve {url}; check network/API rate limits and retry")
    return result.stdout.decode("utf-8")


def get_json(url):
    return json.loads(fetch(url))


def github(repo, major=None, tag_template=None):
    base = f"https://api.github.com/repos/{repo}/releases"
    latest = get_json(base + "/latest")
    newest = release_version(latest, tag_template)
    if not newest:
        raise ValueError(f"No stable latest release for {repo}")
    if major is None or order(newest)[0] == major:
        return newest, latest
    # Search older maintained majors rather than accepting a breaking upgrade.
    for page in range(1, 11):
        releases = get_json(f"{base}?per_page=100&page={page}")
        candidates = [(release_version(item, tag_template), item) for item in releases]
        candidates = [(v, item) for v, item in candidates if v and order(v)[0] == major]
        if candidates:
            return max(candidates, key=lambda item: order(item[0]))
        if len(releases) < 100:
            break
    raise ValueError(f"No stable release found for {repo} major {major}; review the repository pin")


def upstream(entry, meta, major=None):
    ident = entry["id"]
    if ident == "cloud.aws_cli":
        if major is None:
            tags = get_json("https://api.github.com/repos/aws/aws-cli/tags?per_page=100")
            versions = [item["name"].removeprefix("v") for item in tags]
            return max((v for v in versions if stable(v)), key=order), {}
        versions = re.findall(r"^([0-9]+\.[0-9]+\.[0-9]+)\r?$", fetch(
            "https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst"), re.M)
        versions = [v for v in versions if major is None or order(v)[0] == major]
        if not versions:
            raise ValueError("AWS CLI stable major unavailable")
        return max(versions, key=order), {}
    if ident == "cloud.gcloud":
        latest = str(get_json("https://dl.google.com/dl/cloudsdk/channels/rapid/components-2.json")["version"])
        return latest, {}
    if ident == "cloud.kubectl":
        return fetch("https://dl.k8s.io/release/stable.txt").strip().removeprefix("v"), {}
    if ident in {"languages.go", "languages.node", "languages.python"}:
        versions = releases.release_versions(ident, meta, get_json)
        return max((v for v in versions if stable(v)), key=order), {}
    if ident in {"languages.rust", "languages.cargo"}:
        data = tomllib.loads(fetch("https://static.rust-lang.org/dist/channel-rust-stable.toml"))
        # Cargo's crate/package version is not the Rust toolchain/CLI version.
        return data["pkg"]["rust"]["version"].split()[0], {}
    if ident == "languages.java":
        feature = get_json("https://api.adoptium.net/v3/info/available_releases")["most_recent_feature_release"]
        data = get_json(f"https://api.adoptium.net/v3/assets/latest/{feature}/hotspot?architecture=x64&image_type=jdk&os=linux")
        numeric = data[0]["version"]
        core = ".".join(str(numeric[key]) for key in ("major", "minor", "security"))
        if numeric.get("patch"):
            core += "." + str(numeric["patch"])
        return core + "+" + str(numeric["build"]), {}
    if ident == "cloud.terraform":
        return github("hashicorp/terraform", major)
    if ident == "cloud.azure_cli":
        return github("Azure/azure-cli", major)
    if meta.get("source") in {"npm", "pypi", "uvx", "uv"}:
        versions = releases.release_versions(ident, meta, get_json)
        if not versions:
            raise ValueError(f"No installable stable release for {ident}")
        return max(versions, key=order), {}
    if meta.get("repo"):
        return github(meta["repo"], major, meta.get("tag_template"))
    if ident in releases.DISTRO_ADVISORIES:
        return github(releases.DISTRO_ADVISORIES[ident], major)
    raise ValueError("No stable upstream resolver; use the version audit report")


def checksum(text, asset):
    for line in text.splitlines():
        fields = line.split()
        if fields and re.fullmatch(r"[0-9a-fA-F]{64}", fields[0]):
            if len(fields) == 1 or fields[-1].lstrip("*") == asset:
                return fields[0].lower()
    raise ValueError(f"No SHA256 found for {asset}")


def github_release_by_tag(repo, requested, tag_template=None):
    template = tag_template or (
        "azure-cli-{version}" if repo == "Azure/azure-cli" else "v{version}"
    )
    tag = template.format(version=requested)
    release = get_json(f"https://api.github.com/repos/{repo}/releases/tags/{tag}")
    parsed = release_version(release, tag_template)
    if parsed != requested:
        raise ValueError("Requested version is not an eligible stable release")
    return parsed


def upgrade_candidate(ident, baseline, node, meta, requested=None):
    if requested is not None and not stable(requested):
        raise ValueError("Requested version is not an eligible stable release")
    policies = releases.update_rules(ROOT / "scripts/update-policy.json")
    rule = policies.get(ident, "stable")
    entry = {"id": ident, "requested": baseline}
    if ident == "languages.java":
        if requested is not None:
            feature = order(requested)[0]
            data = get_json(
                f"https://api.adoptium.net/v3/assets/feature_releases/{feature}/ga"
                "?architecture=x64&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os=linux&vendor=eclipse"
            )
        else:
            feature = order(baseline)[0]
            data = get_json(
                f"https://api.adoptium.net/v3/assets/latest/{feature}/hotspot"
                "?architecture=x64&image_type=jdk&os=linux"
            )
        candidates = [item["release_name"].removeprefix("jdk-") for item in data]
    elif ident == "cloud.kubectl":
        if requested is not None:
            candidates = []
            req_line = ".".join(str(part) for part in order(requested)[:2])
            for url in (
                f"https://dl.k8s.io/release/stable-{req_line}.txt",
                "https://dl.k8s.io/release/stable.txt",
            ):
                try:
                    candidates.append(fetch(url).strip().removeprefix("v"))
                except ValueError:
                    pass
                if requested in candidates:
                    break
            if requested not in candidates:
                try:
                    digest = fetch(
                        f"https://dl.k8s.io/release/v{requested}/bin/linux/amd64/kubectl.sha256"
                    ).strip()
                    if re.fullmatch(r"[0-9a-fA-F]{64}", digest):
                        candidates.append(requested)
                except ValueError:
                    pass
        elif rule == "minor":
            line = ".".join(str(part) for part in order(baseline)[:2])
            candidates = [
                fetch(f"https://dl.k8s.io/release/stable-{line}.txt").strip().removeprefix("v")
            ]
        else:
            candidates = [upstream(entry, meta)[0]]
    elif ident in {"languages.rust", "languages.cargo"} and requested is not None:
        candidates = []
        try:
            candidates.append(upstream(entry, meta)[0])
        except ValueError:
            pass
        if requested not in candidates:
            try:
                data = tomllib.loads(
                    fetch(f"https://static.rust-lang.org/dist/channel-rust-{requested}.toml")
                )
                candidates.append(data["pkg"]["rust"]["version"].split()[0])
            except (ValueError, KeyError, tomllib.TOMLDecodeError):
                pass
    elif ident == "cloud.aws_cli" and requested is not None:
        candidates = []
        try:
            tags = get_json("https://api.github.com/repos/aws/aws-cli/tags?per_page=100")
            candidates.extend(item["name"].removeprefix("v") for item in tags)
        except (ValueError, KeyError, TypeError):
            pass
        if requested not in candidates and order(requested)[0] == 2:
            try:
                candidates.extend(
                    re.findall(
                        r"^([0-9]+\.[0-9]+\.[0-9]+)\r?$",
                        fetch("https://raw.githubusercontent.com/aws/aws-cli/v2/CHANGELOG.rst"),
                        re.M,
                    )
                )
            except ValueError:
                pass
        if requested not in candidates:
            try:
                ref = get_json(f"https://api.github.com/repos/aws/aws-cli/git/ref/tags/{requested}")
                if isinstance(ref, dict) and ref.get("ref") == f"refs/tags/{requested}":
                    candidates.append(requested)
            except (ValueError, TypeError):
                pass
    else:
        candidates = releases.release_versions(ident, meta, get_json, node=node)
        if candidates is None:
            if requested is not None:
                repo = (
                    "hashicorp/terraform"
                    if ident == "cloud.terraform"
                    else "Azure/azure-cli"
                    if ident == "cloud.azure_cli"
                    else meta.get("repo")
                )
                candidates = (
                    [github_release_by_tag(repo, requested, meta.get("tag_template"))]
                    if repo
                    else [upstream(entry, meta)[0]]
                )
            else:
                candidates = [
                    upstream(entry, meta, major=order(baseline)[0])[0]
                    if rule == "major"
                    else upstream(entry, meta)[0]
                ]
    return releases.latest_compatible(candidates, baseline, rule, requested=requested)


def integrity(entry, release, arch):
    ident, target = entry["id"], entry["target"]
    if ident in {"core.github_cli", "cloud.cloudflared"}:
        asset = (f"gh_{target}_linux_{arch}.tar.gz" if ident == "core.github_cli"
                 else f"cloudflared-linux-{arch}.deb")
        item = next((item for item in release.get("assets", []) if item["name"] == asset), {})
        digest = item.get("digest") or ""
        if re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            return digest
        if ident == "core.github_cli":
            sums = fetch(f"https://github.com/cli/cli/releases/download/v{target}/gh_{target}_checksums.txt")
            return "sha256:" + checksum(sums, asset)
        raise ValueError(f"Missing release-asset SHA256 for {asset}; no unverified fallback")
    if ident == "cloud.helm":
        asset = f"helm-v{target}-linux-{arch}.tar.gz"
        return "sha256:" + checksum(fetch(f"https://get.helm.sh/{asset}.sha256sum"), asset)
    if ident == "cloud.terraform":
        asset = f"terraform_{target}_linux_{arch}.zip"
        url = f"https://releases.hashicorp.com/terraform/{target}/terraform_{target}_SHA256SUMS"
        return "sha256:" + checksum(fetch(url), asset)
    if ident == "cloud.aws_cli":
        return "aws-pgp:" + AWS_FINGERPRINT
    return "apt-signature"


def selected(root, sections):
    registry = json.loads((root / "scripts/sections.json").read_text())
    unknown = set(sections) - registry.keys()
    if unknown:
        raise ValueError("Unknown sections: " + ", ".join(sorted(unknown)))
    if not any(registry[section]["manifest"] for section in sections):
        return []
    entries = software.catalog()
    override = os.environ.get("DOTFILES_WSL", "auto")
    wsl = override in {"true", "1", "yes"} or (override == "auto" and (
        bool(os.environ.get("WSL_DISTRO_NAME")) or "microsoft" in platform.release().lower()))
    return [entry for entry in entries if not (wsl and (
        entry["id"].startswith("media.") or entry["id"] == "terminal.kitty")) and any(
        any(entry["id"] == prefix or entry["id"].startswith(prefix + ".")
            for prefix in registry[section]["manifest"])
        and entry["id"] not in registry[section].get("exclude", [])
        for section in sections) and entry["commands"]
        and (stable(entry["requested"]) or entry["id"] in ROLLING)]


def resolve(entry, meta, arch, reviewed_baseline=False):
    _, observed = software.probe(entry)
    entry = {**entry, "current": observed["version"] or "", "path": observed["path"],
             "probe": observed.get("probe", "unknown"),
             "target": entry["requested"], "policy": "same-major" if entry["id"] in ROLLING else "repo-minimum"}
    scheme = releases.release_scheme(entry["id"])
    entry["release_scheme"] = scheme
    if reviewed_baseline:
        entry["policy"] = "reviewed-baseline"
        entry["resolution_warning"] = "Discovery disabled explicitly; freshness unknown; using repository pin"
        if not stable(entry["requested"]):
            entry["error"] = "Reviewed-baseline mode requires an exact repository version for this tool"
        return entry
    try:
        latest, _ = upstream(entry, meta)
        if not stable(latest):
            raise ValueError("Upstream did not supply a stable numeric version")
        entry["latest"] = latest
        if entry["id"] in ROLLING:
            baseline = entry["requested"] if stable(entry["requested"]) else entry["current"] or latest
            boundary = None if scheme in {"vendor-sdk", "calendar"} else order(baseline)[0]
            target, release = upstream(entry, meta, boundary)
            if boundary is None:
                entry["policy"] = scheme
            # Never regress below the tested repository baseline.
            if stable(entry["requested"]) and order(target) < order(entry["requested"]):
                raise ValueError("Upstream latest is older than the repository baseline")
            entry["target"] = target
            entry["integrity"] = integrity(entry, release, arch)
    except (ValueError, KeyError, TypeError, AttributeError, subprocess.TimeoutExpired) as error:
        entry["target"] = entry["requested"]
        entry.pop("integrity", None)
        entry["resolution_warning"] = str(error)
        if entry["id"] in ROLLING and not (
                entry["current"] and stable(entry["requested"])
                and order(entry["current"]) >= order(entry["requested"])):
            entry["error"] = str(error)
    return entry


def ownership_status(path, state):
    """Use the installer's authoritative digest checks, never ledger presence alone."""
    ledger = state / "installed.tsv"
    recorded = ledger.is_file() and any(
        len(fields := line.split("\t")) >= 4 and fields[3] == path
        for line in ledger.read_text().splitlines())
    if not recorded:
        return "unowned"
    stamp = state / "ownership" / (hashlib.sha256(path.encode()).hexdigest() + ".sha256")
    if not stamp.is_file():
        return "legacy-no-stamp"
    try:
        result = subprocess.run(
            ["bash", "-c", 'source "$1/scripts/lib.sh"; target_is_owned "$2"',
             "ownership-check", str(ROOT), path], capture_output=True, timeout=30,
            env={**os.environ, "DOTFILES_SOURCE_DIR": str(ROOT), "DOTFILES_STATE_DIR": str(state)})
    except (OSError, subprocess.TimeoutExpired):
        return "modified-or-unverifiable"
    if result.returncode == 0:
        return "verified-dotfiles"
    return "modified-or-unverifiable"


def explicit_replacement(entry, check_package=True):
    if check_package:
        result = subprocess.run(["dpkg-query", "-S", str(Path(entry["path"]).resolve())],
                                capture_output=True, text=True, timeout=5)
        if result.returncode == 0:
            return "preserve distro package; use its package manager", "distro"
    blocker = replacement_blocker(Path(entry["path"]).name, entry.get("owner", "direct"), entry["id"])
    if blocker:
        return "skip; preserve unowned installation; " + blocker, "unsupported-replacement"
    return "back up and replace explicitly named executable; recheck before replacement", "explicit-replacement"


def planned_action(entry):
    if entry["id"] in {"languages.rust", "languages.cargo"}:
        if entry["current"] and stable(entry["target"]) and order(entry["current"]) >= order(entry["target"]):
            return "skip; preserve equal/newer version", "unchanged"
        command = "rustc" if entry["id"] == "languages.rust" else "cargo"
        try:
            check = subprocess.run(
                ["bash", "-c", 'source "$1/scripts/lib.sh"; rust_mutation_blocker "${@:2}"',
                 "rust-ownership-check", str(ROOT), entry["target"], entry["current"], command, entry["path"] or ""],
                capture_output=True, text=True, timeout=30)
            reason = check.stdout.strip() if check.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            reason = None
        if reason is None:
            reason = "Rust ownership could not be verified; manual Rust migration required"
        if reason:
            return "skip; preserve Rust/Cargo: " + reason, "unsupported-replacement"
        if not entry["path"]:
            return "install", "missing"
        return "update verified Rust toolchain and default; recheck before activation", "verified-dotfiles"
    if not entry["path"]:
        return "install", "missing"
    if not version(entry["current"]):
        names = {*entry.get("commands", []), Path(entry["path"]).name}
        replacements = set(os.environ.get("DOTFILES_REPLACE_BINARIES", "").split(","))
        if names & replacements:
            return explicit_replacement(entry)
        return "skip; preserve active executable with unknown version; explicit named replacement required", "unknown-version"
    if entry["current"] and stable(entry["target"]) and order(entry["current"]) >= order(entry["target"]):
        return "skip; preserve equal/newer version", "unchanged"
    if entry["id"] == "core.fzf":
        return "install/update user-local ~/.fzf; preserve distro binary", "side-by-side"
    if entry["id"] == "languages.python":
        return "install side-by-side using verified private uv if needed; keep system Python", "external"
    if entry["id"] == "languages.java":
        ready = subprocess.run(["bash", "-c", 'source "$1/scripts/lib.sh"; runtime_activation_ready java',
                                "activation-check", str(ROOT)], capture_output=True, timeout=30)
        if ready.returncode:
            return "skip; preserve activation pointer; manual Java migration required", "unsupported-replacement"
    state = Path(os.environ.get("DOTFILES_STATE_DIR", str(Path.home() / ".local/state/dotfiles")))
    ownership = ownership_status(entry["path"], state)
    if entry["id"] == "cloud.aws_cli" and ownership_status("/usr/local/aws-cli", state) == "verified-dotfiles":
        ownership = "verified-dotfiles"
    if ownership == "verified-dotfiles":
        return "update verified managed executable; recheck before replacement", ownership
    if ownership != "unowned":
        names = {*entry.get("commands", []), Path(entry["path"]).name}
        if names & set(os.environ.get("DOTFILES_REPLACE_BINARIES", "").split(",")):
            return explicit_replacement(entry)
        return "skip; preserve until explicit backed-up replacement is approved", ownership
    result = subprocess.run(["dpkg-query", "-S", str(Path(entry["path"]).resolve())],
                            capture_output=True, text=True, timeout=5)
    if entry["id"] in {"cloud.gcloud", "cloud.azure_cli"}:
        package = "google-cloud-cli" if entry["id"] == "cloud.gcloud" else "azure-cli"
        if result.returncode == 0 and package + ":" in result.stdout:
            return "update via signed APT repository", "apt"
    if result.returncode == 0:
        return "preserve distro package; repository version is advisory, not an APT target", "distro"
    names = {*entry.get("commands", []), Path(entry["path"]).name}
    if names & set(os.environ.get("DOTFILES_REPLACE_BINARIES", "").split(",")):
        return explicit_replacement(entry, check_package=False)
    return "skip; preserve unowned/modified executable", "unowned"


def version_label(entry):
    if entry["current"]:
        return entry["current"]
    return f"version unknown (probe: {entry.get('probe', 'unknown')})" if entry["path"] else "missing"


def decision_backend(ident, meta):
    owner = meta.get("owner")
    source = meta.get("source")
    if ident in {"system.git_credential_manager", "cloud.cloudflared"} or owner == "dpkg":
        return "dpkg"
    if ident in {"editor.neovim", "terminal.kitty"} or owner == "dotfiles-runtime":
        return "archive"
    if owner == "apt" or source in {"apt", "apt_repo"}:
        return "apt"
    if owner == "dotfiles-binary":
        return "binary"
    if owner in {"npm", "node-runtime"} or source == "npm":
        return "npm"
    if owner == "uv" or source in {"uv", "pypi"}:
        return "uv"
    if owner == "rustup" or source == "rustup":
        return "rustup"
    if owner == "ephemeral" or source == "uvx":
        return "uvx"
    if ident == "cloud.aws_cli" or owner == "vendor-installer":
        return "vendor"
    if owner == "chezmoi-external" or source == "external":
        return "external"
    return source or "unknown"


def backend_decision(entry, meta):
    action = entry["action"]
    if entry["ownership"] == "unchanged":
        operation = "noop"
    elif action.startswith(("skip", "preserve")):
        operation = "preserve"
    elif entry["ownership"] == "missing":
        operation = "install"
    else:
        operation = "update"
    return {"schema": 1, "operation": operation, "reason": action,
            "backend": decision_backend(entry["id"], meta),
            "target": entry["target"], "integrity": entry.get("integrity") or {
                key: value for key, value in meta.items() if key.startswith("sha256") or key == "integrity"},
            "evidence": {"ownership": entry["ownership"], "path": entry["path"], "version": entry["current"]}}


def _expected_decision_operation(entry):
    ownership = entry.get("ownership")
    action = str(entry.get("action", ""))
    if ownership == "unchanged":
        return "noop"
    if action.startswith(("skip", "preserve")):
        return "preserve"
    if ownership == "missing":
        return "install"
    return "update"


def validate_plan_decisions(plan):
    if not isinstance(plan, dict):
        raise ValueError("Version plan must be a JSON object")
    schema = plan.get("schema")
    if schema is not None and (isinstance(schema, bool) or schema != 1):
        raise ValueError(f"Unsupported version plan schema: {schema!r}")
    tools = plan.get("tools")
    if not isinstance(tools, dict):
        raise ValueError("Version plan tools must be a JSON object")
    validated = 0
    for ident, entry in tools.items():
        if not isinstance(entry, dict):
            raise ValueError(f"Tool entry for {ident} must be a JSON object")
        decision = entry.get("decision")
        if decision is None:
            if schema == 1:
                raise ValueError(f"{ident}: missing schema-1 decision")
            continue
        if not isinstance(decision, dict):
            raise ValueError(f"{ident}: decision must be a JSON object")
        if isinstance(decision.get("schema"), bool) or decision.get("schema") != 1:
            raise ValueError(f"{ident}: unsupported decision schema {decision.get('schema')!r}")
        operation = decision.get("operation")
        if operation not in {"install", "update", "preserve", "noop"}:
            raise ValueError(f"{ident}: invalid decision operation {operation!r}")
        if not isinstance(decision.get("backend"), str) or not decision["backend"]:
            raise ValueError(f"{ident}: missing decision backend")
        if decision.get("target") != entry.get("target"):
            raise ValueError(f"{ident}: decision target does not match entry target")
        if "action" in entry and decision.get("reason") != entry.get("action"):
            raise ValueError(f"{ident}: decision reason does not match entry action")
        if "integrity" not in decision:
            raise ValueError(f"{ident}: missing decision integrity reference")
        evidence = decision.get("evidence")
        if not isinstance(evidence, dict):
            raise ValueError(f"{ident}: missing decision evidence")
        if "ownership" in entry and evidence.get("ownership") != entry.get("ownership"):
            raise ValueError(f"{ident}: evidence ownership mismatch")
        if "path" in entry and evidence.get("path") != entry.get("path"):
            raise ValueError(f"{ident}: evidence path mismatch")
        if "current" in entry and evidence.get("version") != entry.get("current"):
            raise ValueError(f"{ident}: evidence version mismatch")
        if "ownership" in entry and "action" in entry and operation != _expected_decision_operation(entry):
            raise ValueError(f"{ident}: operation {operation!r} contradicts ownership/action")
        validated += 1
    return validated


def validate_resolved(plan):
    count = validate_plan_decisions(plan)
    if "sections" not in plan:
        return count  # Decision-only fixtures and pre-bootstrap legacy consumers.
    if plan.get("schema") != 1 or plan.get("source") != str(ROOT):
        raise ValueError("Version plan inputs changed")
    expected = {entry["id"]: entry for entry in selected(ROOT, plan["sections"])}
    if set(plan["tools"]) != set(expected):
        raise ValueError("Version plan tools differ from selected sections")
    metadata = load_metadata(ROOT / "packages.meta.yaml")
    for ident, entry in plan["tools"].items():
        group, key = ident.split(".")
        if (entry.get("id") != ident or entry.get("requested") != expected[ident]["requested"]
                or entry.get("commands") != expected[ident]["commands"] or not entry.get("target")):
            raise ValueError(f"{ident}: invalid version plan entry")
        if entry["decision"] != backend_decision(entry, metadata.get(group, {}).get(key, {})):
            raise ValueError(f"{ident}: decision differs from backend or integrity policy")
    return count


def read_resolved(path, run=None):
    if path.is_symlink() or not path.is_file() or path.parent.resolve() != path.parent.absolute():
        raise ValueError("Missing or redirected version plan")
    payload = path.read_bytes()
    if run is not None and run.get("versions_sha256") != hashlib.sha256(payload).hexdigest():
        raise ValueError("Resolved version plan does not match the run. Start a new installation run")
    return json.loads(payload)


def recommendations(root):
    """Global stable advisories, including versions outside automatic compatibility lines."""
    packages, metadata = load_repository(root)
    policies = releases.update_rules(root / "scripts/update-policy.json")
    node = str(packages["languages"]["node"])
    lines = ["## Latest Stable Recommendations", "",
             "Repository pins remain authoritative until reviewed and tested. The compatible column follows the configured upgrade policy; the latest-stable column can cross major versions.", "",
             "| Component | Repository pin | Latest compatible | Latest stable | Available update | Upgrade policy |",
             "|---|---|---|---|---|---|"]
    manifest_ids = {f"{group}.{key}" for group, tools in packages.items() for key in tools}
    entries = [entry for entry in software.catalog() if entry["id"] in manifest_ids]
    unavailable = (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.TimeoutExpired)
    def recommend(entry):
        ident = entry["id"]
        group, key = ident.split(".")
        baseline = entry["requested"]
        meta = metadata.get(group, {}).get(key, {})
        rule = policies.get(ident, "stable")
        route, _ = releases.upgrade_route(ident, baseline, meta, rule)
        if route in {"apt", "install_script", "selection", "manual"}:
            reason = {
                "apt": "Signed package repository; no upstream version pin",
                "install_script": "Vendor installer; grouped review verifies script content, not runtime version",
                "selection": "Font family selection; release tracked by fonts.nerd_font_version",
                "manual": "No automatic resolver; manual review required",
            }[route]
            return f"| {ident} | {baseline} | n/a | n/a | {reason} | {route} |"
        try:
            latest, _ = upstream(entry, meta)
            if not stable(latest):
                raise ValueError("Unstable upstream release")
        except unavailable:
            latest = "unknown"
        if route == "apt-advisory":
            return f"| {ident} | {baseline} | APT | {latest} | Upstream advisory only; signed APT controls installation | {route} |"
        try:
            compatible = upgrade_candidate(ident, baseline, node, meta)
        except unavailable:
            compatible = "unknown"

        def delta(target):
            if order(target) <= order(baseline):
                return ""
            if rule in {"vendor-sdk", "calendar"}:
                return f"{rule} release"
            if order(target)[0] != order(baseline)[0]:
                return "major"
            if order(target)[1] != order(baseline)[1]:
                return "minor"
            return "patch"

        compatible_note = delta(compatible)
        latest_note = delta(latest)
        status_parts = []
        if compatible_note:
            status_parts.append(f"within policy: {compatible_note}")
        if latest_note:
            if rule == "major" and order(latest)[0] != order(baseline)[0]:
                status_parts.append(f"newer major {order(latest)[0]} available")
            elif rule == "minor" and order(latest)[:2] != order(baseline)[:2]:
                status_parts.append("newer minor line available")
            elif compatible != "unknown" and order(latest) > order(compatible):
                status_parts.append(f"outside policy: {latest_note}")
        if "unknown" in {latest, compatible}:
            status_parts.append("manual upstream review needed")
        status = "; ".join(status_parts) or "pin current"
        return f"| {ident} | {baseline} | {compatible} | {latest} | {status} | {rule} |"
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        lines.extend(pool.map(recommend, entries))
    return "\n".join(lines) + "\n"


def runtime_fallback_paths(home=None):
    """Return the same fallback runtime directories appended by scripts/lib.sh."""
    base = Path(home) if home is not None else Path.home()
    npm_prefix = os.environ.get("DOTFILES_NPM_PREFIX") or str(base / ".local/share/npm")
    return [
        str(base / ".local/bin"),
        str(Path(npm_prefix) / "bin"),
        str(base / ".cargo/bin"),
        str(base / ".fzf/bin"),
        "/usr/local/go/bin",
    ]


@contextlib.contextmanager
def runtime_probe_path(home=None):
    """Temporarily append scripts/lib.sh fallback runtime directories to PATH."""
    previous = os.environ.get("PATH")
    parts = previous.split(os.pathsep) if previous else []
    for directory in runtime_fallback_paths(home):
        if directory not in parts:
            parts.append(directory)
    os.environ["PATH"] = os.pathsep.join(parts)
    try:
        yield os.environ["PATH"]
    finally:
        if previous is None:
            os.environ.pop("PATH", None)
        else:
            os.environ["PATH"] = previous


def host_checks(home, sections):
    checks = []
    if ubuntu_label(platform.freedesktop_os_release()) == "unsupported" and os.environ.get("DOTFILES_ALLOW_UNSUPPORTED") != "1":
        checks.append(("FAIL", "Supported host required: Ubuntu 24.04 or 26.04 native or WSL"))
    if platform.machine() not in {"x86_64", "aarch64", "arm64"}:
        checks.append(("FAIL", "Only amd64 and arm64 release assets are supported"))
    if not home.is_dir() or not os.access(home, os.W_OK | os.X_OK):
        checks.append(("FAIL", f"Home directory is not writable: {home}"))
    free = shutil.disk_usage(home).free
    if free < 200 * 1024 ** 2:
        checks.append(("FAIL", "Less than 200 MiB free in home; free space before installation"))
    elif free < 5 * 1024 ** 3:
        checks.append(("WARN", "Less than 5 GiB free in home; large profiles may need more space"))
    if os.geteuid() != 0 and not shutil.which("sudo"):
        checks.append(("FAIL", "sudo is required for selected installation sections"))
    if str(home / ".local/bin") not in os.environ.get("PATH", "").split(os.pathsep):
        checks.append(("WARN", "~/.local/bin is absent from PATH; restart the shell after installation"))
    if (Path("/var/lib/dpkg/updates").is_dir()
            and any(path.name.isdigit() for path in Path("/var/lib/dpkg/updates").iterdir())):
        checks.append(("FAIL", "Interrupted dpkg operation; review 'sudo dpkg --configure -a' before retrying"))
    audit = subprocess.run(["/usr/bin/dpkg", "--audit"], capture_output=True, text=True, timeout=10)
    if audit.returncode or audit.stdout.strip():
        checks.append(("FAIL", "dpkg reports incomplete package configuration; review 'sudo dpkg --audit' before retrying"))
    if "languages" in sections and any(os.environ.get(key) for key in ("VIRTUAL_ENV", "CONDA_PREFIX")):
        checks.append(("WARN", "Active virtual environment detected; project environments will not be changed"))
    return checks


def atomic_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.is_symlink() or path.parent.resolve() != path.parent.absolute():
        raise ValueError("Refusing redirected version-plan path")
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            payload = (json.dumps(data, indent=2) + "\n").encode()
            stream.write(payload)
        os.replace(temporary, path)
        return hashlib.sha256(payload).hexdigest()
    finally:
        Path(temporary).unlink(missing_ok=True)


def redact(message):
    # Match scripts/lib/redact.sh for the event and manager logs.
    message = re.sub(r"\x1b\[[0-9;]*[a-zA-Z]", "", message)
    return re.sub(
        r"""(?i)((?:token|password|secret|api[_-]?key)["']?\s*[=:]\s*|"""
        r"""authorization["']?\s*[=:]\s*["']?(?:(?:bearer|basic)\s+)?|bearer\s+)"""
        r"""(?:"[^"]*"|'[^']*'|\S+)""", r"\1[REDACTED]", message)


def say(level, message, section="preflight", quiet=False):
    message = redact(message)
    color = os.environ.get("DOTFILES_COLOR_ACTIVE") == "true" or (
        sys.stdout.isatty() and os.environ.get("TERM") != "dumb")
    color = color and not os.environ.get("NO_COLOR") and os.environ.get("DOTFILES_COLOR") != "never"
    codes = {"HIGH": "31", "FAIL": "31", "WARN": "33", "LOW": "33", "INFO": "36"}
    label = f"[{level}]"
    if color:
        label = f"\033[{codes[level]}m{label}\033[0m"
    if quiet and os.environ.get("DOTFILES_MANAGER_LOG") and os.environ.get("DOTFILES_VERBOSE") != "1":
        with open(os.environ["DOTFILES_MANAGER_LOG"], "a") as stream:
            stream.write(f"[{level}] {message}\n")
    else:
        print(f"{label} {message}", flush=True)
    event_log = os.environ.get("DOTFILES_EVENT_LOG")
    if event_log:
        event = {"time": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                 "run_id": os.environ.get("DOTFILES_RUN_ID", "unknown"),
                 "section": section, "level": level.lower(), "message": message}
        with open(event_log, "a") as stream:
            stream.write(json.dumps({key: redact(value) for key, value in event.items()}) + "\n")


def report(entries):
    warnings = []
    entries = list(entries)
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        observations = list(pool.map(software.probe, entries))
    for entry, (_, observed) in zip(entries, observations):
        current, latest = observed.get("managed_version") or observed["version"] or "", entry.get("latest", "")
        if observed.get("managed_version"):
            say("INFO", f"{entry['id']}: {observed['managed_source']} {current}; active PATH version {observed['version'] or 'unknown'}", section="update-report")
        if entry.get("resolution_warning"):
            warnings.append(("WARN", f"{entry['id']}: freshness unknown; {entry['resolution_warning']}"))
        elif not current:
            warnings.append(("WARN", f"{entry['id']}: installed version unavailable; latest stable {latest or 'unknown'}"))
        elif latest and order(current) < order(latest):
            vendor_train = releases.release_scheme(entry["id"]) in {"vendor-sdk", "calendar"}
            severity = "HIGH" if order(latest)[0] > order(current)[0] and not vendor_train else "LOW"
            note = "vendor release update; review current update policy" if vendor_train else (
                "new major; review before upgrading" if severity == "HIGH" else "minor/patch update available")
            warnings.append((severity, f"{entry['id']}: installed {current}; latest stable {latest} "
                             f"({note}); "
                             f"policy {entry['policy']}, run target {entry['target']}"))
    for level, message in warnings:
        say(level, message, section="update-report", quiet=level == "LOW")
    deferred = sum(bool(entry.get("current")) and stable(entry.get("target", ""))
                   and order(entry["current"]) < order(entry["target"])
                   and str(entry.get("action", "")).startswith("skip") for entry in entries)
    if deferred:
        say("INFO", f"{deferred} preflight targets required preservation/migration review; no automatic ownership adoption or blanket replacement is permitted", section="update-report")
    if warnings:
        summary_level = "LOW" if any(level == "LOW" for level, _ in warnings) else "INFO"
        say(summary_level, f"Freshness advisories: {sum(level == 'HIGH' for level, _ in warnings)} high, {sum(level == 'LOW' for level, _ in warnings)} low, {sum(level == 'WARN' for level, _ in warnings)} unknown; details retained in text/event logs", section="update-report")
    if not warnings:
        say("INFO", "Checked update targets are current; active PATH and managed requests are reported separately", section="update-report")
    return [{"severity": level.lower(), "message": redact(message)} for level, message in warnings]


def main():
    global ROOT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["preflight", "report", "get", "decision", "recommendations", "candidate", "validate-plan"], nargs="?", default="preflight")
    parser.add_argument("--source", type=Path, default=ROOT)
    parser.add_argument("--sections", default="core,languages,cloud,ai")
    parser.add_argument("--plan", type=Path)
    parser.add_argument("--run-plan", type=Path)
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--reviewed-baseline", action="store_true")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--tool")
    parser.add_argument("--field", default="target")
    parser.add_argument("--active-path", default="")
    parser.add_argument("--target", default="")
    parser.add_argument("--baseline")
    parser.add_argument("--node", help="effective Node version for candidate eligibility")
    parser.add_argument("--version", help="explicit candidate, still subject to release eligibility")
    args = parser.parse_args()
    ROOT = args.source.resolve()
    software.ROOT = ROOT
    run = None
    if args.run_plan:
        if args.run_plan.is_symlink():
            raise ValueError("Redirected run plan")
        run = json.loads(args.run_plan.read_text())
        if run.get("schema") != 2 or run.get("source") != str(ROOT):
            raise ValueError("Invalid run plan")
    if args.command == "validate-plan":
        print(validate_resolved(read_resolved(args.plan, run)))
        return
    if args.command == "decision":
        data = json.loads(args.plan.read_text())
        entry = data.get("tools", {}).get(args.tool, {})
        decision = entry.get("decision")
        if decision is None:
            # Legacy plans retain live safety guards; never infer ownership.
            print("live-check")
        elif (data.get("schema") != 1 or decision.get("schema") != 1
              or decision.get("operation") not in {"preserve", "noop", "install", "update"}
              or decision.get("target") != args.target
              or decision.get("evidence", {}).get("path", "") != (args.active_path or None)):
            print("preserve-stale")
        else:
            print(decision["operation"] + "\t" + str(decision.get("reason", "preservation requested by run plan")).replace("\n", " ").replace("\t", " "))
        return
    if args.command == "candidate":
        packages = load_versions(Path(os.environ.get("DOTFILES_PACKAGES_FILE", ROOT / "packages.yaml")))
        metadata = load_metadata(Path(os.environ.get("DOTFILES_PACKAGES_META_FILE", ROOT / "packages.meta.yaml")))
        group, key = args.tool.split(".")
        node = args.node if args.node is not None else str(packages.get("languages", {}).get("node", ""))
        print(upgrade_candidate(args.tool, args.baseline or str(packages[group][key]), node,
                                metadata.get(group, {}).get(key, {}),
                                requested=args.version.removeprefix("v") if args.version is not None else None))
        return
    if args.command == "recommendations":
        print(recommendations(ROOT), end="")
        return
    if args.command == "get":
        data = json.loads(args.plan.read_text())
        print(data["tools"].get(args.tool, {}).get(args.field, ""))
        return
    if args.command == "report":
        data = read_resolved(args.plan, run)
        with runtime_probe_path(Path.home()):
            warnings = report(data["tools"].values())
        atomic_json(args.plan.with_name("update-warnings.json"), warnings)
        return
    sections = args.sections.split(",")
    checks = host_checks(Path.home(), sections)
    if args.reviewed_baseline:
        checks.append(("WARN", "Reviewed-baseline mode: discovery disabled; freshness unknown; exact repository pins and mandatory integrity checks remain in force"))
    if run is not None and (run["sections"] != args.sections or (not args.resume and "versions_sha256" in run)):
        raise ValueError("Cannot replace the run's resolved versions")
    if (args.resume and args.plan and not args.plan.exists() and not args.plan.is_symlink()
            and "versions_sha256" not in (run or {})
            and not (args.plan.parent / "checkpoints/preflight.done").exists()):
        # A failure before preflight produced a plan may resolve for the first
        # time. A previously completed stage must never silently re-resolve.
        args.resume = False
    if args.resume:
        if not args.plan or not args.plan.is_file():
            raise ValueError("Resume has no resolved version plan; start a new installation run")
        data = read_resolved(args.plan, run)
        if data.get("schema") != 1 or data.get("sections") != sections or data.get("source") != str(ROOT):
            raise ValueError("Version plan inputs changed; start a new installation run")
        if data.get("reviewed_baseline", False) != args.reviewed_baseline:
            raise ValueError("Version plan discovery mode changed; start a new installation run")
        validate_resolved(data)
    else:
        metadata = load_metadata(ROOT / "packages.meta.yaml")
        entries = selected(ROOT, sections)
        arch = "amd64" if platform.machine() == "x86_64" else "arm64"
        with runtime_probe_path(Path.home()):
            def resolve_one(entry):
                group, key = entry["id"].split(".")
                return resolve(entry, metadata.get(group, {}).get(key, {}), arch, args.reviewed_baseline)
            with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
                tools = list(pool.map(resolve_one, entries))
            for entry in tools:
                entry["action"], entry["ownership"] = planned_action(entry)
                group, key = entry["id"].split(".")
                entry["decision"] = backend_decision(entry, metadata.get(group, {}).get(key, {}))
                if entry["ownership"] in {"unknown-version", "unsupported-replacement"}:
                    checks.append(("WARN", f"{entry['id']}: {entry['action']}"))
        data = {"schema": 1, "source": str(ROOT), "sections": sections, "reviewed_baseline": args.reviewed_baseline,
                "resolved_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "tools": {entry["id"]: entry for entry in tools}}
    for entry in data["tools"].values():
        if entry.get("error"):
            checks.append(("FAIL", entry["id"] + ": " + entry["error"]))
    data["checks"] = checks
    if args.json:
        print(json.dumps(data, indent=2))
    else:
        for level, message in checks:
            say(level, message)
        for entry in data["tools"].values():
            say("INFO", f"{entry['id']}: {version_label(entry)} -> {entry['target']} "
                f"({entry['policy']}); {entry['path'] or 'not on PATH'}; "
                f"{entry['ownership']}: {entry['action']}")
        say("INFO", "No credentials, project pins, or package configuration changed by preflight")
    if any(level == "FAIL" for level, _ in checks):
        raise SystemExit(1)
    if args.plan and not args.resume:
        validate_resolved(data)
        digest = atomic_json(args.plan, data)
        if run is not None:
            # Bind the exact bytes produced here, before any downstream preflight
            # or checkpoint. An interrupted publication must fail closed on resume.
            run["versions_sha256"] = digest
            atomic_json(args.run_plan, run)
            read_resolved(args.plan, run)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, subprocess.TimeoutExpired) as error:
        raise SystemExit(f"preflight: {error}") from error
