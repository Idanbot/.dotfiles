#!/usr/bin/env bash
# Fast repository policy checks for the CI gate.
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
NC='\033[0m'

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
FAILED=0

pass() { echo -e "  ${GREEN}✓${NC} $*"; }
fail() {
  echo -e "  ${RED}✗${NC} $*"
  FAILED=1
}

echo -e "\n${BOLD}══ Static Policy Test ══${NC}\n"

check_git_whitespace() {
  if ! git -C "$DOTFILES_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return 2
  fi

  if [[ -n "${GITHUB_BASE_REF:-}" ]]; then
    git -C "$DOTFILES_DIR" rev-parse --verify "refs/remotes/origin/$GITHUB_BASE_REF" >/dev/null
    git -C "$DOTFILES_DIR" diff --check "refs/remotes/origin/$GITHUB_BASE_REF" HEAD
  elif [[ "${GITHUB_ACTIONS:-}" == "true" ]] && git -C "$DOTFILES_DIR" rev-parse HEAD^ >/dev/null 2>&1; then
    git -C "$DOTFILES_DIR" diff --check HEAD^ HEAD
  else
    git -C "$DOTFILES_DIR" diff --check
  fi
}

if check_git_whitespace; then
  pass "git diff whitespace check passed"
else
  case $? in
    2)
      if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        fail "git repository metadata is required in CI"
      else
        pass "git diff whitespace check skipped outside a git worktree"
      fi
      ;;
    *)
      fail "git diff whitespace check failed"
      ;;
  esac
fi

check_json_files() {
  local target_root="$1" json_failed=0 json_file
  while IFS= read -r -d '' json_file; do
    if ! jq empty "$json_file" >/dev/null; then
      echo "    invalid JSON: ${json_file#"$target_root"/}"
      json_failed=1
    fi
  done < <(
    find "$target_root" \
      \( -path "$target_root/.git" -o -path "$target_root/artifacts" \) -prune -o \
      -type f \
      -name '*.json' \
      -print0
  )
  return "$json_failed"
}

if check_json_files "$DOTFILES_DIR"; then
  pass "JSON files parse cleanly"
else
  fail "one or more JSON files are invalid"
fi

missing_exec=$(
  find "$DOTFILES_DIR/scripts" "$DOTFILES_DIR/tests" \
    -type f -name '*.sh' ! -path "$DOTFILES_DIR/scripts/lib/*" \
    ! -perm -111 -print
)
if [[ -z "$missing_exec" ]]; then
  pass "script and test shell files are executable"
else
  echo "$missing_exec" | sed "s#^$DOTFILES_DIR/#    missing executable bit: #"
  fail "some shell entrypoints are not executable"
fi

if python3 "$DOTFILES_DIR/scripts/ci/run-tests.py" --root "$DOTFILES_DIR" --validate; then
  pass "every test entrypoint is registered or has an explicit caller"
else
  fail "test registry is incomplete"
fi

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

cp "$DOTFILES_DIR/README.md" "$tmpdir/README.md"
"$DOTFILES_DIR/scripts/generate-tool-inventory.sh" "$tmpdir/tool-inventory.md" "$tmpdir/README.md"
if cmp -s "$tmpdir/README.md" "$DOTFILES_DIR/README.md"; then
  pass "README version inventory is fresh"
else
  fail "README version inventory is stale; regenerate tool inventory"
fi
if cmp -s "$tmpdir/tool-inventory.md" "$DOTFILES_DIR/docs/tool-inventory.md"; then
  pass "tool inventory doc is fresh"
else
  diff -u "$DOTFILES_DIR/docs/tool-inventory.md" "$tmpdir/tool-inventory.md" || true
  fail "tool inventory doc is stale"
fi

"$DOTFILES_DIR/scripts/generate-keybinding-docs.sh" "$tmpdir/keybindings.md"
if cmp -s "$tmpdir/keybindings.md" "$DOTFILES_DIR/docs/keybindings.md"; then
  pass "keybinding doc is fresh"
else
  diff -u "$DOTFILES_DIR/docs/keybindings.md" "$tmpdir/keybindings.md" || true
  fail "keybinding doc is stale"
fi

check_markdown_and_workflows() {
  python3 - "$1" <<'PYTEST'
from __future__ import annotations

import re
import sys
from pathlib import Path
from urllib.parse import unquote

root = Path(sys.argv[1]).resolve()
failures: list[str] = []
link_pattern = re.compile(r"(?<!!)\[[^\]\n]+\]\(([^)\n]+)\)")

# Floating major/minor comments drift away from otherwise immutable SHA pins.
workflows_dir = root / ".github/workflows"
if workflows_dir.is_dir():
    for workflow in sorted(workflows_dir.glob("*.yml")):
        for number, line in enumerate(workflow.read_text().splitlines(), 1):
            if re.search(r"uses:.*@[0-9a-f]{40}\s+#\s+v\d+(?:\.\d+)?\s*$", line):
                failures.append(f"{workflow.relative_to(root)}:{number}: use an exact release version comment")


def ignored_target(target: str) -> bool:
    return (
        not target
        or target.startswith("#")
        or target.startswith("http://")
        or target.startswith("https://")
        or target.startswith("mailto:")
        or target.startswith("tel:")
    )


for markdown in sorted(root.rglob("*.md")):
    relative = markdown.relative_to(root)
    if ".git" in relative.parts or relative.parts[0] == "artifacts":
        continue
    text = markdown.read_text(encoding="utf-8")

    fence_open = False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fence_open = not fence_open
    if fence_open:
        failures.append(f"{relative}: unclosed fenced code block")

    for match in link_pattern.finditer(text):
        target = match.group(1).strip().split()[0].strip("<>")
        if ignored_target(target):
            continue

        path_part = target.split("#", 1)[0]
        if ignored_target(path_part):
            continue

        candidate = root / path_part.lstrip("/") if path_part.startswith("/") else markdown.parent / unquote(path_part)
        if not candidate.exists():
            failures.append(f"{relative}: missing local link target {target}")

if failures:
    for failure in failures:
        print(failure)
    raise SystemExit(1)
PYTEST
}

