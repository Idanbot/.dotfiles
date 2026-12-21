#!/usr/bin/env python3
"""Real Chezmoi decisions after source, content, permissions, or symlink drift."""

import os
import functools
import hashlib
import http.server
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import threading
import unittest

ROOT = (
    Path(sys.argv.pop(1)).resolve()
    if len(sys.argv) > 1
    else Path(__file__).resolve().parents[1]
)


@unittest.skipUnless(shutil.which("chezmoi"), "chezmoi required")
class DriftTests(unittest.TestCase):
    def test_skipped_external_archive_children_preserve_their_subtree(self):
        overlay = self.source / "dot_fixture/custom/plugins/my-functions/overlay.txt"
        overlay.parent.mkdir(parents=True)
        overlay.write_text("repository overlay\n")
        archive = self.root / "fixture.tar.gz"
        with tarfile.open(archive, "w:gz") as stream:
            item = tarfile.TarInfo("file.txt")
            payload = b"managed external\n"
            item.size = len(payload)
            stream.addfile(item, io.BytesIO(payload))
        handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(self.root))
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
        for exact in (False, True):
            with self.subTest(exact=exact):
                # Chezmoi forbids source overlays beneath an exact archive.
                if exact:
                    shutil.rmtree(self.source / "dot_fixture")
                descriptor = {"type": "archive", "exact": exact,
                              "url": f"http://127.0.0.1:{server.server_port}/fixture.tar.gz",
                              "checksum": {"sha256": checksum}}
                externals = {".fixture": descriptor,
                             ".new-parent/plugins/plugin": {**descriptor, "exact": False}}
                if not exact:
                    externals[".fixture/custom/plugins/another"] = {**descriptor, "exact": False}
                (self.source / ".chezmoiexternal.yaml").write_text(json.dumps(externals))
                args = ["chezmoi", "apply", f"--source={self.source}", "--exclude=scripts", "--force"]
                initial = subprocess.run(args, env=self.env, capture_output=True, text=True)
                self.assertEqual(initial.returncode, 0, initial.stderr)
                shutil.rmtree(self.home / ".new-parent")
                child = self.home / ".fixture/file.txt"
                child.write_text("local sentinel\n")
                child.chmod(0o640)
                extra = self.home / ".fixture/local-only.txt"
                extra.write_text("keep exact-removal sentinel\n")
                before = child.stat()
                script = '''set -euo pipefail
source "$1/scripts/conflicts.sh"
log_info() { :; }; log_warn() { :; }; log_skip() { :; }; log_success() { :; }
log_error() { printf '%s\\n' "$*" >&2; }
read_user() { printf -v "$2" s; }
CHEZMOI_STATUS_OUTPUT="$(chezmoi status --source="$CHEZMOI_SOURCE" --exclude=scripts)"
dotfiles_apply_selected_conflicts
'''
                for policy in ("skip", "backup"):
                    env = {**self.env, "DOTFILES_CONFLICT_POLICY": policy,
                           "CONFLICT_AUTO_APPROVE": "true" if policy == "skip" else "false"}
                    result = subprocess.run(["bash", "-c", script, "_", str(ROOT)], env=env,
                                            capture_output=True, text=True, timeout=20)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(child.read_text(), "local sentinel\n")
                    self.assertEqual(child.stat().st_mode, before.st_mode)
                    self.assertEqual(child.stat().st_ino, before.st_ino)
                    self.assertTrue(extra.exists())
                    self.assertEqual((self.home / ".new-parent/plugins/plugin/file.txt").read_bytes(), payload)
                    if policy == "skip":
                        shutil.rmtree(self.home / ".new-parent")
                accepted = subprocess.run(
                    ["bash", "-c", script.replace('read_user() { printf -v "$2" s; }',
                                                 'read_user() { printf -v "$2" a; }'), "_", str(ROOT)],
                    env=self.env, capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(accepted.returncode, 0, accepted.stderr)
                self.assertEqual(child.read_bytes(), payload)
                if not exact:
                    self.assertEqual((self.home / ".fixture/custom/plugins/my-functions/overlay.txt").read_text(), "repository overlay\n")

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / "home"
        self.source = self.root / "source"
        self.home.mkdir()
        self.source.mkdir()
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "CHEZMOI_SOURCE": str(self.source),
            "CONFLICT_AUTO_APPROVE": "false",
            "NO_COLOR": "1",
        }
        self.managed = self.source / "dot_zshrc"
        self.managed.write_text("export MANAGED_VALUE=old\n")
        self.chezmoi("apply", "--force")
        self.target = self.home / ".zshrc"
        self.target.write_text("export MANAGED_VALUE=local\nexport KEEP_LOCAL=yes\n")
        self.target.chmod(0o640)
        self.managed.write_text("export MANAGED_VALUE=new\n")
        self.preserved = {}
        for relative in (
            ".zsh_history",
            ".bash_history",
            ".ssh/config.local",
            ".config/dotfiles/local.zsh",
        ):
            path = self.home / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("local sentinel\n")
            path.chmod(0o600)
            self.preserved[path] = (path.read_bytes(), path.stat().st_mode)

    def chezmoi(self, *arguments):
        return subprocess.run(
            [
                "chezmoi",
                f"--source={self.source}",
                "--exclude=scripts,externals",
                *arguments,
            ],
            env=self.env,
            capture_output=True,
            text=True,
            check=True,
        )

    def decide(self, answer):
        sources = {
            path: path.read_bytes() for path in self.source.rglob("*") if path.is_file()
        }
        script = """set -euo pipefail
source "$1/scripts/conflicts.sh"
log_info() { :; }; log_success() { :; }; log_warn() { :; }; log_skip() { :; }
log_error() { printf '%s\\n' "$*" >&2; }
read_user() { local prompt="$1" destination="$2" selected_choice; IFS= read -r selected_choice || return 1; printf -v "$destination" '%s' "$selected_choice"; }
CHEZMOI_STATUS_OUTPUT="$(chezmoi status --source="$CHEZMOI_SOURCE" --exclude=scripts,externals)"
export CHEZMOI_STATUS_OUTPUT
dotfiles_apply_selected_conflicts
"""
        result = subprocess.run(
            ["bash", "-c", script, "_", str(ROOT)],
            env=self.env,
            input=answer,
            capture_output=True,
            text=True,
            cwd=self.source,
        )
        for path, expected in self.preserved.items():
            self.assertEqual(
                expected, (path.read_bytes(), path.stat().st_mode), str(path)
            )
        for path, content in sources.items():
            self.assertEqual(content, path.read_bytes())
        self.assertFalse(list(self.home.rglob(".dotfiles-merge.*")))
        return result

    def test_skip_and_quit_preserve_local_config_exactly(self):
        before = (self.target.read_bytes(), self.target.stat().st_mode)
        self.assertEqual(0, self.decide("s\n").returncode)
        self.assertEqual(before, (self.target.read_bytes(), self.target.stat().st_mode))
        for choice in ("q\n", ""):
            self.assertEqual(130, self.decide(choice).returncode)
            self.assertEqual(
                before, (self.target.read_bytes(), self.target.stat().st_mode)
            )

    def test_explicit_replace_repairs_drift_and_converges(self):
        self.assertEqual(0, self.decide("r\n").returncode)
        self.assertEqual(self.managed.read_text(), self.target.read_text())
        self.assertFalse(self.chezmoi("status").stdout.strip())
        before = (self.target.read_bytes(), self.target.stat().st_mode)
        self.assertEqual(0, self.decide("").returncode)
        self.assertEqual(before, (self.target.read_bytes(), self.target.stat().st_mode))

    def test_append_merge_is_repeatable_and_preserves_local_lines(self):
        merged = self.decide("m\n")
        self.assertEqual(0, merged.returncode, merged.stderr)
        before = self.target.read_bytes()
        self.assertIn(b"export KEEP_LOCAL=yes", before)
        self.assertIn(b"export MANAGED_VALUE=new", before)
        self.assertEqual(0o640, self.target.stat().st_mode & 0o777)
        repeated = self.decide("m\n")
        self.assertEqual(0, repeated.returncode, repeated.stderr)
        self.assertEqual(before, self.target.read_bytes())

    def test_source_updates_refresh_merge_without_duplicating_local_content(self):
        self.assertEqual(0, self.decide("m\n").returncode)
        with self.target.open("a") as stream:
            stream.write("export ADDED_LATER=yes\n")
        self.managed.write_text("export MANAGED_VALUE=newest\n")
        refreshed = self.decide("m\n")
        self.assertEqual(0, refreshed.returncode, refreshed.stderr)
        content = self.target.read_text()
        self.assertTrue(content.startswith(self.managed.read_text()))
        self.assertEqual(1, content.count("export KEEP_LOCAL=yes"))
        self.assertEqual(1, content.count("export ADDED_LATER=yes"))
        self.assertEqual(1, content.count("# >>> dotfiles merged local content"))
        self.assertNotIn("export MANAGED_VALUE=new\n", content)
        self.assertEqual(0o640, self.target.stat().st_mode & 0o777)

    def test_invalid_merge_preserves_destination_and_cleans_temporary_files(self):
        self.managed.write_text("if then\n")
        before = (self.target.read_bytes(), self.target.stat().st_mode)
        rejected = self.decide("m\n")
        self.assertNotEqual(0, rejected.returncode)
        self.assertEqual(before, (self.target.read_bytes(), self.target.stat().st_mode))

    def test_retargeted_symlink_is_not_followed_or_replaced_on_skip(self):
        foreign = self.root / "foreign.zsh"
        foreign.write_text("external configuration\n")
        self.target.unlink()
        self.target.symlink_to(foreign)
        self.assertEqual(0, self.decide("s\n").returncode)
        self.assertTrue(self.target.is_symlink())
        self.assertEqual(foreign, self.target.resolve())
        self.assertEqual("external configuration\n", foreign.read_text())

    def test_private_mode_drift_requires_a_choice(self):
        self.managed.unlink()
        self.target.unlink()
        source = self.source / "private_dot_ssh/private_config"
        source.parent.mkdir()
        source.write_text("Host fixture\n  HostName fixture.invalid\n")
        self.chezmoi("apply", "--force")
        target = self.home / ".ssh/config"
        target.chmod(0o644)
        self.assertEqual(0, self.decide("s\n").returncode)
        self.assertEqual(0o644, target.stat().st_mode & 0o777)
        self.assertEqual(0, self.decide("r\n").returncode)
        self.assertEqual(0o600, target.stat().st_mode & 0o777)


if __name__ == "__main__":
    unittest.main()
