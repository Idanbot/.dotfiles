"""Audit allowlisted observed software, with explicit consent for OSV requests."""

import datetime
import importlib.util
import re

from .local_review import ReviewError, entries, numeric_version, validate_receipt
from .metadata import load_metadata

LEVELS = {"none", "low", "moderate", "high", "critical", "unspecified"}
DEFAULT_MAX_AGE_DAYS = 7


def audit_module(root):
    spec = importlib.util.spec_from_file_location(
        "dotfiles_osv_audit", root / "scripts/audit-vulnerabilities.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def advisory_id(value):
    return isinstance(value, str) and bool(
        re.fullmatch(
            r"(?:GHSA-[23456789cfghjmpqrvwx]{4}-[23456789cfghjmpqrvwx]{4}-[23456789cfghjmpqrvwx]{4}"
            r"|(?:CVE|GO|RUSTSEC|PYSEC|OSV|MAL|GSD|PSF)-[0-9]{4}-[0-9]{1,12})",
            value,
        )
    )


def fixed_identifier(value):
    if not isinstance(value, str) or len(value) > 64:
        return None
    if numeric_version(value) == value:
        return value
    if re.fullmatch(r"[0-9a-fA-F]{7,64}", value):
        return value
    return None


def fixed_sort_key(value, version_key):
    if numeric_version(value) == value:
        return (0, version_key(value), value)
    return (1, (), value)


def tool_coordinates(module, ident, pin, meta):
    coords_fn = getattr(module, "coordinates", None)
    if callable(coords_fn):
        coords = coords_fn(ident, pin, meta)
        if isinstance(coords, list):
            return coords
    single = module.coordinate(ident, pin, meta)
    return [single] if single else []


def validate_cache(data, root):
    if (
        not isinstance(data, dict)
        or set(data) != {"schema", "kind", "as_of", "tools"}
        or type(data["schema"]) is not int
        or data["schema"] != 1
        or data["kind"] != "dotfiles-advisories"
    ):
        raise ReviewError("invalid-advisory-data")
    if not isinstance(data["as_of"], str) or not re.fullmatch(
        r"\d{4}-\d{2}-\d{2}", data["as_of"]
    ):
        raise ReviewError("invalid-advisory-data")
    datetime.date.fromisoformat(data["as_of"])
    known = {entry["id"] for entry in entries(root)}
    if not isinstance(data["tools"], list) or len(data["tools"]) > len(known):
        raise ReviewError("invalid-advisory-data")
    seen = set()
    for item in data["tools"]:
        if (
            not isinstance(item, dict)
            or set(item) != {"id", "version", "advisories"}
            or not isinstance(item["id"], str)
            or item["id"] not in known
            or item["id"] in seen
            or numeric_version(item["version"]) != item["version"]
            or item["version"] is None
        ):
            raise ReviewError("invalid-advisory-data")
        seen.add(item["id"])
        if not isinstance(item["advisories"], list) or len(item["advisories"]) > 1000:
            raise ReviewError("invalid-advisory-data")
        for advisory in item["advisories"]:
            if (
                not isinstance(advisory, dict)
                or set(advisory) != {"id", "severity", "fixed"}
                or not advisory_id(advisory["id"])
                or not isinstance(advisory["severity"], str)
                or advisory["severity"] not in LEVELS
                or not isinstance(advisory["fixed"], list)
                or any(
                    fixed_identifier(value) != value for value in advisory["fixed"]
                )
            ):
                raise ReviewError("invalid-advisory-data")
    return data


def audit(
    root,
    receipt,
    *,
    online=False,
    cache=None,
    request=None,
    fetch=None,
    max_age_days=DEFAULT_MAX_AGE_DAYS,
    today=None,
):
    validate_receipt(receipt, root)
    if type(max_age_days) is not int or not 0 <= max_age_days <= 365:
        raise ReviewError("invalid-advisory-max-age")
    today = today or datetime.datetime.now(datetime.timezone.utc).date()
    if online and cache is not None:
        raise ReviewError("choose-online-or-offline-data")
    if cache is not None:
        validate_cache(cache, root)
    module = audit_module(root)
    metadata = load_metadata(root / "packages.meta.yaml")
    plans = {}
    for item in receipt["tools"]:
        if not item["version"]:
            continue
        group, key = item["id"].split(".", 1)
        queries = tool_coordinates(
            module,
            item["id"],
            item["version"],
            metadata.get(group, {}).get(key, {}),
        )
        if queries:
            plans[item["id"]] = queries
    if online:
        request = request or module.post_json
        fetch = fetch or module.get_json
        unique_queries = []
        seen_queries = {}
        for queries in plans.values():
            for query in queries:
                key = (
                    query["package"]["ecosystem"],
                    query["package"]["name"],
                    query["version"],
                )
                if key not in seen_queries:
                    seen_queries[key] = query
                    unique_queries.append(query)
        results = (
            module.batch_results(
                request(module.QUERY, {"queries": unique_queries}),
                len(unique_queries),
            )
            if unique_queries
            else []
        )
        retrieved = {}
        records_by_key = {}
        for query, result in zip(unique_queries, results):
            key = (
                query["package"]["ecosystem"],
                query["package"]["name"],
                query["version"],
            )
            records = []
            for summary in result.get("vulns", []):
                name = summary["id"]
                if not advisory_id(name):
                    raise ReviewError("invalid-advisory-id")
                records.append(
                    module.fetch_advisory(name, query["package"], fetch, retrieved)
                )
            records_by_key[key] = records
        cached_tools = []
        installed_by_id = {item["id"]: item for item in receipt["tools"]}
        for ident, queries in plans.items():
            combined = []
            for query in queries:
                key = (
                    query["package"]["ecosystem"],
                    query["package"]["name"],
                    query["version"],
                )
                combined.extend(records_by_key[key])
            findings = []
            for vulnerability in module.merge_advisories(combined):
                name = vulnerability["id"]
                if not advisory_id(name):
                    raise ReviewError("invalid-advisory-id")
                fixed = sorted(
                    {
                        value
                        for value in module.fixed_versions(vulnerability)
                        if fixed_identifier(value) == value
                    },
                    key=lambda value: fixed_sort_key(value, module.version_key),
                )
                findings.append(
                    {
                        "id": name,
                        "severity": module.severity(vulnerability),
                        "fixed": fixed,
                    }
                )
            findings.sort(
                key=lambda item: (
                    -module.SEVERITY_RANK.get(item["severity"], -1),
                    item["id"],
                )
            )
            installed = installed_by_id[ident]
            cached_tools.append(
                {"id": ident, "version": installed["version"], "advisories": findings}
            )
        cache = {
            "schema": 1,
            "kind": "dotfiles-advisories",
            "as_of": today.isoformat(),
            "tools": cached_tools,
        }
        validate_cache(cache, root)
    age = (today - datetime.date.fromisoformat(cache["as_of"])).days if cache else None
    freshness = (
        "unavailable"
        if age is None
        else "future-dated"
        if age < 0
        else "expired"
        if age > max_age_days
        else "fresh"
    )
    observations = (
        {(item["id"], item["version"]): item["advisories"] for item in cache["tools"]}
        if cache
        else {}
    )
    tools = []
    for item in receipt["tools"]:
        findings = observations.get((item["id"], item["version"]))
        if not item["version"]:
            status = "missing" if item["state"] == "missing" else "unobserved"
        elif item["id"] not in plans:
            status = "unsupported"
        elif findings is None:
            status = "unknown"
        elif freshness != "fresh":
            status = "stale"
        else:
            status = "advisories" if findings else "no-known-advisories"
        tools.append(
            {
                "id": item["id"],
                "version": item["version"],
                "status": status,
                "advisories": findings or [],
            }
        )
    return {
        "schema": 1,
        "kind": "dotfiles-installed-audit",
        "source": "online" if online else "offline",
        "as_of": cache["as_of"] if cache else None,
        "freshness": {
            "status": freshness,
            "age_days": age,
            "max_age_days": max_age_days,
        },
        "warnings": ["advisory-cache-" + freshness]
        if freshness in {"expired", "future-dated"}
        else [],
        "coverage": {
            status: sum(item["status"] == status for item in tools)
            for status in (
                "advisories",
                "no-known-advisories",
                "stale",
                "unknown",
                "unsupported",
                "unobserved",
                "missing",
            )
        },
        "tools": tools,
    }, cache
