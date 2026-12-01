#!/usr/bin/env python3
"""Semantic contracts for the CI graph and its security boundaries."""

import argparse
import json
from pathlib import Path
import re
import shlex

import yaml


def load(path):
    return yaml.safe_load(path.read_text())


def triggers(workflow):
    return workflow.get("on", workflow.get(True, {}))


def needs(job):
    value = job.get("needs", [])
    return {value} if isinstance(value, str) else set(value)


def platform_coverage(workflows):
    arm = workflows["arm64-smoke.yml"]
    assert set(triggers(arm)) == {"schedule", "workflow_dispatch"}
    assert triggers(arm)["schedule"] == [{"cron": "29 5 8 * *"}]
    assert arm["permissions"] == {"contents": "read"}
    assert arm["concurrency"]["cancel-in-progress"] is False
    assert all(
        key in arm["concurrency"]["group"]
        for key in ("github.event_name", "workflow_dispatch", "github.run_id")
    )
    assert set(arm["jobs"]) == {"arm64-smoke"}
    job = arm["jobs"]["arm64-smoke"]
    assert job["runs-on"] == "ubuntu-24.04-arm"
    assert 0 < job["timeout-minutes"] <= 20
    assert job["if"] == "github.event.repository.private == false"
    assert not job.get("strategy"), "Periodic ARM smoke is not a full profile matrix"
    assert job["defaults"]["run"]["shell"] == "bash"
    assert job.get("continue-on-error", False) is False
    steps = job["steps"]
    base = next(step for step in steps if step.get("id") == "base")
    build = shlex.split(base["run"])
    assert '[[ "$(uname -m)" == aarch64 ]]' in base["run"]
    for flag, value in (
        ("--target", "base"),
        ("--platform", "linux/arm64"),
        ("-f", ".github/e2e/Dockerfile.ubuntu-24.04"),
        ("-t", "dotfiles-arm64-smoke"),
    ):
        assert build[build.index(flag) + 1] == value
    assert build.index("docker") < build.index("--target")
    smoke = next(step for step in steps if step.get("id") == "smoke")
    assert "if" not in base and "if" not in smoke
    run = shlex.split(smoke["run"])
    assert run[run.index("--platform") + 1] == "linux/arm64"
    assert "DOTFILES_WSL=false" in run and "dotfiles-arm64-smoke" in run
    position = run.index("-c")
    assert run[position - 3 : position] == ["bash", "-euo", "pipefail"]
    script = run[position + 1]
    for required in (
        '"$(uname -m)" == aarch64',
        '"$(dpkg --print-architecture)" == arm64',
        "/dotfiles/scripts/install-chezmoi.sh",
        "install_github_archive eza",
        "install_github_binary sops",
        "package_metadata core eza sha256_arm64",
        '"$HOME/.local/bin/$binary" --version',
    ):
        assert required in script, required
    assert "|| true" not in smoke["run"] and "|| true" not in base["run"]
    assert steps.index(base) < steps.index(smoke)
    assert any(
        "upload-artifact@" in step.get("uses", "") and step.get("if") == "always()"
        for step in steps
    )

    wsl = workflows["wsl-e2e.yml"]
    assert set(triggers(wsl)) == {"workflow_dispatch"}, "Real WSL is opt-in only"
    assert wsl["permissions"] == {"contents": "read"}
    assert wsl["concurrency"]["cancel-in-progress"] is False
    assert set(wsl["jobs"]) == {"wsl"}
    host = wsl["jobs"]["wsl"]
    assert host["runs-on"] == ["self-hosted", "windows", "x64", "wsl-ubuntu-24.04"]
    bootstrap = next(
        step for step in host["steps"] if "test-wsl.ps1" in step.get("run", "")
    )
    assert bootstrap["shell"] == "pwsh"
    assert bootstrap["env"]["DOTFILES_WSL_ROOTFS"] == "${{ vars.WSL_E2E_ROOTFS }}"
    assert '-Rootfs "$env:DOTFILES_WSL_ROOTFS"' in bootstrap["run"]
    for workflow in (arm, wsl):
        for job in workflow["jobs"].values():
            assert job.get("continue-on-error", False) is False
            for step in job["steps"]:
                assert step.get("continue-on-error", False) is False
                if "uses" in step:
                    assert re.fullmatch(
                        r"(?:actions/(?:checkout|upload-artifact)|step-security/harden-runner)@[0-9a-f]{40}",
                        step["uses"],
                    ), (
                        "Acceptance must not restore validators, install state, or unpinned actions"
                    )


