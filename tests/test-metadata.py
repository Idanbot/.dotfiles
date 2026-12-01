#!/usr/bin/python3
"""Shared parser, release mapping, and public shell metadata contract tests."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = (
    Path(sys.argv.pop(1)).resolve()
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-")
    else Path(__file__).resolve().parent.parent
)
sys.path.insert(0, str(ROOT / "scripts"))

from dotfiles.metadata import (  # noqa: E402
    MetadataError,
    load_metadata,
    load_repository,
    load_versions,
    release_fields,
    release_spec,
    validate_repository,
)


class MetadataTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)

    def write(self, name, text):
        path = self.root / name
        path.write_text(text)
        return path

    def cli(self, *args, check=True):
        return subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts/dotfiles/metadata.py"),
                *map(str, args),
            ],
            capture_output=True,
            text=True,
            check=check,
        )

    def shell(self, script, **env):
        return subprocess.run(
            ["bash", "-c", 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; ' + script],
            env={
                **os.environ,
                "DOTFILES_SOURCE_DIR": str(ROOT),
                "DOTFILES_VERSION_PLAN": "",
                **env,
            },
            capture_output=True,
            text=True,
        )

    def test_scalars_comments_quotes_flow_yaml_and_order(self):
        path = self.write(
            "versions.yaml",
            """second:
  numeric: 01.20
  date: 2026-10-19
  quoted: "1.2#build:7" # actual comment
  escaped: 'don''t-strip'
first: {inline: latest}
""",
        )
        data = load_versions(path)
        self.assertEqual(list(data), ["second", "first"])
        self.assertEqual(list(data["second"]), ["numeric", "date", "quoted", "escaped"])
        self.assertEqual(data["second"]["numeric"], "01.20")
        self.assertEqual(data["second"]["date"], "2026-10-19")
        self.assertEqual(data["second"]["quoted"], "1.2#build:7")
        self.assertEqual(data["second"]["escaped"], "don't-strip")

    def test_invalid_versions_fail_with_path(self):
        fixtures = [
            "",
            "[]",
            "core: []",
            "core: {tool: []}",
            "core: {tool: null}",
            "core: {tool: true}",
            'core: {tool: ""}',
            'core: {tool: "line\\nbreak"}',
            "core: {tool: 1, tool: 2}",
            "core: {}\ncore: {}",
            "core: {tool: 1}\ncore: {other: 2}",
            "core: [",
            "core: {tool: !!python/object:untrusted {}}",
            "? [invalid, key]\n: {}",
            "core: {tool: &recursive {child: *recursive}}",
        ]
        for fixture in fixtures:
            with self.subTest(fixture=fixture):
                path = self.write("invalid.yaml", fixture)
                with self.assertRaises(MetadataError) as raised:
                    load_versions(path)
                self.assertIn(str(path), str(raised.exception))

    def test_metadata_integrity_and_coverage_validation(self):
        prefix = "core:\n  tool:\n    source: github\n    owner: dotfiles-binary\n"
        for suffix in (
            "",
            "    integrity: null\n",
            "    integrity: missing\n",
            "    integrity: pinned-sha256\n",
            "    integrity: upstream-checksum\n    sha256: bad\n",
            "    integrity: upstream-checksum\n    repo: []\n",
            "    integrity: upstream-checksum\n    osv_ecosystem: Go\n",
            "    integrity: upstream-checksum\n    osv_package: stdlib\n",
        ):
            with self.subTest(suffix=suffix):
                with self.assertRaises(MetadataError):
                    load_metadata(self.write("meta.yaml", prefix + suffix))
        digest = "0" * 64
        valid = load_metadata(
            self.write(
                "meta.yaml",
                prefix + f"    integrity: pinned-sha256\n    sha256: {digest}\n",
            )
        )
        self.assertEqual(valid["core"]["tool"]["sha256"], digest)
        versions = {"core": {"tool": "1.2"}}
        self.assertEqual(validate_repository(versions, valid), (versions, valid))
        with self.assertRaisesRegex(MetadataError, "missing metadata"):
            validate_repository(versions, {})
        with self.assertRaisesRegex(MetadataError, "metadata without version"):
            validate_repository({}, valid)

    def test_release_mapping_and_arch_specific_precedence(self):
        meta = {
            "repo": "vendor/tool",
            "tag_template": "tool-v{version}",
            "asset_template": "tool-{tag}-{arch}.zip",
            "arch_amd64": "x64",
            "arch_arm64": "aarch64",
        }
        self.assertEqual(
            release_spec(meta, "v1.2.3", "amd64"),
            {
                "repo": "vendor/tool",
                "tag": "tool-v1.2.3",
                "asset": "tool-tool-v1.2.3-x64.zip",
            },
        )
        meta["asset_template_arm64"] = "tool-{release_arch}.tgz"
        self.assertEqual(
            release_spec(meta, "1.2.3", "arm64")["asset"], "tool-aarch64.tgz"
        )
        for broken in ({"repo": "x/y"}, {**meta, "tag_template": "{unknown}"}):
            with self.assertRaises(MetadataError):
                release_spec(broken, "1", "amd64")
        with self.assertRaises(MetadataError):
            release_spec(meta, "1", "mips")

    def test_repository_release_cli_and_fonts(self):
        versions, metadata = load_repository(ROOT)
        specs = 0
        for section, tools in metadata.items():
            for name, meta in tools.items():
                if not meta.get("tag_template"):
                    continue
                specs += 1
                output = self.cli(
                    "release-spec",
                    ROOT / "packages.meta.yaml",
                    ROOT / "packages.yaml",
                    f"{section}.{name}",
                ).stdout.strip()
                fields = output.split("|")
                self.assertEqual(len(fields), 5)
                self.assertEqual(fields[0], meta["repo"])
                self.assertEqual(fields[1], meta["tag_template"])
                self.assertEqual(
                    fields[2],
                    meta["asset_template"].replace(
                        "{font}", versions["fonts"]["nerd_font"]
                    ),
                )
        self.assertGreater(specs, 20)
        result = self.cli(
            "release-spec",
            ROOT / "packages.meta.yaml",
            ROOT / "packages.yaml",
            "missing.tool",
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Traceback", result.stderr)

    def test_shell_lookup_defaults_overrides_and_invalid_input(self):
        versions = self.write("versions.yaml", 'core: {tool: "v1.2#7"}\n')
        meta = self.write(
            "meta.yaml",
            """core:
  tool: {source: npm, owner: npm, integrity: npm-registry, package: "@vendor/tool#1"}
