"""Arch package policy for the explicit Omarchy workstation profile."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]


def sections():
    registry = json.loads((ROOT / "scripts/sections.json").read_text())
    return {name: entry["omarchy"] for name, entry in registry.items() if "omarchy" in entry}


def tools():
    return {command: package for group in sections().values() for command, package in group.items()}


def query(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=60,
                            env={**os.environ, "LC_ALL": "C"})
    if result.returncode:
        raise ValueError(f"{args[0]} query failed. Complete the normal Omarchy update and retry.")
    return result.stdout.strip()


def resolve():
    """Plan only absent commands. Check the complete transaction, including dependencies."""
    installed = set(query("pacman", "-Qq").splitlines())
    missing = []
    for command, package in tools().items():
        if not re.fullmatch(r"(core|extra)/[a-z0-9+._-]+", package):
            raise ValueError(f"Invalid Arch package for {command}")
        if shutil.which(command):
            continue
        if package.split("/")[1] in installed:
            raise ValueError(f"{package} is installed but {command} is unavailable. Check PATH.")
        missing.append(package)
    transaction = {}
    if missing:
        global_policy = query("pacman-conf", "SigLevel")
        for repo in ("core", "extra"):
            policy = query("pacman-conf", "-r", repo, "SigLevel") or global_policy
            if {line for line in policy.splitlines() if line.startswith("Package")} != {
                    "PackageRequired", "PackageTrustedOnly"}:
                raise ValueError(f"{repo} must require trusted package signatures")
        proposal = query("pacman", "-Sp", "--needed", "--print-format", "%r/%n %v", "--", *missing)
        for line in proposal.splitlines():
            package, version = line.split()
            if not re.fullmatch(r"(core|extra)/[a-z0-9+._-]+", package):
                raise ValueError("Unsupported repository in the proposed package transaction")
            if package.split("/")[1] in installed:
                raise ValueError(f"Preserving installed {package}. Complete the normal Omarchy update first.")
            transaction[package] = version
        if not set(missing) <= transaction.keys():
            raise ValueError("Incomplete pacman transaction. Check ignored packages and sync databases.")
    return {"missing": missing, "transaction": transaction}


def install(path, yes):
    run = json.loads(path.read_text())
    if run["profile"] != "omarchy" or run["source"] != str(ROOT):
        raise ValueError("Invalid Omarchy plan")
    plan = run["pacman"]
    current = resolve()
    if (not set(current["missing"]) <= set(plan["missing"])
            or not current["transaction"].items() <= plan["transaction"].items()):
        raise ValueError("The pacman transaction changed. Start a new installation run.")
    if current["missing"]:
        # Request the top-level packages only, so dependencies retain pacman's
        # normal dependency status. Never refresh databases or perform upgrades.
        args = ["sudo", "--", "/usr/bin/pacman", "-S", "--needed"]
        if yes:
            args.append("--noconfirm")
        subprocess.run([*args, "--", *current["missing"]], check=True, umask=0o022)


def doctor(as_json):
    results = []
    for command in tools():
        state = "pass" if shutil.which(command) else "fail"
        results.append({"name": command, "state": state, "detail": "available" if state == "pass" else "missing"})
    for line in sys.stdin:
        action, helper = line.strip().split()
        state = {"verified": "pass", "preserve": "warn"}.get(action, "fail")
        results.append({"name": helper, "state": state, "detail": action})
    failures = sum(row["state"] == "fail" for row in results)
    if as_json:
        print(json.dumps({"schema_version": 1, "platform": "arch-omarchy-native",
                          "sections": list(sections()), "checks": len(results),
                          "warnings": sum(row["state"] == "warn" for row in results),
                          "healthy": not failures, "failures": failures, "results": results}, indent=2))
    else:
        for row in results:
            print("[{state}] {name} {detail}".format(**row))
    return int(bool(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["sections", "preview", "install", "doctor"])
    parser.add_argument("--plan", type=Path)
    parser.add_argument("--yes", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    if args.action == "sections":
        print(",".join(sections()))
    elif args.action == "preview":
        print("commands=" + ",".join(tools()))
        for package, version in resolve()["transaction"].items():
            print("install", package, version)
    elif args.action == "install":
        install(args.plan, args.yes)
    else:
        return doctor(args.json)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"Omarchy: {error}") from error
