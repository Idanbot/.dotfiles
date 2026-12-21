#!/usr/bin/env bash
# Failed integrity or ineligible releases must never become accepted updates.
set -euo pipefail
DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
exec /usr/bin/python3 - "$DOTFILES_DIR" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import quote

import yaml

ROOT = Path(sys.argv.pop(1)).resolve()
TRACKED = ("packages.yaml", "packages.meta.yaml", "packages.lock", "README.md",
           "docs/tool-inventory.md", ".chezmoiexternal.yaml")
SHA = "a" * 64
AWS_FPR = "FB5DB77FD5C118B80511ADA8A6310ACC4672475C"


class UpdaterTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.tmp = Path(self.directory.name)
        self.source = self.tmp / "source"
        shutil.copytree(ROOT / "scripts", self.source / "scripts",
                        ignore=shutil.ignore_patterns("__pycache__"))
        for name in TRACKED:
            target = self.source / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, target)
        self.pins = yaml.safe_load((self.source / "packages.yaml").read_text())
        self.meta = yaml.safe_load((self.source / "packages.meta.yaml").read_text())
        self.responses = {}
        self.calls = self.tmp / "calls"
        self.arg_log = self.tmp / "curl-args.jsonl"
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text('''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
url = args[-1]
with open(os.environ["MOCK_CALLS"], "a") as log:
    log.write(url + "\\n")
with open(os.environ["MOCK_ARG_LOG"], "a") as log:
    log.write(json.dumps(args) + "\\n")
item = json.loads(Path(os.environ["MOCK_RESPONSES"]).read_text()).get(url, {})
body = item.get("body", "")
body = body if isinstance(body, str) else json.dumps(body)
if "-o" in args:
    Path(args[args.index("-o") + 1]).write_text(body)
else:
    sys.stdout.write(body)
sys.exit(item.get("status", 22))
''')
        curl.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}",
                    "HOME": str(self.tmp), "DOTFILES_SOURCE_DIR": str(self.source),
                    "DOTFILES_STATE_DIR": str(self.tmp / "state"),
                    "GITHUB_TOKEN": "fixture-token", "GH_TOKEN": "fixture-token",
                    "MOCK_CALLS": str(self.calls),
                    "MOCK_ARG_LOG": str(self.arg_log),
                    "MOCK_RESPONSES": str(self.tmp / "responses.json")}
        for name in ("DOTFILES_UPGRADE_FIXTURE", "DOTFILES_PACKAGES_FILE", "DOTFILES_META_FILE",
                     "DOTFILES_PACKAGES_META_FILE", "DOTFILES_EXTERNALS_FILE", "DOTFILES_DIR"):
            self.env.pop(name, None)

    def install_mock_gpg(self, fingerprint=AWS_FPR, verify_status=0):
        gpg = self.bin / "gpg"
        gpg.write_text(f'''#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == --with-colons ]]; then
    printf 'fpr:::::::::%s:\\n' "{fingerprint}"
    exit 0
  fi
  if [[ "$arg" == --verify ]]; then
    exit {verify_status}
  fi
done
exit 0
''')
        gpg.chmod(0o755)
        self.addCleanup(lambda: gpg.unlink(missing_ok=True))

    def respond(self, url, body, status=0):
        self.responses[url] = {"body": body, "status": status}
        return url

    def run_updater(self, *args):
        Path(self.env["MOCK_RESPONSES"]).write_text(json.dumps(self.responses))
        result = subprocess.run(
            ["bash", str(self.source / "scripts/update-packages.sh"), *args,
             "--report", str(self.tmp / "report.md")],
            env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=60,
        )
        self.output = result.stdout
        self.report = (self.tmp / "report.md").read_text()
        return result.returncode

    def snapshot(self):
        return {name: (self.source / name).read_bytes() for name in TRACKED}

    def reject(self, target, unresolved=True):
        before = self.snapshot()
        try:
            status = self.run_updater("--apply", target)
            changed = [name for name, body in before.items()
                       if (self.source / name).read_bytes() != body]
            self.assertEqual(changed, [], f"Rejected {target} mutated outputs:\n{self.output}")
            self.assertNotEqual(status, 0, self.output)
            if unresolved:
                self.assertIn("unresolved", self.report)
                self.assertIn("selected updates contain unresolved checksums", self.output)
        finally:
            for name, body in before.items():
                (self.source / name).write_bytes(body)

    def fail_transfers(self, target, urls, unresolved=True):
        for url in urls:
            original = self.responses[url].copy()
            for status, body in ((22, ""), (18, original["body"])):
                with self.subTest(target=target, url=url, status=status):
                    self.responses[url] = {"body": body, "status": status}
                    self.reject(target, unresolved=unresolved)
            self.responses[url] = original

    def test_github_fallback_and_release_metadata(self):
        assets = []
        urls = []
        for arch in ("x86_64", "aarch64"):
            asset = f"eza_{arch}-unknown-linux-gnu.tar.gz"
            url = self.respond(f"https://fixtures.test/{asset}", "partial archive")
            assets.append({"name": asset, "browser_download_url": url})
            urls.append(url)
        release = self.respond("https://api.github.com/repos/eza-community/eza/releases/tags/v99.0.0",
                               {"tag_name": "v99.0.0", "assets": assets})
        self.fail_transfers("core.eza@99.0.0", urls)
        for asset in assets:
            asset["digest"] = "sha256:" + SHA
        self.responses[release]["body"] = {"tag_name": "v99.0.0", "assets": assets}
        self.fail_transfers("core.eza@99.0.0", [release], unresolved=False)

    def test_external_archives(self):
        for ident, repo in (("core.fzf", "junegunn/fzf"),
                            ("ai_tools.ponytail", "DietrichGebert/ponytail"),
                            ("ai_tools.caveman", "juliusbrussee/caveman")):
            group, key = ident.split(".")
            self.respond(f"https://api.github.com/repos/{repo}/releases/tags/v99.0.0",
                         {"tag_name": "v99.0.0"})
            old = self.respond(f"https://codeload.github.com/{repo}/tar.gz/refs/tags/v{self.pins[group][key]}",
                               "complete old archive")
            new = self.respond(f"https://codeload.github.com/{repo}/tar.gz/refs/tags/v99.0.0",
                               "partial new archive")
            self.fail_transfers(ident + "@99.0.0", [old, new] if key == "fzf" else [new])

    def test_pypi_integrity(self):
        package = "tmuxp"
        current = self.pins["terminal"][package]
        base = f"https://pypi.org/pypi/{package}"
        self.respond(base + "/json", {"info": {"version": "99.0.0"},
                                     "releases": {current: [{}], "99.0.0": [{}]}})
        urls = [self.respond(f"{base}/{value}/json", {"urls": [{"digests": {"sha256": SHA}}]})
                for value in (current, "99.0.0")]
        self.fail_transfers("terminal.tmuxp@99.0.0", urls)

    def test_mutable_installer_transfer_failure(self):
        for key in ("codex_cli", "antigravity_cli"):
            url = self.respond(self.meta["ai_tools"][key]["url"], "partial installer")
            self.fail_transfers("ai_tools." + key, [url], unresolved=False)

    def node_checksums(self, value):
        return self.respond(f"https://nodejs.org/dist/v{value}/SHASUMS256.txt",
                            "".join(f"{SHA}  node-v{value}-linux-{arch}.tar.xz\n"
                                    for arch in ("x64", "arm64")))

    def test_direct_checksums(self):
        self.install_mock_gpg()
        for ident, proposed in (("languages.node", "26.99.9"), ("languages.go", "1.27.99"),
                                ("languages.java", "25.99.0+1"), ("cloud.kubectl", "1.99.0"),
                                ("cloud.helm", "4.99.0"), ("cloud.terraform", "1.99.0"),
                                ("cloud.aws_cli", "2.99.0")):
            group, key = ident.split(".")
            urls = []
            validation_urls = set()
            if key == "node":
                self.respond("https://nodejs.org/dist/index.json", [{"version": "v" + proposed}])
            elif key == "kubectl":
                self.respond("https://dl.k8s.io/release/stable-1.99.txt", f"v{proposed}\n")
            elif key == "helm":
                self.respond(f"https://api.github.com/repos/helm/helm/releases/tags/v{proposed}",
                             {"tag_name": f"v{proposed}"})
            elif key == "terraform":
                self.respond(f"https://api.github.com/repos/hashicorp/terraform/releases/tags/v{proposed}",
                             {"tag_name": f"v{proposed}"})
            elif key == "aws_cli":
                self.respond("https://api.github.com/repos/aws/aws-cli/tags?per_page=100",
                             [{"name": proposed}])
            for value in (self.pins[group][key], proposed):
                if key == "node":
                    url = self.node_checksums(value)
                    if value == proposed:
                        urls.append(url)
                elif key == "go":
                    files = [{"filename": f"go{v}.linux-{arch}.tar.gz", "sha256": SHA}
                             for v in (self.pins[group][key], proposed) for arch in ("amd64", "arm64")]
                    url = self.respond("https://go.dev/dl/?mode=json&include=all",
                                       [{"version": "go" + proposed, "stable": True, "files": files}])
                    urls = [url]
                    validation_urls.add(url)
                elif key == "java":
                    for arch in ("x64", "aarch64"):
                        for path_part in (f"feature_releases/{value.split('.')[0]}/ga",
                                          f"latest/{value.split('.')[0]}/hotspot"):
                            url = self.respond(
                                f"https://api.adoptium.net/v3/assets/{path_part}?architecture={arch}&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os=linux&vendor=eclipse"
                                if "feature_releases" in path_part
                                else f"https://api.adoptium.net/v3/assets/{path_part}?architecture={arch}&image_type=jdk&os=linux",
                                [{"release_name": "jdk-" + v, "binaries": [{"package": {"checksum": SHA}}]}
                                 for v in (self.pins[group][key], proposed)])
                            if value == proposed and "feature_releases" in path_part:
                                urls.append(url)
                                if arch == "x64":
                                    validation_urls.add(url)
                elif key == "terraform":
                    url = self.respond(
                        f"https://releases.hashicorp.com/terraform/{value}/terraform_{value}_SHA256SUMS",
                        "".join(f"{SHA}  terraform_{value}_linux_{arch}.zip\n" for arch in ("amd64", "arm64")))
                    if value == proposed:
                        urls.append(url)
                else:
                    for arch in ("amd64", "arm64"):
                        if key == "kubectl":
                            url, body = f"https://dl.k8s.io/release/v{value}/bin/linux/{arch}/kubectl.sha256", SHA
                            self.respond(url, body)
                            if value == proposed:
                                urls.append(url)
                        elif key == "helm":
                            url = f"https://get.helm.sh/helm-v{value}-linux-{arch}.tar.gz.sha256sum"
                            body = f"{SHA}  helm-v{value}-linux-{arch}.tar.gz\n"
                            self.respond(url, body)
                            if value == proposed:
                                urls.append(url)
                        else:
                            vendor_arch = "x86_64" if arch == "amd64" else "aarch64"
                            zip_url = f"https://awscli.amazonaws.com/awscli-exe-linux-{vendor_arch}-{value}.zip"
                            self.respond(zip_url, "aws archive")
                            self.respond(zip_url + ".sig", "aws sig")
                            if value == proposed:
                                urls.extend((zip_url, zip_url + ".sig"))
            for url in urls:
                original = self.responses[url].copy()
                unresolved = url not in validation_urls
                for status, body in ((22, ""), (18, original["body"])):
                    with self.subTest(target=ident + "@" + proposed, url=url, status=status):
                        self.responses[url] = {"body": body, "status": status}
                        self.reject(ident + "@" + proposed, unresolved=unresolved)
                self.responses[url] = original

    def npm(self, ident, choices, latest):
        group, key = ident.split(".")
        package = self.meta[group][key]["package"]
        base = "https://registry.npmjs.org/" + quote(package, safe="@")
        versions = {value: {"version": value, "engines": {"node": engine},
                            "dist": {"integrity": "sha512-fixture-" + value}}
                    for value, engine in choices.items()}
        self.respond(base, {"dist-tags": {"latest": latest}, "versions": versions})
        self.respond(base + "/latest", versions[latest])
        for value, item in versions.items():
            self.respond(base + "/" + value, item)

    def candidate_fixture(self):
        self.pins["languages"].update(node="26.11.1", npm="12.0.0", typescript="7.0.0")
        self.pins["ai_tools"].update(opencode="1.0.0", ponytail_caveman="1.0.0")
        (self.source / "packages.yaml").write_text(yaml.safe_dump(self.pins, sort_keys=False))
        self.respond("https://nodejs.org/dist/index.json",
                     [{"version": "v" + value} for value in ("27.0.0", "26.12.0", "26.11.2")])
        for value in ("26.11.1", "26.11.2", "26.12.0", "27.0.0"):
            self.node_checksums(value)
        for ident in ("ai_tools.opencode", "ai_tools.ponytail_caveman"):
            self.npm(ident, {"1.0.0": ">=26", "1.1.0": ">=26", "2.0.0": ">=26.12",
                             "3.0.0": ">=27", "4.0.0": ">=26"}, "3.0.0")
        self.npm("languages.npm", {"12.0.0": ">=26", "12.0.1": ">=26",
                                   "13.0.0": ">=26.12", "14.0.0": ">=27"}, "14.0.0")
        self.npm("languages.typescript", {"7.0.0": ">=26", "7.1.0": ">=26.12", "8.0.0": ">=26"}, "8.0.0")

    def assert_pins(self, **expected):
        actual = yaml.safe_load((self.source / "packages.yaml").read_text())
        for ident, value in expected.items():
            group, key = ident.split(".")
            self.assertEqual(actual[group][key], value, self.output)

    def test_selected_npm_uses_pinned_node(self):
        self.candidate_fixture()
        self.assertEqual(self.run_updater("--apply", "ai_tools.opencode", "ai_tools.ponytail_caveman", "languages.npm"), 0,
                         self.output)
        self.assert_pins(**{"languages.node": "26.11.1", "languages.npm": "12.0.1",
                            "ai_tools.opencode": "1.1.0", "ai_tools.ponytail_caveman": "1.1.0"})
        self.assertNotIn("https://nodejs.org/dist/index.json", self.calls.read_text())
        self.assertNotIn("/latest", self.calls.read_text())

    def test_npm_candidate_without_registry_integrity_is_rejected(self):
        self.candidate_fixture()
        url = "https://registry.npmjs.org/opencode-ai/1.1.0"
        for integrity in (None, ""):
            with self.subTest(integrity=integrity):
                self.respond(url, {"dist": {"integrity": integrity}})
                self.reject("ai_tools.opencode@1.1.0")

    def test_apply_all_uses_proposed_node_and_release_lines(self):
        self.candidate_fixture()
        self.pins["cloud"].update(kubectl="1.37.1", terraform="1.17.1")
        (self.source / "packages.yaml").write_text(yaml.safe_dump(self.pins, sort_keys=False))
        self.respond("https://dl.k8s.io/release/stable-1.37.txt", "v1.37.3\n")
        self.respond("https://dl.k8s.io/release/stable.txt", "v1.38.0\n")
        for value in ("1.37.1", "1.37.3", "1.38.0"):
            for arch in ("amd64", "arm64"):
                self.respond(f"https://dl.k8s.io/release/v{value}/bin/linux/{arch}/kubectl.sha256", SHA)
        terraform = "https://api.github.com/repos/hashicorp/terraform/releases"
        self.respond(terraform + "/latest", {"tag_name": "v2.0.0"})
        self.respond(terraform + "?per_page=100&page=1",
                     [{"tag_name": tag} for tag in ("v2.0.0", "v1.18.0-rc1", "v1.17.2")])
        for value in ("1.17.1", "1.17.2"):
            self.respond(f"https://releases.hashicorp.com/terraform/{value}/terraform_{value}_SHA256SUMS",
                         "".join(f"{SHA}  terraform_{value}_linux_{arch}.zip\n" for arch in ("amd64", "arm64")))
        self.assertEqual(self.run_updater("--apply-all"), 0, self.output)
        self.assert_pins(**{"languages.node": "26.12.0", "languages.npm": "13.0.0",
                            "languages.typescript": "7.1.0", "ai_tools.opencode": "2.0.0",
                            "cloud.kubectl": "1.37.3", "cloud.terraform": "1.17.2"})
        self.assertEqual(self.run_updater("--apply", "cloud.kubectl@1.38.0"), 0, self.output)
        self.assert_pins(**{"cloud.kubectl": "1.38.0"})

    def test_apply_all_skips_candidate_with_unresolved_integrity(self):
        self.candidate_fixture()
        self.pins["core"]["starship"] = "1.26.0"
        (self.source / "packages.yaml").write_text(yaml.safe_dump(self.pins, sort_keys=False))
        self.respond("https://api.github.com/repos/starship/starship/releases/latest",
                     {"tag_name": "v1.27.0"})
        self.respond("https://api.github.com/repos/starship/starship/releases/tags/v1.27.0",
                     {"assets": [
                         {"name": f"starship-{arch}-unknown-linux-gnu.tar.gz",
                          "browser_download_url": f"https://fixtures.test/starship-{arch}.tar.gz"}
                         for arch in ("x86_64", "aarch64")
                     ]})
        self.respond("https://fixtures.test/starship-x86_64.tar.gz", "", status=22)
        self.respond("https://fixtures.test/starship-aarch64.tar.gz", "", status=22)
        self.assertEqual(self.run_updater("--apply-all"), 0, self.output)
        self.assertIn("core.starship", self.report)
        self.assertIn("Skipping core.starship", self.output)
        self.assert_pins(**{"languages.node": "26.12.0", "core.starship": "1.26.0"})

    def test_starship_uses_published_architecture_assets(self):
        self.pins["core"]["starship"] = "1.26.0"
        (self.source / "packages.yaml").write_text(yaml.safe_dump(self.pins, sort_keys=False))
        for version in ("1.26.0", "1.27.0"):
            self.respond(f"https://api.github.com/repos/starship/starship/releases/tags/v{version}",
                         {"tag_name": f"v{version}",
                          "assets": [
                              {"name": f"starship-{arch}.tar.gz", "digest": f"sha256:{SHA}"}
                              for arch in ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-musl")
                          ]})
        self.assertEqual(self.run_updater("--apply", "core.starship@1.27.0"), 0, self.output)
        self.assert_pins(**{"core.starship": "1.27.0"})
        self.assertIn("`1.26.0` -> `1.27.0`", self.report)

    def test_node_checksum_failure_skips_only_node_in_grouped_apply(self):
        self.candidate_fixture()
        self.responses["https://nodejs.org/dist/v26.12.0/SHASUMS256.txt"]["status"] = 18
        self.assertEqual(self.run_updater("--apply-all"), 0, self.output)
        self.assertIn("Skipping languages.node", self.output)
        self.assert_pins(**{"languages.node": "26.11.1", "languages.npm": "13.0.0"})

    def test_explicit_node_governs_every_npm_candidate(self):
        for node, expected in (("26.11.2", "1.1.0"), ("27.0.0", "3.0.0")):
            with self.subTest(node=node):
                self.candidate_fixture()
                self.assertEqual(self.run_updater("--apply", "ai_tools.opencode", "languages.node@" + node), 0,
                                 self.output)
                self.assert_pins(**{"languages.node": node, "ai_tools.opencode": expected})

    def test_explicit_npm_cannot_bypass_eligibility(self):
        self.candidate_fixture()
        for target in ("ai_tools.opencode@3.0.0", "ai_tools.opencode@4.0.0",
                       "ai_tools.opencode@3.0.0-rc.1", "ai_tools.opencode@9.0.0"):
            with self.subTest(target=target):
                self.reject(target, unresolved=False)

    def test_explicit_compatible_major_remains_available(self):
        self.candidate_fixture()
        self.assertEqual(self.run_updater("--apply", "languages.typescript@8.0.0"), 0, self.output)
        self.assert_pins(**{"languages.typescript": "8.0.0", "languages.node": "26.11.1"})

    def test_incompatible_only_updates_are_held(self):
        self.candidate_fixture()
        self.npm("ai_tools.opencode", {"1.0.0": ">=26", "3.0.0": ">=27"}, "3.0.0")
        self.reject("ai_tools.opencode", unresolved=False)

    def test_aws_cli_requires_valid_pgp_signature_before_pinning(self):
        self.respond("https://api.github.com/repos/aws/aws-cli/tags?per_page=100",
                     [{"name": "2.99.0"}])
        amd_payload = "awscli-amd64-payload"
        arm_payload = "awscli-arm64-payload"
        amd_url = self.respond("https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.99.0.zip", amd_payload)
        arm_url = self.respond("https://awscli.amazonaws.com/awscli-exe-linux-aarch64-2.99.0.zip", arm_payload)
        self.respond(amd_url + ".sig", "forged signature")
        self.respond(arm_url + ".sig", "forged signature")
        # Real gpg must reject forged signatures against scripts/keys/aws-cli.asc.
        self.reject("cloud.aws_cli@2.99.0")
        self.install_mock_gpg(fingerprint="0" * 40, verify_status=0)
        self.reject("cloud.aws_cli@2.99.0")
        self.install_mock_gpg(fingerprint=AWS_FPR, verify_status=1)
        self.reject("cloud.aws_cli@2.99.0")
        self.install_mock_gpg(fingerprint=AWS_FPR, verify_status=0)
        self.responses[arm_url + ".sig"]["status"] = 22
        self.reject("cloud.aws_cli@2.99.0")
        self.responses[arm_url + ".sig"]["status"] = 0
        self.assertEqual(self.run_updater("--apply", "cloud.aws_cli@2.99.0"), 0, self.output)
        self.assert_pins(**{"cloud.aws_cli": "2.99.0"})
        updated_meta = yaml.safe_load((self.source / "packages.meta.yaml").read_text())
        self.assertEqual(
            updated_meta["cloud"]["aws_cli"]["sha256_amd64"],
            hashlib.sha256(amd_payload.encode()).hexdigest(),
        )
        self.assertEqual(
            updated_meta["cloud"]["aws_cli"]["sha256_arm64"],
            hashlib.sha256(arm_payload.encode()).hexdigest(),
        )
        logged_calls = [json.loads(line) for line in self.arg_log.read_text().splitlines()]
        self.assertTrue(logged_calls)
        self.assertTrue(all("--connect-timeout" in args and "--max-time" in args for args in logged_calls))

    def test_explicit_version_cannot_bypass_policy_on_candidate_or_github_routes(self):
        self.respond("https://api.github.com/repos/python/cpython/tags?per_page=100",
                     [{"name": "v3.14.10"}, {"name": "v3.15.0rc1"}])
        self.respond("https://static.rust-lang.org/dist/channel-rust-stable.toml",
                     '[pkg.rust]\nversion = "1.99.1 (fixture)"\n')
        for bad_tag in ("draft", "prerelease"):
            self.respond("https://api.github.com/repos/eza-community/eza/releases/tags/v99.99.99",
                         {"tag_name": "v99.99.99", bad_tag: True, "assets": []})
            self.reject("core.eza@99.99.99", unresolved=False)
        for target in ("languages.python@99.99.99", "languages.python@3.15.0rc1",
                       "languages.rust@99.99.99", "languages.rust@1.99.0-beta.1",
                       "core.eza@99.0.0-rc1", "ai_tools.codex_cli@1.0.0"):
            with self.subTest(target=target):
                self.reject(target, unresolved=False)

    def test_explicit_cross_major_stable_apply_succeeds_for_major_and_minor_ruled_tools(self):
        for arch in ("x64", "aarch64"):
            self.respond(
                f"https://api.adoptium.net/v3/assets/feature_releases/27/ga?architecture={arch}&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os=linux&vendor=eclipse",
                [{"release_name": "jdk-27.0.0+35", "binaries": [{"package": {"checksum": SHA}}]}],
            )
        self.assertEqual(self.run_updater("--apply", "languages.java@27.0.0+35"), 0, self.output)
        self.assert_pins(**{"languages.java": "27.0.0+35"})

        self.respond("https://api.github.com/repos/hashicorp/terraform/releases/tags/v2.0.0",
                     {"tag_name": "v2.0.0"})
        for value in (self.pins["cloud"]["terraform"], "2.0.0"):
            self.respond(
                f"https://releases.hashicorp.com/terraform/{value}/terraform_{value}_SHA256SUMS",
                "".join(f"{SHA}  terraform_{value}_linux_{arch}.zip\n" for arch in ("amd64", "arm64")),
            )
        self.assertEqual(self.run_updater("--apply", "cloud.terraform@2.0.0"), 0, self.output)
        self.assert_pins(**{"cloud.terraform": "2.0.0"})

        self.respond("https://api.github.com/repos/helm/helm/releases/tags/v5.0.0",
                     {"tag_name": "v5.0.0"})
        for value in (self.pins["cloud"]["helm"], "5.0.0"):
            for arch in ("amd64", "arm64"):
                self.respond(f"https://get.helm.sh/helm-v{value}-linux-{arch}.tar.gz.sha256sum",
                             f"{SHA}  helm-v{value}-linux-{arch}.tar.gz\n")
        self.assertEqual(self.run_updater("--apply", "cloud.helm@5.0.0"), 0, self.output)
        self.assert_pins(**{"cloud.helm": "5.0.0"})

    def test_apply_all_skips_mutable_vendor_scripts_without_opt_in(self):
        self.candidate_fixture()
        codex_url = self.meta["ai_tools"]["codex_cli"]["url"]
        ag_url = self.meta["ai_tools"]["antigravity_cli"]["url"]
        codex_body = "#!/bin/sh\necho new-codex\n"
        ag_body = "#!/bin/sh\necho new-antigravity\n"
        self.respond(codex_url, codex_body)
        self.respond(ag_url, ag_body)
        old_codex_sha = self.meta["ai_tools"]["codex_cli"]["sha256"]
        old_ag_sha = self.meta["ai_tools"]["antigravity_cli"]["sha256"]

        self.assertEqual(self.run_updater("--apply-all"), 0, self.output)
        meta_after = yaml.safe_load((self.source / "packages.meta.yaml").read_text())
        self.assertEqual(meta_after["ai_tools"]["codex_cli"]["sha256"], old_codex_sha)
        self.assertEqual(meta_after["ai_tools"]["antigravity_cli"]["sha256"], old_ag_sha)
        self.assertIn("Skipping ai_tools.codex_cli: mutable vendor install script", self.output)
        self.assertIn("Skipping ai_tools.antigravity_cli: mutable vendor install script", self.output)
        self.assertIn("./scripts/update-packages.sh --apply ai_tools.codex_cli", self.report)
        self.assertIn("Installer review required for `ai_tools.codex_cli`", self.report)

        self.assertEqual(self.run_updater("--apply", "ai_tools.codex_cli"), 0, self.output)
        meta_after = yaml.safe_load((self.source / "packages.meta.yaml").read_text())
        self.assertEqual(meta_after["ai_tools"]["codex_cli"]["sha256"], hashlib.sha256(codex_body.encode()).hexdigest())
        self.assertEqual(meta_after["ai_tools"]["antigravity_cli"]["sha256"], old_ag_sha)

        self.assertEqual(self.run_updater("--apply-all", "--include-mutable-scripts"), 0, self.output)
        meta_after = yaml.safe_load((self.source / "packages.meta.yaml").read_text())
        self.assertEqual(meta_after["ai_tools"]["antigravity_cli"]["sha256"], hashlib.sha256(ag_body.encode()).hexdigest())


unittest.main()
PY
