#!/usr/bin/env python3
"""Audit repository-pinned versions against OSV without installing packages."""

import argparse
from datetime import date, datetime, timezone
import json
import os
from pathlib import Path
import re
import sys
import time
import urllib.error
import urllib.request

import yaml
try:
    from cvss import CVSS2, CVSS3, CVSS4
    from cvss.exceptions import CVSSError
except ImportError:
    # Offline machine reports remain usable without installing audit extras.
    # Vector-only findings stay unscored, never "clean" or lower severity.
    CVSS2 = CVSS3 = CVSS4 = None
    CVSSError = ValueError

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from dotfiles import releases  # noqa: E402
from dotfiles.advisories import alias_groups, scoped_advisory, validate_advisory, validate_advisory_id  # noqa: E402
from dotfiles.metadata import load_versions  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
QUERY = "https://api.osv.dev/v1/querybatch"
VULN = "https://api.osv.dev/v1/vulns/"

# Versions whose upstream release tags differ from their package pin.
SPECIAL = {
    "cloud.cloudflared": ("GIT", "cloudflare/cloudflared", "{version}"),
    "cloud.aws_cli": ("GIT", "aws/aws-cli", "{version}"),
    "ai_tools.bun": ("GIT", "oven-sh/bun", "bun-v{version}"),
    "languages.go": ("GIT", "golang/go", "go{version}"),
    "languages.node": ("GIT", "nodejs/node", "v{version}"),
    "languages.python": ("GIT", "python/cpython", "v{version}"),
    "languages.rust": ("GIT", "rust-lang/rust", "{version}"),
    "cloud.kubectl": ("GIT", "kubernetes/kubernetes", "v{version}"),
    "cloud.terraform": ("GIT", "hashicorp/terraform", "v{version}"),
    "core.ast_grep": ("GIT", "ast-grep/ast-grep", "{version}"),
    "ai_tools.codex_cli": None,
    "ai_tools.antigravity_cli": None,
    "languages.java": None,
    "languages.cargo": None,
}


version_key = releases.order


def git_coordinate(repo, pin, template):
    if not isinstance(template, str) or template.count("{version}") != 1:
        raise ValueError("Git tag template must contain exactly one {version}")
    return {"package": {"ecosystem": "GIT", "name": f"https://github.com/{repo}.git"},
            "version": template.format(version=pin)}


def coord_tuple(coord):
    return (coord["package"]["ecosystem"], coord["package"]["name"], coord["version"])


def entry_coordinates(entry):
    coords = entry.get("coordinates")
    if coords:
        return coords
    return [{"package": entry["package"], "version": entry["version"]}]


def entry_key(entry):
    return coord_tuple(entry)


def _format_osv_package(template, pin):
    if "{major}" not in template:
        return template
    major = version_key(pin)[0]
    if template.endswith("/v{major}") and major <= 1:
        return template.removesuffix("/v{major}")
    return template.format(major=major)


def _git_fallback_coordinate(ident, pin, meta):
    if ident in SPECIAL:
        spec = SPECIAL[ident]
        if spec is None:
            return None
        _, repo, tag = spec
        return git_coordinate(meta.get("repo", repo), pin, meta.get("tag_template", tag))
    source = meta.get("source")
    repo = meta.get("repo")
    if source in {"github", "apt_or_github", "external"} and repo:
        return git_coordinate(repo, pin, meta.get("tag_template", "v{version}"))
    return None


def coordinates(ident, pin, meta):
    if ident in SPECIAL and SPECIAL[ident] is None:
        return []
    osv_eco = meta.get("osv_ecosystem")
    osv_pkg = meta.get("osv_package")
    if bool(osv_eco) != bool(osv_pkg):
        raise ValueError("osv_ecosystem and osv_package must be set together")
    coords = []
    source = meta.get("source")
    if osv_eco and osv_pkg:
        for name in osv_pkg.split(","):
            pkg_name = name.strip()
            if not pkg_name:
                raise ValueError("osv_package entries must be nonempty")
            coords.append({
                "package": {
                    "ecosystem": str(osv_eco),
                    "name": _format_osv_package(pkg_name, pin),
                },
                "version": str(pin),
            })
    if source == "npm" and meta.get("package"):
        coords.append({"package": {"ecosystem": "npm", "name": meta["package"]},
                       "version": str(pin)})
    if source in {"pypi", "uv", "uvx"} and meta.get("package"):
        coords.append({"package": {"ecosystem": "PyPI", "name": meta["package"]},
                       "version": str(pin)})
    git_coord = _git_fallback_coordinate(ident, pin, meta)
    if git_coord is not None:
        coords.append(git_coord)
    unique = []
    seen = set()
    for coord in coords:
        key = coord_tuple(coord)
        if key not in seen:
            seen.add(key)
            unique.append(coord)
    return unique


