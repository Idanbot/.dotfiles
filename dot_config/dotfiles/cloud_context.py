#!/usr/bin/env python3
"""Save, switch, inspect, and isolate cloud CLI context identifiers."""

from __future__ import annotations

import contextlib
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Iterator

USAGE = """\
Usage: cloud-context [command]

  --status                  Show active provider contexts
  -s, --save NAME           Save current kubectl, gcloud, AWS, and Azure contexts
  -l, --load NAME           Activate a saved context profile through native CLIs
      --select PROVIDER     Pick a GCP project, AWS profile, or Azure subscription
      --recent              Pick one of the five most recent pre-clear profiles
  -c, --clear [PROVIDER]    Clear supported selections; Azure is preserved with an error
  -t, --test [PROVIDER] [--yes]
                            Clear old fakes, then add a prompt fixture (not a sandbox)
      --test-clear [PROVIDER]
                            Remove one fake context or all fake contexts
  --list                    List saved profiles
  prompt aws --refresh      Refresh the cached AWS account immediately

Selectable providers: gcloud, aws, azure
Clear/test providers: kubectl, gcloud, aws, azure"""

PROFILE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\Z")
SESSION_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")
TIMESTAMP_RE = re.compile(r"^[0-9]{8}-[0-9]{6}\Z")
ACCOUNT_ID_RE = re.compile(r"^[0-9]{12}\Z")

PROFILE_KEYS = (
    "kubectl_context",
    "gcloud_configuration",
    "gcloud_project",
    "aws_profile",
    "aws_region",
    "azure_subscription",
)

TEST_TRACKED_VARS = (
    "KUBECONFIG",
    "CLOUDSDK_CONFIG",
    "AWS_PROFILE",
    "AWS_DEFAULT_PROFILE",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "CLOUD_CONTEXT_TEST_AWS_ACCOUNT",
    "AZURE_CONFIG_DIR",
)

