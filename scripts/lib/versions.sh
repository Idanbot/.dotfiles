#!/usr/bin/env bash
# Internal version and probe helpers; source scripts/lib.sh as the public entry point.

resolve_tool_version() {
  local repo="$1" requested="${2:-latest}"
  if [[ -z "$requested" || "$requested" == "latest" ]]; then
    github_latest_release "$repo"
  else
    printf '%s\n' "$requested"
  fi
}

version_without_v() { printf '%s\n' "${1#v}"; }

extract_version() {
  local value="${1#v}"
  # lazygit emits commit/build metadata before its actual version field.
  if [[ "$value" =~ version=([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return
  fi
  grep -oE '[0-9]+([.][0-9]+){1,3}(-[0-9A-Za-z._-]+|(rc|alpha|beta|dev|pre|ea|[ab][0-9])[0-9A-Za-z.]*)?(\+[0-9A-Za-z._-]+)?|[0-9]+' <<<"$value" | head -1
}

_VERSION_PRE_TOKENS=()

_version_split_pre() {
  local text="${1:-}" i ch token="" is_num="" cur_num
  _VERSION_PRE_TOKENS=()
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    if [[ "$ch" == "." || "$ch" == "-" || "$ch" == "_" ]]; then
      if [[ -n "$token" ]]; then
        _VERSION_PRE_TOKENS+=("$token")
        token=""
        is_num=""
      fi
      continue
    fi
    if [[ "$ch" =~ [0-9] ]]; then
      cur_num=1
    else
      cur_num=0
      ch="${ch,,}"
    fi
    if [[ -n "$is_num" && "$cur_num" != "$is_num" ]]; then
      _VERSION_PRE_TOKENS+=("$token")
      token=""
    fi
    token+="$ch"
    is_num="$cur_num"
  done
  if [[ -n "$token" ]]; then
    _VERSION_PRE_TOKENS+=("$token")
  fi
}

version_compare() {
  local LC_ALL=C left right lraw rraw lcore rcore lpre="" rpre="" lbuild_raw="" rbuild_raw=""
  local -a lparts=() rparts=() ltokens=() rtokens=()
  local i max_len lpart rpart ltok rtok lbuild=0 rbuild=0

  left="$(extract_version "${1:-}")"
  right="$(extract_version "${2:-}")"
  [[ -n "$left" && -n "$right" ]] || return 2
  if [[ "$left" == "$right" ]]; then
    printf '0\n'
    return 0
  fi

  lraw="$left"
  rraw="$right"
  if [[ "$lraw" == *+* ]]; then
    lbuild_raw="${lraw#*+}"
    lraw="${lraw%%+*}"
  fi
  if [[ "$rraw" == *+* ]]; then
    rbuild_raw="${rraw#*+}"
    rraw="${rraw%%+*}"
  fi

  if [[ "$lraw" == *-* ]]; then
    lpre="${lraw#*-}"
    lcore="${lraw%%-*}"
  elif [[ "$lraw" =~ ^([0-9]+(\.[0-9]+)*)([A-Za-z].*)$ ]]; then
    lcore="${BASH_REMATCH[1]}"
    lpre="${BASH_REMATCH[3]}"
  else
    lcore="$lraw"
  fi

  if [[ "$rraw" == *-* ]]; then
    rpre="${rraw#*-}"
    rcore="${rraw%%-*}"
  elif [[ "$rraw" =~ ^([0-9]+(\.[0-9]+)*)([A-Za-z].*)$ ]]; then
    rcore="${BASH_REMATCH[1]}"
    rpre="${BASH_REMATCH[3]}"
  else
    rcore="$rraw"
  fi

  IFS=. read -ra lparts <<<"$lcore"
  IFS=. read -ra rparts <<<"$rcore"
  max_len=${#lparts[@]}
  if ((${#rparts[@]} > max_len)); then
    max_len=${#rparts[@]}
  fi
  for ((i = 0; i < max_len; i++)); do
    lpart="10#${lparts[i]:-0}"
    rpart="10#${rparts[i]:-0}"
    if ((lpart < rpart)); then
      printf -- '-1\n'
      return 0
    elif ((lpart > rpart)); then
      printf '1\n'
      return 0
    fi
  done

  if [[ -n "$lpre" && -z "$rpre" ]]; then
    printf -- '-1\n'
    return 0
  elif [[ -z "$lpre" && -n "$rpre" ]]; then
    printf '1\n'
    return 0
  elif [[ "$lpre" != "$rpre" ]]; then
    _version_split_pre "$lpre"
    ltokens=("${_VERSION_PRE_TOKENS[@]}")
    _version_split_pre "$rpre"
    rtokens=("${_VERSION_PRE_TOKENS[@]}")
    max_len=${#ltokens[@]}
    if ((${#rtokens[@]} > max_len)); then
      max_len=${#rtokens[@]}
    fi
    for ((i = 0; i < max_len; i++)); do
      if ((i >= ${#ltokens[@]})); then
        printf -- '-1\n'
        return 0
      elif ((i >= ${#rtokens[@]})); then
        printf '1\n'
        return 0
      fi
      ltok="${ltokens[i]}"
      rtok="${rtokens[i]}"
      [[ "$ltok" != "$rtok" ]] || continue
      if [[ "$ltok" =~ ^[0-9]+$ && "$rtok" =~ ^[0-9]+$ ]]; then
        if ((10#$ltok < 10#$rtok)); then
          printf -- '-1\n'
        else
          printf '1\n'
        fi
        return 0
      elif [[ "$ltok" =~ ^[0-9]+$ ]]; then
        printf -- '-1\n'
        return 0
      elif [[ "$rtok" =~ ^[0-9]+$ ]]; then
        printf '1\n'
        return 0
      elif [[ "$ltok" < "$rtok" ]]; then
        printf -- '-1\n'
        return 0
      else
        printf '1\n'
        return 0
      fi
    done
  fi

  [[ "$lbuild_raw" =~ ^[0-9]{1,6}$ ]] && lbuild=$((10#$lbuild_raw))
  [[ "$rbuild_raw" =~ ^[0-9]{1,6}$ ]] && rbuild=$((10#$rbuild_raw))
  if ((lbuild < rbuild)); then
    printf -- '-1\n'
  elif ((lbuild > rbuild)); then
    printf '1\n'
  else
    printf '0\n'
  fi
}

version_equals() { [[ "$(version_compare "$1" "$2" 2>/dev/null || printf x)" == 0 ]]; }

version_ge() {
  local result
  result="$(version_compare "$1" "$2" 2>/dev/null || printf x)"
  [[ "$result" == 0 || "$result" == 1 ]]
}

version_major_matches() {
  local current expected
  current="$(extract_version "${1:-}")"
  expected="$(extract_version "${2:-}")"
  [[ -n "$current" && -n "$expected" && "${current%%.*}" == "${expected%%.*}" ]]
}

bounded_probe() {
  timeout --kill-after=1 3 "$@" </dev/null
}

observe_version() (
  local executable key cache="" temporary output
  executable="$(command -v "$1")" || return 1
  if [[ -n "${DOTFILES_VERSION_PLAN:-}" ]]; then
    cache="$(dirname "$DOTFILES_VERSION_PLAN")/probe-cache"
    [[ "$(realpath -m -- "$cache")" == "$cache" ]] || return 1
    mkdir -p -- "$cache" || return 1
    chmod 700 "$cache" || return 1
    key="$({
      printf '%s\0' "$@" "$PATH" "$HOME"
      stat -Lc '%d:%i:%s:%y:%z:%a' "$executable"
    } | sha256sum)"
    cache="$cache/${key%% *}"
    if [[ -f "$cache" ]]; then
      cat "$cache"
      return 0
    fi
  fi
  output="$(bounded_probe "$@" 2>&1)" || return 1
  if [[ -n "$cache" ]]; then
    temporary="$(mktemp "${cache}.XXXXXX")" || return 1
    printf '%s\n' "$output" >"$temporary" || return 1
    chmod 600 "$temporary" || return 1
    mv -Tf -- "$temporary" "$cache" || return 1
  fi
  printf '%s\n' "$output"
)
