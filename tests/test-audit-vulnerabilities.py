#!/usr/bin/env python3
"""Unit tests for the mocked, read-only pinned-version OSV audit."""

from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "audit_vulnerabilities", ROOT / "scripts/audit-vulnerabilities.py")
audit_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit_module)


def advisory(ident, package=None, **fields):
    return {"id": ident, "affected": [{"package": package or {"ecosystem": "npm", "name": "demo"}}],
            **fields}


class VulnerabilityAuditTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        (self.root / "packages.yaml").write_text(yaml.safe_dump({
            "core": {"gitleaks": "8.30.1", "gitleaks_alias": "8.30.1",
                     "jq": "distro"},
            "ai_tools": {"claude_cli": "2.1.296", "codex_cli": "standalone"},
        }))
        (self.root / "packages.meta.yaml").write_text(yaml.safe_dump({
            "core": {"gitleaks": {"source": "github", "repo": "gitleaks/gitleaks"},
                     "gitleaks_alias": {"source": "github", "repo": "gitleaks/gitleaks"},
                     "jq": {"source": "apt"}},
            "ai_tools": {
                "claude_cli": {"source": "npm", "package": "@anthropic-ai/claude-code"},
                "codex_cli": {"source": "install_script"},
            },
        }))

    def tearDown(self):
        self.temp.cleanup()

    def run_gate(self, level, exceptions=()):
        rules = self.root / "scripts/ci/advisory-exceptions.json"
        rules.parent.mkdir(parents=True, exist_ok=True)
        rules.write_text(json.dumps(exceptions))

        def response(request, **kwargs):
            if request.full_url == audit_module.QUERY:
                queries = json.loads(request.data)["queries"]
                self.assertEqual(len(queries), 2)
                result = {"results": [
                    {"vulns": [{"id": "OSV-2026-1"}]} if q["package"]["ecosystem"] == "npm" else {}
                    for q in queries
                ]}
            else:
                self.assertEqual(request.full_url, audit_module.VULN + "OSV-2026-1")
                result = advisory("OSV-2026-1", {"ecosystem": "npm", "name": "@anthropic-ai/claude-code"},
                                  database_specific={"severity": level})
            return io.BytesIO(json.dumps(result).encode())

        output = io.StringIO()
        with patch.object(sys, "argv", ["audit", "--source", str(self.root), "--gate"]), \
                patch.object(audit_module.urllib.request, "urlopen", side_effect=response), \
                patch.object(audit_module, "candidate_advice", side_effect=AssertionError("release discovery")), \
                redirect_stdout(output):
            status = audit_module.main()
        return status, output.getvalue()

    def test_gate_blocks_high_and_critical_without_release_discovery(self):
        for level in ("HIGH", "CRITICAL"):
            with self.subTest(level=level):
                status, output = self.run_gate(level)
                self.assertEqual(status, 1)
                self.assertIn("ai_tools.claude_cli@2.1.296", output)
                self.assertIn("OSV-2026-1", output)
                self.assertIn("2 unmapped", output)
        self.assertEqual(self.run_gate("MODERATE")[0], 0)
        status, output = self.run_gate("")
        self.assertEqual(status, 0)
        self.assertIn("1 unscored", output)

    def test_gate_exceptions_match_one_finding_and_expire_at_utc_midnight(self):
        today = datetime.now(timezone.utc).date()
        rule = {"tool": "ai_tools.claude_cli", "version": "2.1.296", "advisory": "OSV-2026-1",
                "severity": "high", "reason": "Update in validation", "expires": str(today + timedelta(days=2))}
        status, output = self.run_gate("HIGH", [rule])
        self.assertEqual(status, 0)
        self.assertIn("EXCEPTED high", output)
        self.assertIn(rule["expires"], output)
        self.assertNotEqual(self.run_gate("CRITICAL", [rule])[0], 0)
        for change in ({"tool": "*"}, {"version": "2.1.297"}, {"advisory": "OSV-2026-2"},
                       {"reason": "  "}, {"expires": str(today)}, {"expires": "tomorrow"},
                       {"expires": str(today + timedelta(days=31))}, {"extra": "unused"}):
            with self.subTest(change=change), redirect_stderr(io.StringIO()):
                self.assertNotEqual(self.run_gate("HIGH", [{**rule, **change}])[0], 0)
        with redirect_stderr(io.StringIO()):
            for invalid in ([rule, rule], [None], {}, ["*"]):
                self.assertEqual(self.run_gate("HIGH", invalid)[0], 2)

    def test_gate_requires_complete_data_and_scoring(self):
        args = ["audit", "--source", str(self.root), "--gate"]
        with patch.object(sys, "argv", args), redirect_stderr(io.StringIO()), \
                patch.object(audit_module.urllib.request, "urlopen") as request:
            with patch.object(audit_module, "CVSS4", None):
                self.assertEqual(audit_module.main(), 2)
            request.assert_not_called()
            request.return_value = io.BytesIO(b'{"results":[]}')
            self.assertEqual(audit_module.main(), 2)
            self.assertEqual(request.call_count, 1)
            with patch.object(audit_module, "load_pins", return_value=([], [])):
                self.assertEqual(audit_module.main(), 2)

    def test_gate_retries_transient_osv_errors_but_never_passes_an_outage(self):
        args = ["audit", "--source", str(self.root), "--gate"]
        with patch.object(sys, "argv", args), redirect_stderr(io.StringIO()), \
                patch("time.sleep"), patch.object(audit_module.urllib.request, "urlopen",
                                                 side_effect=TimeoutError) as request:
            self.assertEqual(audit_module.main(), 2)
            self.assertEqual(request.call_count, 3)

    def test_coordinates_cover_exact_pins_and_report_unmapped(self):
        scanned, skipped = audit_module.load_pins(self.root)
        self.assertEqual(len(scanned), 3)
        self.assertEqual(len(skipped), 2)
        npm = next(item for item in scanned if item["id"] == "ai_tools.claude_cli")
        self.assertEqual(npm["package"], {
            "ecosystem": "npm", "name": "@anthropic-ai/claude-code"})
        git = next(item for item in scanned if item["id"] == "core.gitleaks")
        self.assertEqual(git["version"], "v8.30.1")
        ast_grep = audit_module.coordinate(
            "core.ast_grep", "0.50.0",
            {"source": "github", "repo": "ast-grep/ast-grep"})
        self.assertEqual(ast_grep["version"], "0.50.0")

    def test_repository_git_coordinates_follow_metadata_tag_templates(self):
        packages = audit_module.load_versions(ROOT / "packages.yaml")
        metadata = yaml.safe_load((ROOT / "packages.meta.yaml").read_text())
        for section, tools in metadata.items():
            for name, meta in tools.items():
                if meta.get("source") not in {"github", "apt_or_github"} or not meta.get("tag_template"):
                    continue
                ident = f"{section}.{name}"
                pin = packages[section][name]
                if not audit_module.stable_version(pin):
                    continue
                with self.subTest(ident=ident):
                    coords = audit_module.coordinates(ident, pin, meta)
                    git_coord = next(
                        (item for item in coords if item["package"]["ecosystem"] == "GIT"),
                        None,
                    )
                    self.assertIsNotNone(git_coord)
                    self.assertEqual(git_coord["version"], meta["tag_template"].format(version=pin))
                    self.assertEqual(git_coord["package"]["name"], f"https://github.com/{meta['repo']}.git")

    def test_explicit_metadata_overrides_special_git_tag_fallback(self):
        coord = audit_module.coordinate("core.ast_grep", "0.50.0", {
            "source": "github", "repo": "ast-grep/ast-grep", "tag_template": "ast-{version}"})
        self.assertEqual(coord["version"], "ast-0.50.0")

    def test_git_templates_without_one_version_placeholder_fail_closed(self):
        for template in ("latest", "v{version}-{version}", None):
            with self.subTest(template=template), self.assertRaises(ValueError):
                audit_module.coordinate("core.demo", "1.0.0", {
                    "source": "github", "repo": "demo/tool", "tag_template": template})

    def test_metadata_tags_are_used_in_both_current_and_candidate_osv_queries(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        (scripts / "update-policy.json").write_text('{}')
        vuln = advisory("STILL-AFFECTED", {
            "ecosystem": "GIT", "name": "https://github.com/demo/tool.git"},
            database_specific={"severity": "HIGH"})
        for template in ("{version}", "release-{version}-stable"):
            with self.subTest(template=template):
                (self.root / "packages.yaml").write_text(yaml.safe_dump({"core": {"demo": "1.0.0"}}))
                (self.root / "packages.meta.yaml").write_text(yaml.safe_dump({"core": {"demo": {
                    "source": "github", "repo": "demo/tool", "tag_template": template,
                }}}))
                queries = []

                def request(_, payload):
                    queries.extend(payload["queries"])
                    return {"results": [{"vulns": [{"id": vuln["id"]}]}]}

                def fetch(url):
                    if url.startswith(audit_module.VULN):
                        return vuln
                    return [{"name": template.format(version="1.0.1")}]

                _, _, findings = audit_module.audit(self.root, request=request, fetch=fetch)
                self.assertEqual([query["version"] for query in queries], [
                    template.format(version="1.0.0"), template.format(version="1.0.1")])
                self.assertEqual(len(findings), 1)
                self.assertIn("WARNING:", findings[0]["recommendation"])

    def test_audit_deduplicates_coordinates_and_reports_fixed_release(self):
        requests = []

        def mocked_post(url, payload):
            requests.append((url, payload))
            return {"results": [
                {},
                {"vulns": [{"id": "GHSA-test-1234"}]},
            ]}

        vuln = {
            "id": "GHSA-test-1234",
            "aliases": ["CVE-2026-12345"],
            "summary": "Example vulnerability",
            "affected": [{"package": {"ecosystem": "GIT", "name": "https://github.com/gitleaks/gitleaks.git"},
                          "database_specific": {"severity": "HIGH"},
                          "ranges": [{"events": [
                              {"introduced": "0"}, {"fixed": "abcdef123456"}]}]}],
        }
        scanned, skipped, findings = audit_module.audit(
            self.root, request=mocked_post, fetch=lambda _: vuln,
            resolve_candidates=lambda *_: [])
        self.assertEqual(len(requests), 1)
        self.assertEqual(len(requests[0][1]["queries"]), 2)
        self.assertEqual(len(scanned), 3)
        self.assertEqual(len(skipped), 2)
        self.assertEqual(len(findings), 2)
        self.assertTrue(all(item["severity"] == "high" for item in findings))
        self.assertTrue(all(item["fixed"] == ["abcdef123456"] for item in findings))
        report = audit_module.markdown(
            scanned, skipped, findings, "https://example.test/issues/34")
        self.assertIn("upstream commit fix(es)", report)
        self.assertIn("CVE-2026-12345", report)
        self.assertIn("not pinned to a stable upstream package version", report)
        self.assertIn("no newer candidate", report)

    def test_major_fix_is_not_misrepresented_as_same_major(self):
        result = {
            "id": "OSV-TEST",
            "summary": "Major fix",
            "affected": [{"ranges": [{"events": [
                {"introduced": "1"}, {"fixed": "2.0.0"}]}]}],
        }
        rendered = audit_module.markdown(
            [{"id": "x", "pin": "1.2.3"}], [], [{
                "id": "x", "pin": "1.2.3", "severity": "high",
                "fixed": ["2.0.0"], "vulnerability": result,
            }], "https://example.test/issues/34")
        self.assertIn("major upgrade", rendered)
        self.assertNotIn("same-major fix", rendered)

    def test_alias_chains_merge_per_pin_and_retain_all_source_links(self):
        package = {"ecosystem": "npm", "name": "demo"}
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
                 "ecosystem": "npm", "package": package}
        records = [advisory("CVE-2026-10001", package, aliases=["PSF-2026-1"],
                            database_specific={"severity": "CRITICAL"}),
                   advisory("PSF-2026-1", package, aliases=["GHSA-demo-1234"]),
                   advisory("GHSA-demo-1234", package), advisory("OSV-independent", package)]
        by_id = {record["id"]: record for record in records}
        with patch.object(audit_module, "load_pins", return_value=([entry], [])):
            scanned, skipped, findings = audit_module.audit(
                self.root, request=lambda *_: {"results": [{"vulns": [{"id": key} for key in by_id]}]},
                fetch=lambda url: by_id[url.rsplit("/", 1)[1]], resolve_candidates=lambda *_: [])
        self.assertEqual(len(findings), 2)
        self.assertEqual({finding["severity"] for finding in findings}, {"critical", "unspecified"})
        report = audit_module.markdown(scanned, skipped, findings, "https://example.test")
        self.assertIn("Affected pinned entries: **1**", report)
        self.assertIn("Vulnerable package/version pairs: **1**", report)
        self.assertIn("Unique vulnerabilities: **2**", report)
        self.assertIn("Upstream advisory records: **4**", report)
        for ident in by_id:
            self.assertIn(f"https://osv.dev/vulnerability/{ident}", report)

    def test_known_alias_severity_can_inform_advice_but_independent_unknown_cannot(self):
        package = {"ecosystem": "npm", "name": "demo"}
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0", "package": package, "ecosystem": "npm"}
        records = {"CVE-2026-10001": advisory("CVE-2026-10001", package,
                   aliases=["PSF-2026-1"], database_specific={"severity": "CRITICAL"}),
                   "PSF-2026-1": advisory("PSF-2026-1", package),
                   "OTHER": advisory("OTHER", package),
                   "CANDIDATE": advisory("CANDIDATE", package, database_specific={"severity": "HIGH"})}
        for independent in (False, True):
            with self.subTest(independent=independent):
                ids = ["CVE-2026-10001", "PSF-2026-1"] + (["OTHER"] if independent else [])
                def request(_, payload):
                    names = ids if payload["queries"][0]["version"] == "1.0.0" else ["CANDIDATE"]
                    return {"results": [{"vulns": [{"id": ident} for ident in names]}]}
                with patch.object(audit_module, "load_pins", return_value=([entry], [])):
                    _, _, findings = audit_module.audit(
                        self.root, request=request, fetch=lambda url: records[url.rsplit("/", 1)[1]],
                        resolve_candidates=lambda *_: [{"version": "1.0.1", "query_version": "1.0.1",
                                                       "labels": ["latest-compatible"]}])
                self.assertTrue(all(("WARNING:" if independent else "Recommend 1.0.1") in finding["recommendation"]
                                    for finding in findings))

    def test_alias_counts_and_conflicting_scores_stay_scoped_across_packages(self):
        packages = [{"ecosystem": "npm", "name": name} for name in ("first", "second")]
        entries = [{"id": name, "pin": "1.0.0", "version": "1.0.0", "ecosystem": "npm", "package": package}
                   for name, package in zip(("first", "second", "first-alias"), [*packages, packages[0]])]
        records = [{"id": ident, "aliases": ["CVE-2026-10001"], "affected": [
            {"package": package, "database_specific": {"severity": score}}
            for package, score in zip(packages, scores)]}
            for ident, scores in (("GHSA-example", ("HIGH", "LOW")),
                                  ("PSF-example", ("CRITICAL", "MODERATE")))]
        originals = json.loads(json.dumps(records))
        with patch.object(audit_module, "load_pins", return_value=(entries, [])):
            scanned, skipped, findings = audit_module.audit(
                self.root, request=lambda *_: {"results": [{"vulns": [{"id": record["id"]} for record in records]}] * 2},
                fetch=lambda url: next(record for record in records if record["id"] == url.rsplit("/", 1)[1]),
                resolve_candidates=lambda *_: [])
        self.assertEqual({item["id"]: item["severity"] for item in findings},
                         {"first": "critical", "first-alias": "critical", "second": "moderate"})
        report = audit_module.markdown(scanned, skipped, findings, "https://example.test")
        for label, count in (("Affected pinned entries", 3), ("Vulnerable package/version pairs", 2),
                             ("Unique vulnerabilities", 1), ("Upstream advisory records", 2)):
            self.assertIn(f"{label}: **{count}**", report)
        self.assertEqual(records, originals, "grouping modified the raw advisory cache")

    def test_package_fixed_release_is_classified_as_same_major(self):
        rendered = audit_module.markdown(
            [{"id": "x", "pin": "1.2.3", "ecosystem": "npm"}], [], [{
                "id": "x", "pin": "1.2.3", "ecosystem": "npm", "severity": "high",
                "fixed": ["1.2.4"],
                "vulnerability": {"id": "GHSA", "summary": "Patch"},
            }], "https://example.test/issues/34")
        self.assertIn("same-major fix", rendered)

    def test_git_commit_hashes_are_not_reported_as_semver_upgrades(self):
        rendered = audit_module.markdown(
            [{"id": "language.runtime", "pin": "1.2.3", "ecosystem": "GIT"}], [], [{
                "id": "language.runtime", "pin": "1.2.3", "ecosystem": "GIT",
                "severity": "unspecified", "fixed": ["abcd1234"],
                "vulnerability": {"id": "OSV-GIT", "summary": "Commit-based advisory"},
            }], "https://example.test/issues/34")
        self.assertIn("upstream commit fix(es)", rendered)
        self.assertNotIn("major upgrade", rendered)

    def test_incomplete_batch_response_fails_closed(self):
        with self.assertRaisesRegex(RuntimeError, "incomplete batch"):
            audit_module.audit(self.root, request=lambda *_: {"results": []})

    def test_current_and_candidate_advisories_reject_invalid_details(self):
        package = {"ecosystem": "npm", "name": "demo"}
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
                 "ecosystem": "npm", "package": package}
        valid = {"id": "OSV-2026-1", "affected": [{"package": package}],
                 "database_specific": {"severity": "HIGH"}}
        invalid = [None, [], {}, {**valid, "id": "OSV-2026-2"},
                   {"id": valid["id"]}, {**valid, "affected": None},
                   {**valid, "affected": []}, {**valid, "affected": [None]},
                   {**valid, "affected": [{"package": package, "ranges": [None]}]},
                   {**valid, "affected": [{"package": package, "ranges": [{"events": [None]}]}]},
                   {**valid, "affected": [{"package": package, "ranges": [{"events": []}]}]},
                   {**valid, "affected": [{"package": package, "ranges": [{"events": [{"fixed": None}]}]}]},
                   {**valid, "severity": [None]},
                   {**valid, "aliases": None}, {**valid, "summary": []},
                   {**valid, "affected": [{"package": {**package, "name": "unrelated"}}]}]
        for candidate in (False, True):
            for record in invalid:
                with self.subTest(candidate=candidate, record=record), self.assertRaises(RuntimeError):
                    def request(_, payload):
                        return {"results": [{"vulns": [{"id": valid["id"]}]}]}

                    if candidate:
                        audit_module.candidate_advice(
                            self.root, [entry], [{"coordinate": ("npm", "demo", "1.0.0"),
                                                 "vulnerability": valid}],
                            request=request, fetch=lambda _: record,
                            resolve_candidates=lambda *_: [{"version": "1.0.1", "query_version": "1.0.1",
                                                           "labels": ["latest-compatible"]}],
                            vulnerability_cache={})
                    else:
                        with patch.object(audit_module, "load_pins", return_value=([entry], [])):
                            audit_module.audit(
                                self.root, request=request, fetch=lambda _: record,
                                resolve_candidates=lambda *_: [])

    def test_fix_and_package_severity_are_scoped_to_queried_coordinate(self):
        package = {"ecosystem": "npm", "name": "demo"}
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
                 "ecosystem": "npm", "package": package}
        record = {"id": "OSV-2026-1", "affected": [
            {"package": package, "database_specific": {"severity": "low"},
             "ranges": [{"events": [{"fixed": "1.0.1"}]}]},
            {"package": {**package, "name": "unrelated"},
             "database_specific": {"severity": "critical"},
             "ranges": [{"events": [{"fixed": "9.0.0"}]}]},
        ]}
        with patch.object(audit_module, "load_pins", return_value=([entry], [])):
            _, _, findings = audit_module.audit(
                self.root, request=lambda *_: {"results": [{"vulns": [{"id": record["id"]}]}]},
                fetch=lambda _: record, resolve_candidates=lambda *_: [])
        self.assertEqual(findings[0]["fixed"], ["1.0.1"])
        self.assertEqual(findings[0]["severity"], "low")

    def test_cached_advisory_is_validated_and_scoped_for_each_package(self):
        first = {"ecosystem": "npm", "name": "first"}
        second = {"ecosystem": "npm", "name": "second"}
        entries = [{"id": package["name"], "pin": "1.0.0", "version": "1.0.0",
                    "ecosystem": "npm", "package": package} for package in (first, second)]
        record = {"id": "OSV-2026-1", "affected": [
            {"package": package, "ranges": [{"events": [{"fixed": fixed}]}]}
            for package, fixed in ((first, "1.0.1"), (second, "2.0.0"))]}
        calls = []
        with patch.object(audit_module, "load_pins", return_value=(entries, [])):
            _, _, findings = audit_module.audit(
                self.root,
                request=lambda *_: {"results": [{"vulns": [{"id": record["id"]}]}] * 2},
                fetch=lambda url: calls.append(url) or record,
                resolve_candidates=lambda *_: [])
        self.assertEqual(len(calls), 1)
        self.assertEqual([item["fixed"] for item in findings], [["1.0.1"], ["2.0.0"]])
        self.assertEqual(len(record["affected"]), 2)
        with self.assertRaises(RuntimeError):
            audit_module.fetch_advisory(
                record["id"], first, lambda _: self.fail("cached data was refetched"),
                {record["id"]: {**record, "id": "OSV-2026-2"}})

    def test_git_ranges_match_repository_not_unrelated_package_or_repo(self):
        package = {"ecosystem": "GIT", "name": "https://github.com/demo/tool.git"}
        record = {"id": "OSV-2026-1", "affected": [{
            "package": {"ecosystem": "PyPI", "name": "demo-tool"},
            "ranges": [
                {"type": "GIT", "repo": "https://github.com/demo/tool/",
                 "events": [{"fixed": "abc123"}]},
                {"type": "GIT", "repo": "https://github.com/other/tool",
                 "events": [{"fixed": "unrelated"}]},
            ]}]}
        scoped = audit_module.fetch_advisory(record["id"], package, lambda _: record, {})
        self.assertEqual(audit_module.fixed_versions(scoped), ["abc123"])
        pypi = audit_module.fetch_advisory(
            record["id"], {"ecosystem": "PyPI", "name": "Demo_Tool"}, lambda _: record, {})
        self.assertEqual(len(pypi["affected"]), 1)

    def test_malformed_response_does_not_overwrite_or_publish_a_report(self):
        output = self.root / "report.md"
        output.write_text("previous report\n")
        def response(request, **kwargs):
            if request.full_url == audit_module.QUERY:
                data = {"results": [{"vulns": [{"id": "OSV-2026-1"}]}, {}]}
            else:
                data = {"id": "OSV-2026-2"}
            return io.BytesIO(json.dumps(data).encode())
        stdout = io.StringIO()
        with patch.object(sys, "argv", ["audit", "--source", str(self.root), "--output", str(output)]), \
                patch.object(audit_module.urllib.request, "urlopen", side_effect=response), \
                redirect_stdout(stdout), self.assertRaises(RuntimeError):
            audit_module.main()
        self.assertEqual(output.read_text(), "previous report\n")
        self.assertEqual(stdout.getvalue(), "")

    def test_cvss_vectors_and_package_severity_are_normalized(self):
        vectors = [
            ("CVSS_V3", "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H", "critical"),
            ("CVSS_V3", "CVSS:3.0/AV:L/AC:H/PR:H/UI:R/S:U/C:L/I:N/A:N", "low"),
            ("CVSS_V4", "CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:H/SI:H/SA:N", "critical"),
            ("CVSS_V2", "AV:N/AC:L/Au:N/C:P/I:P/A:P", "high"),
            ("CVSS_V2", "AC:L/AV:N/Au:N/C:P/I:P/A:P", "high"),
        ]
        for kind, vector, expected in vectors:
            with self.subTest(kind=kind, vector=vector):
                self.assertEqual(audit_module.severity({
                    "severity": [{"type": kind, "score": vector}]}), expected)
        self.assertEqual(audit_module.severity({"affected": [{
            "severity": [{"type": "CVSS_V3", "score": vectors[0][1]}]}]}), "critical")
        self.assertEqual(audit_module.severity({"database_specific": {"severity": "MEDIUM"}}), "moderate")
        self.assertEqual(audit_module.severity({"severity": [{"score": "4.0"}],
                                               "affected": [{"database_specific": {"severity": "HIGH"}}]}), "high")
        for score in ("CVSS:3.1/invalid", "CVSS:4.0/invalid", "CVSS:2.0/invalid", "11", "-1", "NaN"):
            with self.subTest(score=score):
                self.assertEqual(audit_module.severity({"severity": [{"score": score}]}), "unspecified")

    def test_optional_cvss_dependency_never_turns_unknown_vectors_into_clean(self):
        vector = {"severity": [{"type": "CVSS_V3",
                               "score": "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"}]}
        with patch.multiple(audit_module, CVSS2=None, CVSS3=None, CVSS4=None):
            self.assertEqual("unspecified", audit_module.severity(vector))
            vector["database_specific"] = {"severity": "HIGH"}
            self.assertEqual("high", audit_module.severity(vector))
            self.assertEqual("critical", audit_module.severity({"severity": [{"score": "9.8"}]}))

    def test_tagged_git_candidate_still_vulnerable_is_not_clean(self):
        key = ("GIT", "https://github.com/demo/tool.git", "v1.0.0")
        entry = {"id": "demo", "pin": "1.0.0", "version": key[2],
                 "package": {"ecosystem": key[0], "name": key[1]}}
        vuln = advisory("OLD", entry["package"], database_specific={"severity": "HIGH"})
        requests = []

        def request(_, payload):
            requests.extend(payload["queries"])
            return {"results": [{"vulns": [{"id": "OLD"}]}]}

        advice = audit_module.candidate_advice(
            self.root, [entry], [{"coordinate": key, "vulnerability": vuln}],
            request=request, fetch=lambda _: vuln,
            resolve_candidates=lambda *_: [{"version": "1.0.1", "query_version": "v1.0.1",
                                           "labels": ["latest-compatible"]}],
            vulnerability_cache={"OLD": vuln})
        self.assertEqual(requests[0]["version"], "v1.0.1")
        self.assertIn("WARNING:", advice[key])
        self.assertNotIn("no OSV advisories", advice[key])

    def test_missing_candidate_results_fail_closed(self):
        key = ("npm", "demo", "1.0.0")
        entry = {"id": "demo", "package": {"ecosystem": "npm", "name": "demo"},
                 "version": "1.0.0", "pin": "1.0.0"}
        for response in ({}, {"results": []}, {"results": [None]}):
            with self.subTest(response=response), self.assertRaises(RuntimeError):
                audit_module.candidate_advice(
                    self.root, [entry], [{"coordinate": key, "vulnerability": {"id": "OLD"}}],
                    request=lambda *_: response, fetch=lambda _: {},
                    resolve_candidates=lambda *_: [{"version": "1.0.1", "query_version": "1.0.1",
                                                   "labels": ["latest-compatible"]}],
                    vulnerability_cache={})

    def test_paginated_response_fails_instead_of_hiding_advisories(self):
        def paginated(*_):
            return {"results": [{"vulns": [], "next_page_token": "next"},
                                {"vulns": []}]}
        with self.assertRaisesRegex(RuntimeError, "partial audit"):
            audit_module.audit(self.root, request=paginated)

    def test_latest_compatible_and_latest_stable_git_candidates(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        (scripts / "update-policy.json").write_text(
            '{"languages.python": "minor"}')
        entry = {
            "id": "languages.python", "pin": "3.14.8", "version": "v3.14.8",
            "package": {"ecosystem": "GIT",
                        "name": "https://github.com/python/cpython.git"},
        }
        candidates = audit_module.upgrade_candidates(
            entry, self.root,
            fetch=lambda _: [{"name": tag} for tag in
                             ("v3.15.0", "v3.14.9", "v3.14.10")])
        self.assertEqual(candidates, [
            {"version": "3.14.10", "query_version": "v3.14.10",
             "labels": ["latest-compatible"]},
            {"version": "3.15.0", "query_version": "v3.15.0",
             "labels": ["latest-stable", "outside compatibility policy"]},
        ])

    def test_registry_candidates_use_shared_installable_release_rules(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        (scripts / "update-policy.json").write_text('{}')
        (self.root / "packages.yaml").write_text(yaml.safe_dump({"languages": {"node": "26.11.1"}}))
        npm = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
               "package": {"ecosystem": "npm", "name": "demo"}}
        data = {"dist-tags": {"latest": "2.0.0"}, "versions": {
            "1.1.0": {"engines": {"node": ">=26"}},
            "2.0.0": {"engines": {"node": ">=27"}},
            "3.0.0": {"engines": {"node": ">=26"}},
        }}
        candidates = audit_module.upgrade_candidates(npm, self.root, fetch=lambda _: data)
        self.assertEqual(candidates, [{"version": "1.1.0", "query_version": "1.1.0",
                                       "labels": ["latest-compatible", "latest-stable"]}])
        pypi = {**npm, "package": {"ecosystem": "PyPI", "name": "demo"}}
        candidates = audit_module.upgrade_candidates(pypi, self.root, fetch=lambda _: {"releases": {
            "1.1.0": [{"yanked": False}], "2.0.0": [{"yanked": True}], "3.0.0": [],
        }})
        self.assertEqual([item["version"] for item in candidates], ["1.1.0"])

    def test_candidate_pagination_or_malformed_advisories_fail_closed(self):
        key = ("npm", "demo", "1.0.0")
        entry = {"id": "demo", "version": key[2], "pin": key[2],
                 "package": {"ecosystem": key[0], "name": key[1]}}
        for result in ({"next_page_token": "more"}, {"vulns": None}, {"vulns": [{}]},
                       {"error": "query failed"}):
            with self.subTest(result=result), self.assertRaises(RuntimeError):
                audit_module.candidate_advice(
                    self.root, [entry], [{"coordinate": key, "vulnerability": {"id": "OLD"}}],
                    request=lambda *_: {"results": [result]}, fetch=lambda _: {},
                    resolve_candidates=lambda *_: [{"version": "1.0.1", "query_version": "1.0.1",
                                                   "labels": ["latest-compatible"]}],
                    vulnerability_cache={})

    def test_candidate_advice_prefers_clean_or_lower_severity(self):
        key = ("npm", "demo", "1.0.0")
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
                 "ecosystem": "npm", "package": {"ecosystem": "npm", "name": "demo"}}
        current = {"id": "OLD", "severity": [{"score": "8.0"}]}
        finding = {"id": "demo", "coordinate": key, "vulnerability": current}
        options = [{"version": "1.0.1", "query_version": "1.0.1",
                    "labels": ["latest-compatible"]}]
        clean = audit_module.candidate_advice(
            self.root, [entry], [finding],
            request=lambda *_: {"results": [{}]}, fetch=lambda _: {},
            resolve_candidates=lambda *_: options, vulnerability_cache={})
        self.assertIn("no OSV advisories", clean[key])

        low = advisory("LOW", database_specific={"severity": "LOW"})
        reduced = audit_module.candidate_advice(
            self.root, [entry], [finding],
            request=lambda *_: {"results": [{"vulns": [{"id": "LOW"}]}]},
            fetch=lambda _: low, resolve_candidates=lambda *_: options,
            vulnerability_cache={})
        self.assertIn("maximum severity high to low", reduced[key])

    def test_candidate_with_same_or_unknown_severity_gets_warning(self):
        key = ("npm", "demo", "1.0.0")
        entry = {"id": "demo", "pin": "1.0.0", "version": "1.0.0",
                 "ecosystem": "npm", "package": {"ecosystem": "npm", "name": "demo"}}
        finding = {"id": "demo", "coordinate": key, "vulnerability": {
            "id": "OLD", "database_specific": {"severity": "unspecified"}}}
        advice = audit_module.candidate_advice(
            self.root, [entry], [finding],
            request=lambda *_: {"results": [{"vulns": [{"id": "NEW"}]}]},
            fetch=lambda _: advisory("NEW", database_specific={"severity": "low"}),
            resolve_candidates=lambda *_: [
                {"version": "1.0.1", "query_version": "1.0.1",
                 "labels": ["latest-compatible"]}],
            vulnerability_cache={})
        self.assertIn("WARNING: no newer candidate", advice[key])

    def test_repository_coordinates_cover_native_ecosystems_chezmoi_and_fzf(self):
        scanned, skipped = audit_module.load_pins(ROOT)
        by_id = {item["id"]: item for item in scanned}
        skipped_ids = {ident for ident, _ in skipped}
        self.assertNotIn("bootstrap.chezmoi", skipped_ids)
        self.assertNotIn("core.fzf", skipped_ids)
        expected = {
            "bootstrap.chezmoi": ("Go", "chezmoi.io/chezmoi/v2"),
            "core.fzf": ("Go", "github.com/junegunn/fzf"),
            "core.eza": ("crates.io", "eza"),
            "core.starship": ("crates.io", "starship"),
            "core.github_cli": ("Go", "github.com/cli/cli/v2"),
            "languages.go": ("Go", "stdlib"),
            "languages.uv": ("PyPI", "uv"),
            "cloud.kubectl": ("Go", "k8s.io/kubernetes"),
            "cloud.helm": ("Go", "helm.sh/helm/v4"),
            "cloud.terraform": ("Go", "github.com/hashicorp/terraform"),
            "system.git_credential_manager": ("NuGet", "git-credential-manager"),
            "ai_tools.bun": ("npm", "bun"),
        }
        for ident, pair in expected.items():
            with self.subTest(ident=ident):
                self.assertIn(ident, by_id)
                coords = by_id[ident]["coordinates"]
                self.assertEqual((coords[0]["package"]["ecosystem"], coords[0]["package"]["name"]), pair)
                self.assertTrue(any(c["package"]["ecosystem"] == "GIT" for c in coords))
        go_pairs = [(c["package"]["ecosystem"], c["package"]["name"]) for c in by_id["languages.go"]["coordinates"]]
        self.assertIn(("Go", "toolchain"), go_pairs)
        rtk_ecosystems = {c["package"]["ecosystem"] for c in by_id["ai_tools.rtk"]["coordinates"]}
        self.assertEqual(rtk_ecosystems, {"GIT"})

    def test_go_module_major_version_suffix_updates_for_major_candidates(self):
        meta = {"source": "github", "repo": "helm/helm",
                "osv_ecosystem": "Go", "osv_package": "helm.sh/helm/v{major}"}
        self.assertEqual(
            [c["package"] for c in audit_module.coordinates("cloud.helm", "1.9.0", meta)],
            [{"ecosystem": "Go", "name": "helm.sh/helm"},
             {"ecosystem": "GIT", "name": "https://github.com/helm/helm.git"}])
        self.assertEqual(
            audit_module.coordinates("cloud.helm", "3.10.0", meta)[0]["package"]["name"],
            "helm.sh/helm/v3")
        self.assertEqual(
            audit_module.coordinates("cloud.helm", "4.3.1", meta)[0]["package"]["name"],
            "helm.sh/helm/v4")

    def test_multi_coordinate_audit_merges_aliases_assesses_all_ecosystems_and_formats_mixed_fixes(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        (scripts / "update-policy.json").write_text('{"cloud.helm": "major"}')
        (self.root / "packages.yaml").write_text(yaml.safe_dump({"cloud": {"helm": "3.10.0"}}))
        (self.root / "packages.meta.yaml").write_text(yaml.safe_dump({"cloud": {"helm": {
            "source": "github", "repo": "helm/helm", "tag_template": "v{version}",
            "osv_ecosystem": "Go", "osv_package": "helm.sh/helm/v{major}",
        }}}))
        go_pkg = {"ecosystem": "Go", "name": "helm.sh/helm/v3"}
        records = {
            "GO-2026-100": {"id": "GO-2026-100", "aliases": ["CVE-2026-9001"],
                            "database_specific": {"severity": "HIGH"},
                            "affected": [{"package": go_pkg, "ranges": [{"events": [{"fixed": "3.11.0"}]}]}]},
            "CVE-2026-9001": {"id": "CVE-2026-9001", "aliases": ["GO-2026-100"],
                              "summary": "Shared native and GIT advisory",
                              "affected": [{"ranges": [{"type": "GIT",
                                                        "repo": "https://github.com/helm/helm.git",
                                                        "events": [{"fixed": "abcdef123456"}]}]}]},
            "GIT-CANDIDATE": {"id": "GIT-CANDIDATE",
                              "database_specific": {"severity": "CRITICAL"},
                              "affected": [{"ranges": [{"type": "GIT",
                                                        "repo": "https://github.com/helm/helm.git",
                                                        "events": [{"fixed": "99999999"}]}]}]},
        }

        def request(_, payload):
            vulns = []
            for q in payload["queries"]:
                if q["version"] in {"3.10.0", "v3.10.0"}:
                    vid = "GO-2026-100" if q["package"]["ecosystem"] == "Go" else "CVE-2026-9001"
                    vulns.append({"vulns": [{"id": vid}]})
                elif q["package"]["ecosystem"] == "GIT":
                    vulns.append({"vulns": [{"id": "GIT-CANDIDATE"}]})
                else:
                    vulns.append({})
            return {"results": vulns}

        scanned, skipped, findings = audit_module.audit(
            self.root, request=request, fetch=lambda url: records[url.rsplit("/", 1)[1]],
            resolve_candidates=lambda *_: [{"version": "3.11.0", "query_version": "3.11.0",
                                           "labels": ["latest-compatible", "latest-stable"]}])
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0]["fixed"], ["abcdef123456", "3.11.0"])
        self.assertIn("WARNING:", findings[0]["recommendation"])
        report = audit_module.markdown(scanned, skipped, findings, "https://example.test/issues/34")
        self.assertIn("Distinct package/version queries: **2**", report)
        self.assertIn("`3.11.0` (same-major fix); plus 1 upstream commit fix(es)", report)
        self.assertNotIn("major upgrade", report)

    def test_go_upgrade_candidates_use_go_dev_index_not_github_tags(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        (scripts / "update-policy.json").write_text('{"languages.go": "minor"}')
        meta = {"source": "direct", "osv_ecosystem": "Go", "osv_package": "stdlib"}
        coords = audit_module.coordinates("languages.go", "1.27.3", meta)
        entry = {"id": "languages.go", "pin": "1.27.3", "ecosystem": "Go",
                 **coords[0], "coordinates": coords, "meta": meta}
        seen_urls = []

        def fetch(url):
            seen_urls.append(url)
            self.assertIn("go.dev/dl/?mode=json&include=all", url)
            return [{"version": "go1.27.4", "stable": True},
                    {"version": "go1.28.0", "stable": True},
                    {"version": "go1.28rc1", "stable": False}]

        options = audit_module.upgrade_candidates(entry, self.root, fetch=fetch)
        self.assertEqual([item["version"] for item in options], ["1.27.4", "1.28.0"])
        self.assertEqual(len(seen_urls), 1)


if __name__ == "__main__":
    unittest.main()
