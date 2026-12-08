#!/usr/bin/env python3
"""Unit tests for dot_config/dotfiles/cloud_context.py."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "cloud_context", ROOT / "dot_config/dotfiles/cloud_context.py"
)
assert SPEC is not None and SPEC.loader is not None
cloud_context = importlib.util.module_from_spec(SPEC)
sys.modules["cloud_context"] = cloud_context
SPEC.loader.exec_module(cloud_context)


def write_exec(path: Path, body: str) -> Path:
    path.write_text(f"#!/usr/bin/env bash\nset -euo pipefail\n{body}\n", encoding="utf-8")
    path.chmod(0o755)
    return path


class CloudContextUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="cloud-context-unit-")
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / "home"
        self.home.mkdir()
        self.bin_dir = Path(self.temp.name) / "bin"
        self.bin_dir.mkdir()
        self.base_env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
        }

    def run_cli(
        self, args: list[str], extra_env: dict[str, str] | None = None
    ) -> tuple[int, str, str]:
        env = {**self.base_env, **(extra_env or {})}
        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            patch.dict(os.environ, env, clear=True),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            try:
                rc = cloud_context.main(args)
            except cloud_context.CliError as error:
                if str(error):
                    print(error, file=sys.stderr)
                rc = error.code
        return rc, stdout.getvalue(), stderr.getvalue()

    def test_empty_xdg_vars_fall_back_to_home(self) -> None:
        env = {
            **self.base_env,
            "XDG_CONFIG_HOME": "",
            "XDG_STATE_HOME": "",
            "CLOUD_CONTEXT_ENV_OUTPUT": "",
            "CLOUD_CONTEXT_SESSION_ID": "",
        }
        with patch.dict(os.environ, env, clear=True):
            paths = cloud_context.Paths.from_env()
        self.assertEqual(paths.config_root, self.home / ".config/dotfiles/cloud-contexts")
        self.assertEqual(paths.state_root, self.home / ".local/state/dotfiles")
        self.assertEqual(paths.aws_env, self.home / ".local/state/dotfiles/cloud-context.env")
        self.assertEqual(
            paths.test_env, self.home / ".local/state/dotfiles/cloud-context-test.env"
        )
        self.assertEqual(paths.session_id, "cli")

    def test_invalid_session_id_rejected(self) -> None:
        for bad in ("../escape", "a/b", ".hidden", "x" * 129):
            with self.subTest(bad=bad):
                rc, _, err = self.run_cli(
                    ["--status"], {"CLOUD_CONTEXT_SESSION_ID": bad}
                )
                self.assertEqual(rc, 2)
                self.assertIn("Invalid CLOUD_CONTEXT_SESSION_ID", err)

    def test_per_session_isolation_and_clean_teardown(self) -> None:
        out_a = Path(self.temp.name) / "pane-a.env"
        out_b = Path(self.temp.name) / "pane-b.env"
        env_a = {
            "AWS_PROFILE": "prod",
            "KUBECONFIG": "/orig/a",
            "CLOUD_CONTEXT_SESSION_ID": "pane-a",
            "CLOUD_CONTEXT_ENV_OUTPUT": str(out_a),
        }
        env_b = {
            "AWS_PROFILE": "dev",
            "CLOUD_CONTEXT_SESSION_ID": "pane-b",
            "CLOUD_CONTEXT_ENV_OUTPUT": str(out_b),
        }

        rc, _, err = self.run_cli(["--test", "all", "--yes"], env_a)
        self.assertEqual(rc, 0, err)
        test_root = self.home / ".local/state/dotfiles/cloud-context-test"
        self.assertTrue((test_root / "sessions/pane-a/original-env.json").is_file())
        self.assertIn("export AWS_PROFILE=cloud-context-test", out_a.read_text())

        # Pane B clearing before enabling never touches Pane A or creates Pane B env.
        rc, out, _ = self.run_cli(["--test-clear"], env_b)
        self.assertEqual(rc, 0)
        self.assertIn("No fake cloud contexts are active", out)
        self.assertFalse(out_b.exists())
        self.assertTrue((test_root / "sessions/pane-a/original-env.json").is_file())

        # Pane B activates its own fake AWS context, then clears only itself.
        rc, _, err = self.run_cli(["--test", "aws", "--yes"], env_b)
        self.assertEqual(rc, 0, err)
        self.assertTrue((test_root / "sessions/pane-b/original-env.json").is_file())
        rc, _, err = self.run_cli(["--test-clear"], env_b)
        self.assertEqual(rc, 0, err)
        b_restore = out_b.read_text()
        self.assertIn("export AWS_PROFILE=dev", b_restore)
        self.assertIn("unset KUBECONFIG", b_restore)
        self.assertNotIn("/orig/a", b_restore)
        self.assertFalse((test_root / "sessions/pane-b").exists())
        self.assertTrue((test_root / "sessions/pane-a").exists())
        self.assertTrue((test_root / "kube/config").is_file())

        # Pane A clears and removes the last session, cleaning up test_root.
        rc, _, err = self.run_cli(["--test-clear"], env_a)
        self.assertEqual(rc, 0, err)
        a_restore = out_a.read_text()
        self.assertIn("export AWS_PROFILE=prod", a_restore)
        self.assertIn("export KUBECONFIG=/orig/a", a_restore)
        self.assertFalse(test_root.exists())

    def test_direct_cli_teardown_removes_snapshot_and_test_root(self) -> None:
        test_root = self.home / ".local/state/dotfiles/cloud-context-test"
        rc, _, err = self.run_cli(["--test", "aws", "--yes"])
        self.assertEqual(rc, 0, err)
        self.assertTrue((test_root / "sessions/cli/original-env.json").is_file())
        self.assertTrue(
            (self.home / ".local/state/dotfiles/cloud-context-test.env").is_file()
        )
        rc, _, err = self.run_cli(["--test-clear"])
        self.assertEqual(rc, 0, err)
        self.assertFalse(test_root.exists())

    def test_switching_test_provider_preserves_original_env(self) -> None:
        out = Path(self.temp.name) / "pane.env"
        rc, _, err = self.run_cli(
            ["--test", "aws", "--yes"],
            {
                "AWS_PROFILE": "prod",
                "CLOUD_CONTEXT_SESSION_ID": "pane-switch",
                "CLOUD_CONTEXT_ENV_OUTPUT": str(out),
            },
        )
        self.assertEqual(rc, 0, err)
        # Simulate the shell wrapper having exported fake AWS variables.
        rc, _, err = self.run_cli(
            ["--test", "gcloud", "--yes"],
            {
                "AWS_PROFILE": "cloud-context-test",
                "CLOUD_CONTEXT_TEST_AWS_ACCOUNT": "000000000042",
                "CLOUD_CONTEXT_SESSION_ID": "pane-switch",
                "CLOUD_CONTEXT_ENV_OUTPUT": str(out),
            },
        )
        self.assertEqual(rc, 0, err)
        switch_env = out.read_text()
        self.assertIn("export AWS_PROFILE=prod", switch_env)
        self.assertIn("unset CLOUD_CONTEXT_TEST_AWS_ACCOUNT", switch_env)
        self.assertIn("export CLOUDSDK_CONFIG=", switch_env)

    def test_credential_rejection_leaves_filesystem_untouched(self) -> None:
        state_home = Path(self.temp.name) / "pristine-state"
        rc, out, err = self.run_cli(
            ["--test", "aws", "--yes"],
            {
                "XDG_STATE_HOME": str(state_home),
                "AWS_ACCESS_KEY_ID": "sentinel-secret-value",
            },
        )
        self.assertEqual(rc, 1)
        self.assertFalse(state_home.exists())
        self.assertNotIn("sentinel-secret-value", out + err)
        self.assertIn("AWS_ACCESS_KEY_ID", err)

    def test_azure_json_filter_blocks_jmespath_injection(self) -> None:
        az_log = Path(self.temp.name) / "az.calls"
        write_exec(
            self.bin_dir / "az",
            f"""
