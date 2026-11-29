#!/usr/bin/env python3
"""Regression coverage for immutable resume inputs, without installing tools."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]).resolve()
os.environ["DOTFILES_WSL"] = "false"
with tempfile.TemporaryDirectory() as temporary:
    base = Path(temporary)
    source = base / "source"
    run = base / "run"
    source.mkdir()
    run.mkdir()
    manifest = source / "packages.yaml"
    manifest.write_text("version: 1\n")
    command = [sys.executable, str(root / "scripts/run-plan.py"), "prepare",
               "--source", str(source), "--run-dir", str(run),
               "--sections", "languages", "--profile", "custom",
               "--conflict-policy", "skip", "--doctor", "false"]
    subprocess.run(command, check=True)
    plan = run / "plan.json"
    original = plan.read_bytes()
    assert plan.stat().st_mode & 0o777 == 0o600
    subprocess.run(command + ["--resume"], check=True)
    assert plan.read_bytes() == original
    for cache_name in (".ruff_cache", ".pytest_cache", "__pycache__"):
        cache = source / cache_name
        cache.mkdir()
        payload = cache / "unreadable"
        payload.write_text("ephemeral validator cache\n")
        payload.chmod(0)
        try:
            subprocess.run(command + ["--resume"], check=True)
            cache.chmod(0)
            subprocess.run(command + ["--resume"], check=True)
            assert plan.read_bytes() == original
        finally:
            cache.chmod(0o700)
            payload.chmod(0o600)
    protected = source / "managed-config"
    protected.write_text("real source must remain readable\n")
    protected.chmod(0)
    try:
        result = subprocess.run(command + ["--resume"], capture_output=True, text=True)
        assert result.returncode and "Permission denied" in result.stderr
        assert plan.read_bytes() == original
    finally:
        protected.chmod(0o600)
        protected.unlink()
    options = subprocess.check_output([
        sys.executable, str(root / "scripts/run-plan.py"), "options",
        "--run-dir", str(run)], text=True)
    assert "conflict_policy\tskip" in options and "doctor\tfalse" in options
    assert "reviewed_baseline\tfalse" in options
    for option, value in [("--sections", "ai"), ("--profile", "full"),
                          ("--conflict-policy", "replace"), ("--doctor", "true")]:
        changed = command.copy()
        changed[changed.index(option) + 1] = value
        result = subprocess.run(changed + ["--resume"], capture_output=True, text=True)
        assert result.returncode and "Resume inputs changed" in result.stderr
        assert plan.read_bytes() == original
    manifest.write_text("version: 2\n")
    result = subprocess.run(command + ["--resume"], capture_output=True, text=True)
    assert result.returncode and "source_sha256" in result.stderr
    assert plan.read_bytes() == original
    assert json.loads(original)["schema"] == 2
    manifest.write_text("version: 1\n")
    for option, value in [("--reviewed-baseline", "true"), ("--platform", "changed-platform"), ("--arch", "changed-arch"),
                          ("--template-data", '{"sessionizer_dirs":"~/Different"}')]:
        result = subprocess.run(command + [option, value, "--resume"], capture_output=True, text=True)
        assert result.returncode and "Resume inputs changed" in result.stderr
        assert plan.read_bytes() == original
    result = subprocess.run(command + ["--resume"], env={**os.environ, "DOTFILES_WSL": "true"},
                            capture_output=True, text=True)
    assert result.returncode and "wsl_override" in result.stderr
    plan.unlink()
    result = subprocess.run(command + ["--resume"], capture_output=True, text=True)
    assert result.returncode and "Legacy run" in result.stderr
    # Pre-source interrupted runs may create initial plan.json once during resume.
    checkpoints = run / "checkpoints"
    checkpoints.mkdir(exist_ok=True)
    subprocess.run(command + ["--resume", "--allow-initial"], check=True)
    assert plan.stat().st_mode & 0o777 == 0o600
    plan.unlink()
    (checkpoints / "prerequisites.done").write_text("0\n")
    subprocess.run(command + ["--resume", "--allow-initial"], check=True)
    assert plan.stat().st_mode & 0o777 == 0o600
    # Once source.done exists without plan.json, refuse even with --allow-initial.
    plan.unlink()
    (checkpoints / "source.done").write_text("0\n")
    rejected = subprocess.run(command + ["--resume", "--allow-initial"], capture_output=True, text=True)
    assert rejected.returncode and "Legacy run" in rejected.stderr
    assert not plan.exists()
print("PASS: resume validates source, options, private plan, and legacy refusal")
