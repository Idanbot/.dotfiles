#!/usr/bin/env bash
# Offline contract tests for scripts/update-externals.sh.
set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

exec /usr/bin/python3 - "$DOTFILES_DIR" "$TMP_ROOT" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(sys.argv[1]).resolve()
TMP = Path(sys.argv[2]).resolve()
TRACKED = (
    ".chezmoiexternal.yaml",
    "packages.yaml",
    "packages.meta.yaml",
    "packages.lock",
    "docs/tool-inventory.md",
    "README.md",
)

updater_text = (ROOT / "scripts/update-externals.sh").read_text(encoding="utf-8")
entries = re.findall(
    r"^update_entry\s+(\S+)\s+(\S+)\s+(commit|release)\s*$",
    updater_text,
    flags=re.MULTILINE,
)
assert len(entries) == 10, entries


def copy_repo(dest: Path) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    shutil.copytree(ROOT / "scripts", dest / "scripts", ignore=shutil.ignore_patterns("__pycache__"))
    shutil.copytree(ROOT / "tests", dest / "tests", ignore=shutil.ignore_patterns("__pycache__"))
    for rel in (
        *TRACKED,
        "docs/keybindings.md",
        "dot_tmux.conf.tmpl",
        "dot_config/private_kitty/kitty.conf.tmpl",
        "dot_zshrc.tmpl",
    ):
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, target)
    return dest


def snapshot(repo: Path) -> dict[str, bytes]:
    return {rel: (repo / rel).read_bytes() for rel in TRACKED}


bin_dir = TMP / "bin"
bin_dir.mkdir()
curl_mock = bin_dir / "curl"
curl_mock.write_text(
    """#!/usr/bin/python3
import json
import os
import sys
from pathlib import Path

args = sys.argv[1:]
url = args[-1]
with open(os.environ["MOCK_CURL_LOG"], "a", encoding="utf-8") as stream:
    stream.write(json.dumps({"url": url, "args": args}) + "\\n")
if url.startswith("https://github.com/") and "/archive/" in url:
    sys.stderr.write(f"unexpected non-codeload archive url: {url}\\n")
    sys.exit(99)
responses = json.loads(Path(os.environ["MOCK_RESPONSES"]).read_text(encoding="utf-8"))
item = responses.get(url, {})
body = item.get("body", "")
if not isinstance(body, str):
    body = json.dumps(body)
if "-o" in args:
    Path(args[args.index("-o") + 1]).write_text(body, encoding="utf-8")
else:
    sys.stdout.write(body)
sys.exit(item.get("status", 22))
""",
    encoding="utf-8",
)
curl_mock.chmod(0o755)

responses = {}
expected_hashes = {}
expected_urls = {}
commit_sha = "1234567890abcdef1234567890abcdef12345678"
other_sha = "fedcba0987654321fedcba0987654321fedcba09"
for index, (target, repo, ref_type) in enumerate(entries):
    archive_body = f"mock-archive-{index}-{target}".encode()
    expected_hashes[target] = hashlib.sha256(archive_body).hexdigest()
    if ref_type == "commit":
        responses[f"https://api.github.com/repos/{repo}"] = {
            "status": 0,
            "body": {"parent": {"default_branch": "wrong-nested"}, "default_branch": "main"},
        }
        responses[f"https://api.github.com/repos/{repo}/commits/main"] = {
            "status": 0,
            "body": {"parents": [{"sha": other_sha}], "sha": commit_sha},
        }
        url = f"https://codeload.github.com/{repo}/tar.gz/{commit_sha}"
    else:
        tag = "v0.76.0" if target == ".fzf" else f"v9.{index}.0"
        responses[f"https://api.github.com/repos/{repo}/releases/latest"] = {
            "status": 0,
            "body": {
                "author": {"tag_name": "wrong-nested-tag"},
                "draft": False,
                "prerelease": False,
                "tag_name": tag,
            },
        }
        url = f"https://codeload.github.com/{repo}/tar.gz/refs/tags/{tag}"
    expected_urls[target] = url
    responses[url] = {"status": 0, "body": archive_body.decode("utf-8")}