""",
        )
        result = self.shell(
            "package_version core tool; package_version core absent fallback; "
            "package_metadata core tool package; package_metadata core tool absent fallback",
            DOTFILES_PACKAGES_FILE=str(versions),
            DOTFILES_PACKAGES_META_FILE=str(meta),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["v1.2#7", "fallback", "@vendor/tool#1", "fallback"],
        )
        result = self.shell(
            "package_version core tool fallback; package_metadata core tool source fallback",
            DOTFILES_PACKAGES_FILE=str(self.root / "missing"),
            DOTFILES_PACKAGES_META_FILE=str(self.root / "missing-meta"),
        )
        self.assertEqual(result.stdout.splitlines(), ["fallback", "fallback"])
        self.write("versions.yaml", "core: {tool: []}")
        result = self.shell(
            "package_version core tool fallback", DOTFILES_PACKAGES_FILE=str(versions)
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected a nonempty string scalar", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_release_fields_cli_and_font_templates(self):
        meta = {
            "repo": "vendor/tool",
            "tag_template": "tool-v{version}",
            "asset_template": "tool-{tag}-{arch}.zip",
            "arch_amd64": "x64",
            "arch_arm64": "aarch64",
            "checksum_template": "https://github.com/{repo}/releases/download/{tag}/{asset}.sha256",
        }
        amd64 = release_fields(meta, "v1.2.3", "amd64")
        self.assertEqual(
            amd64,
            {
                "repo": "vendor/tool",
                "tag": "tool-v1.2.3",
                "arch": "x64",
                "asset": "tool-tool-v1.2.3-x64.zip",
                "url": "https://github.com/vendor/tool/releases/download/tool-v1.2.3/tool-tool-v1.2.3-x64.zip",
                "checksum": "https://github.com/vendor/tool/releases/download/tool-v1.2.3/tool-tool-v1.2.3-x64.zip.sha256",
            },
        )
        font_meta = ROOT / "packages.meta.yaml"
        packages_file = ROOT / "packages.yaml"
        self.assertEqual(
            self.cli(
                "release-field",
                font_meta,
                "fonts",
                "nerd_font_version",
                "3.5.1",
                "arm64",
                "checksum",
                "--packages",
                packages_file,
            ).stdout.strip(),
            "https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/SHA-256.txt",
        )
        self.assertEqual(
            self.cli(
                "release-field",
                font_meta,
                "fonts",
                "nerd_font_version",
                "3.5.1",
                "amd64",
                "asset",
                "--font",
                "JetBrainsMono",
            ).stdout.strip(),
            "JetBrainsMono.zip",
        )
        no_checksum = self.cli(
            "release-field",
            font_meta,
            "core",
            "eza",
            "0.23.5",
            "arm64",
            "checksum",
            check=False,
        )
        self.assertNotEqual(no_checksum.returncode, 0)
        self.assertNotIn("Traceback", no_checksum.stderr)

    def test_batched_shell_cache_invalidation_and_safety(self):
        source = self.root / "src"
        shutil.copytree(ROOT / "scripts", source / "scripts")
        calls_file = self.root / "metadata_calls"
        real_meta = ROOT / "scripts/dotfiles/metadata.py"
        wrapper = source / "scripts/dotfiles/metadata.py"
        wrapper.write_text(
            f"#!{sys.executable}\n"
            "import os, sys\n"
            "with open(os.environ['META_CALLS'], 'a') as h:\n"
            "    h.write(' '.join(sys.argv[1:3]) + '\\n')\n"
            f"os.execv({sys.executable!r}, [{sys.executable!r}, {str(real_meta)!r}, *sys.argv[1:]])\n"
        )
        wrapper.chmod(0o755)

        versions = self.write(
            "packages.yaml",
            "core:\n"
            "  tool: \"1.2.3\"\n"
            "  special: \"1.2#7 'q' $UNSET \\\\s\"\n"
            "fonts:\n"
            "  nerd_font: FiraMono\n",
        )
        meta = self.write(
            "packages.meta.yaml",
            "core:\n"
            "  tool:\n"
            "    source: github\n"
            "    owner: dotfiles-binary\n"
            "    repo: vendor/tool\n"
            "    tag_template: \"v{version}\"\n"
            "    asset_template: \"tool-{version}-{arch}.tar.gz\"\n"
            "    arch_amd64: x64\n"
            "    arch_arm64: arm64\n"
            "    checksum_template: \"https://github.com/{repo}/releases/download/{tag}/{asset}.sha256\"\n"
            "    binary: realtool\n"
            "    integrity: upstream-checksum\n"
            "  special:\n"
            "    source: npm\n"
            "    owner: npm\n"
            "    package: \"@scope/pkg#1\"\n"
            "    integrity: npm-registry\n"
            "fonts:\n"
            "  nerd_font:\n"
            "    source: github\n"
            "    owner: dotfiles-assets\n"
            "    repo: ryanoasis/nerd-fonts\n"
            "    integrity: upstream-checksum\n",
        )
        plan = self.write(
            "plan.json",
            json.dumps(
                {
                    "schema": 1,
                    "tools": {
                        "core.tool": {
                            "target": "2.0.0",
                            "decision": {
                                "schema": 1,
                                "operation": "preserve",
                                "target": "2.0.0",
                                "reason": "preserve external binary",
                                "evidence": {"path": "/custom/bin/realtool"},
                            },
                        }
                    },
                }
            ),
        )
        base_env = {
            **os.environ,
            "DOTFILES_SOURCE_DIR": str(source),
            "DOTFILES_PACKAGES_FILE": str(versions),
            "DOTFILES_PACKAGES_META_FILE": str(meta),
            "DOTFILES_VERSION_PLAN": str(plan),
            "DOTFILES_STATE_DIR": str(self.root / "state"),
            "META_CALLS": str(calls_file),
        }
        probe_script = (
            'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"\n'
            'printf "%s\\n" "$(package_version core tool)"\n'
            'printf "%s\\n" "$(package_version core special)"\n'
            'printf "%s\\n" "$(package_metadata core special package)"\n'
            'printf "%s\\n" "$(package_release_field core tool 2.0.0 arm64 asset)"\n'
            'printf "%s\\n" "$(package_release_field core tool 2.0.0 amd64 url)"\n'
            'printf "%s\\n" "$(package_release_field core tool 2.0.0 arm64 checksum)"\n'
            'printf "%s\\n" "$(version_plan_value core.tool target)"\n'
            'printf "%s\\n" "$(tool_id_for_binary realtool)"\n'
            'printf "%s\\n" "$(version_plan_decision core.tool 2.0.0 /custom/bin/realtool)"\n'
            'printf "%s\\n" "$(version_plan_decision core.tool 2.0.0 /changed)"\n'
        )
        res = subprocess.run(["bash", "-euo", "pipefail", "-c", probe_script], env=base_env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = res.stdout.splitlines()
        self.assertEqual(len(calls_file.read_text().splitlines()), 1)
        self.assertEqual(lines[0], "2.0.0")
        self.assertEqual(lines[1], "1.2#7 'q' $UNSET \\s")
        self.assertEqual(lines[2], "@scope/pkg#1")
        self.assertEqual(lines[3], "tool-2.0.0-arm64.tar.gz")
        self.assertEqual(lines[4], "https://github.com/vendor/tool/releases/download/v2.0.0/tool-2.0.0-x64.tar.gz")
        self.assertEqual(lines[5], "https://github.com/vendor/tool/releases/download/v2.0.0/tool-2.0.0-arm64.tar.gz.sha256")
        self.assertEqual(lines[6], "2.0.0")
        self.assertEqual(lines[7], "core.tool")
        self.assertEqual(lines[8], "preserve\tpreserve external binary")
        self.assertEqual(lines[9], "preserve-stale")

        cache_file = self.root / "run.cache"
        write_res = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", 'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; packages_write_cache "$1"', "_", str(cache_file)],
            env=base_env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(write_res.returncode, 0, write_res.stderr)
        self.assertEqual(cache_file.stat().st_mode & 0o777, 0o600)
        calls_before = len(calls_file.read_text().splitlines())
        warm_res = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", probe_script],
            env={**base_env, "DOTFILES_METADATA_CACHE": str(cache_file)},
            capture_output=True,
            text=True,
        )
        self.assertEqual(warm_res.returncode, 0, warm_res.stderr)
        self.assertEqual(warm_res.stdout, res.stdout)
        self.assertEqual(len(calls_file.read_text().splitlines()), calls_before)

        # Updating manifests or plan invalidates both in-memory and shared caches.
        self.write(
            "packages.yaml",
            "core:\n  tool: \"3.0.0\"\n  special: \"updated\"\nfonts:\n  nerd_font: FiraMono\n",
        )
        updated_res = subprocess.run(
            [
                "bash",
                "-euo",
                "pipefail",
                "-c",
                'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; DOTFILES_VERSION_PLAN="" package_version core tool',
            ],
            env={**base_env, "DOTFILES_METADATA_CACHE": str(cache_file)},
            capture_output=True,
            text=True,
        )
        self.assertEqual(updated_res.stdout.strip(), "3.0.0")

        # Symlinked or world-readable shared cache files are ignored rather than trusted.
        poison = self.root / "poison.cache"
        poison.write_text(cache_file.read_text().replace("\x1f2.0.0", "\x1f9.9.9"))
        poison.chmod(0o644)
        symlink_cache = self.root / "link.cache"
        private_poison = self.root / "private-poison.cache"
        private_poison.write_text(poison.read_text())
        private_poison.chmod(0o600)
        symlink_cache.symlink_to(private_poison)
        for bad_cache in (poison, symlink_cache):
            safe_res = subprocess.run(
                [
                    "bash",
                    "-euo",
                    "pipefail",
                    "-c",
                    'source "$DOTFILES_SOURCE_DIR/scripts/lib.sh"; DOTFILES_VERSION_PLAN="" package_version core special',
                ],
                env={**base_env, "DOTFILES_METADATA_CACHE": str(bad_cache)},
                capture_output=True,
                text=True,
            )
            self.assertEqual(safe_res.stdout.strip(), "updated")

    def test_section_hash_preserves_legacy_section_text_digest(self):
        section = "core:\n  tool: '1'\n\n"
        path = self.write("versions.yaml", section + "other: {tool: '2'}\n")
        before = self.cli("section-hash", path, "core").stdout
        self.assertEqual(before.strip(), hashlib.sha256(section.encode()).hexdigest())
        self.write("versions.yaml", "# comment\n" + section + "other: {tool: '9'}\n")
        self.assertEqual(before, self.cli("section-hash", path, "core").stdout)
        self.write("versions.yaml", "core:\n  tool: '3'\n")
        self.assertNotEqual(before, self.cli("section-hash", path, "core").stdout)

    def test_generators_format_fields_and_validate_before_writing(self):
        versions = self.write("packages.yaml", 'core: {tool: "1.2.3"}\n')
        metadata = self.write(
            "packages.meta.yaml",
            """core:
  tool:
    source: github
    owner: dotfiles-binary
    repo: vendor/tool
    tag_template: "v{version}"
    asset_template: "tool-{arch}.zip"
    arch_amd64: x64
    arch_arm64: aarch64
    integrity: upstream-checksum