def coordinate(ident, pin, meta):
    coords = coordinates(ident, pin, meta)
    return coords[0] if coords else None


def request_json(request):
    osv = request.full_url.startswith("https://api.osv.dev/")
    for attempt in range(3):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
            transient = (not isinstance(exc, json.JSONDecodeError)
                         and getattr(exc, "code", None) in (None, 408, 429, 500, 502, 503, 504))
            if not osv or not transient or attempt == 2:
                raise RuntimeError(
                    f"Audit request failed ({type(exc).__name__}). Retry the audit.") from None
            time.sleep(2 ** attempt)


def post_json(url, payload):
    return request_json(urllib.request.Request(
        url, data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"}))


def get_json(url):
    headers = {}
    token = os.environ.get("GITHUB_TOKEN", "")
    if url.startswith("https://api.github.com/") and token:
        headers["Authorization"] = f"Bearer {token}"
    return request_json(urllib.request.Request(url, headers=headers))


stable_version = releases.stable


def release_versions(entry, fetch=get_json):
    return releases.release_versions(entry["id"], entry.get("meta", {}), fetch,
                                     node=entry.get("node", ""), entry=entry) or []


def candidate_coordinates(entry, option):
    if "meta" in entry:
        return coordinates(entry["id"], option["version"], entry["meta"])
    coords = entry_coordinates(entry)
    if len(coords) == 1 and "query_version" in option:
        return [{"package": coords[0]["package"], "version": option["query_version"]}]
    updated = []
    for coord in coords:
        prefix, found, suffix = coord["version"].partition(entry["pin"])
        if not found:
            raise ValueError("OSV query version does not contain its pin")
        updated.append({
            "package": coord["package"],
            "version": f"{prefix}{option['version']}{suffix}",
        })
    return updated


def upgrade_candidates(entry, root, fetch=get_json):
    policy = json.loads((root / "scripts/update-policy.json").read_text())
    rule = policy.get(entry["id"], "stable")
    source = entry.get("meta", {}).get("source")
    if source == "npm" or (not source and entry["package"]["ecosystem"] == "npm"):
        packages = load_versions(root / "packages.yaml")
        entry = {**entry, "node": str(packages.get("languages", {}).get("node", ""))}
    options = releases.candidate_options(release_versions(entry, fetch), entry["pin"], rule)
    prefix, found, suffix = entry["version"].partition(entry["pin"])
    if not found:
        raise ValueError("OSV query version does not contain its pin")
    return [{**option, "query_version": f"{prefix}{option['version']}{suffix}"}
            for option in options]


def load_pins(root):
    packages = load_versions(root / "packages.yaml")
    metadata = yaml.safe_load((root / "packages.meta.yaml").read_text())
    scanned, skipped = [], []
    for section, tools in packages.items():
        if not isinstance(tools, dict):
            continue
        for name, pin in tools.items():
            ident = f"{section}.{name}"
            if str(pin).lower() in {"distro", "standalone"}:
                skipped.append((ident, "not pinned to a stable upstream package version"))
                continue
            if not re.match(r"^\d", str(pin)):
                skipped.append((ident, "manifest value is not a version number"))
                continue
            meta = metadata.get(section, {}).get(name, {})
            coords = coordinates(ident, pin, meta)
            if not coords:
                skipped.append((ident, "no reliable OSV package coordinate"))
                continue
            primary = coords[0]
            scanned.append({
                "id": ident,
                "pin": str(pin),
                "ecosystem": primary["package"]["ecosystem"],
                **primary,
                "coordinates": coords,
                "meta": meta,
            })
    return scanned, skipped


def fixed_versions(vulnerability):
    versions = set()
    for affected in vulnerability.get("affected", []):
        for version_range in affected.get("ranges", []):
            for event in version_range.get("events", []):
                if event.get("fixed"):
                    versions.add(str(event["fixed"]))
    return sorted(versions, key=lambda value: (version_key(value), value))


SEVERITY_RANK = {"none": 0, "low": 1, "moderate": 2, "high": 3, "critical": 4}


def severity(vulnerability):
    values = []
    records = [vulnerability, *vulnerability.get("affected", [])]
    for record in records:
        for item in record.get("severity", []):
            raw = str(item.get("score", "")).strip()
            try:
                if re.fullmatch(r"\d+(?:\.\d+)?", raw):
                    score = float(raw)
                elif raw.startswith("CVSS:4.0/") and CVSS4 is not None:
                    score = float(CVSS4(raw).scores()[0])
                elif raw.startswith(("CVSS:3.0/", "CVSS:3.1/")) and CVSS3 is not None:
                    score = float(CVSS3(raw).scores()[0])
                elif CVSS2 is not None and (item.get("type") == "CVSS_V2" or raw.startswith(("AV:", "CVSS:2.0/"))):
                    score = float(CVSS2(raw.removeprefix("CVSS:2.0/")).scores()[0])
                else:
                    continue
            except (ValueError, CVSSError):
                continue
            if 0 <= score <= 10:
                values.append("critical" if score >= 9 else "high" if score >= 7
                              else "moderate" if score >= 4 else "low" if score else "none")
    for source in [vulnerability.get("database_specific", {}),
                   *(affected.get("database_specific", {}) for affected in vulnerability.get("affected", [])),
                   *(affected.get("ecosystem_specific", {}) for affected in vulnerability.get("affected", []))]:
        value = str(source.get("severity", "")).lower()
        value = "moderate" if value == "medium" else value
        if value in SEVERITY_RANK:
            values.append(value)
    return max(values, key=SEVERITY_RANK.get) if values else "unspecified"


def batch_results(response, count, candidate=False):
    label = "candidate batch" if candidate else "batch"
    results = response.get("results") if isinstance(response, dict) else None
    if not isinstance(results, list) or len(results) != count:
        raise RuntimeError(f"OSV returned an incomplete {label} response")
    for result in results:
        if not isinstance(result, dict) or not isinstance(result.get("vulns", []), list):
            raise RuntimeError(f"OSV returned a malformed {label} response")
        if "error" in result:
            raise RuntimeError(f"OSV returned an error in its {label} response")
        if any(not isinstance(item, dict) or not item.get("id") for item in result.get("vulns", [])):
            raise RuntimeError(f"OSV returned a malformed {label} advisory")
        for item in result.get("vulns", []):
            validate_advisory_id(item["id"])
        if result.get("next_page_token"):
            context = "candidate response" if candidate else "response"
            action = "advice" if candidate else "audit"
            raise RuntimeError(f"OSV {context} was paginated; refusing a partial {action}")
    return results


def fetch_advisory(ident, package, fetch, cache):
    validate_advisory_id(ident)
    record = cache[ident] if ident in cache else fetch(VULN + ident)
    validate_advisory(record, ident)
    result = scoped_advisory(record, package)
    result.pop("source_ids", None)
    cache[ident] = record
    return result


def merge_advisories(records):
    merged = []
    for group in alias_groups(records):
        group = sorted(group, key=lambda item: (not item["id"].startswith("CVE-"), item["id"]))
        primary = group[0]
        identities = {ident for item in group for ident in [item["id"], *item.get("aliases", [])]}
        known = [level for item in group if (level := severity(item)) in SEVERITY_RANK]
        specific = dict(primary.get("database_specific", {}))
        if known:
            specific["severity"] = max(known, key=SEVERITY_RANK.get)
        merged.append({**primary, "aliases": sorted(identities - {primary["id"]}),
                       "summary": next((item.get("summary") for item in group if item.get("summary")), ""),
                       "source_ids": sorted({ident for item in group for ident in item.get("source_ids", [item["id"]])}),
                       "database_specific": specific,
                       "affected": [affected for item in group for affected in item.get("affected", [])]})
    return merged


def audit(root, request=post_json, fetch=get_json, resolve_candidates=upgrade_candidates, *, recommend=True):
    scanned, skipped = load_pins(root)
    query_packages = {}
    for entry in scanned:
        for coord in entry_coordinates(entry):
            query_packages.setdefault(coord_tuple(coord), coord["package"])
    keys = list(query_packages)
    payload = {"queries": [
        {"package": query_packages[key], "version": key[2]}
        for key in keys]}
    results = batch_results(request(QUERY, payload), len(keys)) if keys else []
    records_by_key = {}
    vulnerability_cache = {}
    for key, result in zip(keys, results):
        records_by_key[key] = [
            fetch_advisory(item["id"], query_packages[key], fetch, vulnerability_cache)
            for item in result.get("vulns", [])
        ]
    grouped_entries = {}
    for entry in scanned:
        signature = tuple(coord_tuple(coord) for coord in entry_coordinates(entry))
        grouped_entries.setdefault(signature, []).append(entry)
    findings = []
    for signature, group in grouped_entries.items():
        records = [record for key in signature for record in records_by_key[key]]
        for vuln in merge_advisories(records):
            for entry in group:
                findings.append({"id": entry["id"], "pin": entry["pin"],
                                 "ecosystem": entry["ecosystem"],
                                 "coordinate": entry_key(entry),
                                 "vulnerability": vuln,
                                 "fixed": fixed_versions(vuln),
                                 "severity": severity(vuln)})
    if recommend:
        advice = candidate_advice(root, scanned, findings, request, fetch, resolve_candidates,
                                  vulnerability_cache)
        for finding in findings:
            finding["recommendation"] = advice.get(
                finding["coordinate"],
                "WARNING: no newer candidate with lower known OSV severity was established")
    findings.sort(key=lambda item: (
        {"critical": 0, "high": 1, "moderate": 2, "medium": 2,
         "low": 3}.get(item["severity"], 4),
        item["id"], item["vulnerability"].get("id", "")))
    return scanned, skipped, findings


def candidate_advice(root, scanned, findings, request, fetch, resolve_candidates,
                     vulnerability_cache):
    """Compare only the latest policy-compatible and latest-stable candidates."""
    affected = {}
    entries = {}
    current_vulns = {}
    for entry in scanned:
        key = entry_key(entry)
        entries.setdefault(key, entry)
    for finding in findings:
        current_vulns.setdefault(finding["coordinate"], {})[
            finding["vulnerability"]["id"]] = finding["vulnerability"]
    candidates, lookup_errors = {}, {}
    option_coords_map = {}
    for key in current_vulns:
        try:
            candidates[key] = resolve_candidates(entries[key], root, fetch)
        except (RuntimeError, ValueError, KeyError, OSError, TimeoutError) as exc:
            candidates[key] = []
            lookup_errors[key] = type(exc).__name__
        for index, option in enumerate(candidates[key]):
            option_coords = candidate_coordinates(entries[key], option)
            option_coords_map[(key, index)] = option_coords
            for coord in option_coords:
                affected.setdefault(coord_tuple(coord), coord["package"])

    candidate_keys = list(affected)
    queries = {"queries": [
        {"package": affected[ckey], "version": ckey[2]}
        for ckey in candidate_keys]}
    results = batch_results(request(QUERY, queries), len(candidate_keys), candidate=True) if candidate_keys else []

    candidate_records = {}
    for ckey, result in zip(candidate_keys, results):
        ids = [item["id"] for item in result.get("vulns", [])]
        records = []
        for vuln_id in ids:
            records.append(fetch_advisory(
                vuln_id, affected[ckey], fetch, vulnerability_cache))
        candidate_records[ckey] = records

    advice = {}
    rank = SEVERITY_RANK
    for key, options in candidates.items():
        current = merge_advisories(list(current_vulns[key].values()))
        current_levels = [severity(item) for item in current]
        current_known = all(level in rank for level in current_levels)
        current_max = max((rank.get(level, 0) for level in current_levels), default=0)
        improved = []
        for index, option in enumerate(options):
            option_coords = option_coords_map.get((key, index), [])
            if not option_coords or any(
                coord_tuple(coord) not in candidate_records for coord in option_coords
            ):
                raise RuntimeError("OSV candidate result is missing; refusing partial advice")
            combined = [
                record
                for coord in option_coords
                for record in candidate_records[coord_tuple(coord)]
            ]
            levels = [severity(item) for item in merge_advisories(combined)]
            clean = not levels
            lower = (current_known and all(level in rank for level in levels) and
                     bool(levels) and max(rank[level] for level in levels) < current_max)
            if clean or lower:
                improved.append((not clean, "latest-compatible" not in option["labels"],
                                 option, levels, clean))
        if improved:
            _, _, option, levels, clean = min(improved, key=lambda item: (item[0], item[1]))
            label = " and ".join(option["labels"])
            if clean:
                message = f"Recommend {option['version']} ({label}; no OSV advisories)"
            else:
                before = max(rank[level] for level in current_levels)
                after = max(rank[level] for level in levels)
                names = {value: name for name, value in rank.items()}
                message = (f"Recommend {option['version']} ({label}; maximum severity "
                           f"{names[before]} to {names[after]})")
            advice[key] = message
        elif key in lookup_errors:
            advice[key] = (f"WARNING: candidate lookup failed ({lookup_errors[key]}); "
                           "no safer upgrade could be established")
        else:
            advice[key] = ("WARNING: no newer candidate with no advisories or lower "
                           "known maximum severity was found")
    return advice


def markdown(scanned, skipped, findings, upgrade_url):
    distinct = {
        (coord.get("package", {}).get("ecosystem", ""),
         coord.get("package", {}).get("name", entry["id"]),
         coord.get("version", entry["pin"]))
        for entry in scanned
        for coord in (entry.get("coordinates") or [entry])
    }
    lines = [
        "# Pinned-version vulnerability audit", "",
        "Exact repository pins were queried against OSV. This advisory check does not guarantee that a package is vulnerability-free.",
        "", f"- Pinned entries with mapped OSV coordinates: **{len(scanned)}**",
        f"- Distinct package/version queries: **{len(distinct)}**",
        f"- Pins without reliable OSV coordinates: **{len(skipped)}**",
        f"- Affected pinned entries: **{len({(item['id'], item['pin']) for item in findings})}**",
        f"- Vulnerable package/version pairs: **{len({item.get('coordinate', (item['id'], item['pin'])) for item in findings})}**",
        f"- Unique vulnerabilities: **{len(alias_groups([item['vulnerability'] for item in findings]))}**",
        f"- Upstream advisory records: **{len({ident for item in findings for ident in item['vulnerability'].get('source_ids', [item['vulnerability']['id']])})}**", ""]
    if findings:
        lines += [
            "## Findings", "",
            "| Severity | Pin | Advisory | Summary | Fixed versions / upgrade width | Safer candidate |",
            "|---|---|---|---|---|---|"]
        for finding in findings:
            vuln = finding["vulnerability"]
            ident = vuln.get("id", "OSV")
            aliases = [alias for alias in vuln.get("aliases", [])
                       if alias.startswith(("CVE-", "GHSA-"))]
            sources = list(dict.fromkeys([ident, *vuln.get("source_ids", []), *aliases]))
            links = ", ".join(f"[{source}](https://osv.dev/vulnerability/{source})" for source in sources)
            fixed = finding["fixed"]
            commit_fixes = [
                ver for ver in fixed if re.fullmatch(r"[0-9a-fA-F]{7,64}", ver)
            ]
            release_fixes = [
                ver
                for ver in fixed
                if not re.fullmatch(r"[0-9a-fA-F]{7,64}", ver)
                and releases.version(ver)
            ]
            if not fixed:
                remediation = "No fixed version listed; review upstream advisory"
            elif not release_fixes:
                count = len(commit_fixes) if commit_fixes else len(fixed)
                remediation = (f"{count} upstream commit fix(es) listed; "
                               "review advisory and release notes")
            else:
                pin_major = version_key(finding["pin"])[:1]
                tick = chr(96)
                remediation = ", ".join(
                    f"{tick}{ver}{tick} ({'same-major fix' if version_key(ver)[:1] == pin_major else 'major upgrade'})"
                    for ver in release_fixes)
                if commit_fixes:
                    remediation += f"; plus {len(commit_fixes)} upstream commit fix(es)"
            summary = re.sub(r"\s+", " ", vuln.get("summary", ""))[:180].replace("|", "\\|")
            lines.append(
                f"| {finding['severity']} | {chr(96)}{finding['id']}@{finding['pin']}{chr(96)} | "
                f"{links} | {summary} | "
                f"{remediation} | {finding.get('recommendation', 'Not assessed')} |")
        lines += ["", "Review fixes against the repository compatibility policy before changing pins."]
    else:
        lines += ["No known advisories matched the queried pinned versions."]
    if skipped:
        lines += ["", "## Not queried", "",
                  "Entries without exact stable upstream pins or reliable OSV coordinates:", ""]
        lines.extend(f"- {chr(96)}{ident}{chr(96)}: {reason}" for ident, reason in skipped)
    lines += [
        "", f"The weekly [stable-version report]({upgrade_url}) separately lists latest compatible and latest stable releases, including major/minor availability.", ""]
    return "\n".join(lines)


def gate_exceptions(root, scanned):
    """An exception cannot carry over to another tool, version or severity."""
    entries = json.loads((root / "scripts/ci/advisory-exceptions.json").read_text())
    if not isinstance(entries, list):
        raise ValueError("Expected an array of advisory exceptions")
    today = datetime.now(timezone.utc).date()
    pins = {(entry["id"], entry["pin"]) for entry in scanned}
    rules = {}
    fields = {"tool", "version", "advisory", "severity", "reason", "expires"}
    for index, entry in enumerate(entries, 1):
        label = f"Exception {index}"
        if (not isinstance(entry, dict) or set(entry) != fields
                or any(not isinstance(value, str) or not value.strip() for value in entry.values())):
            raise ValueError(f"{label} requires exact fields and a reason")
        if (entry["tool"], entry["version"]) not in pins or entry["severity"] not in ("high", "critical"):
            raise ValueError(f"{label} must match a mapped pin and specify high or critical")
        validate_advisory_id(entry["advisory"])
        expires = date.fromisoformat(entry["expires"])
        if expires.isoformat() != entry["expires"] or not 1 <= (expires - today).days <= 30:
            raise ValueError(f"{label} must expire in the next 30 days (YYYY-MM-DD UTC)")
        key = (entry["tool"], entry["version"], entry["advisory"], entry["severity"])
        if key in rules:
            raise ValueError(f"{label} duplicates another exception")
        rules[key] = expires
    return rules


def gate(root):
    """Check exact pins only, with no upstream version discovery or remediation queries."""
    if None in (CVSS2, CVSS3, CVSS4):
        raise RuntimeError("The required CVSS scorers are unavailable")
    scanned, skipped, findings = audit(root, recommend=False)
    if not scanned:
        raise RuntimeError("No mapped pins to audit")
    rules = gate_exceptions(root, scanned)
    unscored = sum(f["severity"] == "unspecified" for f in findings)
    lines = [f"OSV coverage | {len(scanned)} mapped | {len(skipped)} unmapped | {unscored} unscored"]
    blocked = False
    for finding in findings:
        level = finding["severity"]
        ident = finding["vulnerability"]["id"]
        label = f"{finding['id']}@{finding['pin']} {ident}"
        expiry = rules.get((finding["id"], finding["pin"], ident, level))
        if expiry:
            lines.append(f"EXCEPTED {level} {label} until {expiry} UTC")
        elif level in ("high", "critical"):
            blocked = True
            lines.append(f"BLOCK {level} {label}")
        else:
            lines.append(f"REVIEW {level} {label}")
    lines.extend(f"UNMAPPED {tool} ({reason})" for tool, reason in skipped)
    return int(blocked), "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--gate", action="store_true",
                        help="Reject unresolved high or critical findings without release discovery")
    parser.add_argument("--upgrade-report-url", default=
                        "https://github.com/Idanbot/.dotfiles/issues/34")
    args = parser.parse_args()
    if args.gate:
        try:
            status, report = gate(args.source)
        except (RuntimeError, ValueError, OSError) as error:
            print(f"Pinned audit incomplete. {error}", file=sys.stderr)
            return 2
        if args.output:
            args.output.write_text(report)
        print(report, end="")
        return status
    scanned, skipped, findings = audit(args.source)
    report = markdown(scanned, skipped, findings, args.upgrade_report_url)
    if args.output:
        args.output.write_text(report)
    print(report)
    for finding in findings:
        message = (f"Pinned advisory: {finding['id']}@{finding['pin']}; "
                   f"{finding['recommendation']}")
        message = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        print(f"::warning title={finding['severity']} pinned vulnerability::{message}",
              file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
