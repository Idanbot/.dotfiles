#!/usr/bin/env bash
# Shared log and diff redaction helper; safe to source without environment.sh.

redact_sensitive_output() {
  local ansi_expr='s/^//'
  if [[ "${1:-}" == --strip-ansi ]]; then
    ansi_expr=$'s/\033\\[[0-9;]*[[:alpha:]]//g'
  fi
  sed -u -E \
    -e "$ansi_expr" \
    -e 's/((token|password|secret|api[_-]?key)[[:space:]]*[=:][[:space:]]*)[^[:space:]]+/\1[REDACTED]/Ig' \
    -e 's/((authorization)[[:space:]]*[=:][[:space:]]*(bearer[[:space:]]+)?)[^[:space:]]+/\1[REDACTED]/Ig' \
    -e 's/(bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig'
}
