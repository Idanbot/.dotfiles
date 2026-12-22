#!/usr/bin/env bash
# Retry transient external-download failures without returning partial status.

chezmoi_with_retry() (
  local attempts="${DOTFILES_CHEZMOI_ATTEMPTS:-4}" delay="${DOTFILES_CHEZMOI_RETRY_DELAY:-10}"
  local timeout_seconds="${DOTFILES_CHEZMOI_TIMEOUT:-300}"
  local attempt status temporary timed_out use_timeout=false
  local -a cmd=(chezmoi "$@")
  [[ "$attempts" =~ ^[1-9][0-9]*$ && "$delay" =~ ^[0-9]+$ && "$timeout_seconds" =~ ^[0-9]+$ ]] || return 2
  if ((timeout_seconds > 0)) && [[ "$(type -t chezmoi 2>/dev/null || true)" == file ]] && command -v timeout >/dev/null 2>&1; then
    use_timeout=true
    cmd=(timeout "$timeout_seconds" "${cmd[@]}")
  fi
  temporary="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$temporary"' EXIT
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    timed_out=false
    if "${cmd[@]}" </dev/null >"$temporary/stdout" 2>"$temporary/stderr"; then
      cat "$temporary/stdout"
      cat "$temporary/stderr" >&2
      return 0
    else
      status=$?
      if [[ "$use_timeout" == true && "$status" -eq 124 ]]; then
        timed_out=true
        printf 'chezmoi: command timed out after %ss\n' "$timeout_seconds" >>"$temporary/stderr"
      fi
    fi
    cat "$temporary/stderr" >&2
    if grep -Eiq 'checksum|signature|template:|not managed|permission denied' "$temporary/stderr" ||
      ((attempt == attempts)) ||
      { [[ "$timed_out" != true ]] &&
        ! grep -Eiq '(https?://|download|fetch).*(429|Too Many Requests|50[0-9]|timeout|timed out|connection reset|unexpected EOF|temporary failure)|dial tcp.*(timeout|temporary failure)|TLS handshake timeout' \
          "$temporary/stderr"; }; then
      return "$status"
    fi
    printf 'Chezmoi external download temporarily unavailable (attempt %s/%s); retrying in %ss\n' \
      "$attempt" "$attempts" "$delay" >&2
    sleep "$delay"
  done
)
