#!/usr/bin/python3
"""Passive receipt catalog; explicit refresh probes versions, optionally isolated."""

import argparse
import concurrent.futures
import datetime
from email.parser import Parser
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from dotfiles.metadata import load_repository

ROOT = Path(__file__).resolve().parent.parent
COMMANDS = {
    "bubblewrap": ["bwrap"],
    "fd": ["fd", "fdfind"],
    "bat": ["bat", "batcat"],
    "github_cli": ["gh"],
    "aws_cli": ["aws"],
    "azure_cli": ["az"],
    "claude_cli": ["claude"],
    "codex_cli": ["codex"],
    "antigravity_cli": ["agy"],
    "java": ["java"],
    "python": ["python3", "python"],
    "rust": ["rustc"],
    "typescript": ["tsc"],
    "tealdeer": ["tldr"],
    "ast_grep": ["ast-grep", "sg"],
}
# Only these known binaries are executed, and only with version-only arguments.
PROBES = {
    name: ["--version"]
    for name in [
        "chezmoi",
        "fzf",
        "fdfind",
        "fd",
        "rg",
        "bat",
        "batcat",
        "eza",
        "lazygit",
        "btop",
        "starship",
        "gh",
        "jq",
        "gojq",
        "yq",
        "pigz",
        "zstd",
        "htop",
        "zoxide",
        "direnv",
        "delta",
        "hyperfine",
        "duf",
        "sops",
        "lazydocker",
        "tldr",
        "curlie",
        "trip",
        "ast-grep",
        "gitleaks",
        "rustc",
        "cargo",
        "node",
        "npm",
        "tsc",
        "python3",
        "python",
        "uv",
        "atuin",
        "nvim",
        "usql",
        "iredis",
        "pgloader",
        "docker",
        "ansible",
        "k9s",
        "aws",
        "cloudflared",
        "s5cmd",
        "kcat",
        "stern",
        "helmfile",
        "kubectx",
        "kubens",
        "kubecolor",
        "kubectl-radar",
        "kitty",
        "tmuxp",
        "git-credential-manager",
        "claude",
        "codex",
        "agy",
        "opencode",
        "omp",
        "bun",
        "serena",
        "context-mode",
        "graphify",
        "rtk",
        "yt-dlp",
        "rmpc",
        "cava",
        "psql",
        "redis-cli",
        "mysql",
        "mariadb",
        "tailscale",
    ]
}
PROBES.update(
    {
        "bwrap": ["--version"],
        "kubectl": ["version", "--client", "-o", "json"],
        "helm": ["version", "--short"],
        "go": ["version"],
        "gcloud": ["version", "--format=json"],
        "az": ["version", "--output", "json"],
        "java": ["-XshowSettings:properties", "-version"],
        "terraform": ["version", "-json"],
        "gitleaks": ["version"],
        "curlie": ["version"],
        "s5cmd": ["version"],
        "kubecolor": ["--kubecolor-version"],
        "k9s": ["version", "--short"],
        "tmux": ["-V"],
        "ssh": ["-V"],
    }
)


def catalog():
    manifest, metadata = load_repository(ROOT)
    config = json.loads((ROOT / "dot_config/dotfiles/catalog.json").read_text())
    result = []
    for category, tools in manifest.items():
        for name, requested in tools.items():
            meta = metadata.get(category, {}).get(name, {})
            entry = {
                "id": f"{category}.{name}",
                "category": category,
                "commands": COMMANDS.get(name, [meta.get("binary", name)]),
                "requested": str(requested),
                "source": meta.get("source", "unknown"),
                "owner": meta.get("owner", "unknown"),
                "tags": config["categories"].get(category, []) + [name, category],
                "description": name.replace("_", " "),
                "upstream": "",
            }
            if meta.get("repo"):
                entry["upstream"] = "https://github.com/" + meta["repo"]
            elif meta.get("source") == "npm":
                entry["upstream"] = "https://www.npmjs.com/package/" + meta.get(
                    "package", name
                )
            elif meta.get("source") == "pypi":
                entry["upstream"] = (
                    "https://pypi.org/project/" + meta.get("package", name) + "/"
                )
            overlay = config["entries"].get(entry["id"], {})
            entry.update(
                {key: value for key, value in overlay.items() if key != "tags"}
            )
            entry["tags"] = sorted(set(entry["tags"] + overlay.get("tags", [])))
            result.append(entry)
    for extra in config["extras"]:
        result.append(
            {
                "requested": "unmanaged",
                "source": "external",
                "owner": "unmanaged",
                "description": extra["id"],
                "upstream": "",
                **extra,
            }
        )
    return sorted(result, key=lambda entry: entry["id"])