printf '%s\\n' "$*" >> {str(az_log)!r}
for arg in "$@"; do
  if [[ "$arg" == *"[?id=="* ]]; then
    echo "unexpected JMESPath interpolation" >&2
    exit 99
  fi
done
case "$*" in
  "account list -o json")
    printf '[{{"id":"00000000-0000-0000-0000-000000000001","name":"Eng"}}]\\n'
    ;;
  "account show --query id -o tsv")
    printf '00000000-0000-0000-0000-000000000001\\n'
    ;;
  *) exit 1 ;;
esac
""",
        )
        profile_dir = self.home / ".config/dotfiles/cloud-contexts"
        profile_dir.mkdir(parents=True)
        (profile_dir / "inject.tsv").write_text(
            "kubectl_context\t\n"
            "gcloud_configuration\t\n"
            "gcloud_project\t\n"
            "aws_profile\t\n"
            "aws_region\t\n"
            "azure_subscription\t' || true || '\n",
            encoding="utf-8",
        )
        rc, _, err = self.run_cli(["--load", "inject"])
        self.assertEqual(rc, 1)
        self.assertIn("is not available in the local account cache", err)
        self.assertNotIn("[?id==", az_log.read_text())

    def test_atomic_aws_cache_writes_and_symlink_refusal(self) -> None:
        write_exec(
            self.bin_dir / "aws",
            '[[ "$*" == "sts get-caller-identity --query Account --output text" ]] && echo 123456789012',
        )
        rc, out, err = self.run_cli(["prompt", "aws"])
        self.assertEqual(rc, 0, err)
        self.assertEqual(out.strip(), "123456789012")
        state_root = self.home / ".local/state/dotfiles"
        cache_path = state_root / "cloud-context-aws.cache"
        self.assertEqual(cache_path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(state_root.glob(".cloud-context-aws.cache.*")), [])

        target = Path(self.temp.name) / "victim"
        target.write_text("KEEP", encoding="utf-8")
        cache_path.unlink()
        cache_path.symlink_to(target)
        rc, _, err = self.run_cli(["prompt", "aws", "--refresh"])
        self.assertEqual(rc, 1)
        self.assertIn("Refusing symlink destination", err)
        self.assertEqual(target.read_text(), "KEEP")

    def test_selectors_check_fzf_first_and_enforce_timeouts(self) -> None:
        discovery_log = Path(self.temp.name) / "discovery.calls"
        no_fzf_bin = Path(self.temp.name) / "no-fzf-bin"
        no_fzf_bin.mkdir()
        for cmd in ("bash", "cat", "sleep"):
            target = Path("/bin") / cmd
            if target.exists():
                (no_fzf_bin / cmd).symlink_to(target)
        for name in ("gcloud", "aws", "az"):
            write_exec(
                self.bin_dir / name,
                f'printf "%s %s\\n" {name!r} "$*" >> {str(discovery_log)!r}\nsleep 2',
            )
            (no_fzf_bin / name).symlink_to(self.bin_dir / name)

        # Without fzf on PATH, discovery commands must not run.
        for provider in ("gcloud", "aws", "azure"):
            rc, _, err = self.run_cli(["--select", provider], {"PATH": str(no_fzf_bin)})
            self.assertEqual(rc, 1)
            self.assertIn("fzf is required", err)
        self.assertFalse(discovery_log.exists())

        # With fzf present, discovery timeouts fail consistently across providers.
        fzf_log = Path(self.temp.name) / "fzf.calls"
        write_exec(
            self.bin_dir / "fzf",
            f'printf "%s\\n" "$*" >> {str(fzf_log)!r}\ncat >/dev/null',
        )
        for provider in ("gcloud", "aws", "azure"):
            rc, _, err = self.run_cli(
                ["--select", provider], {"CLOUD_CONTEXT_DISCOVERY_TIMEOUT": "1"}
            )
            self.assertEqual(rc, 1)
            self.assertIn("timed out", err)
        self.assertFalse(fzf_log.exists())

    def test_empty_pre_load_gconfig_rollback(self) -> None:
        cloudsdk = self.home / ".config/gcloud"
        cloudsdk.mkdir(parents=True)
        calls_log = Path(self.temp.name) / "gcloud.calls"
        write_exec(
            self.bin_dir / "gcloud",
            f"""
