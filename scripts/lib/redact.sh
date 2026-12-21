#!/usr/bin/env bash
# Shared log and diff redaction helper; safe to source without environment.sh.

redact_sensitive_output() {
  local ansi_expr='s/^//'
  if [[ "${1:-}" == --strip-ansi ]]; then
    ansi_expr=$'s/\033\\[[0-9;]*[[:alpha:]]//g'
  fi
  sed -u -E \
    -e "$ansi_expr" \
    -e 's/((token|password|secret|api[_-]?key)["\x27]?[[:space:]]*[=:][[:space:]]*)("[^"]*"|\x27[^\x27]*\x27|[^[:space:]]+)/\1[REDACTED]/Ig' \
    -e 's/((authorization)["\x27]?[[:space:]]*[=:][[:space:]]*["\x27]?((bearer|basic)[[:space:]]+)?)[^[:space:]]+/\1[REDACTED]/Ig' \
    -e 's/(bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig'
}