def snapshot_path():
    return (
        Path(
            os.environ.get(
                "DOTFILES_STATE_DIR", str(Path.home() / ".local/state/dotfiles")
            )
        )
        / "catalog.json"
    )


def locate(entry):
    for command in entry["commands"]:
        path = shutil.which(command)
        if not path and command == "fzf":
            external = Path.home() / ".fzf/bin/fzf"
            if external.is_file() and os.access(external, os.X_OK):
                path = str(external)
        if path:
            # sg is also a Unix group-switching utility (often symlinked to newgrp).
            if command == "sg":
                candidate = Path(path)
                try:
                    resolved = candidate.resolve()
                except OSError:
                    resolved = candidate
                system_sg = {
                    Path("/usr/bin/sg"),
                    Path("/bin/sg"),
                    Path("/usr/bin/newgrp"),
                    Path("/bin/newgrp"),
                }
                if (
                    candidate in system_sg
                    or resolved in system_sg
                    or resolved.name == "newgrp"
                ):
                    continue
            return command, path
    return None, None


def isolated_command(path, arguments):
    """Minimal filesystem view: no host home, credentials, sockets or network."""
    sandbox = shutil.which("bwrap")
    if not sandbox:
        return None
    args = [sandbox, "--unshare-all", "--die-with-parent", "--new-session", "--cap-drop", "ALL", "--clearenv",
            "--ro-bind", "/usr", "/usr", "--dir", "/proc", "--dev", "/dev",
            "--tmpfs", "/tmp", "--dir", "/home/probe", "--dir", "/probe",
            "--setenv", "HOME", "/home/probe", "--setenv", "PATH", "/usr/bin:/bin",
            "--setenv", "NO_COLOR", "1", "--chdir", "/tmp"]
    for directory in ("/bin", "/lib", "/lib64"):
        if Path(directory).exists():
            args += ["--ro-bind", directory, directory]
    executable = str(Path(path).resolve())
    args += ["--ro-bind", executable, "/probe/tool", "--", "/probe/tool", *arguments]
    return args


def parse_java_version(text):
    """Extract Java runtime version including +build from -XshowSettings or -version output."""
    prop = re.search(r"^\s*java\.runtime\.version\s*=\s*(\S+)\s*$", text, re.MULTILINE)
    candidates = []
    if prop:
        candidates.append(prop.group(1).removesuffix("-LTS"))
    build = re.search(
        r"\(build\s+(\d+(?:\.\d+)*(?:\+\d+)?)(?:-LTS)?[,)\s]",
        text,
    )
    if build:
        candidates.append(build.group(1))
    for value in candidates:
        ga = re.fullmatch(r"(\d+)\+(\d+)", value)
        if ga:
            return f"{ga.group(1)}.0.0+{ga.group(2)}"
        if re.fullmatch(r"\d+(?:\.\d+)+(?:\+\d+)?(?:-[\w.-]+)?", value):
            return value
    return None


