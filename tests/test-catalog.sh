#!/usr/bin/env bash
# Catalog coverage, offline queries, bounded probes, picker, and dot routing.
set -euo pipefail
DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 - "$DOTFILES_DIR" <<'PYTEST'
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
spec = importlib.util.spec_from_file_location("catalog", root / "scripts/catalog.py")
catalog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(catalog)


class CatalogTests(unittest.TestCase):
    def test_real_isolation_blocks_network_and_host_files_when_available(self):
        invocation = catalog.isolated_command(sys.executable, ["-c", "print('sandbox-ready')"])
        if invocation is None:
            if os.environ.get("DOTFILES_REQUIRE_ISOLATION") == "1":
                self.fail("Required Bubblewrap is missing")
            self.skipTest("Bubblewrap unavailable; refusal path tested separately")
        available = subprocess.run(invocation, capture_output=True, timeout=5)
        if available.returncode:
            if os.environ.get("DOTFILES_REQUIRE_ISOLATION") == "1":
                self.fail("Required namespace isolation unavailable")
            self.skipTest("Namespaces blocked; refusal path tested separately")
        private = Path(self.temp.name) / "private"
        private.write_text("synthetic-secret")
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            code = '''import os,pathlib,socket,sys
assert os.environ['HOME'] == '/home/probe'
assert 'SYNTHETIC_SECRET' not in os.environ
assert not pathlib.Path(sys.argv[1]).exists()
try:
 pathlib.Path('/usr/probe-write').write_text('forbidden')
except OSError: pass
else: raise AssertionError('host filesystem writable')
try:
 socket.create_connection(('127.0.0.1',int(sys.argv[2])),timeout=.2)
except OSError: pass
else: raise AssertionError('host network reachable')
print('isolated 1.2.3')
'''
            args = catalog.isolated_command(sys.executable, ["-c", code, str(private), str(listener.getsockname()[1])])
            result = subprocess.run(args, capture_output=True, timeout=5, env={**os.environ, "SYNTHETIC_SECRET": "hidden"})
        self.assertEqual(result.returncode, 0)
        self.assertEqual(private.read_text(), "synthetic-secret")
        hanging = catalog.isolated_command(sys.executable, ["-c",
            "import subprocess,time;subprocess.Popen(['sleep','60']);time.sleep(60)"])
        started = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired):
            subprocess.run(hanging, capture_output=True, timeout=.2)
        self.assertLess(time.monotonic() - started, 3)

    def test_isolation_unavailable_never_executes_the_tool(self):
        with patch.object(catalog, "locate", return_value=("gh", "/fixture/gh")), \
                patch.object(catalog.shutil, "which", return_value=None), \
                patch.object(catalog.subprocess, "run", side_effect=AssertionError("unrestricted execution")), \
                patch.object(catalog, "managed_observation", side_effect=AssertionError("managed process")):
            self.assertEqual(catalog.probe({"id": "core.github_cli"}, isolated=True)[1]["probe"], "isolation-unavailable")

    def test_isolation_failure_has_no_host_fallback(self):
        with patch.object(catalog, "locate", return_value=("gh", "/fixture/gh")), \
                patch.object(catalog.shutil, "which", return_value="/usr/bin/bwrap"), \
                patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "namespace blocked")) as run, \
                patch.object(catalog, "managed_observation", side_effect=AssertionError("managed process")):
            result = catalog.probe({"id": "core.github_cli"}, isolated=True)[1]
            self.assertEqual(result["probe"], "isolation-or-probe-failed")
            self.assertEqual(run.call_count, 1)
            args = run.call_args.args[0]
            self.assertIn("--unshare-all", args)
            self.assertIn("--clearenv", args)
            self.assertNotIn("--share-net", args)
            self.assertEqual(run.call_args.kwargs["env"], {"PATH": "/usr/bin:/bin", "NO_COLOR": "1"})

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.state = Path(self.temp.name) / "state"
        self.env = {**os.environ, "DOTFILES_STATE_DIR": str(self.state), "DOTFILES_SOURCE_DIR": str(root)}

    def query(self, *args):
        return subprocess.run([sys.executable, str(root / "scripts/catalog.py"), *args],
                              env=self.env, text=True, capture_output=True, check=True)

    def test_readme_installer_examples_use_supported_flags(self):
        readme = (root / "README.md").read_text()
        examples = re.findall(r"\./scripts/(install\.sh|e2e-shell\.sh) ([^\n]+)", readme)
        self.assertTrue(examples)
        help_by_script = {}
        for script, arguments in examples:
            if script not in help_by_script:
                help_by_script[script] = subprocess.run(
                    ["bash", str(root / "scripts" / script), "--help"], env=self.env,
                    capture_output=True, text=True, check=True, timeout=10).stdout
            for token in shlex.split(arguments):
                if token.startswith("--"):
                    with self.subTest(script=script, flag=token):
                        self.assertIn(token.split("=", 1)[0], help_by_script[script])

    def test_distro_yq_examples_execute_on_synthetic_yaml(self):
        entry = next(item for item in catalog.catalog() if item["id"] == "core.yq")
        fixture = Path(self.temp.name)
        for filename in ("compose.yaml", "config.yaml"):
            (fixture / filename).write_text("services: [api]\n")
        for example in entry["examples"]:
            with self.subTest(command=example["command"]):
                completed = subprocess.run(shlex.split(example["command"]), cwd=fixture,
                                           capture_output=True, text=True, timeout=5)
                self.assertEqual(completed.returncode, 0, completed.stderr)
                self.assertIn("api", completed.stdout)

    def test_coverage_and_tags(self):
        entries = catalog.catalog()
        ids = {entry["id"] for entry in entries}
        manifest, _ = catalog.load_repository(root)
        for section, tools in manifest.items():
            self.assertTrue({f"{section}.{tool}" for tool in tools} <= ids)
        self.assertEqual(len(ids), len(entries))
        for entry in entries:
            self.assertGreater(len(entry["description"].split()), 2, entry["id"])
            self.assertTrue(not entry["commands"] or set(entry["commands"]) <= set(entry.get("binary_descriptions", {})), entry["id"])
            self.assertTrue(not entry["commands"] or entry.get("examples"), entry["id"])
            for example in entry.get("examples", []):
                self.assertIsInstance(example, dict, entry["id"])
                self.assertTrue(example.get("command"), entry["id"])
                self.assertGreater(len(example.get("description", "").split()), 2, entry["id"])
        usql = next(entry for entry in entries if entry["id"] == "database.usql")
        self.assertTrue({"db", "database", "rdb", "rdbms", "postgresql"} <= set(usql["tags"]))
        self.assertEqual(usql["upstream"], "https://github.com/xo/usql")
        atuin = next(entry for entry in entries if entry["id"] == "history.atuin")
        self.assertIn("shell history", atuin["description"])
        self.assertEqual(atuin["binary_descriptions"]["atuin"], "Shell history database, sync client, and search UI")

    def test_mcp_servers_are_unmanaged_inventory_only(self):
        manifest, metadata = catalog.load_repository(root)
        entries = {entry["id"]: entry for entry in catalog.catalog()}
        for name in ("serena", "context_mode"):
            self.assertNotIn(name, manifest["ai_tools"])
            self.assertNotIn(name, metadata["ai_tools"])
            self.assertEqual(entries[f"ai_tools.{name}"]["requested"], "unmanaged")
            self.assertEqual(entries[f"ai_tools.{name}"]["owner"], "unmanaged")

    def test_offline_search_filters_and_details(self):
        result = json.loads(self.query("postgresql", "--available", "--json").stdout)
        self.assertIn("database.usql", [entry["id"] for entry in result])
        result = json.loads(self.query("--category", "languages", "--available", "--json").stdout)
        self.assertTrue(result)
        self.assertTrue(all(entry["category"] == "languages" for entry in result))
        result = json.loads(self.query("--tag", "vpn", "--available", "--json").stdout)
        self.assertIn("network.tailscale", [entry["id"] for entry in result])
        result = json.loads(self.query("prior", "entries", "--available", "--json").stdout)
        self.assertIn("history.atuin", [entry["id"] for entry in result])
        self.assertFalse(self.state.exists())
        self.assertIn("Example (not executed)", self.query("show", "database.usql").stdout)
        atuin_details = self.query("show", "history.atuin").stdout
        self.assertIn("atuin: Shell history", atuin_details)
        self.assertIn("Find prior history entries", atuin_details)

    def test_queries_never_probe_and_stale_path(self):
        self.state.mkdir()
        (self.state / "catalog.json").write_text(json.dumps({"schema": 1, "entries": {"core.fzf": {"path": "/old/fzf", "version": "9.9"}}}))
        with patch.dict(os.environ, self.env), patch.object(catalog, "locate", return_value=("fzf", "/new/fzf")), patch.object(catalog.subprocess, "run", side_effect=AssertionError("query executed binary")):
            entries = catalog.view(catalog.catalog())
            self.assertIsNone(next(entry for entry in entries if entry["id"] == "core.fzf")["installed_version"])

    def test_probe_arguments_and_timeout(self):
        entry = {"id": "cloud.kubectl", "commands": ["kubectl"]}
        with patch.object(catalog, "locate", return_value=("kubectl", "/mock/kubectl")), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, '{"clientVersion":{"gitVersion":"v1.37.1"}}', "")) as run:
            self.assertEqual(catalog.probe(entry)[1]["version"], "1.37.1")
            self.assertEqual(run.call_args.args[0], ["/mock/kubectl", "version", "--client", "-o", "json"])
            self.assertEqual(run.call_args.kwargs["timeout"], 3)
        with patch.object(catalog, "locate", return_value=("kubectl", "/mock/kubectl")), patch.object(catalog.subprocess, "run", side_effect=subprocess.TimeoutExpired("kubectl", 3)):
            self.assertEqual(catalog.probe(entry)[1]["probe"], "timeout")
        with patch.object(catalog, "locate", return_value=("kubectl", "/mock/kubectl")), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "failure")):
            self.assertEqual(catalog.probe(entry)[1]["probe"], "failed")
        with patch.object(catalog, "locate", return_value=("wg", "/mock/wg")), patch.object(catalog.subprocess, "run", side_effect=AssertionError("unsafe probe")):
            self.assertEqual(catalog.probe(entry)[1]["probe"], "not-supported")

    def test_server_metadata_avoids_launching_mcp(self):
        root = Path(self.temp.name) / "context-mode"
        (root / "bin").mkdir(parents=True)
        (root / "package.json").write_text(json.dumps({"name": "context-mode", "version": "1.0.169"}))
        binary = root / "bin/server.js"
        binary.write_text("must not execute")
        with patch.object(catalog, "locate", return_value=("context-mode", str(binary))), \
                patch.object(catalog.subprocess, "run", side_effect=AssertionError("MCP was started")):
            record = catalog.probe({"id": "ai_tools.context_mode"})[1]
        self.assertEqual(record["version"], "1.0.169")
        self.assertEqual(record["probe"], "package-metadata")
        (root / "package.json").write_text('{}')
        with patch.object(catalog, "locate", return_value=("context-mode", str(binary))), \
                patch.object(catalog.subprocess, "run", side_effect=AssertionError("MCP was started")):
            self.assertEqual(catalog.probe({"id": "ai_tools.context_mode"})[1]["probe"], "metadata-unavailable")

    def test_managed_python_and_tmuxp_are_separate_from_path(self):
        entry = {"id": "languages.python", "requested": "3.14.9"}
        with patch.object(catalog.shutil, "which", return_value="/mock/uv"), \
                patch.object(catalog.subprocess, "run", side_effect=[
                    subprocess.CompletedProcess([], 0, "/managed/python3\n", ""),
                    subprocess.CompletedProcess([], 0, "Python 3.14.9\n", "")]):
            self.assertEqual(catalog.managed_observation(entry)["managed_version"], "3.14.9")
        self.state.mkdir()
        (self.state / "installed.tsv").write_text("tmuxp\t1.74.0\tuvx\ttmuxp==1.74.0\n")
        with patch.dict(os.environ, self.env):
            result = catalog.managed_observation({"id": "terminal.tmuxp", "requested": "1.74.0"})
        self.assertEqual(result["managed_version"], "1.74.0")
        self.assertIn("request", result["managed_source"])

    def test_serena_metadata_is_read_without_executing_launcher(self):
        root = Path(self.temp.name) / "tools/serena-agent"
        binary = root / "bin/serena"
        binary.parent.mkdir(parents=True)
        binary.write_text("must not execute")
        metadata = root / "lib/python3.13/site-packages/serena_agent-1.7.0.dist-info/METADATA"
        metadata.parent.mkdir(parents=True)
        metadata.write_text("Name: serena-agent\nVersion: 1.7.0\n")
        self.assertEqual(catalog.server_package_version("serena", str(binary)), "1.7.0")

    def test_json_probe_uses_cli_field_not_component_version(self):
        fixtures = [
            ("gcloud", {"bundled-python3-unix": "3.14.0", "Google Cloud SDK": "600.0.0"}, "600.0.0"),
            ("az", {"extensions": {"other": "99.0.0"}, "azure-cli": "2.91.0"}, "2.91.0"),
            ("kubectl", {"kustomizeVersion": "v5.9.0", "clientVersion": {"gitVersion": "v1.37.1"}}, "1.37.1"),
            ("terraform", {"provider_selections": {"example": "99.0.0"}, "terraform_version": "1.16.5"}, "1.16.5"),
        ]
        for command, data, expected in fixtures:
            entry = {"id": command, "commands": [command]}
            with patch.object(catalog, "locate", return_value=(command, "/mock/" + command)), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, json.dumps(data), "")):
                self.assertEqual(catalog.probe(entry)[1]["version"], expected)
        with patch.object(catalog, "locate", return_value=("az", "/mock/az")), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "not json", "")):
            self.assertIsNone(catalog.probe({"id": "az", "commands": ["az"]})[1]["version"])

    def test_fzf_external_path_and_nonstandard_version_probes(self):
        home = Path(self.temp.name) / "home"
        binary = home / ".fzf/bin/fzf"
        binary.parent.mkdir(parents=True)
        binary.write_text("#!/bin/sh\necho 0.74.5\n")
        binary.chmod(0o755)
        with patch.object(catalog.shutil, "which", return_value=None), patch.object(catalog.Path, "home", return_value=home):
            self.assertEqual(catalog.locate({"commands": ["fzf"]}), ("fzf", str(binary)))
        self.assertEqual(catalog.PROBES["k9s"], ["version", "--short"])
        self.assertEqual(catalog.PROBES["kubecolor"], ["--kubecolor-version"])
        self.assertEqual(catalog.PROBES["java"], ["-XshowSettings:properties", "-version"])

    def test_java_probe_captures_build_metadata_and_fallbacks(self):
        entry = {"id": "languages.java", "commands": ["java"]}
        cases = [
            (
                'Property settings:\n'
                '    java.home = /home/user/.local/share/dotfiles/tools/java/current\n'
                '    java.runtime.version = 25.0.5+8-LTS\n',
                'openjdk version "25.0.5" 2026-10-20\n',
                "25.0.5+8",
            ),
            (
                "Property settings:\n    java.runtime.version = 25.0.5.1+1-LTS\n",
                "",
                "25.0.5.1+1",
            ),
            (
                "Property settings:\n    java.runtime.version = 25+36-LTS\n",
                "",
                "25.0.0+36",
            ),
            (
                "",
                'openjdk version "25.0.5" 2026-10-20\n'
                'OpenJDK Runtime Environment Temurin-25.0.5+8 (build 25.0.5+8-LTS, mixed mode)\n',
                "25.0.5+8",
            ),
            ("", "99.99.99\n", "99.99.99"),
        ]
        for stderr, stdout, expected in cases:
            with self.subTest(expected=expected), \
                    patch.object(catalog, "locate", return_value=("java", "/mock/java")), \
                    patch.object(catalog, "managed_observation", return_value={}), \
                    patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, stdout, stderr)) as run:
                self.assertEqual(catalog.probe(entry)[1]["version"], expected)
                self.assertEqual(run.call_args.args[0], ["/mock/java", "-XshowSettings:properties", "-version"])

    def test_refresh_private_snapshot(self):
        with patch.dict(os.environ, self.env), patch.object(catalog, "probe", return_value=("fixture.tool", {"version": "1.2.3", "path": "/mock/tool"})):
            catalog.refresh([{"id": "fixture.tool"}])
        path = self.state / "catalog.json"
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        self.assertEqual(json.loads(path.read_text())["schema"], 1)

    def test_cached_version_invalidated_by_binary_change(self):
        binary = Path(self.temp.name) / "node"
        binary.write_text("#!/bin/sh\nprintf 'v26.11.1\\n'\n")
        binary.chmod(0o700)
        entry = {"id": "languages.node", "commands": ["node"]}
        with patch.dict(os.environ, self.env), patch.object(catalog, "locate", return_value=("node", str(binary))):
            catalog.refresh([entry])
            observed = catalog.view(catalog.catalog())
            self.assertEqual(next(item for item in observed if item["id"] == "languages.node")["installed_version"], "26.11.1")
            binary.write_text("#!/bin/sh\nprintf 'v26.12.0 changed\\n'\n")
            observed = catalog.view(catalog.catalog())
            self.assertIsNone(next(item for item in observed if item["id"] == "languages.node")["installed_version"])

    def test_picker_preview_and_cancel(self):
        with patch.object(sys, "argv", ["catalog", "--available", "--pick", "postgresql"]), patch.object(catalog.shutil, "which", return_value="/mock/fzf"), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 130, "")) as run:
            self.assertEqual(catalog.main(), 0)
            command = run.call_args.args[0]
            self.assertIn("show {1}", command[command.index("--preview") + 1])
            self.assertIn("database.usql", run.call_args.kwargs["input"])
        with patch.object(sys, "argv", ["catalog", "--available", "--pick", "postgresql"]), patch.object(catalog.shutil, "which", return_value="/mock/fzf"), patch.object(catalog.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "database.usql\tdescription\n")), patch.object(catalog, "details") as details:
            self.assertEqual(catalog.main(), 0)
            self.assertEqual(details.call_args.args[0]["id"], "database.usql")

    def test_installed_default_and_empty_picker(self):
        with patch.object(sys, "argv", ["catalog", "--json"]), patch.object(catalog, "locate", return_value=(None, None)), patch("builtins.print") as output:
            self.assertEqual(catalog.main(), 0)
            self.assertEqual(output.call_args.args[0], "[]")
        with patch.object(sys, "argv", ["catalog", "--available", "--pick", "does-not-exist"]), patch.object(catalog.shutil, "which", return_value="/mock/fzf"), patch.object(catalog.subprocess, "run", side_effect=AssertionError("empty picker launched")):
            self.assertEqual(catalog.main(), 0)

    def test_dot_routing(self):
        for subcommand in ("tools", "catalog"):
            result = subprocess.run(["bash", str(root / "dot_local/bin/executable_dot"), subcommand, "--available", "--json"], env=self.env, capture_output=True, text=True, check=True)
            self.assertIn("ai_tools.omp", [entry["id"] for entry in json.loads(result.stdout)])

    def test_invalid_snapshot_has_recovery_message(self):
        self.state.mkdir()
        (self.state / "catalog.json").write_text('[]')
        result = subprocess.run([sys.executable, str(root / "scripts/catalog.py"), "--json"], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("dot tools refresh", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_real_fzf_filter(self):
        if not catalog.shutil.which("fzf"):
            self.skipTest("fzf is unavailable")
        self.env["FZF_DEFAULT_OPTS"] = "--filter=database.usql"
        result = self.query("--available", "--pick", "postgresql")
        self.assertIn("database.usql", result.stdout)
        self.assertIn("Tags:", result.stdout)

    def test_ssh_local_precedence_without_connecting(self):
        ssh = "/usr/bin/ssh"
        if not Path(ssh).exists():
            self.skipTest("OpenSSH client is unavailable")
        directory = Path(self.temp.name)
        overlay = directory / "config.local"
        overlay.write_text("Host rpi4\n    User local-user\n    Port 2222\n")
        overlay.chmod(0o600)
        config = directory / "config"
        rendered = subprocess.check_output(
            ["bash", str(root / "tests/fixtures/render-ssh-config.sh"), str(root)], text=True
        )
        self.assertIn(".ssh/config.local", (root / ".chezmoiignore").read_text())
        config.write_text(rendered.replace("Include ~/.ssh/config.local", f"Include {overlay}"))
        result = subprocess.run([ssh, "-G", "-F", str(config), "rpi4"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("user local-user\n", result.stdout)
        self.assertIn("port 2222\n", result.stdout)
        self.assertIn('proxycommand "$HOME/.local/bin/cloudflare-ssh" proxy "%h" "%n"\n', result.stdout)
        self.assertIn("proxyusefdpass yes\n", result.stdout)

    def test_fd_and_bat_probe_both_command_names_and_dot_privacy_has_no_audit(self):
        entries = {entry["id"]: entry for entry in catalog.catalog()}
        self.assertEqual(entries["core.fd"]["commands"], ["fd", "fdfind"])
        self.assertEqual(entries["core.bat"]["commands"], ["bat", "batcat"])
        for ident, preferred, fallback in (
            ("core.fd", "fd", "fdfind"),
            ("core.bat", "bat", "batcat"),
        ):
            bindir = Path(self.temp.name) / f"bin-{preferred}"
            bindir.mkdir(parents=True)
            (bindir / fallback).write_text("#!/bin/sh\necho 1.0\n")
            (bindir / fallback).chmod(0o755)
            with patch.dict(os.environ, {"PATH": str(bindir)}):
                self.assertEqual(catalog.locate(entries[ident]), (fallback, str(bindir / fallback)))
                (bindir / preferred).write_text("#!/bin/sh\necho 2.0\n")
                (bindir / preferred).chmod(0o755)
                self.assertEqual(catalog.locate(entries[ident]), (preferred, str(bindir / preferred)))
        privacy_examples = [ex["command"] for ex in entries["ai_tools.dot_privacy"]["examples"]]
        self.assertIn("dot-privacy", privacy_examples)
        self.assertTrue(all("dot-privacy audit" not in cmd for cmd in privacy_examples))

    def test_ast_grep_ignores_system_sg_and_newgrp_symlinks(self):
        entry = next(item for item in catalog.catalog() if item["id"] == "core.ast_grep")
        self.assertEqual(entry["commands"], ["ast-grep", "sg"])

        if Path("/usr/bin/sg").exists() and not catalog.shutil.which("ast-grep", path="/usr/bin:/bin"):
            with patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}):
                self.assertEqual(catalog.locate(entry), (None, None))

        bindir = Path(self.temp.name) / "ast-grep-bin"
        bindir.mkdir(parents=True)
        newgrp = bindir / "newgrp"
        newgrp.write_text("#!/bin/sh\nexit 0\n")
        newgrp.chmod(0o755)
        sg_link = bindir / "sg"
        sg_link.symlink_to(newgrp)
        with patch.dict(os.environ, {"PATH": str(bindir)}):
            self.assertEqual(catalog.locate(entry), (None, None))

        sg_link.unlink()
        sg_link.write_text("#!/bin/sh\necho ast-grep 0.51.3\n")
        sg_link.chmod(0o755)
        with patch.dict(os.environ, {"PATH": f"{bindir}:/usr/bin:/bin"}):
            self.assertEqual(catalog.locate(entry), ("sg", str(sg_link)))

        ast_grep_bin = bindir / "ast-grep"
        ast_grep_bin.write_text("#!/bin/sh\necho ast-grep 0.51.3\n")
        ast_grep_bin.chmod(0o755)
        with patch.dict(os.environ, {"PATH": f"{bindir}:/usr/bin:/bin"}):
            self.assertEqual(catalog.locate(entry), ("ast-grep", str(ast_grep_bin)))


unittest.main(argv=[sys.argv[0]], verbosity=2)
PYTEST
