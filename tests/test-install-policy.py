#!/usr/bin/python3
"""Offline policy/preflight tests; CI runs these without touching the host."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("install_policy", ROOT / "scripts/install-policy.py")
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)


def release(tag, **kwargs):
    return {"tag_name": tag, "draft": False, "prerelease": False, "assets": [], **kwargs}


class PolicyTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.home = Path(self.directory.name)
        self.env = patch.dict(os.environ, {"HOME": str(self.home), "NO_COLOR": "1"})
        self.env.start()
        self.addCleanup(self.env.stop)
        policy.fetch.cache_clear()

    def entry(self, ident="core.github_cli", requested="2.0.0", current="1.9.0"):
        return {"id": ident, "requested": requested, "commands": ["gh"],
                "current": current, "target": requested, "policy": "same-major", "path": "/test/gh"}

    def test_exact_rolling_allowlist(self):
        self.assertEqual(policy.ROLLING, {"core.github_cli", "cloud.aws_cli", "cloud.gcloud",
                                         "cloud.helm", "cloud.terraform", "cloud.azure_cli", "cloud.cloudflared"})
        self.assertNotIn("cloud.kubectl", policy.ROLLING)

    def test_host_checks_accept_supported_ubuntu_releases_only(self):
        with patch.dict(os.environ, {"DOTFILES_ALLOW_UNSUPPORTED": "0"}), \
                patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")):
            for distro, release, supported in [("ubuntu", "24.04", True), ("ubuntu", "26.04", True),
                                               ("ubuntu", "25.10", False), ("debian", "26.04", False)]:
                with self.subTest(distro=distro, release=release), patch.object(
                        policy.platform, "freedesktop_os_release", return_value={"ID": distro, "VERSION_ID": release}):
                    checks = policy.host_checks(self.home, [])
                    self.assertEqual(any(message.startswith("Supported host required") for _, message in checks),
                                     not supported)

    def test_default_ai_plan_has_no_mcp_install_targets_or_requirements(self):
        targets = {entry["id"] for entry in policy.selected(ROOT, ["ai"])}
        self.assertNotIn("ai_tools.serena", targets)
        self.assertNotIn("ai_tools.context_mode", targets)
        self.assertIn("ai_tools.omp", targets)
        commands = json.loads((ROOT / "scripts/sections.json").read_text())["ai"]["commands"]
        self.assertNotIn("serena", commands)
        self.assertNotIn("context-mode", commands)

    def test_backend_decision_is_structured_and_keeps_evidence(self):
        cases = [
            ("system.git_credential_manager", {"source": "github", "owner": "dpkg", "integrity": "pinned-sha256", "sha256_amd64": "a" * 64}, "dpkg"),
            ("cloud.cloudflared", {"source": "github", "owner": "vendor-installer", "integrity": "pinned-sha256"}, "dpkg"),
            ("editor.neovim", {"source": "github", "owner": "dotfiles-runtime", "integrity": "pinned-sha256", "sha256_amd64": "a" * 64}, "archive"),
            ("terminal.kitty", {"source": "github", "owner": "dotfiles-binary", "integrity": "pinned-sha256"}, "archive"),
            ("core.github_cli", {"source": "github", "owner": "dotfiles-binary", "integrity": "pinned-sha256"}, "binary"),
            ("cloud.azure_cli", {"source": "apt_repo", "owner": "apt", "integrity": "apt-signature"}, "apt"),
            ("ai_tools.claude_cli", {"source": "npm", "owner": "npm", "integrity": "npm-registry"}, "npm"),
            ("ai_tools.graphify", {"source": "pypi", "owner": "uv", "integrity": "pypi"}, "uv"),
            ("languages.rust", {"source": "rustup", "owner": "rustup", "integrity": "upstream-checksum"}, "rustup"),
            ("terminal.tmuxp", {"source": "uvx", "owner": "ephemeral", "integrity": "pypi"}, "uvx"),
            ("cloud.aws_cli", {"source": "direct", "owner": "vendor-installer", "integrity": "pinned-sha256"}, "vendor"),
            ("core.fzf", {"source": "external", "owner": "chezmoi-external", "integrity": "pinned-sha256"}, "external"),
        ]
        for ident, meta, backend in cases:
            for ownership, action, operation in [("missing", "install", "install"),
                    ("verified-dotfiles", "update verified executable", "update"),
                    ("unchanged", "skip; preserve equal/newer version", "noop"),
                    ("unowned", "skip; preserve existing", "preserve"),
                    ("distro", "preserve distro package", "preserve")]:
                entry = {**self.entry(ident), "ownership": ownership, "action": action}
                decision = policy.backend_decision(entry, meta)
                self.assertEqual(decision["operation"], operation)
                self.assertEqual(decision["backend"], backend)
                self.assertEqual(decision["target"], entry["target"])
                self.assertEqual(decision["evidence"]["ownership"], ownership)

    def test_validate_plan_decisions_contract(self):
        plan = {
            "schema": 1,
            "tools": {
                "core.github_cli": {
                    "id": "core.github_cli",
                    "target": "2.103.3",
                    "action": "install",
                    "ownership": "missing",
                    "path": None,
                    "current": "",
                },
                "cloud.azure_cli": {
                    "id": "cloud.azure_cli",
                    "target": "2.70.0",
                    "action": "update via signed APT repository",
                    "ownership": "apt",
                    "path": "/usr/bin/az",
                    "current": "2.60.0",
                },
                "ai_tools.claude_cli": {
                    "id": "ai_tools.claude_cli",
                    "target": "2.1.319",
                    "action": "skip; preserve equal/newer version",
                    "ownership": "unchanged",
                    "path": "/mock/claude",
                    "current": "2.1.319",
                },
            },
        }
        metas = {
            "core.github_cli": {"source": "github", "owner": "dotfiles-binary", "integrity": "pinned-sha256"},
            "cloud.azure_cli": {"source": "apt_repo", "owner": "apt", "integrity": "apt-signature"},
            "ai_tools.claude_cli": {"source": "npm", "owner": "npm", "integrity": "npm-registry"},
        }
        for ident, entry in plan["tools"].items():
            entry["decision"] = policy.backend_decision(entry, metas[ident])
        self.assertEqual(policy.validate_plan_decisions(plan), 3)
        plan_file = self.home / "valid-plan.json"
        policy.atomic_json(plan_file, plan)
        with patch.object(sys, "argv", ["policy", "validate-plan", "--plan", str(plan_file)]), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            policy.main()
        self.assertEqual(output.getvalue(), "3\n")

        self.assertEqual(policy.validate_plan_decisions({"tools": {"core.github_cli": {"target": "2.0.0"}}}), 0)

        bad_mutations = [
            lambda d: d["tools"]["core.github_cli"].pop("decision"),
            lambda d: d["tools"]["core.github_cli"]["decision"].update(operation="bogus"),
            lambda d: d["tools"]["cloud.azure_cli"]["decision"].update(backend=""),
            lambda d: d["tools"]["cloud.azure_cli"]["decision"].update(target="9.9.9"),
            lambda d: d["tools"]["cloud.azure_cli"]["decision"].update(reason="changed"),
            lambda d: d["tools"]["ai_tools.claude_cli"]["decision"].pop("integrity"),
            lambda d: d["tools"]["ai_tools.claude_cli"]["decision"]["evidence"].update(path="/other"),
            lambda d: d["tools"]["core.github_cli"]["decision"].update(operation="update"),
        ]
        for mutate in bad_mutations:
            broken = json.loads(json.dumps(plan))
            mutate(broken)
            with self.assertRaises(ValueError):
                policy.validate_plan_decisions(broken)

    def test_vendor_schemes_allow_sdk_and_calendar_rollover(self):
        for ident, old, new in [("cloud.gcloud", "583.0.0", "591.0.0"),
                                ("cloud.cloudflared", "2026.10.0", "2027.1.0")]:
            with self.subTest(ident=ident), patch.object(policy.software, "probe", return_value=(None, {
                    "version": old, "path": "/fixture/tool"})), \
                    patch.object(policy, "upstream", return_value=(new, {})) as upstream, \
                    patch.object(policy, "integrity", return_value="sha256:" + "a" * 64):
                result = policy.resolve(self.entry(ident, old), {}, "amd64")
                self.assertEqual(result["target"], new)
                self.assertIsNone(upstream.call_args.args[2])

    def test_reviewed_baseline_does_not_contact_discovery(self):
        with patch.object(policy.software, "probe", return_value=(None, {
                "version": "9.0.0", "path": "/fixture/gh"})), \
                patch.object(policy, "upstream", side_effect=AssertionError("network discovery")):
            result = policy.resolve(self.entry(), {}, "amd64", reviewed_baseline=True)
            self.assertEqual(result["target"], "2.0.0")
            self.assertIn("freshness unknown", result["resolution_warning"])
            result = policy.resolve(self.entry(requested="distro"), {}, "amd64", reviewed_baseline=True)
            self.assertIn("exact repository version", result["error"])

    def test_reviewed_baseline_resume_preserves_plan_without_discovery(self):
        plan = self.home / "versions.json"
        base = ["install-policy", "preflight", "--source", str(ROOT), "--plan", str(plan), "--json"]
        with patch.object(policy, "host_checks", return_value=[]), \
                patch.object(policy, "selected", return_value=[self.entry()]), \
                patch.object(policy.software, "probe", return_value=(None, {"version": "9.0.0", "path": "/fixture/gh"})), \
                patch.object(policy, "upstream", side_effect=AssertionError("discovery")), \
                contextlib.redirect_stdout(io.StringIO()):
            with patch.object(sys, "argv", base + ["--reviewed-baseline"]):
                policy.main()
            before = plan.read_bytes()
            with patch.object(sys, "argv", base + ["--reviewed-baseline", "--resume"]):
                policy.main()
            self.assertEqual(plan.read_bytes(), before)
            with patch.object(sys, "argv", base + ["--resume"]):
                with self.assertRaisesRegex(ValueError, "discovery mode changed"):
                    policy.main()

    def test_run_binds_first_resolution_even_without_completed_checkpoint(self):
        plan = self.home / "versions.json"
        run = self.home / "plan.json"
        policy.atomic_json(run, {"schema": 2, "source": str(ROOT), "sections": "core"})
        args = ["policy", "preflight", "--sections", "core", "--plan", str(plan),
                "--run-plan", str(run), "--reviewed-baseline", "--resume", "--json"]
        with patch.object(policy, "host_checks", return_value=[]), \
                patch.object(policy, "selected", return_value=[self.entry()]), \
                patch.object(policy.software, "probe", return_value=(None, {"version": "", "path": None})), \
                patch.object(sys, "argv", args), contextlib.redirect_stdout(io.StringIO()):
            policy.main()
            original = plan.read_bytes()
            with patch.object(policy, "resolve", side_effect=AssertionError("re-resolved")):
                policy.main()
                self.assertEqual(plan.read_bytes(), original)
                for field in ("backend", "integrity"):
                    data = json.loads(original)
                    data["tools"]["core.github_cli"]["decision"][field] = "changed"
                    with self.assertRaisesRegex(ValueError, "backend or integrity"):
                        policy.validate_resolved(data)
                for payload in (original + b" ", b"{}", None):
                    if payload is None:
                        plan.unlink()
                    else:
                        plan.write_bytes(payload)
                    with self.assertRaisesRegex(ValueError, "version plan"):
                        policy.main()

    def test_python_uv_source_uses_cpython_not_pypi(self):
        with patch.object(policy, "get_json", return_value=[{"name": "v3.14.9"}]) as fetch:
            self.assertEqual(policy.upstream({"id": "languages.python"}, {"source": "uv"})[0], "3.14.9")
        self.assertIn("python/cpython/tags", fetch.call_args.args[0])

    def test_named_legacy_upgrade_is_explicit_not_silent_adoption(self):
        with patch.object(policy, "ownership_status", return_value="legacy-no-stamp"), \
                patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": ""}):
            self.assertEqual(policy.planned_action(self.entry())[1], "legacy-no-stamp")
        with patch.object(policy, "ownership_status", return_value="legacy-no-stamp"), \
                patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": "gh"}):
            action, ownership = policy.planned_action(self.entry())
            self.assertEqual(ownership, "explicit-replacement")
            self.assertIn("back up", action)

    def test_named_unowned_upgrade_does_not_override_distro_ownership(self):
        for output, expected in [("", "explicit-replacement"), ("fixture-package: /test/gh\n", "distro")]:
            with self.subTest(expected=expected), \
                    patch.object(policy, "ownership_status", return_value="unowned"), \
                    patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess(
                        [], 0 if output else 1, output, "")), \
                    patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": "gh"}):
                self.assertEqual(policy.planned_action(self.entry())[1], expected)

    def test_stable_rejects_prereleases_and_drafts(self):
        for item in [release("v3.0.0-rc1"), release("v3.0.0", draft=True), release("v3.0.0", prerelease=True)]:
            self.assertEqual(policy.release_version(item), "")
        self.assertEqual(policy.release_version(release("azure-cli-2.99.0")), "2.99.0")
        self.assertGreater(policy.order("25.0.4.1+2"), policy.order("25.0.4.1+1"))

    def test_unsupported_named_takeovers_are_preserved_instead_of_promised(self):
        for ident, owner, binary in (("ai_tools.serena", "uv", "serena"),
                                     ("ai_tools.context_mode", "npm", "context-mode"),
                                     ("languages.java", "dotfiles-runtime", "java"),
                                     ("languages.rust", "rustup", "rustc")):
            entry = {**self.entry(ident), "commands": [binary], "path": str(self.home / binary), "owner": owner}
            for current in ("", "1.0.0"):
                with self.subTest(ident=ident, current=current), \
                        patch.object(policy, "ownership_status", return_value="legacy-no-stamp"), \
                        patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": binary}):
                    action, ownership = policy.planned_action({**entry, "current": current})
                    self.assertEqual(ownership, "unsupported-replacement")
                    self.assertIn("preserve", action)
                    self.assertIn("manual", action)

    def test_java_activation_migration_is_detected_even_when_the_command_is_owned(self):
        pointer = self.home / ".local/share/dotfiles/tools/java/current"
        pointer.parent.mkdir(parents=True)
        pointer.symlink_to(self.home / "external-jdk")
        entry = {**self.entry("languages.java"), "path": str(self.home / ".local/bin/java"),
                 "commands": ["java"], "owner": "dotfiles-runtime"}
        with patch.object(policy, "ownership_status", return_value="verified-dotfiles"):
            action, ownership = policy.planned_action(entry)
        self.assertEqual(ownership, "unsupported-replacement")
        self.assertIn("activation pointer", action)

    def test_major_boundary_searches_maintained_series(self):
        def get(url):
            if url.endswith("/latest"):
                return release("v3.0.0")
            return [release("v3.0.0"), release("v2.9.0"), release("v2.10.0"), release("v2.99.0-rc1")]
        with patch.object(policy, "get_json", side_effect=get):
            self.assertEqual(policy.github("cli/cli", 2)[0], "2.10.0")
        with patch.object(policy, "get_json", side_effect=[release("v3.0.0"), []]):
            with self.assertRaisesRegex(ValueError, "major 2"):
                policy.github("cli/cli", 2)

    def test_digest_from_selected_release_not_repository_pin(self):
        entry = self.entry(requested="2.10.0")
        entry["target"] = "2.10.0"
        item = release("v2.10.0", assets=[{"name": "gh_2.10.0_linux_arm64.tar.gz", "digest": "sha256:" + "a" * 64}])
        self.assertEqual(policy.integrity(entry, item, "arm64"), "sha256:" + "a" * 64)
        with patch.object(policy, "fetch", return_value="b" * 64 + "  gh_2.10.0_linux_arm64.tar.gz\n"):
            self.assertEqual(policy.integrity(entry, release("v2.10.0"), "arm64"), "sha256:" + "b" * 64)
        with self.assertRaises(ValueError):
            policy.integrity({"id": "cloud.cloudflared", "target": "2026.9.0"}, {}, "amd64")
        with self.assertRaises(ValueError):
            policy.checksum("a" * 64 + "  other-file", "target-file")

    def test_resolve_same_major_but_report_new_major(self):
        entry = self.entry()
        observed = (entry["id"], {"path": "/test/gh", "version": "2.0.0"})
        with patch.object(policy.software, "probe", return_value=observed), \
                patch.object(policy, "upstream", side_effect=[("3.0.0", {}), ("2.10.0", {})]), \
                patch.object(policy, "integrity", return_value="sha256:" + "a" * 64):
            result = policy.resolve(entry, {}, "amd64")
        self.assertEqual((result["target"], result["latest"]), ("2.10.0", "3.0.0"))

    def test_cannot_silently_fall_back_after_resolution_failure(self):
        observed = ("core.github_cli", {"version": "1.9.0", "path": "/test/gh"})
        with patch.object(policy.software, "probe", return_value=observed), \
                patch.object(policy, "upstream", side_effect=ValueError("API rate limit")):
            result = policy.resolve(self.entry(), {}, "amd64")
        self.assertIn("API rate limit", result["error"])
        entry = self.entry("languages.node", "26.0.0")
        with patch.object(policy.software, "probe", return_value=observed), \
                patch.object(policy, "upstream", side_effect=ValueError("offline")):
            result = policy.resolve(entry, {}, "amd64")
        self.assertNotIn("error", result)
        self.assertEqual(result["target"], "26.0.0")
        self.assertIn("resolution_warning", result)

    def test_optional_freshness_outage_preserves_satisfying_install(self):
        observed = ("gh", {"version": "2.0.0", "path": "/test/gh"})
        with patch.object(policy.software, "probe", return_value=observed), \
                patch.object(policy, "upstream", side_effect=ValueError("offline")):
            result = policy.resolve(self.entry(), {}, "amd64")
        self.assertNotIn("error", result)
        self.assertEqual(result["target"], "2.0.0")
        self.assertIn("offline", result["resolution_warning"])

    def test_unknown_version_is_not_missing(self):
        entry = {**self.entry(), "current": "", "probe": "timeout"}
        self.assertEqual(policy.version_label(entry), "version unknown (probe: timeout)")
        entry["path"] = None
        self.assertEqual(policy.version_label(entry), "missing")

    def test_unknown_active_version_preserved_even_when_digest_owned(self):
        for current in ("", "unparseable"):
            with self.subTest(current=current), \
                    patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": ""}), \
                    patch.object(policy, "ownership_status", return_value="verified-dotfiles") as owned:
                action, ownership = policy.planned_action(self.entry(current=current))
            self.assertIn("preserve active executable with unknown version", action)
            self.assertEqual(ownership, "unknown-version")
            owned.assert_not_called()
        missing = {**self.entry(current=""), "path": None}
        self.assertEqual(policy.planned_action(missing), ("install", "missing"))

    def test_only_explicitly_named_replacement_overrides_unknown_preservation(self):
        for replacement, expected in (("gh", "explicit-replacement"),
                                      ("node,gh", "explicit-replacement"),
                                      ("github_cli", "unknown-version"),
                                      ("other", "unknown-version")):
            with self.subTest(replacement=replacement), \
                    patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": replacement}):
                self.assertEqual(policy.planned_action(self.entry(current=""))[1], expected)

    def test_preflight_warns_when_preserving_unknown_active_version(self):
        args = ["policy", "preflight", "--source", str(ROOT), "--sections", "core", "--json"]
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[]), \
                patch.object(policy, "selected", return_value=[self.entry()]), \
                patch.object(policy, "resolve", return_value=self.entry(current="")), \
                patch.dict(os.environ, {"DOTFILES_REPLACE_BINARIES": ""}), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            policy.main()
        plan = json.loads(output.getvalue())
        self.assertEqual(plan["tools"]["core.github_cli"]["ownership"], "unknown-version")
        self.assertTrue(any(level == "WARN" and "unknown version" in message
                            for level, message in plan["checks"]))

    def test_legacy_and_modified_ownership_are_not_claimed_as_managed(self):
        binary = self.home / "tool"
        binary.write_text("original")
        state = self.home / "state"
        state.mkdir()
        (state / "installed.tsv").write_text(f"tool\t1.0.0\tgithub\t{binary}\n")
        self.assertEqual(policy.ownership_status(str(binary), state), "legacy-no-stamp")
        stamps = state / "ownership"
        stamps.mkdir()
        (stamps / (policy.hashlib.sha256(str(binary).encode()).hexdigest() + ".sha256")).write_text("incorrect")
        self.assertEqual(policy.ownership_status(str(binary), state), "modified-or-unverifiable")
        subprocess.run(["bash", "-c", 'source "$1/scripts/lib.sh"; record_install tool 1.0.0 fixture "$2"',
                        "record-fixture", str(ROOT), str(binary)], check=True, capture_output=True,
                       env={**os.environ, "DOTFILES_SOURCE_DIR": str(ROOT), "DOTFILES_STATE_DIR": str(state)})
        self.assertEqual(policy.ownership_status(str(binary), state), "verified-dotfiles")
        binary.write_text("locally modified")
        self.assertEqual(policy.ownership_status(str(binary), state), "modified-or-unverifiable")

    def test_platform_and_side_by_side_routing(self):
        with patch.dict(os.environ, {"DOTFILES_WSL": "true"}):
            entries = policy.selected(ROOT, ["media", "desktop", "languages"])
        self.assertTrue(entries)
        self.assertFalse(any(entry["id"].startswith("media.") or entry["id"] == "terminal.kitty" for entry in entries))
        self.assertIn("~/.fzf", policy.planned_action(self.entry("core.fzf"))[0])
        self.assertIn("private uv", policy.planned_action(self.entry("languages.python"))[0])

    def test_failed_integrity_resolution_never_leaves_unverified_target(self):
        observed = ("gh", {"version": "2.0.0", "path": "/test/gh"})
        with patch.object(policy.software, "probe", return_value=observed), \
                patch.object(policy, "upstream", return_value=("2.9.0", {})), \
                patch.object(policy, "integrity", side_effect=ValueError("no digest")):
            result = policy.resolve(self.entry(), {}, "amd64")
        self.assertEqual(result["target"], "2.0.0")
        self.assertNotIn("integrity", result)
        self.assertNotIn("error", result)

    def test_compatibility_lines_and_package_manager_majors(self):
        with patch.object(policy, "get_json", return_value=[{"version": "v26.12.0"}, {"version": "v27.1.0"}, {"version": "v26.13.0-rc1"}]):
            self.assertEqual(policy.upgrade_candidate("languages.node", "26.5.0", "", {}), "26.12.0")
        with patch.object(policy, "get_json", return_value=[{"name": "v3.14.9"}, {"name": "v3.15.0"}]):
            self.assertEqual(policy.upgrade_candidate("languages.python", "3.14.8", "", {}), "3.14.9")
        with patch.object(policy, "get_json", return_value=[{"version": "go1.27.3", "stable": True}, {"version": "go1.28.0", "stable": True}]):
            self.assertEqual(policy.upgrade_candidate("languages.go", "1.27.2", "", {}), "1.27.3")
        with patch.object(policy, "upstream", return_value=("1.0.0", {})):
            self.assertEqual(policy.upgrade_candidate("languages.uv", "0.13.0", "", {}), "1.0.0")
        data = {"dist-tags": {"latest": "13.0.0"},
                "versions": {"12.3.0": {"engines": {"node": ">=26.0.0"}},
                             "13.0.0": {"engines": {"node": ">=27.0.0"}}}}
        with patch.object(policy, "get_json", return_value=data):
            self.assertEqual(policy.upgrade_candidate("languages.npm", "12.0.1", "26.11.1", {}), "12.3.0")
        self.assertTrue(policy.node_engine_matches("26.1.0", "^24.0.0 || >=26.0.0"))
        self.assertFalse(policy.node_engine_matches("26.1.0", "unrecognized-engine"))

    def test_npm_candidates_obey_latest_ceiling_and_node_for_all_packages(self):
        data = {"dist-tags": {"latest": "2.0.0"}, "versions": {
            "1.0.0": {},
            "1.5.0": {"engines": {"node": ">=26"}},
            "2.0.0": {"engines": {"node": ">=27"}},
            "2.1.0": {"engines": {"node": ">=26"}},
            "3.0.0-rc.1": {},
        }}
        with patch.object(policy, "get_json", return_value=data) as get:
            candidate = policy.upgrade_candidate(
                "ai_tools.demo", "1.0.0", "26.11.1", {"source": "npm", "package": "@scope/demo"})
        self.assertEqual(candidate, "1.5.0")
        self.assertEqual(get.call_args.args[0], "https://registry.npmjs.org/@scope%2Fdemo")
        with patch.object(policy, "get_json", return_value=data):
            self.assertEqual(policy.upstream(self.entry("ai_tools.demo"),
                                            {"source": "npm", "package": "demo"})[0], "2.0.0")

    def test_npm_missing_or_unstable_latest_fails_closed(self):
        for tags in ({}, {"latest": "2.0.0-rc.1"}):
            with self.subTest(tags=tags), patch.object(policy, "get_json", return_value={
                    "dist-tags": tags, "versions": {"1.1.0": {}}}):
                with self.assertRaisesRegex(ValueError, "npm latest"):
                    policy.upgrade_candidate("languages.npm", "1.0.0", "26.0.0", {})

    def test_candidate_cli_passes_node_pin_for_npm_tools(self):
        args = ["policy", "candidate", "--source", str(ROOT), "--tool", "languages.typescript"]
        node = policy.load_versions(ROOT / "packages.yaml")["languages"]["node"]
        with patch.object(sys, "argv", args), \
                patch.object(policy, "upgrade_candidate", return_value="7.0.3") as candidate, \
                contextlib.redirect_stdout(io.StringIO()) as output:
            policy.main()
        self.assertEqual(candidate.call_args.args[2], node)
        self.assertEqual(output.getvalue(), "7.0.3\n")

    def test_candidate_cli_does_not_propose_an_unselected_node_upgrade(self):
        args = ["policy", "candidate", "--source", str(ROOT), "--tool", "languages.npm"]
        node = policy.load_versions(ROOT / "packages.yaml")["languages"]["node"]
        with patch.object(sys, "argv", args), \
                patch.object(policy, "upgrade_candidate", return_value="12.3.0") as candidate, \
                contextlib.redirect_stdout(io.StringIO()):
            policy.main()
        self.assertEqual(candidate.call_count, 1)
        self.assertEqual(candidate.call_args.args[2], node)

    def test_candidate_cli_accepts_the_effective_proposed_node(self):
        args = ["policy", "candidate", "--source", str(ROOT), "--tool", "languages.typescript",
                "--node", "27.0.0"]
        with patch.object(sys, "argv", args), \
                patch.object(policy, "upgrade_candidate", return_value="7.1.0") as candidate, \
                contextlib.redirect_stdout(io.StringIO()):
            policy.main()
        self.assertEqual(candidate.call_args.args[2], "27.0.0")

    def test_npm_advisory_distinguishes_compatible_and_latest_stable(self):
        data = {"dist-tags": {"latest": "13.0.0"}, "versions": {
            "12.1.0": {"engines": {"node": ">=26"}},
            "13.0.0": {"engines": {"node": ">=27"}},
        }}
        with patch.object(policy.software, "catalog", return_value=[self.entry("languages.npm", "12.0.0")]), \
                patch.object(policy, "get_json", return_value=data):
            report = policy.recommendations(ROOT)
        self.assertIn("| languages.npm | 12.0.0 | 12.1.0 | 13.0.0 |", report)
        self.assertIn("outside policy: major", report)

    def test_advisory_explains_non_pin_routes_and_shows_kubectl_skew_hold(self):
        ids = {"core.jq", "ai_tools.codex_cli", "fonts.nerd_font", "cloud.kubectl"}
        entries = [entry for entry in policy.software.catalog() if entry["id"] in ids]
        kubectl = next(entry for entry in entries if entry["id"] == "cloud.kubectl")
        kubectl["requested"] = "1.37.1"
        upstream = {
            "https://dl.k8s.io/release/stable.txt": "v1.38.0",
            "https://dl.k8s.io/release/stable-1.37.txt": "v1.37.3",
        }
        with patch.object(policy.software, "catalog", return_value=entries), \
                patch.object(policy, "fetch", side_effect=upstream.__getitem__):
            report = policy.recommendations(ROOT)
        self.assertIn("| cloud.kubectl | 1.37.1 | 1.37.3 | 1.38.0 |", report)
        self.assertIn("newer minor line available", report)
        self.assertIn("| core.jq | distro | n/a | n/a | Signed package repository", report)
        self.assertIn("| ai_tools.codex_cli | standalone | n/a | n/a | Vendor installer", report)
        self.assertIn("| fonts.nerd_font | FiraMono | n/a | n/a | Font family selection", report)
        with patch.object(policy.software, "catalog", return_value=[kubectl]), \
                patch.object(policy, "upstream", return_value=("1.38.0", {})), \
                patch.object(policy, "fetch", side_effect=ValueError("line unavailable")):
            report = policy.recommendations(ROOT)
        self.assertIn("| cloud.kubectl | 1.37.1 | unknown | 1.38.0 |", report)

    def test_kubectl_upgrade_candidate_respects_minor_line_and_explicit_override(self):
        meta = {"source": "direct", "owner": "dotfiles-binary", "integrity": "upstream-checksum"}
        sha = "a" * 64
        upstream = {
            "https://dl.k8s.io/release/stable-1.38.txt": "v1.38.1\n",
            "https://dl.k8s.io/release/stable-1.39.txt": "v1.39.0\n",
            "https://dl.k8s.io/release/stable.txt": "v1.39.0\n",
            "https://dl.k8s.io/release/v1.38.0/bin/linux/amd64/kubectl.sha256": f"{sha}\n",
            "https://dl.k8s.io/release/v1.38.9/bin/linux/amd64/kubectl.sha256": "not-a-sha\n",
        }
        with patch.object(policy, "fetch", side_effect=upstream.__getitem__):
            self.assertEqual(policy.upgrade_candidate("cloud.kubectl", "1.38.0", "", meta), "1.38.1")
            self.assertEqual(
                policy.upgrade_candidate("cloud.kubectl", "1.38.0", "", meta, requested="1.39.0"),
                "1.39.0",
            )
            self.assertEqual(
                policy.upgrade_candidate("cloud.kubectl", "1.38.0", "", meta, requested="1.38.0"),
                "1.38.0",
            )
            with self.assertRaises(ValueError):
                policy.upgrade_candidate("cloud.kubectl", "1.38.0", "", meta, requested="1.39.0-rc.1")
            with self.assertRaises(ValueError):
                policy.upgrade_candidate("cloud.kubectl", "1.38.0", "", meta, requested="1.38.9")

    def test_pypi_candidates_skip_yanked_empty_and_prerelease_versions(self):
        data = {"info": {"version": "9.0.0"}, "releases": {
            "1.1.0": [{"yanked": False}],
            "1.2.0": [{"yanked": True}, {"yanked": False}],
            "2.0.0": [{"yanked": True}],
            "3.0.0": [],
            "4.0.0rc1": [{"yanked": False}],
        }}
        meta = {"source": "pypi", "package": "demo"}
        with patch.object(policy, "get_json", return_value=data):
            self.assertEqual(policy.upgrade_candidate("ai_tools.demo", "1.0.0", "", meta), "1.2.0")
            self.assertEqual(policy.upstream(self.entry("ai_tools.demo"), meta)[0], "1.2.0")
            self.assertEqual(policy.upgrade_candidate("ai_tools.demo", "1.3.0", "", meta), "1.3.0")

    def test_node_engine_ranges_reject_unsafe_caret_zero_major_matches(self):
        cases = [
            ("26.11.1", ">= 24 <27", True),
            ("26.11.1", "24.x || 26.x", True),
            ("26.11.1", "24 - 26", True),
            ("27.0.0", "24 - 26", False),
            ("0.2.5", "^0.2.3", True),
            ("0.3.0", "^0.2.3", False),
            ("0.0.4", "^0.0.3", False),
            ("26.11.1", ">=27.0.0", False),
            ("26.11.1", "~26.10.0", False),
            ("26.11.1", "26.11.*", True),
            ("26.11.1", ">=26 nonsense", False),
            ("", ">=0", False),
        ]
        for node, requirement, expected in cases:
            with self.subTest(node=node, requirement=requirement):
                self.assertEqual(policy.node_engine_matches(node, requirement), expected)

    def test_shared_policy_does_not_regress_or_cross_major_minor_lines(self):
        versions = ["1.2.4", "1.3.0", "2.0.0", "3.0.0-rc1"]
        self.assertEqual(policy.releases.latest_compatible(versions, "1.2.3", "minor"), "1.2.4")
        self.assertEqual(policy.releases.latest_compatible(versions, "1.2.3", "major"), "1.3.0")
        self.assertEqual(policy.releases.latest_compatible(versions, "1.2.3"), "2.0.0")
        self.assertEqual(policy.releases.latest_compatible(versions, "4.0.0"), "4.0.0")

    def test_global_recommendations_include_out_of_line_versions(self):
        with patch.object(policy.software, "catalog", return_value=[self.entry("languages.python", "3.14.8")]), \
                patch.object(policy, "upstream", return_value=("3.15.0", {})), \
                patch.object(policy, "upgrade_candidate", return_value="3.14.9"):
            report = policy.recommendations(ROOT)
        self.assertIn("3.14.8 | 3.14.9 | 3.15.0 | within policy: patch; newer minor line available", report)

    def test_java_recommendations_show_pinned_feature_release_and_new_major(self):
        with patch.object(policy.software, "catalog", return_value=[self.entry("languages.java", "25.0.4.1+1")]), \
                patch.object(policy, "upstream", return_value=("27.0.0+35", {})), \
                patch.object(policy, "upgrade_candidate", return_value="25.0.5+2"):
            report = policy.recommendations(ROOT)
        self.assertIn("25.0.4.1+1 | 25.0.5+2 | 27.0.0+35 | within policy: patch; newer major 27 available", report)
        self.assertIn("Latest compatible", report)

    def test_rust_and_cargo_advisories_use_toolchain_not_cargo_crate(self):
        manifest = '[pkg.cargo]\nversion = "0.100.0 (fixture)"\n[pkg.rust]\nversion = "1.99.0 (fixture)"\n'
        with patch.object(policy, "fetch", return_value=manifest):
            for ident in ("languages.rust", "languages.cargo"):
                self.assertEqual(policy.upstream(self.entry(ident), {})[0], "1.99.0")

    def test_repo_baseline_never_regresses(self):
        with patch.object(policy.software, "probe", return_value=("gh", {"version": None, "path": None})), \
                patch.object(policy, "upstream", side_effect=[("2.0.0", {}), ("2.0.0", {})]):
            result = policy.resolve(self.entry(requested="2.10.0"), {}, "amd64")
        self.assertIn("older than", result["error"])

    def test_report_high_low_current_and_unknown_are_nonfatal(self):
        for current, latest, expected in [("2.0.0", "3.0.0", "high"), ("2.0.0", "2.1.0", "low"),
                                           ("3.0.0", "3.0.0", None), ("4.0.0", "3.0.0", None), (None, "3.0.0", "warn")]:
            entry = {**self.entry(), "latest": latest}
            with patch.object(policy.software, "probe", return_value=("gh", {"version": current})), \
                    contextlib.redirect_stdout(io.StringIO()):
                result = policy.report([entry])
            self.assertEqual(result[0]["severity"] if result else None, expected)

    def test_vendor_train_and_managed_runtime_reports(self):
        entry = {**self.entry("cloud.gcloud"), "latest": "591.0.0"}
        with patch.object(policy.software, "probe", return_value=("gcloud", {"version": "583.0.0"})), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(policy.report([entry])[0]["severity"], "low")
        entry = {**self.entry("terminal.tmuxp"), "latest": "1.74.0"}
        with patch.object(policy.software, "probe", return_value=("tmuxp", {"version": "1.70.0", "managed_version": "1.74.0", "managed_source": "uvx request"})), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(policy.report([entry]), [])
        self.assertIn("active PATH version 1.70.0", output.getvalue())

    def test_colors_and_events_are_capability_aware(self):
        output = io.StringIO()
        with patch.dict(os.environ, {"NO_COLOR": "", "DOTFILES_COLOR_ACTIVE": "true", "DOTFILES_COLOR": "always"}), \
                contextlib.redirect_stdout(output):
            policy.say("LOW", "minor")
            policy.say("HIGH", "major")
        self.assertIn("\033[33m", output.getvalue())
        self.assertIn("\033[31m", output.getvalue())
        output = io.StringIO()
        event = self.home / "events.jsonl"
        with patch.dict(os.environ, {"NO_COLOR": "1", "DOTFILES_EVENT_LOG": str(event)}), \
                contextlib.redirect_stdout(output):
            policy.say("HIGH", "major")
        self.assertNotIn("\033", output.getvalue())
        self.assertEqual(json.loads(event.read_text())["level"], "high")

    def test_selector_isolation_and_kubectl_stays_pinned(self):
        entries = policy.selected(ROOT, ["core"])
        self.assertEqual([entry["id"] for entry in entries], ["core.github_cli"])
        self.assertEqual(policy.selected(ROOT, ["detect"]), [])
        with self.assertRaises(ValueError):
            policy.selected(ROOT, ["not-a-section"])
        kubectl = next(entry for entry in policy.selected(ROOT, ["cloud"]) if entry["id"] == "cloud.kubectl")
        with patch.object(policy.software, "probe", return_value=("kubectl", {"version": "1.37.1", "path": "/test/kubectl"})), \
                patch.object(policy, "upstream", return_value=("1.38.0", {})):
            result = policy.resolve(kubectl, {}, "amd64")
        self.assertEqual(result["target"], kubectl["requested"])
        self.assertEqual(result["policy"], "repo-minimum")

    def test_gcloud_sdk_train_is_not_a_semver_major(self):
        entry = self.entry("cloud.gcloud", "distro", "578.0.1")
        with patch.object(policy, "get_json", return_value={"version": "600.0.0"}), \
                patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "google-cloud-cli | 578.0.2-0 | signed repo\ngoogle-cloud-cli | 600.0.0-0 | repo\n", "")):
            self.assertEqual(policy.upstream(entry, {}, 578)[0], "600.0.0")
            self.assertEqual(policy.upstream(entry, {})[0], "600.0.0")

    def test_aws_major_advisory_is_not_limited_to_v2_changelog(self):
        entry = self.entry("cloud.aws_cli", "2.37.12")
        with patch.object(policy, "get_json", return_value=[{"name": "3.0.0"}, {"name": "3.1.0-rc1"}, {"name": "2.40.0"}]), \
                patch.object(policy, "fetch", return_value="2.40.0\n======\n2.39.0\n"):
            self.assertEqual(policy.upstream(entry, {})[0], "3.0.0")
            self.assertEqual(policy.upstream(entry, {}, 2)[0], "2.40.0")

    def test_jdk_ga_major_only_release_name_is_normalized(self):
        data = [{"release_name": "jdk-27+35", "version": {"major": 27, "minor": 0, "security": 0, "build": 35}}]
        with patch.object(policy, "get_json", side_effect=[{"most_recent_feature_release": 27}, data]):
            latest = policy.upstream(self.entry("languages.java", "25.0.4.1+1"), {})[0]
        self.assertEqual(latest, "27.0.0+35")
        self.assertTrue(policy.stable(latest))

    def test_jdk_compatible_candidate_stays_on_pinned_feature_release(self):
        data = [
            {"release_name": "jdk-25.0.4.1+1"},
            {"release_name": "jdk-25.0.5+2"},
        ]
        with patch.object(policy, "get_json", return_value=data):
            candidate = policy.upgrade_candidate("languages.java", "25.0.4.1+1", "", {})
        self.assertEqual(candidate, "25.0.5+2")

    def test_atomic_private_plan_and_redirect_refusal(self):
        path = self.home / "run/versions.json"
        policy.atomic_json(path, {"target": "2.0.0"})
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        redirected = self.home / "redirect"
        redirected.symlink_to(path.parent)
        with self.assertRaisesRegex(ValueError, "redirected"):
            policy.atomic_json(redirected / "versions.json", {})

    def test_resume_does_not_reresolve_or_rewrite_plan(self):
        plan = self.home / "versions.json"
        data = {"schema": 1, "source": str(ROOT), "sections": ["core"], "tools": {}}
        policy.atomic_json(plan, data)
        args = ["policy", "preflight", "--source", str(ROOT), "--sections", "core", "--plan", str(plan), "--resume"]
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[]):
            with self.assertRaisesRegex(ValueError, "tools differ"):
                policy.main()
        data["sections"] = ["detect"]
        args[5] = "detect"
        policy.atomic_json(plan, data)
        original = plan.read_bytes()
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[]), \
                patch.object(policy, "resolve", side_effect=AssertionError("network used on resume")), \
                contextlib.redirect_stdout(io.StringIO()):
            policy.main()
        self.assertEqual(plan.read_bytes(), original)
        data["sections"] = ["cloud"]
        policy.atomic_json(plan, data)
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[]):
            with self.assertRaisesRegex(ValueError, "inputs changed"):
                policy.main()

    def test_standalone_preflight_does_not_write_state(self):
        args = ["policy", "preflight", "--source", str(ROOT), "--sections", "detect", "--json"]
        before = sorted(self.home.rglob("*"))
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[]), \
                contextlib.redirect_stdout(io.StringIO()) as output:
            policy.main()
        self.assertEqual(sorted(self.home.rglob("*")), before)
        self.assertEqual(json.loads(output.getvalue())["tools"], {})

    def test_health_blocker_prevents_plan_publication(self):
        plan = self.home / "versions.json"
        args = ["policy", "preflight", "--sections", "detect", "--plan", str(plan), "--json"]
        with patch.object(sys, "argv", args), patch.object(policy, "host_checks", return_value=[("FAIL", "disk full")]), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as error:
                policy.main()
        self.assertEqual(error.exception.code, 1)
        self.assertFalse(plan.exists())

    def test_fetch_is_bounded_does_not_leak_tokens(self):
        with patch.dict(os.environ, {"GH_TOKEN": "synthetic-test-only"}), \
                patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], 22, b"", b"sensitive")) as run:
            with self.assertRaisesRegex(ValueError, "API rate limits") as error:
                policy.fetch("https://api.github.com/repos/cli/cli/releases/latest")
        self.assertNotIn("sensitive", str(error.exception))
        self.assertIn("--max-time", run.call_args.args[0])
        self.assertEqual(run.call_args.kwargs["timeout"], 100)
        with patch.object(policy.subprocess, "run", side_effect=subprocess.TimeoutExpired(["Authorization: Bearer synthetic"], 100)):
            with self.assertRaisesRegex(ValueError, "timed out") as error:
                policy.fetch("https://api.github.com/repos/cli/cli/releases/latest")
        self.assertNotIn("synthetic", str(error.exception))

    def test_java_probe_with_build_avoids_false_low_warning_and_orders_builds(self):
        settings = (
            "Property settings:\n"
            "    java.runtime.version = 25.0.5+8-LTS\n"
        )
        entry = {**self.entry("languages.java", "25.0.5+8"), "commands": ["java"], "latest": "25.0.5+8"}
        with patch.object(policy.software, "locate", return_value=("java", "/mock/java")), \
                patch.object(policy.software, "managed_observation", return_value={}), \
                patch.object(policy.software.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", settings)), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(policy.report([entry]), [])
        with patch.object(policy, "ownership_status", return_value="verified-dotfiles"):
            self.assertEqual(policy.planned_action(self.entry("languages.java", "25.0.5+8", "25.0.5+8"))[1], "unchanged")
        self.assertGreater(policy.order("25.0.5.1+1"), policy.order("25.0.5+8"))
        self.assertLess(policy.order("1.2.3-rc1"), policy.order("1.2.3"))
        with patch.object(policy, "get_json", return_value=[
            {"release_name": "jdk-25.0.5+8"},
            {"release_name": "jdk-25.0.5.1+1"},
        ]):
            self.assertEqual(policy.upgrade_candidate("languages.java", "25.0.5+8", "", {}), "25.0.5.1+1")
        with patch.object(policy, "ownership_status", return_value="verified-dotfiles"), \
                patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "")):
            self.assertEqual(policy.planned_action(self.entry("core.github_cli", "1.2.3", "1.2.3-rc1"))[1], "verified-dotfiles")
        pre_entry = {**self.entry("core.github_cli", "1.2.3", "1.2.3-rc1"), "latest": "1.2.3"}
        with patch.object(policy.software, "probe", return_value=("gh", {"version": "1.2.3-rc1"})), \
                contextlib.redirect_stdout(io.StringIO()):
            warnings = policy.report([pre_entry])
        self.assertEqual(len(warnings), 1)
        self.assertEqual(warnings[0]["severity"], "low")

    def test_explicit_requested_allows_cross_major_and_rejects_invalid_releases(self):
        with patch.object(policy, "get_json", return_value=[{"release_name": "jdk-27.0.0+35"}]) as get_json:
            self.assertEqual(policy.upgrade_candidate("languages.java", "25.0.5+8", "", {}, requested="27.0.0+35"), "27.0.0+35")
        self.assertIn("/feature_releases/27/ga", get_json.call_args.args[0])
        with patch.object(policy, "get_json", return_value=[{"release_name": "jdk-27.0.0+35"}]), \
                self.assertRaisesRegex(ValueError, "eligible stable"):
            policy.upgrade_candidate("languages.java", "25.0.5+8", "", {}, requested="27.0.0-ea+1")

        def fetch_kubectl(url):
            if url.endswith("/stable-1.38.txt"):
                return "v1.38.0\n"
            raise ValueError("unavailable")

        with patch.object(policy, "fetch", side_effect=fetch_kubectl):
            self.assertEqual(policy.upgrade_candidate("cloud.kubectl", "1.37.2", "", {}, requested="1.38.0"), "1.38.0")
            with self.assertRaisesRegex(ValueError, "eligible stable"):
                policy.upgrade_candidate("cloud.kubectl", "1.37.2", "", {}, requested="1.38.0-rc.1")
            with self.assertRaisesRegex(ValueError, "eligible stable"):
                policy.upgrade_candidate("cloud.kubectl", "1.37.2", "", {}, requested="9.9.9")

        for ident, repo in (("cloud.terraform", "hashicorp/terraform"),
                            ("cloud.helm", "helm/helm"),
                            ("core.github_cli", "cli/cli")):
            meta = {"source": "github", "repo": repo}
            with self.subTest(ident=ident):
                with patch.object(policy, "get_json", return_value=release("v5.0.0")) as gh_get:
                    self.assertEqual(policy.upgrade_candidate(ident, "1.0.0", "", meta, requested="5.0.0"), "5.0.0")
                self.assertIn(f"/repos/{repo}/releases/tags/v5.0.0", gh_get.call_args.args[0])
                for bad in (release("v5.0.0", draft=True), release("v5.0.0", prerelease=True)):
                    with patch.object(policy, "get_json", return_value=bad), \
                            self.assertRaisesRegex(ValueError, "eligible stable"):
                        policy.upgrade_candidate(ident, "1.0.0", "", meta, requested="5.0.0")

        with patch.object(policy, "fetch", side_effect=[
            '[pkg.rust]\nversion = "1.99.1 (fixture)"\n',
            '[pkg.rust]\nversion = "1.98.0 (fixture)"\n',
        ]):
            self.assertEqual(policy.upgrade_candidate("languages.rust", "1.97.0", "", {}, requested="1.98.0"), "1.98.0")
        with self.assertRaisesRegex(ValueError, "eligible stable"):
            policy.upgrade_candidate("languages.rust", "1.97.0", "", {}, requested="1.99.0-beta.1")

        with patch.object(policy, "get_json", return_value=[{"name": "3.0.0"}, {"name": "2.39.6"}]):
            self.assertEqual(policy.upgrade_candidate("cloud.aws_cli", "2.39.6", "", {}, requested="3.0.0"), "3.0.0")
        with patch.object(policy, "get_json", return_value=[{"name": "2.39.6"}]), \
                patch.object(policy, "fetch", side_effect=ValueError("unavailable")):
            with self.assertRaisesRegex(ValueError, "eligible stable"):
                policy.upgrade_candidate("cloud.aws_cli", "2.39.6", "", {}, requested="9.9.9")

    def test_preflight_appends_runtime_fallbacks_while_preserving_host_path_check(self):
        local_bin = self.home / ".local/bin"
        cargo_bin = self.home / ".cargo/bin"
        npm_prefix = self.home / "custom-npm"
        npm_bin = npm_prefix / "bin"
        for directory in (local_bin, cargo_bin, npm_bin):
            directory.mkdir(parents=True)
        for path, version_text in (
            (local_bin / "uv", "uv 0.11.28"),
            (cargo_bin / "rustc", "rustc 1.99.0"),
            (npm_bin / "tsc", "Version 7.0.2"),
        ):
            path.write_text(f"#!/bin/sh\necho '{version_text}'\n")
            path.chmod(0o755)

        with patch.dict(os.environ, {"PATH": "/usr/bin:/bin", "DOTFILES_NPM_PREFIX": str(npm_prefix)}):
            self.assertEqual(
                policy.runtime_fallback_paths(self.home),
                [
                    str(local_bin),
                    str(npm_bin),
                    str(cargo_bin),
                    str(self.home / ".fzf/bin"),
                    "/usr/local/go/bin",
                ],
            )
            with patch.object(policy.platform, "freedesktop_os_release", return_value={"ID": "ubuntu", "VERSION_ID": "24.04"}), \
                    patch.object(policy.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")):
                args = ["policy", "preflight", "--source", str(ROOT), "--sections", "languages",
                        "--reviewed-baseline", "--json"]
                with patch.object(sys, "argv", args), contextlib.redirect_stdout(io.StringIO()) as output:
                    policy.main()
            self.assertEqual(os.environ["PATH"], "/usr/bin:/bin")

        data = json.loads(output.getvalue())
        self.assertIn(
            ["WARN", "~/.local/bin is absent from PATH; restart the shell after installation"],
            data["checks"],
        )
        self.assertEqual(data["tools"]["languages.uv"]["decision"]["evidence"]["path"], str(local_bin / "uv"))
        self.assertEqual(data["tools"]["languages.rust"]["decision"]["evidence"]["path"], str(cargo_bin / "rustc"))
        self.assertEqual(data["tools"]["languages.typescript"]["decision"]["evidence"]["path"], str(npm_bin / "tsc"))


if __name__ == "__main__":
    unittest.main()