def probe(entry, isolated=False):
    command, path = locate(entry)
    record = {
        "path": path,
        "command": command,
        "signature": signature(path),
        "version": None,
        "probe": "unavailable",
    }
    if isolated and path and command in PROBES:
        invocation = isolated_command(path, PROBES[command])
        if invocation is None:
            record["probe"] = "isolation-unavailable"
            return entry["id"], record
    else:
        invocation = [path, *PROBES.get(command, [])]
    if path and command in PROBES:
        package_version = server_package_version(command, path)
        if package_version:
            record.update(version=package_version, probe="package-metadata")
            return entry["id"], record
        if command in {"context-mode", "serena"}:
            record["probe"] = "metadata-unavailable"
            return entry["id"], record
        try:
            output = subprocess.run(
                invocation,
                check=False,
                capture_output=True,
                stdin=subprocess.DEVNULL if isolated else None,
                text=True,
                timeout=3,
                env={"PATH": "/usr/bin:/bin", "NO_COLOR": "1"} if isolated else
                    {**os.environ, "NO_COLOR": "1", "CHECKPOINT_DISABLE": "1",
                     **({"RUSTUP_AUTO_INSTALL": "0"} if command in {"rustc", "cargo"} else {})},
            )
            if output.returncode != 0:
                record["probe"] = "isolation-or-probe-failed" if isolated else "failed"
            else:
                text = output.stdout + output.stderr
                parsed = parse_java_version(text) if command == "java" else None
                if parsed is not None:
                    record.update(version=parsed, probe="ok")
                else:
                    if command in {"gcloud", "az", "kubectl", "terraform"}:
                        data = json.loads(output.stdout)
                        if command == "gcloud":
                            text = data.get("Google Cloud SDK", "")
                        elif command == "az":
                            text = data.get("azure-cli", "")
                        elif command == "terraform":
                            text = data.get("terraform_version", "")
                        else:
                            text = data.get("clientVersion", {}).get("gitVersion", "")
                    match = re.search(
                        r"(?<![\d.])\d+\.\d+(?:\.\d+)*(?:[+.-][\w.-]+)?",
                        text,
                    )
                    record.update(
                        version=match.group() if match else None,
                        probe="ok" if match else "unknown",
                    )
        except subprocess.TimeoutExpired:
            record["probe"] = "timeout"
        except (OSError, UnicodeError, ValueError, TypeError, AttributeError):
            record["probe"] = "failed"
    elif path:
        record["probe"] = "not-supported"
    if not isolated:
        record.update(managed_observation(entry))
    return entry["id"], record


def server_package_version(command, executable):
    """Read known server package metadata without starting an MCP server."""
    if command not in {"context-mode", "serena"}:
        return None
    path = Path(executable).resolve()
    for parent in list(path.parents)[:5]:
        try:
            if command == "context-mode":
                manifest = parent / "package.json"
                if manifest.is_file() and manifest.stat().st_size < 262144:
                    data = json.loads(manifest.read_text())
                    if (
                        isinstance(data, dict)
                        and data.get("name") == "context-mode"
                        and isinstance(data.get("version"), str)
                        and re.fullmatch(
                            r"\d+(?:\.\d+)+(?:[-+][\w.-]+)?", data["version"]
                        )
                    ):
                        return data["version"]
            else:
                for metadata in parent.glob(
                    "lib/python*/site-packages/serena_agent-*.dist-info/METADATA"
                ):
                    if metadata.stat().st_size < 262144:
                        data = Parser().parsestr(metadata.read_text())
                        if data.get("Name", "").replace(
                            "_", "-"
                        ) == "serena-agent" and re.fullmatch(
                            r"\d+(?:\.\d+)+(?:[-+][\w.-]+)?", data.get("Version", "")
                        ):
                            return data.get("Version")
        except (OSError, ValueError, TypeError):
            continue
    return None