if check_markdown_and_workflows "$DOTFILES_DIR"; then
  pass "Markdown local links and fenced code blocks are valid"
else
  fail "Markdown link/style check failed"
fi

# Leftover diagnostics under artifacts/ must not break static checks, while
# real invalid files outside artifacts/ must still fail closed.
artifacts_fixture="$tmpdir/artifacts-fixture"
mkdir -p "$artifacts_fixture/artifacts" "$artifacts_fixture/sub"
cp "$DOTFILES_DIR/.yamllint.yml" "$artifacts_fixture/.yamllint.yml"
printf '{"ok": true}\n' >"$artifacts_fixture/valid.json"
printf '# Fixture\n' >"$artifacts_fixture/README.md"
printf 'ok: true\n' >"$artifacts_fixture/valid.yaml"
printf '{broken\n' >"$artifacts_fixture/artifacts/broken.json"
printf '```\n[bad](missing.md)\n' >"$artifacts_fixture/artifacts/broken.md"
printf 'bad: [unclosed\n' >"$artifacts_fixture/artifacts/broken.yaml"

if check_json_files "$artifacts_fixture" &&
  check_markdown_and_workflows "$artifacts_fixture" &&
  (cd "$artifacts_fixture" && yamllint . >/dev/null); then
  pass "artifacts/ leftovers do not break JSON, Markdown, or YAML checks"
else
  fail "artifacts/ exclusion regression failed"
fi

printf '{broken\n' >"$artifacts_fixture/sub/bad.json"
printf '[bad](missing.md)\n' >"$artifacts_fixture/sub/bad.md"
if ! check_json_files "$artifacts_fixture" >/dev/null 2>&1 &&
  ! check_markdown_and_workflows "$artifacts_fixture" >/dev/null 2>&1; then
  pass "invalid JSON and Markdown outside artifacts/ still fail closed"
else
  fail "static policy unexpectedly ignored invalid files outside artifacts/"
fi

# Reconciled docs and catalog accuracy contracts.
if [[ "$(wc -l <"$DOTFILES_DIR/AGENTS.md")" -le 60 ]] &&
  grep -Fq '24.04' "$DOTFILES_DIR/AGENTS.md" &&
  grep -Fq '26.04' "$DOTFILES_DIR/AGENTS.md"; then
  pass "AGENTS.md covers Ubuntu 24.04/26.04 concisely"
else
  fail "AGENTS.md missing Ubuntu 24.04/26.04 coverage or grew too long"
fi

if ! grep -Fq 'Push/PR CI and the weekly version audit publish' "$DOTFILES_DIR/docs/architecture.md" &&
  ! grep -Fq 'Every push and pull request publishes a non-mutating version and' "$DOTFILES_DIR/docs/handbook.md"; then
  pass "architecture and handbook agree that routine push/PR CI does not publish version reports"
else
  fail "architecture or handbook still claims push/PR CI publishes version reports"
fi

if grep -Fq 'termux' "$DOTFILES_DIR/docs/handbook.md" &&
  grep -Fq 'dot preflight' "$DOTFILES_DIR/docs/handbook.md" &&
  grep -Fq 'dot agent-addons' "$DOTFILES_DIR/docs/handbook.md" &&
  grep -Fq 'dot tools' "$DOTFILES_DIR/docs/handbook.md" &&
  grep -Fq 'dot catalog' "$DOTFILES_DIR/docs/handbook.md" &&
  grep -Fq 'dot backup [list|verify' "$DOTFILES_DIR/docs/handbook.md"; then
  pass "handbook documents Termux profile and current dot subcommands"
else
  fail "handbook omits Termux profile or current dot subcommands"
fi

if ! grep -Fq 'five correlated heavy profiles' "$DOTFILES_DIR/docs/adr/0009-shared-policy-and-ci-suites.md" &&
  ! grep -Fq 'five existing heavy profiles' "$DOTFILES_DIR/docs/adr/0009-shared-policy-and-ci-suites.md" &&
  grep -Fq 'six correlated heavy profiles' "$DOTFILES_DIR/docs/adr/0009-shared-policy-and-ci-suites.md"; then
  pass "ADR 0009 matches the six heavy E2E profiles"
else
  fail "ADR 0009 heavy profile count is stale"
fi

if ! grep -Fq 'dot-privacy audit' "$DOTFILES_DIR/dot_config/dotfiles/catalog.json"; then
  pass "catalog.json does not advertise nonexistent dot-privacy audit"
else
  fail "catalog.json still references nonexistent dot-privacy audit"
fi

if [[ $FAILED -gt 0 ]]; then
  echo -e "\n${RED}${BOLD}STATIC POLICY TEST FAILED${NC}"
  exit 1
fi

echo -e "\n${GREEN}${BOLD}STATIC POLICY TEST PASSED${NC}"