def check(root):
    workflows = {
        path.name: load(path) for path in (root / ".github/workflows").glob("*.yml")
    }
    platform_coverage(workflows)
    main = workflows["ci.yml"]
    reusable = [
        name for name, wf in workflows.items() if "workflow_call" in triggers(wf)
    ]
    assert set(reusable) == {"ci-checks.yml", "ci-live.yml"}, reusable
    assert set(main["jobs"]) == {"checks", "live", "result"}
    assert main["jobs"]["checks"]["uses"].endswith("/ci-checks.yml")
    assert main["jobs"]["live"]["uses"].endswith("/ci-live.yml")
    assert needs(main["jobs"]["live"]) == {"checks"}
    final = main["jobs"]["result"]
    assert final["name"] == "CI Result" and final["if"] == "always()"
    assert needs(final) == set(main["jobs"]) - {"result"}
    final_run = "\n".join(step.get("run", "") for step in final["steps"])
    assert "--required checks live" in final_run
    concurrency = main["concurrency"]
    assert "github.run_id" in concurrency["group"]
    assert "workflow_dispatch" in concurrency["group"]
    assert "push" in concurrency["cancel-in-progress"]
    assert "pull_request" in concurrency["cancel-in-progress"]
    heavy = main["jobs"]["live"]["with"]["heavy"]
    assert "github.event.pull_request.head.repo.full_name == github.repository" in heavy
    assert all(
        key in heavy
        for key in ("schedule", "run_heavy_e2e", "automation/grouped-tool-upgrades")
    )

    checks = workflows["ci-checks.yml"]["jobs"]
    for name in ("gitleaks", "hadolint", "trivy", "dependency-review", "test-image"):
        assert not needs(checks[name]), f"{name} must start without a live dependency"
        if name != "dependency-review":
            assert "if" not in checks[name], f"{name} cannot be skipped"
    assert checks["dependency-review"]["if"] == "github.event_name == 'pull_request'"
    assert needs(checks["contracts"]) == {"test-image"}
    matrix = checks["contracts"]["strategy"]["matrix"]["include"]
    suites = {entry["suite"] for entry in matrix}
    assert suites == {
        "static",
        "behavior",
        "upgrades",
        "selectors",
        "workspace",
        "benchmarks",
        "workflow-security",
    }
    assert {
        (entry["platform"], entry["wsl"])
        for entry in matrix
        if entry["suite"] == "behavior"
    } == {("native", "false"), ("wsl-simulated", "true")}
    expected_matrix = {(suite, "native", "false", "all", "1/1") for suite in suites - {"behavior"}} | {
        ("behavior", "native", "false", "all", "1/2"),
        ("behavior", "native", "false", "all", "2/2"),
        ("behavior", "wsl-simulated", "true", "platform", "1/1"),
    }
    actual_matrix = [
        (entry["suite"], entry["platform"], entry["wsl"], entry.get("scope", "all"), entry.get("shard", "1/1"))
        for entry in matrix
    ]
    assert len(actual_matrix) == len(expected_matrix)
    assert set(actual_matrix) == expected_matrix
    assert len({(entry.get("id", entry["suite"]), entry["platform"]) for entry in matrix}) == len(matrix)
    registry = json.loads((root / "tests/suites.json").read_text())
    updater_paths = {
        "tests/test-package-metadata.sh",
        "tests/test-update-externals.sh",
        "tests/test-update-packages.sh",
        "tests/test-update-integrity-failure.sh",
    }
    updaters = [entry for entry in registry["tests"] if entry["path"] in updater_paths]
    assert len(updaters) == len(updater_paths)
    assert {entry["path"] for entry in updaters} == updater_paths
    assert all(
        entry["kind"] == "suite"
        and entry["suite"] == "upgrades"
        and entry["invocations"] == [["{root}"]]
        for entry in updaters
    )
    for suite in registry["suites"].values():
        for command in suite.get("checks", []):
            if command[0] in {"bash", "python3"}:
                assert not updater_paths.intersection(command[1:]), (
                    "Run registered updater tests through their suite, not duplicate checks"
                )
    assert checks["contracts"].get("continue-on-error", False) is False
    assert "if" not in checks["contracts"]
    suite_step = next(
        step
        for step in checks["contracts"]["steps"]
        if "CI_SUITE" in step.get("env", {})
    )
    assert suite_step.get("continue-on-error", False) is False
    assert "if" not in suite_step
    assert suite_step["env"]["CI_SUITE"] == "${{ matrix.suite }}"
    assert suite_step["env"]["DOTFILES_WSL"] == "${{ matrix.wsl }}"
    assert suite_step["env"]["CI_SCOPE"] == "${{ matrix.scope || 'all' }}"
    assert suite_step["env"]["CI_SHARD"] == "${{ matrix.shard || '1/1' }}"
    assert '--scope "${CI_SCOPE:-all}" --shard "${CI_SHARD:-1/1}"' in suite_step["run"]
    upload = next(
        step
        for step in checks["contracts"]["steps"]
        if "upload-artifact@" in step.get("uses", "")
    )
    assert "matrix.platform" in upload["with"]["name"]
    image_steps = checks["test-image"]["steps"]
    assert any(
        step.get("uses") == "./.github/actions/validator-image" for step in image_steps
    )
    image_upload = next(
        step for step in image_steps if "upload-artifact@" in step.get("uses", "")
    )
    assert image_upload["with"]["retention-days"] == 1
    assert "github.sha" in image_upload["with"]["name"]
    assert any(
        step.get("env", {}).get("DOTFILES_CI_SKIP_BUILD") == "true"
        for step in checks["contracts"]["steps"]
    )

    live = workflows["ci-live.yml"]["jobs"]
    assert "version-report" not in live, "Advisory discovery belongs to the weekly audit, not every acceptance run"
    assert needs(live["github-release-tools"]) == set()
    for name in ("base-e2e", "recovery-e2e"):
        assert not needs(live[name]), "Independent cold installs must run alongside release smoke"
    assert live["base-e2e"]["strategy"]["matrix"]["service"] == ["base-native"]
    assert live["recovery-e2e"]["strategy"]["matrix"]["service"] == ["recovery"]
    assert not needs(live["extended-e2e"])
    assert live["extended-e2e"]["if"] == "inputs.heavy"
    assert set(live["extended-e2e"]["strategy"]["matrix"]["service"]) == {"base-wsl-simulated", "failure-resume"}
    assert not needs(live["heavy-e2e"])
    assert live["heavy-e2e"]["if"] == "inputs.heavy"
    assert live["heavy-e2e"]["name"] == "Live ${{ matrix.service }} E2E"
    assert {"full", "full-native", "full-native-resolute"} <= set(
        live["heavy-e2e"]["strategy"]["matrix"]["service"]
    )
    assert live["heavy-e2e"]["strategy"]["max-parallel"] == 3
    assert live["heavy-e2e"]["strategy"]["fail-fast"] is True
    assert "inputs.heavy" in live["performance-history"]["if"]
    assert live["result"]["if"] == "always()"
    assert needs(live["result"]) == set(live) - {"result"}
    result_run = "\n".join(step.get("run", "") for step in live["result"]["steps"])
    assert "optional+=(heavy-e2e extended-e2e)" in result_run
    assert '"$HEAVY_REQUIRED" == true && "$EVENT_NAME" != pull_request' in result_run
    services = load(root / ".github/e2e/compose.yaml")["services"]
    for name in ("base-native", "base-wsl-simulated", "full", "full-native", "full-native-resolute"):
        assert services[name]["environment"]["E2E_PASSES"] == "2"
        assert services[name]["build"]["target"] == "base"
    for name in ("base-native", "developer", "recovery", "failure-resume", "full-native-resolute"):
        service = services[name]
        assert service["build"]["args"]["UBUNTU_VERSION"] == "26.04"
        assert service["build"]["target"] == "base"
        assert service["environment"]["DOTFILES_WSL"] == "false"
    for name in ("base-native", "developer", "full-native-resolute"):
        assert services[name]["environment"]["E2E_EXPECT_PLATFORM"] == "ubuntu-26.04-native"
    for name in ("base-wsl-simulated", "agent", "cloud", "full", "full-native"):
        assert "UBUNTU_VERSION" not in services[name]["build"].get("args", {})
    assert services["full-native"]["environment"]["DOTFILES_WSL"] == "false"
    assert services["full"]["environment"]["DOTFILES_WSL"] == "true"

    acceptance_steps = load(root / ".github/actions/e2e/action.yml")["runs"]["steps"]
    diagnostics = next(
        step
        for step in acceptance_steps
        if step["name"] == "Upload acceptance diagnostics"
    )
    assert diagnostics["if"] == "always()"
    assert diagnostics["with"]["if-no-files-found"] == "error"
    performance = next(
        step for step in acceptance_steps if step["name"] == "Upload performance sample"
    )
    assert performance["if"] == (
        "success() && inputs.service != 'recovery' && inputs.service != 'failure-resume'"
    )
    assert performance["with"]["if-no-files-found"] == "error"
    assert performance["with"]["path"] == "artifacts/**/performance.json"

    classification_workflow = workflows["ci-outcome.yml"]
    assert classification_workflow["concurrency"] == {
        "group": "ci-outcome-${{ github.event.workflow_run.head_sha }}",
        "cancel-in-progress": False,
    }
    outcome = classification_workflow["jobs"]["classify"]
    assert "if" not in outcome, "Successful runs must clear stale diagnostic failures"
    classify_step = next(
        step for step in outcome["steps"] if step["name"] == "Classify outcome"
    )
    assert '--annotations "$RUNNER_TEMP/annotations.json"' in classify_step["run"]
    assert "--logs" not in classify_step["run"]
    publish = next(
        step
        for step in outcome["steps"]
        if step["name"] == "Publish classification check"
    )
    assert (
        publish["run"]
        == './scripts/publish-ci-classification.sh "$RUNNER_TEMP/classification.json"'
    )
    assert publish["env"]["RUN_ID"] == "${{ github.event.workflow_run.id }}"
    assert (
        publish["env"]["RUN_ATTEMPT"]
        == "${{ github.event.workflow_run.run_attempt || 1 }}"
    )
    checkout = next(
        step for step in outcome["steps"] if "checkout@" in step.get("uses", "")
    )
    assert checkout["with"]["ref"] == "${{ github.event.repository.default_branch }}"
    assert outcome["permissions"] == {
        "actions": "read",
        "checks": "write",
        "contents": "read",
    }

    daily = workflows["vulnerability-audit.yml"]
    weekly = workflows["version-audit.yml"]
    assert triggers(daily)["schedule"] == [{"cron": "23 4 * * 0,2-6"}]
    assert triggers(weekly)["schedule"] == [{"cron": "17 4 * * 1"}]
    for workflow, mode in ((daily, "daily"), (weekly, "weekly")):
        assert "workflow_dispatch" in triggers(workflow)
        commands = "\n".join(
            step.get("run", "")
            for job in workflow["jobs"].values()
            for step in job["steps"]
        )
        assert f"scripts/ci/maintenance-audit.sh {mode}" in commands
        assert any(
            step.get("uses") == "./.github/actions/audit-python"
            for job in workflow["jobs"].values()
            for step in job["steps"]
        )
    assert daily["permissions"] == {"contents": "read"}
    assert weekly["jobs"]["report"]["permissions"] == {
        "contents": "read",
        "issues": "write",
    }
    grouped = workflows["grouped-upgrades.yml"]
    assert triggers(grouped)["schedule"] == [{"cron": "17 4 1 * *"}]
    assert grouped["jobs"]["update"]["permissions"] == {
        "contents": "write",
        "pull-requests": "write",
        "actions": "write",
    }
    canary_steps = [
        step
        for step in grouped["jobs"]["update"]["steps"]
        if "scripts/grouped-upgrade-canary.py" in step.get("run", "")
    ]
    assert len(canary_steps) == 1
    assert canary_steps[0]["if"] == "steps.upgrades.outputs.changed == 'true'"
    assert "--changed true" in canary_steps[0]["run"]
    assert "schedule" in triggers(workflows["native-vm-e2e.yml"])

    for action in ("validator-image", "audit-python"):
        steps = load(root / f".github/actions/{action}/action.yml")["runs"]["steps"]
        restores = [
            step for step in steps if "actions/cache/restore@" in step.get("uses", "")
        ]
        saves = [
            step for step in steps if "actions/cache/save@" in step.get("uses", "")
        ]
        assert len(restores) == len(saves) == 1
        assert "restore-keys" not in restores[0]["with"], (
            "Never restore stale dependency images"
        )
        assert saves[0].get("if") == (
            "github.ref == format('refs/heads/{0}', github.event.repository.default_branch) "
            "&& steps.restore.outputs.cache-hit != 'true'"
        )
        assert restores[0].get("continue-on-error") is True
        assert saves[0].get("continue-on-error") is True
        expected_path = (
            "${{ runner.temp }}/validator-image"
            if action == "validator-image"
            else "~/.cache/pip"
        )
        assert restores[0]["with"]["path"] == expected_path
        assert saves[0]["with"]["path"] == expected_path

    for filename, workflow in workflows.items():
        assert "permissions" in workflow, f"{filename}: implicit token permissions"
        for name, job in workflow["jobs"].items():
            if "uses" not in job:
                assert 0 < job.get("timeout-minutes", 0) <= 240, (filename, name)
            for step in job.get("steps", []):
                if "checkout@" in step.get("uses", ""):
                    assert step.get("with", {}).get("persist-credentials") is False
                command = step.get("run", "")
                assert not any(
                    term in command
                    for term in ("gh run delete", "gh api --method DELETE")
                )
    return workflows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "root", nargs="?", type=Path, default=Path(__file__).resolve().parents[2]
    )
    args = parser.parse_args()
    check(args.root)
    print("CI graph, maintenance, acceptance, and token contracts passed")


if __name__ == "__main__":
    main()
