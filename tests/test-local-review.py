#!/usr/bin/env python3
"""User-invoked local reviews never expose raw machine data or change settings."""

import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = (
    Path(sys.argv.pop(1)).resolve()
    if len(sys.argv) > 1
    else Path(__file__).resolve().parents[1]
)


class LocalReviewTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / "private-person-77"
        self.home.mkdir()
        self.state = self.home / ".local/state/dotfiles"
        self.state.mkdir(parents=True)
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "DOTFILES_STATE_DIR": str(self.state),
            "DOTFILES_SOURCE_DIR": str(ROOT),
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        self.secret = (
            "private-person-77 secret.example.invalid 192.0.2.77 token-super-private"
        )
        self.today = datetime.datetime.now(datetime.timezone.utc).date()
        (self.home / ".zshrc").write_text(
            "# " + self.secret + "\nexport HISTSIZE=34567\n"
        )

    def cli(self, *args):
        return subprocess.run(
            [
                "/usr/bin/python3",
                str(ROOT / "scripts/local-review.py"),
                "--source",
                str(ROOT),
                *map(str, args),
            ],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_offline_check_has_only_codes_and_does_not_change_machine_files(self):
        before = {
            str(path): path.read_bytes()
            for path in self.home.rglob("*")
            if path.is_file()
        }
        result = self.cli("check", "--json")
        self.assertIn(result.returncode, (0, 1), result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual("dotfiles-local-check", report["kind"])
        self.assertTrue(report["checks"])
        self.assertNotIn("private-person", result.stdout + result.stderr)
        self.assertNotIn("secret.example", result.stdout + result.stderr)
        self.assertNotIn("192.0.2.77", result.stdout + result.stderr)
        self.assertNotIn("token-super-private", result.stdout + result.stderr)
        after = {
            str(path): path.read_bytes()
            for path in self.home.rglob("*")
            if path.is_file()
        }
        self.assertEqual(before, after)

    def test_receipts_have_no_raw_paths_or_values_and_compare_offline(self):
        first = self.home / "first.json"
        result = self.cli("receipt", "create", "--output", first)
        self.assertEqual(0, result.returncode, result.stderr)
        report = json.loads(first.read_text())
        self.assertEqual("dotfiles-receipt", report["kind"])
        self.assertEqual(0o600, first.stat().st_mode & 0o777)
        self.assertNotIn(str(self.home), first.read_text())
        self.assertNotIn("private-person", first.read_text())
        self.assertNotIn("PATH", first.read_text())
        same = self.cli("receipt", "compare", first, first)
        self.assertEqual(0, same.returncode, same.stderr)
        self.assertEqual([], json.loads(same.stdout)["changes"])

    def test_capture_only_exports_allowlisted_typed_changes(self):
        patch = self.home / "settings.patch"
        result = self.cli("capture", "zsh", "--output", patch)
        self.assertEqual(0, result.returncode, result.stderr)
        text = patch.read_text()
        self.assertIn("+HISTSIZE=34567", text)
        self.assertIn("b/dot_zshrc.tmpl", text)
        self.assertNotIn("private-person", text + result.stdout + result.stderr)
        self.assertNotIn("secret.example", text)
        self.assertNotIn("192.0.2.77", text)
        self.assertNotIn("token-super-private", text)
        self.assertEqual(0o600, patch.stat().st_mode & 0o777)
        self.assertIn(self.secret, (self.home / ".zshrc").read_text())

    def test_capture_rejects_computed_values_without_echoing_them(self):
        (self.home / ".zshrc").write_text('HISTSIZE="$(echo token-super-private)"\n')
        patch = self.home / "invalid.patch"
        result = self.cli("capture", "zsh", "--output", patch)
        self.assertNotEqual(0, result.returncode)
        self.assertFalse(patch.exists())
        self.assertNotIn("token-super-private", result.stdout + result.stderr)

    def test_receipt_uses_cached_versions_without_executing_tools(self):
        command = self.home / ".local/bin/node"
        command.parent.mkdir(parents=True)
        marker = self.home / "tool-was-executed"
        command.write_text(f"#!/bin/sh\ntouch '{marker}'\nexit 99\n")
        command.chmod(0o755)
        self.env["PATH"] = str(command.parent) + ":" + self.env["PATH"]
        info = command.stat()
        snapshot = {
            "schema": 1,
            "entries": {
                "languages.node": {
                    "path": str(command),
                    "version": "26.11.1",
                    "signature": {
                        "resolved": str(command.resolve()),
                        "mtime_ns": info.st_mtime_ns,
                        "size": info.st_size,
                    },
                    "raw_output": self.secret,
                }
            },
        }
        (self.state / "catalog.json").write_text(json.dumps(snapshot))
        (self.state / "installed.tsv").write_text(
            f"node\t26.11.1\tmanaged\t{command}\tlanguages\tprivate-date\n"
        )
        result = self.cli("receipt", "create")
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(result.stdout)
        node = next(item for item in data["tools"] if item["id"] == "languages.node")
        self.assertEqual("26.11.1", node["version"])
        self.assertEqual("recorded-unverified", node["management"])
        self.assertFalse(marker.exists())
        for private in (
            "private-person",
            "private-date",
            "secret.example",
            "raw_output",
        ):
            self.assertNotIn(private, result.stdout + result.stderr)
        changed = json.loads(result.stdout)
        next(item for item in changed["tools"] if item["id"] == "languages.node")[
            "version"
        ] = "27.0.0"
        before = self.home / "before.json"
        after = self.home / "after.json"
        before.write_text(result.stdout)
        after.write_text(json.dumps(changed))
        compared = self.cli("receipt", "compare", before, after)
        self.assertEqual(0, compared.returncode, compared.stderr)
        self.assertIn("27.0.0", compared.stdout)

    def test_untrusted_receipt_errors_never_echo_private_fields(self):
        result = self.cli("receipt", "create")
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(result.stdout)
        data["private"] = self.secret
        path = self.home / "tainted.json"
        path.write_text(json.dumps(data))
        rejected = self.cli("receipt", "compare", path, path)
        self.assertNotEqual(0, rejected.returncode)
        self.assertNotIn("private-person", rejected.stdout + rejected.stderr)

    def test_output_refuses_existing_or_symlinked_destinations(self):
        original = self.home / "keep.json"
        original.write_text(self.secret)
        link = self.home / "link.json"
        link.symlink_to(original)
        for path in (original, link):
            result = self.cli("receipt", "create", "--output", path)
            self.assertNotEqual(0, result.returncode)
            self.assertEqual(self.secret, original.read_text())

        directory = self.home / "real-output"
        directory.mkdir()
        redirected = self.home / "redirected"
        redirected.symlink_to(directory, target_is_directory=True)
        result = self.cli("receipt", "create", "--output", redirected / "report.json")
        self.assertNotEqual(0, result.returncode)
        self.assertFalse((directory / "report.json").exists())

    def test_check_reports_invalid_syntax_without_sourcing_startup_files(self):
        marker = self.home / "startup-was-executed"
        startup = self.home / "startup"
        startup.write_text(f"touch '{marker}'\n")
        self.env["BASH_ENV"] = str(startup)
        self.env["ENV"] = str(startup)
        (self.home / ".bashrc").write_text("if token-super-private; then\n")
        result = self.cli("check", "--json")
        self.assertEqual(1, result.returncode, result.stderr)
        checks = {
            item["id"]: item["status"] for item in json.loads(result.stdout)["checks"]
        }
        self.assertEqual("attention", checks["shell.bash.syntax"])
        self.assertFalse(marker.exists())
        self.assertNotIn("token-super-private", result.stdout + result.stderr)

    def test_receipt_rejects_boolean_schema_without_echoing_private_data(self):
        result = self.cli("receipt", "create")
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(result.stdout)
        data["schema"] = True
        path = self.home / "bad-schema.json"
        path.write_text(json.dumps(data))
        result = self.cli("receipt", "compare", path, path)
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn("private-person", result.stdout + result.stderr)

    def test_installed_audit_is_offline_and_never_claims_missing_data_is_clean(self):
        receipt = self.home / "receipt.json"
        self.assertEqual(
            0, self.cli("receipt", "create", "--output", receipt).returncode
        )
        result = self.cli("audit", "--installed", "--receipt", receipt)
        self.assertEqual(0, result.returncode, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual("dotfiles-installed-audit", data["kind"])
        self.assertEqual("offline", data["source"])
        self.assertNotIn("clean", result.stdout)
        self.assertNotIn("private-person", result.stdout + result.stderr)

    def test_installed_audit_uses_exact_observed_version_not_repo_pin(self):
        report = self.cli("receipt", "create")
        data = json.loads(report.stdout)
        node = next(item for item in data["tools"] if item["id"] == "languages.node")
        node.update(
            version="27.0.0", state="observed", management="external-or-unrecorded"
        )
        receipt = self.home / "observed.json"
        receipt.write_text(json.dumps(data))
        cache = self.home / "advisories.json"
        cache.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "kind": "dotfiles-advisories",
                    "as_of": self.today.isoformat(),
                    "tools": [
                        {
                            "id": "languages.node",
                            "version": "27.0.0",
                            "advisories": [
                                {
                                    "id": "CVE-2026-12345",
                                    "severity": "high",
                                    "fixed": ["27.0.1"],
                                }
                            ],
                        }
                    ],
                }
            )
        )
        result = self.cli(
            "audit", "--installed", "--receipt", receipt, "--advisories", cache
        )
        self.assertEqual(0, result.returncode, result.stderr)
        audited = next(
            item
            for item in json.loads(result.stdout)["tools"]
            if item["id"] == "languages.node"
        )
        self.assertEqual("27.0.0", audited["version"])
        self.assertEqual("advisories", audited["status"])
        self.assertEqual("high", audited["advisories"][0]["severity"])
        node["version"] = "28.0.0"
        receipt.write_text(json.dumps(data))
        result = self.cli(
            "audit", "--installed", "--receipt", receipt, "--advisories", cache
        )
        audited = next(
            item
            for item in json.loads(result.stdout)["tools"]
            if item["id"] == "languages.node"
        )
        self.assertEqual("unknown", audited["status"])

    def test_expired_advisories_never_establish_current_coverage_offline(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import installed_audit

        data = json.loads(self.cli("receipt", "create").stdout)
        data["tools"] = [
            {
                "id": "languages.node",
                "version": "27.0.0",
                "state": "observed",
                "management": "external-or-unrecorded",
            }
        ]
        cache = {
            "schema": 1,
            "kind": "dotfiles-advisories",
            "as_of": "2000-01-01",
            "tools": [{"id": "languages.node", "version": "27.0.0", "advisories": []}],
        }
        report, unchanged_cache = installed_audit.audit(
            ROOT,
            data,
            cache=cache,
            request=lambda *_: self.fail("offline audit made a request"),
        )
        self.assertEqual("stale", report["tools"][0]["status"])
        self.assertEqual(1, report["coverage"]["stale"])
        self.assertEqual("expired", report["freshness"]["status"])
        self.assertIn("advisory-cache-expired", report["warnings"])
        self.assertEqual(cache, unchanged_cache)

        frozen = datetime.date(2026, 10, 22)
        cache["as_of"] = frozen.isoformat()
        for findings in (
            [],
            [{"id": "CVE-2026-12345", "severity": "high", "fixed": ["27.0.1"]}],
        ):
            cache["tools"][0]["advisories"] = findings
            for age, expected in (
                (0, "fresh"),
                (7, "fresh"),
                (8, "expired"),
                (-1, "future-dated"),
            ):
                with self.subTest(age=age, findings=bool(findings)):
                    before = json.dumps(cache, sort_keys=True)
                    report, _ = installed_audit.audit(
                        ROOT,
                        data,
                        cache=cache,
                        today=frozen + datetime.timedelta(days=age),
                        request=lambda *_: self.fail("offline audit made a request"),
                    )
                    status = "advisories" if findings else "no-known-advisories"
                    if expected != "fresh":
                        status = "stale"
                    self.assertEqual(status, report["tools"][0]["status"])
                    self.assertEqual(findings, report["tools"][0]["advisories"])
                    self.assertEqual(
                        {"status": expected, "age_days": age, "max_age_days": 7},
                        report["freshness"],
                    )
                    self.assertEqual(
                        [] if expected == "fresh" else ["advisory-cache-" + expected],
                        report["warnings"],
                    )
                    self.assertEqual(before, json.dumps(cache, sort_keys=True))
        for invalid in (-1, 366, True):
            with self.subTest(max_age_days=invalid), self.assertRaises(ValueError):
                installed_audit.audit(ROOT, data, cache=cache, max_age_days=invalid)

    def test_audit_cli_reports_expiry_and_accepts_explicit_lifetime(self):
        data = json.loads(self.cli("receipt", "create").stdout)
        data["tools"] = [
            {
                "id": "languages.node",
                "version": "27.0.0",
                "state": "observed",
                "management": "external-or-unrecorded",
            }
        ]
        receipt = self.home / "observed.json"
        receipt.write_text(json.dumps(data))
        cache = self.home / "advisories.json"
        cache.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "kind": "dotfiles-advisories",
                    "as_of": (self.today - datetime.timedelta(days=14)).isoformat(),
                    "tools": [
                        {"id": "languages.node", "version": "27.0.0", "advisories": []}
                    ],
                }
            )
        )
        before = cache.read_bytes()
        args = ("audit", "--installed", "--receipt", receipt, "--advisories", cache)
        expired = self.cli(*args)
        self.assertEqual(0, expired.returncode, expired.stderr)
        self.assertEqual("expired", json.loads(expired.stdout)["freshness"]["status"])
        self.assertEqual("stale", json.loads(expired.stdout)["tools"][0]["status"])
        current = self.cli(*args, "--max-age-days", "30")
        self.assertEqual(0, current.returncode, current.stderr)
        report = json.loads(current.stdout)
        self.assertEqual("fresh", report["freshness"]["status"])
        self.assertEqual("no-known-advisories", report["tools"][0]["status"])
        for invalid in ("-1", "366", "token-super-private"):
            rejected = self.cli(*args, "--max-age-days", invalid)
            self.assertNotEqual(0, rejected.returncode)
            self.assertNotIn("token-super-private", rejected.stdout + rejected.stderr)
        self.assertEqual(before, cache.read_bytes())
        self.assertNotIn("private-person", expired.stdout + current.stdout)

    def test_tmux_and_starship_capture_exclude_other_local_settings(self):
        for target, filename, content, expected in (
            (
                "tmux",
                ".tmux.conf",
                "set -g history-limit 45678\n# " + self.secret + "\n",
                "+set -g history-limit 45678",
            ),
            (
                "starship",
                ".config/starship.toml",
                "# "
                + self.secret
                + '\n[directory]\ntruncation_length = 7\nformat = "private-person-77"\n',
                "+truncation_length = 7",
            ),
        ):
            with self.subTest(target=target):
                local = self.home / filename
                local.parent.mkdir(parents=True, exist_ok=True)
                local.write_text(content)
                output = self.home / (target + ".patch")
                result = self.cli("capture", target, "--output", output)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected, output.read_text())
                self.assertNotIn(
                    "private-person", output.read_text() + result.stdout + result.stderr
                )

    def test_capture_refuses_symlinked_configs_and_never_executes_shell(self):
        local = self.home / ".zshrc"
        (self.home / "original").write_text(local.read_text())
        local.unlink()
        local.symlink_to(self.home / "original")
        result = self.cli("capture", "zsh", "--output", self.home / "linked.patch")
        self.assertNotEqual(0, result.returncode)
        self.assertTrue(local.is_symlink())
        local.unlink()
        marker = self.home / "never-run"
        local.write_text(f"touch '{marker}'\nHISTSIZE=34567\n")
        result = self.cli("capture", "zsh", "--output", self.home / "literal.patch")
        self.assertEqual(0, result.returncode, result.stderr)
        checked = self.cli("check", "--json")
        self.assertIn(checked.returncode, (0, 1), checked.stderr)
        self.assertFalse(marker.exists())

    def test_online_audit_only_sends_public_coordinates_and_strips_vendor_text(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import installed_audit

        data = json.loads(self.cli("receipt", "create").stdout)
        data["tools"] = [
            {
                "id": "languages.node",
                "version": "27.0.0",
                "state": "observed",
                "management": "external-or-unrecorded",
            }
        ]
        queries = []

        def request(url, payload):
            queries.append(payload)
            return {"results": [{"vulns": [{"id": "CVE-2026-12345"}]}]}

        def fetch(url):
            return {
                "id": "CVE-2026-12345",
                "summary": self.secret,
                "database_specific": {"severity": "HIGH"},
                "affected": [
                    {
                        "ranges": [
                            {"repo": "https://github.com/nodejs/node",
                             "events": [{"fixed": "27.0.1"}, {"fixed": self.secret}]}
                        ]
                    },
                    {
                        "package": {"ecosystem": "npm", "name": "unrelated"},
                        "ranges": [{"events": [{"fixed": "99.0.0"}]}],
                    },
                ],
            }

        report, cache = installed_audit.audit(
            ROOT, data, online=True, request=request, fetch=fetch
        )
        self.assertEqual("fresh", report["freshness"]["status"])
        self.assertEqual(0, report["freshness"]["age_days"])
        self.assertEqual("v27.0.0", queries[0]["queries"][0]["version"])
        self.assertEqual({"package", "version"}, set(queries[0]["queries"][0]))
        serialized = json.dumps([report, cache, queries])
        self.assertNotIn("private-person", serialized)
        self.assertNotIn("secret.example", serialized)
        self.assertEqual(["27.0.1"], cache["tools"][0]["advisories"][0]["fixed"])
        for invalid in (None, {}, {"id": "CVE-2026-54321"},
                        {"id": "CVE-2026-12345", "affected": None}):
            with self.subTest(details=invalid), self.assertRaises(RuntimeError):
                installed_audit.audit(
                    ROOT, data, online=True, request=request, fetch=lambda _: invalid
                )
        with patch.object(installed_audit, "audit_module") as module:
            module.return_value.coordinate.return_value = {"version": "v27.0.0"}
            installed_audit.audit(
                ROOT, data, request=lambda *_: self.fail("offline request")
            )

    def test_audit_rejects_tainted_cache_and_partial_network_response(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import installed_audit

        data = json.loads(self.cli("receipt", "create").stdout)
        data["tools"] = [
            {
                "id": "languages.node",
                "version": "27.0.0",
                "state": "observed",
                "management": "external-or-unrecorded",
            }
        ]
        with self.assertRaises(RuntimeError):
            installed_audit.audit(
                ROOT, data, online=True, request=lambda *_: {"results": []}
            )
        receipt = self.home / "audit-receipt.json"
        receipt.write_text(json.dumps(data))
        cache = self.home / "tainted-advisories.json"
        cache.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "kind": "dotfiles-advisories",
                    "as_of": self.secret,
                    "tools": [],
                }
            )
        )
        result = self.cli(
            "audit", "--installed", "--receipt", receipt, "--advisories", cache
        )
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn("private-person", result.stdout + result.stderr)

        cache.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "kind": "dotfiles-advisories",
                    "as_of": self.today.isoformat(),
                    "tools": [
                        {
                            "id": "languages.node",
                            "version": "27.0.0",
                            "advisories": [
                                {
                                    "id": "private-person-77",
                                    "severity": "high",
                                    "fixed": [],
                                }
                            ],
                        }
                    ],
                }
            )
        )
        result = self.cli(
            "audit", "--installed", "--receipt", receipt, "--advisories", cache
        )
        self.assertNotEqual(0, result.returncode)
        self.assertNotIn("private-person", result.stdout + result.stderr)

    def test_dot_routes_the_local_review_commands(self):
        for args in (
            ("check-local", "--json"),
            ("receipt", "create"),
            ("capture", "--list"),
            ("audit", "--installed"),
        ):
            with self.subTest(command=args[0]):
                result = subprocess.run(
                    ["bash", str(ROOT / "dot_local/bin/executable_dot"), *args],
                    env=self.env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertIn(result.returncode, (0, 1), result.stderr)
                json.loads(result.stdout)
                self.assertNotIn("private-person", result.stdout + result.stderr)

    def test_numeric_version_parses_gcm_git_sha_builds_and_preserves_java_builds(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import local_review

        self.assertEqual("3.0.2", local_review.numeric_version("3.0.2+9b7c8e1d"))
        self.assertEqual("3.0.2", local_review.numeric_version("3.0.2+" + "a" * 40))
        self.assertEqual("3.0.2", local_review.numeric_version("3.0.2+1234567"))
        self.assertEqual("3.0.2", local_review.numeric_version("3.0.2+g9b7c8e1d"))
        self.assertEqual("25.0.5+8", local_review.numeric_version("25.0.5+8"))
        self.assertEqual("25.0.5.1+1", local_review.numeric_version("25.0.5.1+1"))
        self.assertIsNone(local_review.numeric_version("3.0.2+private-person-77"))

    def test_online_audit_deduplicates_aliases_preserves_git_fixes_and_sorts_fixed_semantically(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import installed_audit

        data = json.loads(self.cli("receipt", "create").stdout)
        data["tools"] = [
            {
                "id": "cloud.helm",
                "version": "4.3.1",
                "state": "observed",
                "management": "external-or-unrecorded",
            }
        ]
        go_pkg = {"ecosystem": "Go", "name": "helm.sh/helm/v4"}
        records = {
            "GHSA-4hfp-h4cw-hj8p": {
                "id": "GHSA-4hfp-h4cw-hj8p",
                "aliases": ["CVE-2026-44444"],
                "database_specific": {"severity": "LOW"},
                "affected": [
                    {
                        "package": go_pkg,
                        "ranges": [
                            {
                                "events": [
                                    {"fixed": "1.10.0"},
                                    {"fixed": "1.2.0"},
                                    {"fixed": "1.9.0"},
                                    {"fixed": self.secret},
                                ]
                            }
                        ],
                    }
                ],
            },
            "CVE-2026-44444": {
                "id": "CVE-2026-44444",
                "aliases": ["GHSA-4hfp-h4cw-hj8p"],
                "database_specific": {"severity": "HIGH"},
                "affected": [
                    {
                        "ranges": [
                            {
                                "type": "GIT",
                                "repo": "https://github.com/helm/helm.git",
                                "events": [{"fixed": "abcdef123456"}],
                            }
                        ]
                    }
                ],
            },
        }
        queries = []

        def request(_, payload):
            queries.append(payload)
            return {
                "results": [
                    {"vulns": [{"id": "GHSA-4hfp-h4cw-hj8p"}]},
                    {"vulns": [{"id": "CVE-2026-44444"}]},
                ]
            }

        report, cache = installed_audit.audit(
            ROOT,
            data,
            online=True,
            request=request,
            fetch=lambda url: records[url.rsplit("/", 1)[1]],
        )
        self.assertEqual(2, len(queries[0]["queries"]))
        advisories = report["tools"][0]["advisories"]
        self.assertEqual(1, len(advisories))
        self.assertEqual("CVE-2026-44444", advisories[0]["id"])
        self.assertEqual("high", advisories[0]["severity"])
        self.assertEqual(
            ["1.2.0", "1.9.0", "1.10.0", "abcdef123456"], advisories[0]["fixed"]
        )
        self.assertNotIn("private-person", json.dumps([report, cache]))
        offline, _ = installed_audit.audit(
            ROOT,
            data,
            cache=cache,
            request=lambda *_: self.fail("offline cache verification made network call"),
        )
        self.assertEqual(advisories, offline["tools"][0]["advisories"])

    def test_receipt_recognizes_managed_apt_aws_and_dpkg_gcm_receipts(self):
        sysbin = Path(self.temp.name) / "sysbin"
        sysbin.mkdir()
        aws_tree = Path(self.temp.name) / "opt/aws-cli/v2/current/bin"
        aws_tree.mkdir(parents=True)
        for tool_path in (
            sysbin / "jq",
            sysbin / "fdfind",
            sysbin / "git-credential-manager",
            aws_tree / "aws",
        ):
            tool_path.write_text("#!/bin/sh\necho 1.0.0\n")
            tool_path.chmod(0o755)
        aws_link = sysbin / "aws"
        aws_link.symlink_to(aws_tree / "aws")

        # Home override must stay external-or-unrecorded even when apt receipt exists.
        home_override = self.home / ".local/bin/batcat"
        home_override.parent.mkdir(parents=True, exist_ok=True)
        home_override.write_text("#!/bin/sh\necho 0.24.0\n")
        home_override.chmod(0o755)

        (self.state / "installed.tsv").write_text(
            "\n".join(
                [
                    "jq\t1.7.1\tapt\tjq\tcore\t2026-12-01T00:00:00Z",
                    "fd-find\t9.0.0\tapt\tfd-find\tterminal\t2026-12-01T00:00:00Z",
                    "bat\t0.24.0\tapt\tbat\tterminal\t2026-12-01T00:00:00Z",
                    f"aws\t2.36.7\taws-installer\t{aws_tree.parent.parent}\tcloud\t2026-12-01T00:00:00Z",
                    "git-credential-manager\t2.8.0\tdpkg:gcm\tgcm\tsystem\t2026-12-01T00:00:00Z",
                ]
            )
            + "\n"
        )
        self.env["PATH"] = f"{self.home / '.local/bin'}:{sysbin}:/bin"
        result = self.cli("receipt", "create")
        self.assertEqual(0, result.returncode, result.stderr)
        by_id = {item["id"]: item for item in json.loads(result.stdout)["tools"]}
        self.assertEqual("recorded-unverified", by_id["core.jq"]["management"])
        self.assertEqual("recorded-unverified", by_id["core.fd"]["management"])
        self.assertEqual("recorded-unverified", by_id["cloud.aws_cli"]["management"])
        self.assertEqual("recorded-unverified", by_id["system.git_credential_manager"]["management"])
        self.assertEqual("external-or-unrecorded", by_id["core.bat"]["management"])

    def test_capture_settings_exist_in_source_templates(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from dotfiles import capture

        self.assertNotIn("directory.truncate_to_repo", capture.SETTINGS["starship"])
        listing = self.cli("capture", "--list")
        self.assertEqual(0, listing.returncode, listing.stderr)
        self.assertNotIn("directory.truncate_to_repo", listing.stdout)
        for target, (_local, relative) in capture.TARGETS.items():
            lines = (ROOT / relative).read_text().splitlines(keepends=True)
            locations = capture.template_lines(target, lines)
            self.assertEqual(
                set(capture.SETTINGS[target]),
                set(locations),
                f"Mismatch between SETTINGS and template lines for {target}",
            )


if __name__ == "__main__":
    unittest.main()
