#!/usr/bin/env python3
"""Persist and validate the immutable inputs of a resumable bootstrap run."""
import argparse
import hashlib
import json
import os
import platform
from pathlib import Path
import tempfile
import subprocess


def source_digest(root):
    digest = hashlib.sha256()
    excluded = {".git", ".github", "docs", "tests", "__pycache__", "artifacts",
                ".ruff_cache", ".pytest_cache"}

    def unreadable(error):
        raise error

    # Prune ignored trees before traversal, including caches owned by another UID
    # in a read-only Docker bind mount. Real source read errors still fail closed.
    paths = []
    for directory, names, files in os.walk(root, followlinks=False, onerror=unreadable):
        names[:] = sorted(name for name in names if name not in excluded)
        for name in sorted(names + files):
            if name not in excluded:
                path = Path(directory) / name
                if path.is_symlink() or path.is_file():
                    paths.append(path)
    for path in sorted(paths):
        relative = path.relative_to(root)
        payload = os.readlink(path).encode() if path.is_symlink() else path.read_bytes()
        digest.update(str(relative).encode() + b"\0" + hashlib.sha256(payload).digest())
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["prepare", "options"])
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--source", type=Path)
    parser.add_argument("--sections")
    parser.add_argument("--profile")
    parser.add_argument("--conflict-policy")
    parser.add_argument("--doctor")
    parser.add_argument("--only", default="")
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--allow-initial", action="store_true")
    parser.add_argument("--reviewed-baseline", default="false", choices=["true", "false"])
    parser.add_argument("--platform", default=platform.system())
    parser.add_argument("--arch", default=platform.machine())
    parser.add_argument("--template-data", default="{}")
    args = parser.parse_args()
    destination = args.run_dir / "plan.json"
    if args.command == "options":
        data = json.loads(destination.read_text())
        for key in ("conflict_policy", "doctor", "only", "reviewed_baseline"):
            print(f"{key}\t{data.get(key, 'false')}")
        return
    resolved = json.loads(args.template_data)
    allowed = {key: resolved.get(key) for key in
               ("name", "email", "sessionizer_dirs", "is_wsl", "is_native")}
    data = {"schema": 2, "source": str(args.source.resolve()),
            "source_sha256": source_digest(args.source), "sections": args.sections,
            "profile": args.profile, "conflict_policy": args.conflict_policy,
            "doctor": args.doctor, "only": args.only,
            "reviewed_baseline": args.reviewed_baseline,
            "platform": args.platform, "arch": args.arch,
            "wsl_override": os.environ.get("DOTFILES_WSL", "auto"),
            "template_sha256": hashlib.sha256(json.dumps(allowed, sort_keys=True).encode()).hexdigest()}
    if args.resume:
        if not destination.is_file():
            checkpoints_dir = args.run_dir / "checkpoints"
            post_prereq = (
                [p for p in checkpoints_dir.glob("*.done") if p.name != "prerequisites.done"]
                if checkpoints_dir.is_dir()
                else []
            )
            if not (args.allow_initial and checkpoints_dir.is_dir() and not post_prereq):
                raise ValueError("Legacy run has no validated plan. Start a new bootstrap run; existing backups are preserved.")
        else:
            original = json.loads(destination.read_text())
            changed = [key for key, value in data.items() if original.get(key) != value]
            if changed:
                raise ValueError("Resume inputs changed (" + ", ".join(changed) +
                                 "). Start a new bootstrap run to re-plan and review conflicts; no checkpoint was replayed.")
            return
    if args.profile == "omarchy":
        from dotfiles.omarchy import resolve
        data["pacman"] = resolve()
    descriptor, temporary = tempfile.mkstemp(dir=args.run_dir)
    try:
        with os.fdopen(descriptor, "w") as stream:
            json.dump(data, stream, indent=2)
            stream.write("\n")
        os.replace(temporary, destination)
    finally:
        Path(temporary).unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error)) from error