def managed_observation(entry):
    """Distinguish side-by-side runtimes from whichever executable PATH selects."""
    ident, requested = entry["id"], entry.get("requested", "")
    try:
        if ident == "languages.python" and shutil.which("uv"):
            found = subprocess.run(
                ["uv", "python", "find", "--managed-python", "--no-project", requested],
                capture_output=True,
                text=True,
                timeout=3,
                env={**os.environ, "UV_OFFLINE": "1"},
            )
            if found.returncode == 0 and Path(found.stdout.strip()).is_absolute():
                executable = found.stdout.strip()
                result = subprocess.run(
                    [executable, "--version"], capture_output=True, text=True, timeout=3
                )
                match = re.search(r"Python (\d+\.\d+\.\d+)", result.stdout)
                if result.returncode == 0 and match:
                    return {
                        "managed_version": match[1],
                        "managed_source": "uv Python",
                        "managed_path": executable,
                    }
        if ident == "terminal.tmuxp":
            state = Path(
                os.environ.get(
                    "DOTFILES_STATE_DIR", str(Path.home() / ".local/state/dotfiles")
                )
            )
            for line in (state / "installed.tsv").read_text().splitlines():
                fields = line.split("\t")
                if (
                    len(fields) >= 4
                    and fields[0] == "tmuxp"
                    and fields[2] == "uvx"
                    and fields[3] == "tmuxp==" + requested
                ):
                    return {
                        "managed_version": requested,
                        "managed_source": "uvx request (cache may be evicted)",
                    }
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return {}


def signature(path):
    if path:
        try:
            stat = Path(path).stat()
            return {
                "resolved": str(Path(path).resolve()),
                "mtime_ns": stat.st_mtime_ns,
                "size": stat.st_size,
            }
        except OSError:
            pass
    return None


def refresh(entries, isolated=False):
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        records = dict(pool.map(lambda entry: probe(entry, isolated=True) if isolated else probe(entry), entries))
    data = {
        "schema": 1,
        "isolation_requested": isolated,
        "observed_at": datetime.datetime.now(datetime.UTC).isoformat(),
        "entries": records,
    }
    path = snapshot_path()
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix=".catalog-")
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream, indent=2)
            stream.write("\n")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    print(f"Refreshed {len(entries)} entries: {path}")
    if isolated:
        unverified = sum(record.get("version") is None for record in records.values())
        print(f"Isolation requested: {unverified} entries unverified; no unrestricted fallback was used")


def view(entries):
    path = snapshot_path()
    data = json.loads(path.read_text()) if path.exists() else {}
    if path.exists() and (
        not isinstance(data, dict)
        or data.get("schema") != 1
        or not isinstance(data.get("entries"), dict)
        or any(not isinstance(record, dict) for record in data["entries"].values())
    ):
        raise ValueError("Invalid catalog snapshot; repair with 'dot tools refresh'")
    for entry in entries:
        command, executable = locate(entry)
        cached = data.get("entries", {}).get(entry["id"], {})
        current = cached.get("path") == executable and cached.get(
            "signature"
        ) == signature(executable)
        entry.update(
            command=command,
            path=executable,
            resolved_path=str(Path(executable).resolve()) if executable else None,
            status="installed"
            if executable
            else ("package" if not entry["commands"] else "missing"),
            installed_version=cached.get("version") if executable and current else None,
            probe_status="stale"
            if cached and not current
            else cached.get("probe", "not-refreshed"),
            observed_at=data.get("observed_at") if cached else None,
            managed_version=cached.get("managed_version") if current else None,
            managed_source=cached.get("managed_source") if current else None,
        )
    return entries