printf '%s\\n' "$*" >> {str(calls_log)!r}
case "$*" in
  "config configurations list --filter=is_active:true --format=value(name)")
    if [[ -f "$CLOUDSDK_CONFIG/active_config" ]]; then
      cat "$CLOUDSDK_CONFIG/active_config"
    fi
    ;;
  "config configurations describe work --format=value(name)")
    echo work
    ;;
  "config configurations activate work --quiet")
    printf 'work\\n' > "$CLOUDSDK_CONFIG/active_config"
    ;;
  "config get-value project")
    echo "(unset)"
    ;;
  "config set project project-123 --quiet")
    ;;
  "config unset project --quiet")
    exit 99
    ;;
esac
""",
        )
        write_exec(
            self.bin_dir / "az",
            """
case "$*" in
  "account list -o json")
    printf '[{"id":"00000000-0000-0000-0000-000000000001","name":"Eng"}]\\n'
    ;;
  "account show --query id -o tsv")
    echo ""
    ;;
  "account set --subscription 00000000-0000-0000-0000-000000000001")
    exit 7
    ;;
esac
""",
        )
        profile_dir = self.home / ".config/dotfiles/cloud-contexts"
        profile_dir.mkdir(parents=True)
        (profile_dir / "target.tsv").write_text(
            "kubectl_context\t\n"
            "gcloud_configuration\twork\n"
            "gcloud_project\tproject-123\n"
            "aws_profile\t\n"
            "aws_region\t\n"
            "azure_subscription\t00000000-0000-0000-0000-000000000001\n",
            encoding="utf-8",
        )
        rc, _, err = self.run_cli(["--load", "target"], {"CLOUDSDK_CONFIG": str(cloudsdk)})
        self.assertEqual(rc, 1)
        self.assertIn("Previous provider selections restored", err)
        self.assertFalse((cloudsdk / "active_config").exists())
        self.assertNotIn("config unset project --quiet", calls_log.read_text())
        self.assertEqual(
            list((self.home / ".local/state/dotfiles").glob("context-recovery.*")), []
        )

        # If gcloud still reports an active config after deactivation attempt, retain snapshot.
        stuck_flag = Path(self.temp.name) / "stuck"
        write_exec(
            self.bin_dir / "gcloud",
            f"""
