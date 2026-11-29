#!/usr/bin/env bash
# Extended fzf image/dir/pdf preview
# - Directories: ll listing (eza or ls -la --color)
# - PDFs: pdftoppm (first page) -> kitty icat (or chafa fallback)
# - Images: same as official script (kitty/chafa/imgcat)

set -uo pipefail

if [[ $# -ne 1 ]]; then
  >&2 echo "usage: $0 FILENAME[:LINENO][:IGNORED]"
  exit 1
fi

pdf_tmp=""
cleanup_preview() {
  [[ -z "${pdf_tmp:-}" ]] || rm -rf -- "$pdf_tmp"
}
trap cleanup_preview EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Expand ~
file=${1/#\~\//$HOME/}
[[ "$file" != '~' ]] || file="$HOME"

# Optional center line
center=0
if [[ ! -r $file ]]; then
  if [[ $file =~ ^(.+):([0-9]+)\ *$ ]] && [[ -r ${BASH_REMATCH[1]} ]]; then
    file=${BASH_REMATCH[1]}
    center=${BASH_REMATCH[2]}
  elif [[ $file =~ ^(.+):([0-9]+):[0-9]+\ *$ ]] && [[ -r ${BASH_REMATCH[1]} ]]; then
    file=${BASH_REMATCH[1]}
    center=${BASH_REMATCH[2]}
  fi
fi

# If it's a directory: "ll" view
if [[ -d $file ]]; then
  if command -v eza >/dev/null 2>&1; then
    eza -la --group-directories-first --icons=always --color=always -- "$file"
  else
    ls -la --color=always --group-directories-first -- "$file"
  fi
  exit
fi

# MIME type
if command -v file >/dev/null 2>&1; then
  type="$(file --brief --dereference --mime -- "$file" 2>/dev/null || true)"
else
  type=""
fi

# Geometry of the preview pane
dim="${FZF_PREVIEW_COLUMNS:-}x${FZF_PREVIEW_LINES:-}"
tty_size="$({ stty size </dev/tty; } 2>/dev/null || true)"
if [[ "$dim" == x ]]; then
  if [[ -n "$tty_size" ]]; then
    dim="$(awk '{print $2 "x" $1}' <<<"$tty_size")"
  else
    dim="80x24"
  fi
elif [[ -z "${KITTY_WINDOW_ID:-}" && -n "$tty_size" && -n "${FZF_PREVIEW_TOP:-}" && -n "${FZF_PREVIEW_LINES:-}" ]]; then
  tty_rows="$(awk '{print $1}' <<<"$tty_size")"
  if [[ "$tty_rows" =~ ^[0-9]+$ ]] && ((FZF_PREVIEW_TOP + FZF_PREVIEW_LINES == tty_rows)); then
    dim="${FZF_PREVIEW_COLUMNS}x$((FZF_PREVIEW_LINES - 1))"
  fi
fi

# ----- PDF branch -----
if [[ $type == application/pdf* ]]; then
  pdf_tmp="$(mktemp -d "${TMPDIR:-/tmp}/fzfpdf.XXXXXX")"
  prefix="$pdf_tmp/page"
  if command -v pdftoppm >/dev/null 2>&1; then
    pdftoppm -f 1 -l 1 -png -singlefile -- "$file" "$prefix" >/dev/null 2>&1 || {
      echo "pdftoppm failed"
      exit
    }
    png="${prefix}.png"
    if [[ ! -f $png ]]; then
      for candidate in "${prefix}"-*.png; do
        if [[ -f $candidate ]]; then
          png="$candidate"
          break
        fi
      done
    fi
    if [[ -f $png ]]; then
      if { [[ -n "${KITTY_WINDOW_ID:-}" ]] || [[ -n "${GHOSTTY_RESOURCES_DIR:-}" ]]; } &&
        command -v kitten >/dev/null 2>&1; then
        kitten icat --clear --transfer-mode=memory --unicode-placeholder --stdin=no --place="$dim@0x0" -- "$png" |
          sed '$d' | sed $'$s/$/\e[m/'
      elif command -v chafa >/dev/null 2>&1; then
        chafa -s "$dim" -- "$png"
        echo
      elif command -v imgcat >/dev/null 2>&1; then
        imgcat -W "${dim%%x*}" -H "${dim##*x}" "$png"
      elif command -v file >/dev/null 2>&1; then
        file -- "$file"
      else
        printf 'PDF file: %s\n' "$file"
      fi
      exit
    fi
  fi
fi

# ----- Non-image fallback -----
if [[ ! $type =~ ^image/ ]]; then
  if [[ $type =~ =binary ]] || { [[ -z "$type" && -s "$file" ]] && ! LC_ALL=C grep -Iq . "$file"; }; then
    if command -v file >/dev/null 2>&1; then
      file -- "$file"
    else
      printf 'binary file: %s\n' "$file"
    fi
    exit
  fi
  if command -v batcat >/dev/null; then
    batname="batcat"
  elif command -v bat >/dev/null; then
    batname="bat"
  else
    cat -- "$file"
    exit
  fi
  "$batname" --style="${BAT_STYLE:-numbers}" --color=always --pager=never \
    --highlight-line="${center:-0}" -- "$file"
  exit
fi

# ----- Images -----
if { [[ -n "${KITTY_WINDOW_ID:-}" ]] || [[ -n "${GHOSTTY_RESOURCES_DIR:-}" ]]; } && command -v kitten >/dev/null; then
  kitten icat --clear --transfer-mode=memory --unicode-placeholder --stdin=no --place="$dim@0x0" -- "$file" |
    sed '$d' | sed $'$s/$/\e[m/'
elif command -v chafa >/dev/null; then
  chafa -s "$dim" -- "$file"
  echo
elif command -v imgcat >/dev/null; then
  img_target="$file"
  [[ "$img_target" != -* ]] || img_target="./$img_target"
  imgcat -W "${dim%%x*}" -H "${dim##*x}" "$img_target"
elif command -v file >/dev/null 2>&1; then
  file -- "$file"
else
  printf 'image file: %s\n' "$file"
fi