responses_file = TMP / "responses.json"
curl_log = TMP / "curl.jsonl"
repo = copy_repo(TMP / "repo")
env = {
    **os.environ,
    "PATH": f"{bin_dir}:{os.environ['PATH']}",
    "DOTFILES_DIR": str(repo),
    "GH_TOKEN": "secret-fixture-token",
    "MOCK_RESPONSES": str(responses_file),
    "MOCK_CURL_LOG": str(curl_log),
}
env.pop("GITHUB_TOKEN", None)


def run_externals(*cli_args):
    curl_log.write_text("", encoding="utf-8")
    responses_file.write_text(json.dumps(responses), encoding="utf-8")
    return subprocess.run(
        ["bash", str(repo / "scripts/update-externals.sh"), *cli_args],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )


before = snapshot(repo)
check = run_externals("--check")
assert check.returncode == 3, check.stdout + check.stderr
assert before == snapshot(repo), "--check mutated repository files"
assert "v0.76.0" in check.stdout and "0.76.0" in check.stdout, check.stdout

calls = [json.loads(line) for line in curl_log.read_text(encoding="utf-8").splitlines()]
assert calls
for call in calls:
    args = call["args"]
    assert "--connect-timeout" in args and "--max-time" in args, call
    auth_present = any("Bearer secret-fixture-token" in arg for arg in args)
    if call["url"].startswith("https://api.github.com/"):
        assert auth_present, f"GH_TOKEN missing on API call: {call}"
    else:
        assert not auth_present, f"GH_TOKEN leaked outside api.github.com: {call}"

apply_result = run_externals("--apply")
assert apply_result.returncode == 0, apply_result.stdout + apply_result.stderr
externals_text = (repo / ".chezmoiexternal.yaml").read_text(encoding="utf-8")
for target, url in expected_urls.items():
    assert f'"{url}"' in externals_text, (target, url)
    assert f'"{expected_hashes[target]}"' in externals_text, (target, expected_hashes[target])
assert '  fzf: "0.76.0"' in (repo / "packages.yaml").read_text(encoding="utf-8")
assert "`fzf` 0.76.0" in (repo / "README.md").read_text(encoding="utf-8")
assert "| core | fzf | 0.76.0 |" in (repo / "docs/tool-inventory.md").read_text(encoding="utf-8")
subprocess.run(["bash", str(repo / "tests/test-package-metadata.sh"), str(repo)], check=True, timeout=30)

recheck = run_externals("--check")
assert recheck.returncode == 0, recheck.stdout + recheck.stderr
assert "External pins are current" in recheck.stdout

# Fail closed on prerelease / transfer errors without mutating manifests.
responses["https://api.github.com/repos/junegunn/fzf/releases/latest"]["body"]["tag_name"] = "v0.77.0"
responses["https://api.github.com/repos/junegunn/fzf/releases/latest"]["body"]["prerelease"] = True
pre_snapshot = snapshot(repo)
prerelease = run_externals("--apply")
assert prerelease.returncode != 0
assert pre_snapshot == snapshot(repo)

responses["https://api.github.com/repos/junegunn/fzf/releases/latest"]["body"]["prerelease"] = False
url_77 = "https://codeload.github.com/junegunn/fzf/tar.gz/refs/tags/v0.77.0"
responses[url_77] = {"status": 22, "body": ""}
transfer_fail = run_externals("--apply")
assert transfer_fail.returncode != 0
assert pre_snapshot == snapshot(repo)

# Roll back all modified files if lock/inventory generation fails mid-apply.
responses[url_77] = {"status": 0, "body": "mock-fzf-77"}
readme = repo / "README.md"
readme.write_text(readme.read_text(encoding="utf-8").replace("<!-- tool-versions:end -->", ""), encoding="utf-8")
rollback_snapshot = snapshot(repo)
rollback = run_externals("--apply")
assert rollback.returncode != 0
assert rollback_snapshot == snapshot(repo)

print("External updater tests passed")
PY