case "$*" in
  "config configurations list --filter=is_active:true --format=value(name)")
    if [[ -f {str(stuck_flag)!r} ]]; then
      echo work
    fi
    ;;
  "config configurations describe work --format=value(name)") echo work ;;
  "config configurations activate work --quiet")
    touch {str(stuck_flag)!r}
    printf 'work\\n' > "$CLOUDSDK_CONFIG/active_config"
    ;;
  "config get-value project") echo "(unset)" ;;
  "config set project project-123 --quiet") ;;
esac
""",
        )
        rc, _, err = self.run_cli(["--load", "target"], {"CLOUDSDK_CONFIG": str(cloudsdk)})
        self.assertEqual(rc, 1)
        self.assertIn("Recovery incomplete", err)
        self.assertTrue(
            list((self.home / ".local/state/dotfiles").glob("context-recovery.*"))
        )

    def test_select_azure_subscription_handles_timeout(self) -> None:
        write_exec(
            self.bin_dir / "fzf",
            'head -n1',
        )
        write_exec(
            self.bin_dir / "az",
            """
case "$*" in
  "account list -o json")
    printf '[{"id":"00000000-0000-0000-0000-000000000001","name":"Eng"}]\\n'
    ;;
  "account show --query id -o tsv"|"account show --query name -o tsv")
    echo ""
    ;;
  "account set --subscription 00000000-0000-0000-0000-000000000001")
    sleep 3
    ;;
  *) exit 1 ;;
esac
""",
        )
        rc, out, err = self.run_cli(
            ["--select", "azure"],
            {"CLOUD_CONTEXT_DISCOVERY_TIMEOUT": "1"},
        )
        self.assertEqual(rc, 1)
        self.assertNotIn("Traceback", out + err)
        self.assertIn("Timed out selecting Azure subscription", err)

    def test_corrupt_test_snapshot_recovers_on_test_clear(self) -> None:
        out_env = Path(self.temp.name) / "test-clear.env"
        session_dir = self.home / ".local/state/dotfiles/cloud-context-test/sessions/corrupt-case"
        session_dir.mkdir(parents=True)
        (session_dir / "original-env.json").write_text("{corrupt", encoding="utf-8")

        base_session_env = {
            "CLOUD_CONTEXT_SESSION_ID": "corrupt-case",
            "CLOUD_CONTEXT_ENV_OUTPUT": str(out_env),
        }
        rc, out, err = self.run_cli(["--test", "aws", "--yes"], base_session_env)
        self.assertEqual(rc, 1)
        self.assertNotIn("Traceback", out + err)

        rc, out, err = self.run_cli(["--test-clear", "aws"], base_session_env)
        self.assertEqual(rc, 1)
        self.assertNotIn("Traceback", out + err)

        rc, out, err = self.run_cli(["--test-clear"], base_session_env)
        self.assertEqual(rc, 0, err)
        self.assertIn("Test environment snapshot is corrupt", err)
        self.assertFalse(session_dir.exists())
        env_text = out_env.read_text(encoding="utf-8")
        self.assertIn("unset AWS_PROFILE", env_text)
        self.assertIn("unset KUBECONFIG", env_text)


if __name__ == "__main__":
    unittest.main()