def details(entry):
    print(f"{entry['id']}\n{entry['description']}\n")
    for name in (
        "category",
        "status",
        "requested",
        "installed_version",
        "managed_version",
        "managed_source",
        "probe_status",
        "path",
        "resolved_path",
        "source",
        "owner",
        "upstream",
        "observed_at",
    ):
        print(f"{name.replace('_', ' ').title()}: {entry.get(name) or '-'}")
    print("Commands:")
    binary_descriptions = entry.get("binary_descriptions", {})
    for command in entry["commands"]:
        description = binary_descriptions.get(command, "")
        print(f"  {command}" + (f": {description}" if description else ""))
    print("Tags: " + ", ".join(entry["tags"]))
    for example in entry.get("examples", []):
        if isinstance(example, str):
            command, description = example, ""
        else:
            command = example["command"]
            description = example.get("description", "")
        suffix = f" - {description}" if description else ""
        print(f"Example (not executed): {command}{suffix}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("query", nargs="*", help="search terms, or refresh/show ID")
    parser.add_argument("--category")
    parser.add_argument("--tag", action="append", default=[])
    parser.add_argument(
        "--available",
        action="store_true",
        help="include missing candidates and non-executable packages",
    )
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--isolated", action="store_true", help="refresh using enforced network/filesystem isolation; never fall back to host execution")
    parser.add_argument(
        "--pick", action="store_true", help="fzf picker with read-only details preview"
    )
    args = parser.parse_args()
    entries = catalog()
    if args.query == ["refresh"]:
        refresh(entries, isolated=args.isolated)
        return 0
    entries = view(entries)
    if args.query and args.query[0] == "show":
        if len(args.query) != 2:
            parser.error("show requires one catalog ID")
        entry = next((item for item in entries if item["id"] == args.query[1]), None)
        if entry is None:
            parser.error("unknown catalog ID")
        if args.json:
            print(json.dumps(entry, indent=2))
        else:
            details(entry)
        return 0
    terms = [term.casefold() for term in args.query]
    selected = []
    for entry in entries:
        binary_terms = [
            item
            for command, description in entry.get("binary_descriptions", {}).items()
            for item in (command, description)
        ]
        example_terms = [
            item
            for example in entry.get("examples", [])
            for item in (
                (example, "")
                if isinstance(example, str)
                else (example.get("command", ""), example.get("description", ""))
            )
        ]
        haystack = " ".join(
            [
                entry["id"],
                entry["description"],
                *entry["tags"],
                *entry["commands"],
                *binary_terms,
                *example_terms,
            ]
        ).casefold()
        if (not args.available and entry["status"] != "installed") or (
            args.category and entry["category"] != args.category
        ):
            continue
        if not all(tag.casefold() in entry["tags"] for tag in args.tag) or not all(
            term in haystack for term in terms
        ):
            continue
        selected.append(entry)
    if args.json:
        print(json.dumps(selected, indent=2))
    elif args.pick:
        if not shutil.which("fzf"):
            parser.error("fzf is missing; install the terminal section")
        if not selected:
            print("No matching entries. Try --available.")
            return 0
        rows = "\n".join(
            f"{entry['id']}\t{entry['id']}  [{entry['status']}] {entry['description']}"
            for entry in selected
        )
        preview = (
            shlex.join([sys.executable, str(Path(__file__).resolve()), "show"]) + " {1}"
        )
        result = subprocess.run(
            [
                "fzf",
                "--delimiter=\t",
                "--with-nth=2..",
                "--preview",
                preview,
                "--preview-window=right:60%:wrap",
            ],
            check=False,
            input=rows,
            text=True,
            stdout=subprocess.PIPE,
        )
        if result.returncode in (1, 130):
            return 0
        if result.returncode:
            return result.returncode
        chosen = result.stdout.split("\t", 1)[0].strip()
        entry = next((item for item in selected if item["id"] == chosen), None)
        if entry:
            details(entry)
    else:
        if selected:
            print(
                f"{'CATEGORY':12} {'ENTRY':32} {'REQUESTED':15} {'OBSERVED':15} PATH / STATUS"
            )
        for entry in selected:
            print(
                f"{entry['category']:12} {entry['id']:32} {entry['requested']:15} {entry['installed_version'] or '?':15} {entry['path'] or entry['status']}"
            )
        if not selected:
            print("No matching entries. Try --available.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as error:
        print(f"Catalog error: {error}", file=sys.stderr)
        raise SystemExit(1)