TEST_CREDENTIAL_OVERRIDES = (
    ("AWS_ACCESS_KEY_ID", "aws"),
    ("AWS_SECRET_ACCESS_KEY", "aws"),
    ("AWS_SESSION_TOKEN", "aws"),
    ("AWS_SECURITY_TOKEN", "aws"),
    ("AWS_WEB_IDENTITY_TOKEN_FILE", "aws"),
    ("AWS_ROLE_ARN", "aws"),
    ("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "aws"),
    ("AWS_CONTAINER_CREDENTIALS_FULL_URI", "aws"),
    ("AWS_CONTAINER_AUTHORIZATION_TOKEN", "aws"),
    ("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", "aws"),
    ("GOOGLE_APPLICATION_CREDENTIALS", "gcloud"),
    ("GOOGLE_OAUTH_ACCESS_TOKEN", "gcloud"),
    ("CLOUDSDK_AUTH_ACCESS_TOKEN", "gcloud"),
    ("CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE", "gcloud"),
    ("CLOUDSDK_AUTH_ACCESS_TOKEN_FILE", "gcloud"),
    ("CLOUDSDK_AUTH_IMPERSONATE_SERVICE_ACCOUNT", "gcloud"),
    ("AZURE_CLIENT_ID", "azure"),
    ("AZURE_CLIENT_SECRET", "azure"),
    ("AZURE_CLIENT_CERTIFICATE_PATH", "azure"),
    ("AZURE_FEDERATED_TOKEN_FILE", "azure"),
    ("AZURE_USERNAME", "azure"),
    ("AZURE_PASSWORD", "azure"),
    ("AZURE_ACCESS_TOKEN", "azure"),
)

AWS_IDENTITY_ENV_VARS = (
    "AWS_PROFILE",
    "AWS_DEFAULT_PROFILE",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "AWS_SECURITY_TOKEN",
    "AWS_ROLE_ARN",
    "AWS_ROLE_SESSION_NAME",
    "AWS_WEB_IDENTITY_TOKEN_FILE",
    "AWS_CONTAINER_CREDENTIALS_RELATIVE_URI",
    "AWS_CONTAINER_CREDENTIALS_FULL_URI",
    "AWS_CONTAINER_AUTHORIZATION_TOKEN",
    "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE",
    "AWS_EC2_METADATA_DISABLED",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
)

TEST_PROVIDERS = ("kubectl", "gcloud", "aws", "azure")

TEST_KUBE_CONFIG = """\
apiVersion: v1
current-context: cloud-context-test
contexts:
  - name: cloud-context-test
    context:
      cluster: cloud-context-test
      namespace: test
clusters:
  - name: cloud-context-test
    cluster:
      server: https://example.invalid
"""

TEST_GCLOUD_CONFIG = """\
[core]
project = cloud-context-test
[compute]
region = test-region
"""

TEST_AWS_CONFIG = """\
[profile cloud-context-test]
region = us-east-1
credential_process = /bin/false
"""

TEST_AZURE_PROFILE = (
    '{"installationId":"cloud-context-test","subscriptions":['
    '{"id":"00000000-0000-0000-0000-000000000042","name":"Cloud Context Test",'
    '"tenantId":"00000000-0000-0000-0000-000000000043","state":"Enabled",'
    '"user":{"name":"test@example.invalid","type":"user"},"isDefault":true}]}\n'
)


class CliError(Exception):
    def __init__(self, message: str = "", code: int = 1) -> None:
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class Paths:
    config_root: Path
    recent_profile_root: Path
    recent_selection_root: Path
    state_root: Path
    aws_env: Path
    aws_cache: Path
    test_root: Path
    test_env: Path
    test_lock: Path
    session_id: str

    @classmethod
    def from_env(cls) -> Paths:
        config_home_raw = os.environ.get("XDG_CONFIG_HOME", "")
        config_home = (
            Path(config_home_raw).expanduser()
            if config_home_raw
            else Path.home() / ".config"
        )
        state_home_raw = os.environ.get("XDG_STATE_HOME", "")
        state_home = (
            Path(state_home_raw).expanduser()
            if state_home_raw
            else Path.home() / ".local/state"
        )
        config_root = config_home / "dotfiles/cloud-contexts"
        state_root = state_home / "dotfiles"
        env_output_raw = os.environ.get("CLOUD_CONTEXT_ENV_OUTPUT", "")
        env_output = Path(env_output_raw) if env_output_raw else None
        raw_session = os.environ.get("CLOUD_CONTEXT_SESSION_ID", "")
        if raw_session:
            if not SESSION_ID_RE.fullmatch(raw_session):
                raise CliError(
                    f"Invalid CLOUD_CONTEXT_SESSION_ID: {raw_session}", code=2
                )
            session_id = raw_session
        else:
            session_id = "cli"
        return cls(
            config_root=config_root,
            recent_profile_root=config_root / ".recent-profiles",
            recent_selection_root=config_root / ".recent-selections",
            state_root=state_root,
            aws_env=env_output if env_output is not None else state_root / "cloud-context.env",
            aws_cache=state_root / "cloud-context-aws.cache",
            test_root=state_root / "cloud-context-test",
            test_env=env_output if env_output is not None else state_root / "cloud-context-test.env",
            test_lock=state_root / ".cloud-context-test.lock",
            session_id=session_id,
        )

    @property
    def session_dir(self) -> Path:
        return self.test_root / "sessions" / self.session_id


def warn(message: str) -> None:
    print(f"[WARN] {message}", file=sys.stderr)


def info(message: str) -> None:
    print(f"[INFO] {message}")


def have(command: str) -> bool:
    return shutil.which(command) is not None


def clean(value: str | None) -> str:
    if not value:
        return ""
    translated = value.translate(str.maketrans("\t\r\n", "   "))
    return re.sub(r"[ \t\r\n\v\f]+$", "", translated)


def discovery_timeout() -> int:
    raw = os.environ.get("CLOUD_CONTEXT_DISCOVERY_TIMEOUT", "")
    if re.fullmatch(r"[1-9][0-9]*", raw):
        return int(raw)
    return 20


def ensure_dir_private(path: Path) -> None:
    if path.is_symlink():
        raise CliError(f"Refusing symlink directory: {path}")
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(path, 0o700)


def ensure_state_root(paths: Paths) -> None:
    ensure_dir_private(paths.state_root)


def ensure_config_roots(paths: Paths) -> None:
    ensure_dir_private(paths.config_root)
    ensure_dir_private(paths.recent_profile_root)
    ensure_dir_private(paths.recent_selection_root)


def atomic_write_private(
    path: Path, content: str | bytes, mode: int = 0o600
) -> None:
    if path.is_symlink():
        raise CliError(f"Refusing symlink destination: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, mode)
        if isinstance(content, str):
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                stream.write(content)
        else:
            with os.fdopen(fd, "wb") as stream:
                stream.write(content)
        os.replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)


def run_cmd(
    args: list[str], timeout: float | None = None
) -> subprocess.CompletedProcess[str] | None:
    try:
        return subprocess.run(
            args, capture_output=True, text=True, timeout=timeout, check=False
        )
    except (OSError, subprocess.TimeoutExpired):
        return None


def normalize_provider(raw: str | None) -> str:
    value = raw or "all"
    mapping = {
        "all": "all",
        "kubectl": "kubectl",
        "kube": "kubectl",
        "gcloud": "gcloud",
        "google": "gcloud",
        "aws": "aws",
        "azure": "azure",
        "az": "azure",
    }
    if value not in mapping:
        raise CliError(f"Unknown provider: {value}", code=2)
    return mapping[value]


def validate_name(name: str) -> str:
    if not PROFILE_NAME_RE.fullmatch(name):
        raise CliError(f"Invalid profile name: {name}", code=2)
    return name


def profile_path(paths: Paths, name: str) -> Path:
    validate_name(name)
    return paths.config_root / f"{name}.tsv"


def require_fzf() -> bool:
    if have("fzf"):
        return True
    print(
        "fzf is required for interactive cloud context selection",
        file=sys.stderr,
    )
    return False


def kubectl_context(timeout: float | None = None) -> str:
    if not have("kubectl"):
        return ""
    result = run_cmd(["kubectl", "config", "current-context"], timeout=timeout)
    if result is None or result.returncode != 0:
        return ""
    return result.stdout.rstrip("\r\n")


def gcloud_configuration(timeout: float | None = None) -> str:
    if not have("gcloud"):
        return ""
    result = run_cmd(
        [
            "gcloud",
            "config",
            "configurations",
            "list",
            "--filter=is_active:true",
            "--format=value(name)",
        ],
        timeout=timeout,
    )
    if result is None or result.returncode != 0:
        return ""
    return result.stdout.rstrip("\r\n")


def gcloud_project(timeout: float | None = None) -> str:
    if not have("gcloud"):
        return ""
    result = run_cmd(["gcloud", "config", "get-value", "project"], timeout=timeout)
    if result is None or result.returncode != 0:
        return ""
    value = result.stdout.rstrip("\r\n")
    return "" if value == "(unset)" else value


def aws_profile() -> str:
    return (
        os.environ.get("AWS_PROFILE")
        or os.environ.get("AWS_DEFAULT_PROFILE")
        or "default"
    )


def aws_region(timeout: float | None = None) -> str:
    region = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")
    if region:
        return region
    if not have("aws"):
        return ""
    profile = aws_profile()
    result = run_cmd(
        ["aws", "configure", "get", "region", "--profile", profile], timeout=timeout
    )
    if result is None or result.returncode != 0:
        return ""
    return result.stdout.rstrip("\r\n")


def aws_account() -> str:
    test_account = os.environ.get("CLOUD_CONTEXT_TEST_AWS_ACCOUNT", "")
    if test_account:
        return test_account
    if not have("aws"):
        return ""
    result = run_cmd(
        [
            "aws",
            "sts",
            "get-caller-identity",
            "--query",
            "Account",
            "--output",
            "text",
        ],
        timeout=1,
    )
    if result is None or result.returncode != 0:
        return ""
    return result.stdout.rstrip("\r\n")


def azure_value(query: str, timeout: float | None = None) -> str:
    if not have("az"):
        return ""
    result = run_cmd(
        ["az", "account", "show", "--query", query, "-o", "tsv"], timeout=timeout
    )
    if result is None or result.returncode != 0:
        return ""
    return result.stdout.rstrip("\r\n")


def list_azure_accounts(timeout: float | None = None) -> list[dict[str, object]]:
    result = subprocess.run(
        ["az", "account", "list", "-o", "json"],
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if result.returncode != 0:
        raise CliError("az account list failed")
    try:
        payload = json.loads(result.stdout or "[]")
    except ValueError as error:
        raise CliError("az account list returned invalid JSON") from error
    if not isinstance(payload, list):
        raise CliError("az account list returned non-list JSON")
    return [item for item in payload if isinstance(item, dict)]


def write_aws_env(paths: Paths, profile: str, region: str) -> None:
    ensure_state_root(paths)
    lines: list[str] = []
    if profile and profile != "default":
        lines.append(f"export AWS_PROFILE={shlex.quote(profile)}")
    else:
        lines.append("unset AWS_PROFILE")
    lines.append("unset AWS_DEFAULT_PROFILE")
    if region:
        lines.append(f"export AWS_REGION={shlex.quote(region)}")
        lines.append(f"export AWS_DEFAULT_REGION={shlex.quote(region)}")
    else:
        lines.append("unset AWS_DEFAULT_REGION AWS_REGION")
    atomic_write_private(paths.aws_env, "\n".join(lines) + "\n")
    paths.aws_cache.unlink(missing_ok=True)


def show_status() -> int:
    kube = clean(kubectl_context())
    gconfig = clean(gcloud_configuration())
    gproject = clean(gcloud_project())
    aprofile = clean(aws_profile())
    aregion = clean(aws_region())
    aaccount = clean(aws_account())
    azname = clean(azure_value("name"))
    azid = clean(azure_value("id"))
    print(f"kubectl  {kube or '<none>'}")
    gconfig_suffix = f" (config: {gconfig})" if gconfig else ""
    print(f"gcloud   {gproject or '<none>'}{gconfig_suffix}")
    if aaccount:
        region_suffix = f", region: {aregion}" if aregion else ""
        print(f"aws      {aaccount} (profile: {aprofile}{region_suffix})")
    else:
        print("aws      <none>")
    azid_suffix = f" ({azid})" if azid else ""
    print(f"azure    {azname or '<none>'}{azid_suffix}")
    return 0


def capture_profile_data() -> dict[str, str]:
    return {
        "kubectl_context": clean(kubectl_context()),
        "gcloud_configuration": clean(gcloud_configuration()),
        "gcloud_project": clean(gcloud_project()),
        "aws_profile": clean(aws_profile()),
        "aws_region": clean(aws_region()),
        "azure_subscription": clean(azure_value("id")),
    }


def format_profile_tsv(data: dict[str, str]) -> str:
    return "".join(f"{key}\t{data.get(key, '')}\n" for key in PROFILE_KEYS)


def write_profile_file(paths: Paths, file: Path, data: dict[str, str] | None = None) -> None:
    ensure_config_roots(paths)
    ensure_dir_private(file.parent)
    payload = data if data is not None else capture_profile_data()
    atomic_write_private(file, format_profile_tsv(payload))


def read_profile_file(file: Path) -> dict[str, str]:
    data = {key: "" for key in PROFILE_KEYS}
    for line in file.read_text(encoding="utf-8").splitlines():
        if "\t" not in line:
            continue
        key, value = line.split("\t", 1)
        if key in data and not data[key]:
            data[key] = value
    return data


def save_profile(paths: Paths, name: str) -> int:
    target = profile_path(paths, name)
    write_profile_file(paths, target)
    info(f"Saved cloud context profile '{name}' (identifiers only)")
    return 0


def profile_has_context(data: dict[str, str]) -> bool:
    aws = data.get("aws_profile", "")
    return bool(
        data.get("kubectl_context")
        or data.get("gcloud_configuration")
        or data.get("gcloud_project")
        or (aws and aws != "default")
        or data.get("aws_region")
        or data.get("azure_subscription")
    )


def prune_recent_profiles(paths: Paths) -> None:
    files = sorted(
        (p for p in paths.recent_profile_root.iterdir() if p.is_file() and p.suffix == ".tsv"),
        key=lambda p: p.name,
        reverse=True,
    )
    for stale in files[5:]:
        stale.unlink(missing_ok=True)


def snapshot_recent_profile(paths: Paths) -> None:
    raw_ts = os.environ.get("CLOUD_CONTEXT_TIMESTAMP", "")
    if raw_ts:
        if TIMESTAMP_RE.fullmatch(raw_ts):
            timestamp = raw_ts
        else:
            warn("Ignoring invalid CLOUD_CONTEXT_TIMESTAMP override")
            timestamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    else:
        timestamp = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    ensure_config_roots(paths)
    candidate = paths.recent_profile_root / f"{timestamp}.tsv"
    suffix = 0
    while candidate.exists():
        suffix += 1
        candidate = paths.recent_profile_root / f"{timestamp}-{suffix}.tsv"
    data = capture_profile_data()
    if not profile_has_context(data):
        return
    write_profile_file(paths, candidate, data)
    prune_recent_profiles(paths)
    info(f"Cached current contexts as recent profile '{candidate.stem}'")


def remember_selection(paths: Paths, provider: str, value: str) -> None:
    ensure_config_roots(paths)
    target = paths.recent_selection_root / provider
    existing: list[str] = []
    if target.is_file():
        try:
            existing = target.read_text(encoding="utf-8").splitlines()
        except OSError:
            existing = []
    items: list[str] = []
    seen: set[str] = set()
    for entry in [value, *existing]:
        if entry and entry not in seen:
            seen.add(entry)
            items.append(entry)
            if len(items) == 5:
                break
    atomic_write_private(target, "\n".join(items) + ("\n" if items else ""))


def order_selections(paths: Paths, provider: str, available_items: list[str]) -> list[str]:
    recent_file = paths.recent_selection_root / provider
    recent: list[str] = []
    if recent_file.is_file():
        try:
            recent = [line for line in recent_file.read_text(encoding="utf-8").splitlines() if line]
        except OSError:
            recent = []
    available: list[str] = []
    available_set: set[str] = set()
    for item in available_items:
        if item and item not in available_set:
            available_set.add(item)
            available.append(item)
    ordered: list[str] = []
    shown: set[str] = set()
    for item in recent:
        if item in available_set and item not in shown:
            shown.add(item)
            ordered.append(item)
    for item in available:
        if item not in shown:
            shown.add(item)
            ordered.append(item)
    return ordered


def order_tabbed_selections(
    paths: Paths, provider: str, pairs: list[tuple[str, str]]
) -> list[tuple[str, str]]:
    recent_file = paths.recent_selection_root / provider
    recent_keys: list[str] = []
    if recent_file.is_file():
        try:
            for line in recent_file.read_text(encoding="utf-8").splitlines():
                key = line.split("\t", 1)[0]
                if key:
                    recent_keys.append(key)
        except OSError:
            recent_keys = []
    by_key: dict[str, tuple[str, str]] = {}
    available_keys: list[str] = []
    for key, label in pairs:
        if key and key not in by_key:
            by_key[key] = (key, label)
            available_keys.append(key)
    ordered: list[tuple[str, str]] = []
    shown: set[str] = set()
    for key in recent_keys:
        if key in by_key and key not in shown:
            shown.add(key)
            ordered.append(by_key[key])
    for key in available_keys:
        if key not in shown:
            shown.add(key)
            ordered.append(by_key[key])
    return ordered


def fzf_pick(
    prompt: str, items: list[str], extra_args: list[str] | None = None
) -> tuple[int, str]:
    if not require_fzf():
        return 1, ""
    cmd = [
        "fzf",
        "--height=60%",
        "--layout=reverse",
        "--border",
        f"--prompt={prompt}> ",
        "--header=Enter: select  Esc: cancel",
        *(extra_args or []),
    ]
    payload = "\n".join(items) + "\n"
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    stdout = ""
    try:
        stdout, _ = proc.communicate(payload)
    except BrokenPipeError:
        proc.wait()
    if proc.returncode != 0:
        return proc.returncode or 1, ""
    return 0, stdout.rstrip("\r\n")


def select_gcloud_project(paths: Paths) -> int:
    if not have("gcloud"):
        warn("gcloud is unavailable")
        return 1
    if not require_fzf():
        return 1
    timeout_s = discovery_timeout()
    try:
        account_res = subprocess.run(
            [
                "gcloud",
                "auth",
                "list",
                "--filter=status:ACTIVE",
                "--format=value(account)",
            ],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except subprocess.TimeoutExpired:
        warn(f"GCloud account check timed out after {timeout_s}s")
        return 1
    first_account = (
        account_res.stdout.splitlines()[0]
        if account_res.returncode == 0 and account_res.stdout.splitlines()
        else ""
    )
    if not clean(first_account):
        warn("No active GCloud account; run 'gcloud auth login'")
        return 1
    try:
        projects_res = subprocess.run(
            [
                "gcloud",
                "projects",
                "list",
                "--filter=lifecycleState:ACTIVE",
                "--format=value(projectId)",
                "--quiet",
            ],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except subprocess.TimeoutExpired:
        warn(f"GCloud project discovery timed out after {timeout_s}s")
        return 1
    if projects_res.returncode != 0:
        warn("GCloud project discovery failed; run 'gcloud projects list' for details")
        return 1
    current = clean(gcloud_project(timeout=timeout_s))
    raw_choices = ([current] if current else []) + [
        clean(line) for line in projects_res.stdout.splitlines()
    ]
    choices = order_selections(paths, "gcloud", raw_choices)
    if not choices:
        warn("No accessible GCloud projects were found")
        return 1
    rc, raw_choice = fzf_pick("GCP project", choices)
    if rc != 0:
        return rc
    choice = clean(raw_choice)
    if not choice:
        return 1
    set_res = subprocess.run(
        ["gcloud", "config", "set", "project", choice, "--quiet"],
        stdout=subprocess.DEVNULL,
        check=False,
    )
    if set_res.returncode != 0:
        return set_res.returncode
    remember_selection(paths, "gcloud", choice)
    info(f"Selected GCP project '{choice}'")
    return 0


def select_aws_profile(paths: Paths) -> int:
    if not have("aws"):
        warn("AWS CLI is unavailable")
        return 1
    if not require_fzf():
        return 1
    timeout_s = discovery_timeout()
    try:
        profiles_res = subprocess.run(
            ["aws", "configure", "list-profiles"],
            capture_output=True,
            text=True,
            timeout=timeout_s,
            check=False,
        )
    except subprocess.TimeoutExpired:
        warn(f"AWS profile discovery timed out after {timeout_s}s")
        return 1
    if profiles_res.returncode != 0:
        warn("AWS profile discovery failed; run 'aws configure list-profiles' for details")
        return 1
    current = clean(aws_profile())
    raw_choices = ([current] if current else []) + [
        clean(line) for line in profiles_res.stdout.splitlines()
    ]
    choices = order_selections(paths, "aws", raw_choices)
    if not choices:
        warn("No AWS profiles were found")
        return 1
    rc, raw_choice = fzf_pick("AWS profile", choices)
    if rc != 0:
        return rc
    choice = clean(raw_choice)
    if not choice:
        return 1
    region_res = run_cmd(
        ["aws", "configure", "get", "region", "--profile", choice], timeout=timeout_s
    )
    region = region_res.stdout if region_res and region_res.returncode == 0 else ""
    write_aws_env(paths, choice, clean(region))
    remember_selection(paths, "aws", choice)
    info(f"Selected AWS profile '{choice}'")
    info("The shell wrapper applies it to this shell")
    return 0


def select_azure_subscription(paths: Paths) -> int:
    if not have("az"):
        warn("Azure CLI is unavailable")
        return 1
    if not require_fzf():
        return 1
    timeout_s = discovery_timeout()
    try:
        accounts = list_azure_accounts(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        warn(f"Azure subscription discovery timed out after {timeout_s}s")
        return 1
    except CliError:
        warn("Azure subscription discovery failed; run 'az account list' for details")
        return 1
    current_id = clean(azure_value("id", timeout=timeout_s))
    current_name = clean(azure_value("name", timeout=timeout_s))
    pairs: list[tuple[str, str]] = []
    if current_id:
        pairs.append((current_id, current_name or current_id))
    for item in accounts:
        sub_id = clean(str(item.get("id") or ""))
        sub_name = clean(str(item.get("name") or ""))
        if sub_id:
            pairs.append((sub_id, sub_name or sub_id))
    ordered = order_tabbed_selections(paths, "azure", pairs)
    if not ordered:
        warn("No Azure subscriptions were found")
        return 1
    rc, raw_choice = fzf_pick(
        "Azure subscription",
        [f"{sub_id}\t{sub_name}" for sub_id, sub_name in ordered],
        extra_args=["--delimiter=\t", "--with-nth=2,1"],
    )
    if rc != 0:
        return rc
    sub_id_raw, _, sub_name_raw = raw_choice.partition("\t")
    subscription_id = clean(sub_id_raw)
    subscription_name = clean(sub_name_raw)
    if not subscription_id:
        return 1
    try:
        set_res = subprocess.run(
            ["az", "account", "set", "--subscription", subscription_id],
            stdout=subprocess.DEVNULL,
            timeout=timeout_s,
            check=False,
        )
    except subprocess.TimeoutExpired:
        warn(f"Timed out selecting Azure subscription after {timeout_s}s")
        return 1
    if set_res.returncode != 0:
        return set_res.returncode
    remember_selection(paths, "azure", subscription_id)
    info(f"Selected Azure subscription '{subscription_name or subscription_id}'")
    return 0


def select_provider(paths: Paths, provider: str | None) -> int:
    value = provider or ""
    if value in ("gcloud", "google"):
        return select_gcloud_project(paths)
    if value == "aws":
        return select_aws_profile(paths)
    if value in ("azure", "az"):
        return select_azure_subscription(paths)
    print(
        f"Unknown selectable provider: {value or '<none>'} (expected gcloud, aws, or azure)",
        file=sys.stderr,
    )
    return 2


def validate_profile_contexts(data: dict[str, str]) -> bool:
    kube = data.get("kubectl_context", "")
    gconfig = data.get("gcloud_configuration", "")
    aprofile = data.get("aws_profile", "")
    azure = data.get("azure_subscription", "")
    timeout_s = discovery_timeout()
    failed = False

    if kube:
        if not have("kubectl"):
            warn(f"kubectl is required to load context '{kube}'")
            failed = True
        else:
            res = run_cmd(
                ["kubectl", "config", "get-contexts", kube, "-o", "name"],
                timeout=timeout_s,
            )
            if res is None or res.returncode != 0 or kube not in res.stdout.splitlines():
                warn(f"kubectl context '{kube}' does not exist locally")
                failed = True

    if gconfig:
        if not have("gcloud"):
            warn(f"gcloud is required to load configuration '{gconfig}'")
            failed = True
        else:
            res = run_cmd(
                [
                    "gcloud",
                    "config",
                    "configurations",
                    "describe",
                    gconfig,
                    "--format=value(name)",
                ],
                timeout=timeout_s,
            )
            if res is None or res.returncode != 0 or gconfig not in res.stdout.splitlines():
                warn(f"gcloud configuration '{gconfig}' does not exist locally")
                failed = True

    if aprofile and aprofile != "default":
        if not have("aws"):
            warn(f"AWS CLI is required to load profile '{aprofile}'")
            failed = True
        else:
            res = run_cmd(["aws", "configure", "list-profiles"], timeout=timeout_s)
            if res is None or res.returncode != 0 or aprofile not in res.stdout.splitlines():
                warn(f"AWS profile '{aprofile}' does not exist locally")
                failed = True

    if not azure and have("az") and clean(azure_value("id", timeout=timeout_s)):
        warn(
            "An empty Azure selection cannot be restored safely; "
            "account cache preserved, profile not loaded"
        )
        failed = True

    if azure:
        if not have("az"):
            warn(f"Azure CLI is required to load subscription '{azure}'")
            failed = True
        else:
            try:
                accounts = list_azure_accounts(timeout=timeout_s)
                found = any(item.get("id") == azure for item in accounts)
            except (CliError, subprocess.TimeoutExpired):
                found = False
            if not found:
                warn(
                    f"Azure subscription '{azure}' is not available in the local account cache"
                )
                failed = True

    return not failed


def clear_provider(paths: Paths, provider: str) -> bool:
    if provider in ("kubectl", "kube"):
        if not have("kubectl"):
            warn("kubectl is unavailable")
            return False
        res = run_cmd(["kubectl", "config", "unset", "current-context"])
        if res is None or res.returncode != 0:
            warn("kubectl is unavailable or has no current context")
            return False
        return True
    if provider in ("gcloud", "google"):
        if not have("gcloud"):
            warn("gcloud is unavailable")
            return False
        res = run_cmd(["gcloud", "config", "unset", "project", "--quiet"])
        if res is None or res.returncode != 0:
            warn("gcloud is unavailable or has no active project")
            return False
        return True
    if provider == "aws":
        write_aws_env(paths, "", "")
        return True
    if provider in ("azure", "az"):
        warn(
            "Azure clear is unsupported without resetting the account cache; "
            "selection preserved. Run az account clear manually only if you intend to sign in again"
        )
        return False
    raise CliError(f"Unknown provider: {provider}", code=2)


def apply_profile_data(paths: Paths, data: dict[str, str], name: str) -> bool:
    kube = data.get("kubectl_context", "")
    gconfig = data.get("gcloud_configuration", "")
    gproject = data.get("gcloud_project", "")
    aprofile = data.get("aws_profile", "")
    aregion = data.get("aws_region", "")
    azure = data.get("azure_subscription", "")

    if kube:
        res = run_cmd(["kubectl", "config", "use-context", kube])
        if res is None or res.returncode != 0:
            warn(f"kubectl context '{kube}' could not be activated")
            return False
    elif have("kubectl"):
        if not clear_provider(paths, "kubectl"):
            return False

    if gconfig:
        res = run_cmd(["gcloud", "config", "configurations", "activate", gconfig, "--quiet"])
        if res is None or res.returncode != 0:
            warn(f"gcloud configuration '{gconfig}' could not be activated")
            return False

    if gproject:
        res = run_cmd(["gcloud", "config", "set", "project", gproject, "--quiet"])
        if res is None or res.returncode != 0:
            warn(f"gcloud project '{gproject}' could not be activated")
            return False
    elif have("gcloud"):
        if not clear_provider(paths, "gcloud"):
            return False

    if azure:
        res = run_cmd(["az", "account", "set", "--subscription", azure])
        if res is None or res.returncode != 0:
            warn(f"Azure subscription '{azure}' could not be activated")
            return False

    write_aws_env(paths, aprofile, aregion)
    info(f"Loaded cloud context profile '{name}'")
    info("AWS selection is active in this shell through the shell cloud-context wrapper")
    return True


def cloudsdk_active_config_path() -> Path:
    raw = os.environ.get("CLOUDSDK_CONFIG", "")
    root = Path(raw).expanduser() if raw else Path.home() / ".config/gcloud"
    return root / "active_config"


@dataclass(frozen=True)
class ActiveConfigSnapshot:
    path: Path
    existed: bool
    is_symlink: bool
    content: bytes | None


def snapshot_active_config() -> ActiveConfigSnapshot:
    path = cloudsdk_active_config_path()
    is_symlink = path.is_symlink()
    existed = path.exists() or is_symlink
    content: bytes | None = None
    if not is_symlink and path.is_file():
        try:
            content = path.read_bytes()
        except OSError:
            content = None
    return ActiveConfigSnapshot(
        path=path, existed=existed, is_symlink=is_symlink, content=content
    )


def restore_empty_gconfig(pre_active: ActiveConfigSnapshot) -> bool:
    path = pre_active.path
    if pre_active.is_symlink or path.is_symlink() or path.parent.is_symlink():
        warn("Unable to safely restore symlinked gcloud active_config")
        return False
    try:
        if not pre_active.existed:
            if path.is_file():
                path.unlink()
            elif path.exists():
                warn("Unable to deactivate non-regular gcloud active_config")
                return False
        elif pre_active.content is not None:
            atomic_write_private(path, pre_active.content)
        else:
            warn("Unable to restore pre-load gcloud active_config state")
            return False
    except (OSError, CliError):
        warn("Unable to restore pre-load gcloud active_config state")
        return False
    if have("gcloud") and clean(gcloud_configuration()):
        warn("gcloud configuration could not be deactivated during rollback")
        return False
    return True


def rollback_profile_data(
    paths: Paths,
    snapshot_data: dict[str, str],
    pre_active: ActiveConfigSnapshot,
    target_gconfig: str,
) -> bool:
    kube = snapshot_data.get("kubectl_context", "")
    gconfig = snapshot_data.get("gcloud_configuration", "")
    gproject = snapshot_data.get("gcloud_project", "")
    aprofile = snapshot_data.get("aws_profile", "")
    aregion = snapshot_data.get("aws_region", "")
    azure = snapshot_data.get("azure_subscription", "")

    if kube:
        res = run_cmd(["kubectl", "config", "use-context", kube])
        if res is None or res.returncode != 0:
            warn(f"kubectl context '{kube}' could not be activated")
            return False
    elif have("kubectl") and clean(kubectl_context()):
        if not clear_provider(paths, "kubectl"):
            return False

    if gconfig:
        res = run_cmd(
            ["gcloud", "config", "configurations", "activate", gconfig, "--quiet"]
        )
        if res is None or res.returncode != 0:
            warn(f"gcloud configuration '{gconfig}' could not be activated")
            return False
        if gproject:
            res = run_cmd(["gcloud", "config", "set", "project", gproject, "--quiet"])
            if res is None or res.returncode != 0:
                warn(f"gcloud project '{gproject}' could not be activated")
                return False
        elif have("gcloud"):
            if not clear_provider(paths, "gcloud"):
                return False
    elif target_gconfig:
        if not restore_empty_gconfig(pre_active):
            return False
    else:
        if gproject:
            res = run_cmd(["gcloud", "config", "set", "project", gproject, "--quiet"])
            if res is None or res.returncode != 0:
                warn(f"gcloud project '{gproject}' could not be activated")
                return False
        elif have("gcloud") and clean(gcloud_project()):
            if not clear_provider(paths, "gcloud"):
                return False

    if azure:
        res = run_cmd(["az", "account", "set", "--subscription", azure])
        if res is None or res.returncode != 0:
            warn(f"Azure subscription '{azure}' could not be activated")
            return False

    write_aws_env(paths, aprofile, aregion)
    return True


def load_profile_file(paths: Paths, file: Path, name: str) -> int:
    if not file.is_file() or not os.access(file, os.R_OK):
        warn("Cloud context profile not found")
        return 1
    data = read_profile_file(file)
    if not validate_profile_contexts(data):
        warn(f"Profile '{name}' was not loaded; no contexts were changed")
        return 1
    ensure_state_root(paths)
    fd, tmp_name = tempfile.mkstemp(dir=paths.state_root, prefix="context-recovery.")
    os.close(fd)
    snapshot = Path(tmp_name)
    pre_data = capture_profile_data()
    pre_active = snapshot_active_config()
    atomic_write_private(snapshot, format_profile_tsv(pre_data))
    if apply_profile_data(paths, data, name):
        snapshot.unlink(missing_ok=True)
        return 0
    warn(f"Profile '{name}' was only partially loaded; inspect cloud-context --status")
    warn("Profile activation failed; restoring previous provider selections")
    if rollback_profile_data(paths, pre_data, pre_active, data.get("gcloud_configuration", "")):
        snapshot.unlink(missing_ok=True)
        warn("Previous provider selections restored")
    else:
        warn(
            f"Recovery incomplete; identifier-only snapshot retained at {snapshot}; "
            "inspect cloud-context --status"
        )
    return 1


def load_profile(paths: Paths, name: str) -> int:
    return load_profile_file(paths, profile_path(paths, name), name)


def load_recent_profile(paths: Paths) -> int:
    if not require_fzf():
        return 1
    if not paths.recent_profile_root.is_dir():
        info("No recent cloud context profiles")
        return 1
    stems = sorted(
        (
            p.stem
            for p in paths.recent_profile_root.iterdir()
            if p.is_file() and p.suffix == ".tsv"
        ),
        reverse=True,
    )
    if not stems:
        info("No recent cloud context profiles")
        return 1
    rc, raw_choice = fzf_pick("Recent context", stems)
    if rc != 0:
        return rc
    choice = clean(raw_choice)
    if not choice:
        return 1
    validate_name(choice)
    return load_profile_file(paths, paths.recent_profile_root / f"{choice}.tsv", choice)


def clear_contexts(paths: Paths, raw_provider: str | None = "all") -> int:
    provider = normalize_provider(raw_provider)
    snapshot_recent_profile(paths)
    if provider == "all":
        failed = False
        for item in TEST_PROVIDERS:
            if not clear_provider(paths, item):
                failed = True
        if failed:
            warn("Clear completed with unavailable or failed providers")
            return 1
        info("Cleared kubectl, gcloud, AWS, and Azure contexts through native interfaces")
        return 0
    if not clear_provider(paths, provider):
        return 1
    info(f"Cleared {provider} context through its native interface")
    return 0


def reject_test_credentials(provider: str) -> bool:
    failed = False
    for name, owner in TEST_CREDENTIAL_OVERRIDES:
        if provider in ("all", owner) and name in os.environ:
            warn(f"Refusing fake context: credential override {name} is set")
            failed = True
    return not failed


def confirm_test_reset(assume_yes: bool) -> bool:
    if assume_yes or os.environ.get("CLOUD_CONTEXT_ASSUME_YES") == "1":
        return True
    if not sys.stdin.isatty():
        warn("Test context reset requires confirmation; rerun with --yes")
        return False
    print("Clear existing fake cloud contexts before testing? [y/N] ", end="", file=sys.stderr, flush=True)
    try:
        answer = sys.stdin.readline().rstrip("\r\n")
    except OSError:
        return False
    if answer.lower() in ("y", "yes"):
        return True
    info("Test context change cancelled")
    return False


@contextlib.contextmanager
def test_mode_lock(paths: Paths) -> Iterator[None]:
    ensure_state_root(paths)
    fd = os.open(paths.test_lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def write_test_fixtures(paths: Paths) -> None:
    ensure_dir_private(paths.test_root)
    for rel in ("kube", "gcloud", "gcloud/configurations", "aws", "azure", "sessions"):
        ensure_dir_private(paths.test_root / rel)
    atomic_write_private(paths.test_root / "kube/config", TEST_KUBE_CONFIG)
    atomic_write_private(paths.test_root / "gcloud/active_config", "test\n")
    atomic_write_private(
        paths.test_root / "gcloud/configurations/config_test", TEST_GCLOUD_CONFIG
    )
    atomic_write_private(paths.test_root / "aws/config", TEST_AWS_CONFIG)
    atomic_write_private(paths.test_root / "aws/credentials", "")
    atomic_write_private(paths.test_root / "azure/azureProfile.json", TEST_AZURE_PROFILE)


def _load_test_snapshot(snapshot_path: Path) -> dict[str, dict[str, object]] | None:
    try:
        loaded = json.loads(snapshot_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(loaded, dict) or not isinstance(loaded.get("vars"), dict):
        return None
    return loaded


def snapshot_test_environment(paths: Paths) -> dict[str, dict[str, object]]:
    snapshot_path = paths.session_dir / "original-env.json"
    if snapshot_path.is_file():
        loaded = _load_test_snapshot(snapshot_path)
        if loaded is None:
            raise CliError(
                f"Corrupt cloud-context test snapshot: {snapshot_path}; run cloud-context --test-clear to reset"
            )
        return loaded
    ensure_dir_private(paths.session_dir)
    payload = {
        "schema": 1,
        "vars": {
            name: (
                {"set": True, "value": os.environ[name]}
                if name in os.environ
                else {"set": False, "value": ""}
            )
            for name in TEST_TRACKED_VARS
        },
    }
    atomic_write_private(snapshot_path, json.dumps(payload) + "\n")
    return payload


def write_test_environment(
    paths: Paths, snapshot: dict[str, dict[str, object]], enabled: list[str]
) -> None:
    ensure_state_root(paths)
    lines = ["# Generated by cloud-context --test; source through the shell wrapper."]
    vars_map = snapshot.get("vars", {})
    for name in TEST_TRACKED_VARS:
        entry = vars_map.get(name, {})
        if entry.get("set"):
            lines.append(f"export {name}={shlex.quote(str(entry.get('value', '')))}")
        else:
            lines.append(f"unset {name}")
    enabled_set = set(enabled)
    if "kubectl" in enabled_set:
        lines.append(f"export KUBECONFIG={shlex.quote(str(paths.test_root / 'kube/config'))}")
    if "gcloud" in enabled_set:
        lines.append(f"export CLOUDSDK_CONFIG={shlex.quote(str(paths.test_root / 'gcloud'))}")
    if "aws" in enabled_set:
        lines.extend(
            [
                "export AWS_PROFILE=cloud-context-test",
                "unset AWS_DEFAULT_PROFILE AWS_REGION",
                "export AWS_DEFAULT_REGION=us-east-1",
                f"export AWS_CONFIG_FILE={shlex.quote(str(paths.test_root / 'aws/config'))}",
                f"export AWS_SHARED_CREDENTIALS_FILE={shlex.quote(str(paths.test_root / 'aws/credentials'))}",
                "export CLOUD_CONTEXT_TEST_AWS_ACCOUNT=000000000042",
            ]
        )
    if "azure" in enabled_set:
        lines.append(f"export AZURE_CONFIG_DIR={shlex.quote(str(paths.test_root / 'azure'))}")
    atomic_write_private(paths.test_env, "\n".join(lines) + "\n")
    paths.aws_cache.unlink(missing_ok=True)


def test_contexts(paths: Paths, raw_provider: str = "all", assume_yes: bool = False) -> int:
    provider = normalize_provider(raw_provider)
    if not reject_test_credentials(provider):
        return 1
    if not confirm_test_reset(assume_yes):
        return 1
    enabled = list(TEST_PROVIDERS) if provider == "all" else [provider]
    with test_mode_lock(paths):
        write_test_fixtures(paths)
        snapshot = snapshot_test_environment(paths)
        ensure_dir_private(paths.session_dir)
        atomic_write_private(
            paths.session_dir / "enabled.json",
            json.dumps({"schema": 1, "providers": enabled}) + "\n",
        )
        write_test_environment(paths, snapshot, enabled)
    label = "all providers" if provider == "all" else provider
    info(f"Enabled fake {label} prompt fixture; not a security sandbox")
    info("The shell wrapper applies it to this shell; use cloud-context --test-clear")
    return 0


def run_test_command(paths: Paths, args: list[str]) -> int:
    provider = "all"
    assume_yes = False
    provider_set = False
    for arg in args:
        if arg in ("-y", "--yes"):
            assume_yes = True
        else:
            if provider_set:
                print("Only one test provider may be selected", file=sys.stderr)
                return 2
            provider = arg
            provider_set = True
    return test_contexts(paths, provider, assume_yes)


def clear_test_contexts(paths: Paths, raw_provider: str | None = "all") -> int:
    provider = normalize_provider(raw_provider)
    snapshot_path = paths.session_dir / "original-env.json"
    if not snapshot_path.is_file():
        info("No fake cloud contexts are active")
        return 0
    with test_mode_lock(paths):
        if not snapshot_path.is_file():
            info("No fake cloud contexts are active")
            return 0
        snapshot = _load_test_snapshot(snapshot_path)
        if snapshot is None:
            if provider != "all":
                raise CliError(
                    "Corrupt cloud-context test snapshot; run cloud-context --test-clear to reset"
                )
            warn(
                "Test environment snapshot is corrupt; clearing test overrides without restoring prior shell variables"
            )
            snapshot = {"schema": 1, "vars": {}}
        enabled_path = paths.session_dir / "enabled.json"
        current_enabled: list[str] = []
        if enabled_path.is_file():
            try:
                loaded = json.loads(enabled_path.read_text(encoding="utf-8"))
                if isinstance(loaded, dict) and isinstance(loaded.get("providers"), list):
                    current_enabled = [str(p) for p in loaded["providers"]]
            except (OSError, ValueError):
                current_enabled = []
        remaining = (
            []
            if provider == "all"
            else [item for item in current_enabled if item != provider]
        )
        write_test_environment(paths, snapshot, remaining)
        if remaining:
            atomic_write_private(
                enabled_path,
                json.dumps({"schema": 1, "providers": remaining}) + "\n",
            )
        else:
            shutil.rmtree(paths.session_dir, ignore_errors=True)
            sessions_dir = paths.test_root / "sessions"
            if not sessions_dir.exists() or not any(sessions_dir.iterdir()):
                shutil.rmtree(paths.test_root, ignore_errors=True)
    label = "all providers" if provider == "all" else provider
    info(f"Removed isolated fake {label} context")
    return 0


def aws_identity_key() -> str:
    """Hash AWS configuration metadata locally without persisting secret contents."""
    digest = hashlib.sha256()
    for name in AWS_IDENTITY_ENV_VARS:
        digest.update(f"{name}={os.environ.get(name, '')}\0".encode("utf-8"))
    aws_config = os.environ.get("AWS_CONFIG_FILE") or str(Path.home() / ".aws/config")
    aws_creds = os.environ.get("AWS_SHARED_CREDENTIALS_FILE") or str(
        Path.home() / ".aws/credentials"
    )
    file_candidates = [
        aws_config,
        aws_creds,
        os.environ.get("AWS_WEB_IDENTITY_TOKEN_FILE", ""),
        os.environ.get("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", ""),
    ]
    for candidate in file_candidates:
        digest.update(f"{candidate}\0".encode("utf-8"))
        if not candidate:
            continue
        path = Path(candidate)
        if path.is_file() and os.access(path, os.R_OK):
            try:
                file_hash = hashlib.sha256(path.read_bytes()).hexdigest()
                digest.update(f"{file_hash}  -\n".encode("utf-8"))
            except OSError:
                pass
    return digest.hexdigest()


def prompt_aws(paths: Paths, flag: str = "") -> int:
    test_account = os.environ.get("CLOUD_CONTEXT_TEST_AWS_ACCOUNT", "")
    if test_account:
        if not ACCOUNT_ID_RE.fullmatch(test_account):
            return 1
        print(test_account)
        return 0
    if not have("aws"):
        return 1
    profile = aws_identity_key()
    now = int(time.time())
    if flag != "--refresh" and paths.aws_cache.is_file() and os.access(paths.aws_cache, os.R_OK):
        try:
            cached_line = paths.aws_cache.read_text(encoding="utf-8").splitlines()[0]
            parts = cached_line.split("\t", 2)
            if len(parts) == 3:
                cached_at_raw, cached_profile, cached_account = parts
                if cached_profile == profile and cached_at_raw.isdigit():
                    cached_at = int(cached_at_raw)
                    if 0 <= now - cached_at < 30:
                        if cached_account != "-":
                            print(cached_account)
                            return 0
                        return 1
        except (OSError, IndexError):
            pass
    account = clean(aws_account())
    if not ACCOUNT_ID_RE.fullmatch(account):
        account = "-"
    ensure_state_root(paths)
    atomic_write_private(paths.aws_cache, f"{now}\t{profile}\t{account}\n")
    if account != "-":
        print(account)
        return 0
    return 1


def shorten_prompt_label(value: str, max_len: int = 28) -> str:
    if max_len < 16:
        max_len = 28
    if len(value) <= max_len:
        return value
    tail = max_len - 2
    return ".." + value[-tail:]


def prompt_kubectl() -> int:
    context = clean(kubectl_context())
    if not context:
        return 1
    raw_max = os.environ.get("CLOUD_CONTEXT_MAX_LENGTH", "28")
    max_len = int(raw_max) if raw_max.isdigit() else 28
    output = shorten_prompt_label(context, max_len)
    ns_res = run_cmd(
        ["kubectl", "config", "view", "--minify", "--output", "jsonpath={..namespace}"]
    )
    namespace = ns_res.stdout.rstrip("\r\n") if ns_res and ns_res.returncode == 0 else ""
    if namespace and namespace != "default":
        print(f"{output} ({clean(namespace)})")
    else:
        print(output)
    return 0


def list_profiles(paths: Paths) -> int:
    if paths.config_root.is_dir():
        names = sorted(
            p.stem
            for p in paths.config_root.iterdir()
            if p.is_file() and p.suffix == ".tsv"
        )
        for name in names:
            print(name)
    return 0


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    paths = Paths.from_env()
    command = args[0] if args else "--status"

    if command in ("--status", "status"):
        return show_status()
    if command in ("-s", "--save"):
        if len(args) < 2 or not args[1]:
            print(USAGE, file=sys.stderr)
            return 2
        return save_profile(paths, args[1])
    if command in ("-l", "--load"):
        if len(args) < 2 or not args[1]:
            print(USAGE, file=sys.stderr)
            return 2
        return load_profile(paths, args[1])
    if command == "--select":
        if len(args) < 2 or not args[1]:
            print(USAGE, file=sys.stderr)
            return 2
        return select_provider(paths, args[1])
    if command == "--recent":
        return load_recent_profile(paths)
    if command in ("-c", "--clear"):
        return clear_contexts(paths, args[1] if len(args) > 1 and args[1] else "all")
    if command in ("-t", "--test"):
        return run_test_command(paths, args[1:])
    if command == "--test-clear":
        return clear_test_contexts(
            paths, args[1] if len(args) > 1 and args[1] else "all"
        )
    if command in ("--list", "list"):
        return list_profiles(paths)
    if command == "prompt":
        target = args[1] if len(args) > 1 else ""
        if target == "aws":
            return prompt_aws(paths, args[2] if len(args) > 2 else "")
        if target in ("kubectl", "kube"):
            return prompt_kubectl()
        return 2
    if command in ("-h", "--help", "help"):
        print(USAGE)
        return 0
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except CliError as error:
        if str(error):
            print(error, file=sys.stderr)
        sys.exit(error.code)