""",
        )
        lock = self.root / "packages.lock"
        inventory = self.root / "inventory.md"
        readme = self.write(
            "README.md",
            "before\n<!-- tool-versions:start -->\nold\n<!-- tool-versions:end -->\nafter\n",
        )

        def generate(script, *args):
            return subprocess.run(
                ["bash", str(ROOT / "scripts" / script), *map(str, args)],
                env={**os.environ, "DOTFILES_DIR": str(self.root)},
                text=True,
                capture_output=True,
            )

        result = generate("generate-package-lock.sh", lock)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            lock.read_text(),
            "# packages.lock \u2014 generated from packages.yaml and packages.meta.yaml\n"
            "# Regenerate with: ./scripts/generate-package-lock.sh\n\ngenerated_from:\n"
            f"  packages: {hashlib.sha256(versions.read_bytes()).hexdigest()}\n"
            f"  metadata: {hashlib.sha256(metadata.read_bytes()).hexdigest()}\n\ntools:\n"
            "  - section: core\n    name: tool\n    version: 1.2.3\n    source: github\n"
            '    owner: dotfiles-binary\n    repo: vendor/tool\n    tag_template: "v{version}"\n'
            '    asset_template: "tool-{arch}.zip"\n    arch_amd64: x64\n    arch_arm64: aarch64\n'
            "    integrity: upstream-checksum\n",
        )
        result = generate("generate-tool-inventory.sh", inventory, readme)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            inventory.read_text().endswith(
                "| core | tool | 1.2.3 | github | dotfiles-binary | upstream-checksum |\n"
            )
        )
        self.assertEqual(
            readme.read_text(),
            "before\n<!-- tool-versions:start -->\n| Category | Tools and Requested Versions |\n"
            "| --- | --- |\n| core | `tool` 1.2.3 |\n<!-- tool-versions:end -->\nafter\n",
        )
        previous = lock.read_bytes(), inventory.read_bytes(), readme.read_bytes()
        self.write("packages.yaml", "core: {tool: []}\n")
        self.assertNotEqual(generate("generate-package-lock.sh", lock).returncode, 0)
        self.assertNotEqual(
            generate("generate-tool-inventory.sh", inventory, readme).returncode, 0
        )
        self.assertEqual(
            previous, (lock.read_bytes(), inventory.read_bytes(), readme.read_bytes())
        )


if __name__ == "__main__":
    unittest.main()
