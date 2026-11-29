#!/usr/bin/env bash
# Verify fzf-preview.sh GNU sed pipelines, temp cleanup, tilde expansion, and path safety.

set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
PREVIEW="$DOTFILES_DIR/dot_local/bin/executable_fzf-preview.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

export HOME="$TMP_ROOT/home"
export TMPDIR="$TMP_ROOT/tmp"
mkdir -p "$HOME" "$TMPDIR" "$TMP_ROOT/work" "$TMP_ROOT/bin"

printf 'line1\nline2\nline3\n' >"$HOME/sample.txt"
printf -- '-dash text line\n' >"$TMP_ROOT/work/-dash.txt"
printf '%%PDF-1.4\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%%%EOF\n' >"$TMP_ROOT/work/-dash.pdf"
/usr/bin/python3 - "$HOME/blob.bin" "$TMP_ROOT/work/-dash.png" <<'PY'
import struct, sys, zlib
from pathlib import Path

Path(sys.argv[1]).write_bytes(b"\x00\x01\x02\x03\xffbinary-fixture")

def chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

png = (
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(b"\x00\xff\x00\x00"))
    + chunk(b"IEND", b"")
)
Path(sys.argv[2]).write_bytes(png)
PY

CALLS="$TMP_ROOT/calls.log"
: >"$CALLS"

cat >"$TMP_ROOT/bin/file" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'file\t%s\n' "$*" >>"${PREVIEW_CALLS}"
target="${!#}"
[[ -e "$target" ]] || {
  printf 'cannot open %s\n' "$target" >&2
  exit 1
}
brief=false
for arg in "$@"; do
  [[ "$arg" == --brief ]] && brief=true
done
case "$target" in
  *.pdf) out="application/pdf; charset=binary" ;;
  *.png) out="image/png; charset=binary" ;;
  *.bin) out="application/octet-stream; charset=binary" ;;
  *) out="text/plain; charset=utf-8" ;;
esac
if [[ "$brief" == true ]]; then
  printf '%s\n' "$out"
else
  printf '%s: %s\n' "$target" "$out"
fi
EOF
chmod 755 "$TMP_ROOT/bin/file"

cat >"$TMP_ROOT/bin/pdftoppm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'pdftoppm\t%s\n' "$*" >>"${PREVIEW_CALLS}"
[[ "${FAIL_PDFTOPPM:-0}" == 1 ]] && exit 1
out="${!#}"
if [[ " $* " == *" -singlefile "* ]]; then
  printf 'fake-png-bytes\n' >"${out}.png"
else
  printf 'fake-png-bytes\n' >"${out}-1.png"
fi
EOF
chmod 755 "$TMP_ROOT/bin/pdftoppm"

cat >"$TMP_ROOT/bin/kitten" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'kitten\t%s\n' "$*" >>"${PREVIEW_CALLS}"
if [[ "${SLEEP_KITTEN:-0}" == 1 ]]; then
  sleep 10
fi
printf 'row1\nrow2\ntrailing\n'
EOF
chmod 755 "$TMP_ROOT/bin/kitten"

export PREVIEW_CALLS="$CALLS"
export PATH="$TMP_ROOT/bin:/usr/bin:/bin"
cd "$TMP_ROOT/work"
tilde='~'

# 1. Text preview with ~ expansion and line number under headless env (no /dev/tty, no bat).
text_out="$(env -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR -u FZF_PREVIEW_COLUMNS -u FZF_PREVIEW_LINES \
  setsid bash "$PREVIEW" "$tilde/sample.txt:2" 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq 'line2' <<<"$text_out"

# 2. Binary file uses expanded $file rather than raw $1 ~/...
: >"$CALLS"
bin_out="$(env -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR \
  setsid bash "$PREVIEW" "$tilde/blob.bin" 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq "$HOME/blob.bin" <<<"$bin_out"
grep -Fq $'file\t-- '"$HOME"'/blob.bin' "$CALLS"
! grep -Fq "$tilde/blob.bin" "$CALLS"

# 3. Dash-prefixed text file works cleanly without option injection.
dash_txt="$(env -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR \
  setsid bash "$PREVIEW" '-dash.txt' 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq -- '-dash text line' <<<"$dash_txt"

# 4. Directory preview succeeds cleanly.
dir_out="$(env -u KITTY_WINDOW_ID -u GHOSTTY_RESOURCES_DIR \
  setsid bash "$PREVIEW" "$HOME" 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq 'sample.txt' <<<"$dir_out"

# 5. Image preview with KITTY_WINDOW_ID=1 passes -- before -dash.png and runs GNU sed cleanly.
: >"$CALLS"
img_out="$(KITTY_WINDOW_ID=1 FZF_PREVIEW_COLUMNS=80 FZF_PREVIEW_LINES=24 \
  setsid bash "$PREVIEW" '-dash.png' 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq $'kitten\ticat --clear --transfer-mode=memory --unicode-placeholder --stdin=no --place=80x24@0x0 -- -dash.png' "$CALLS"
[[ "$img_out" == $'row1\nrow2\e[m' ]]

# 6. PDF preview with KITTY_WINDOW_ID=1 uses mktemp -d under $TMPDIR, runs GNU sed cleanly, and leaves no temp dirs.
: >"$CALLS"
pdf_out="$(KITTY_WINDOW_ID=1 FZF_PREVIEW_COLUMNS=80 FZF_PREVIEW_LINES=24 \
  setsid bash "$PREVIEW" '-dash.pdf' 2>"$TMP_ROOT/err.log")"
[[ ! -s "$TMP_ROOT/err.log" ]]
grep -Fq ' -- -dash.pdf ' "$CALLS"
[[ "$pdf_out" == $'row1\nrow2\e[m' ]]
[[ -z "$(find "$TMPDIR" -maxdepth 1 -name 'fzfpdf.*' -print)" ]]

# 7. Temp directory is cleaned up both when pdftoppm fails and on SIGTERM during kitten.
FAIL_PDFTOPPM=1 KITTY_WINDOW_ID=1 FZF_PREVIEW_COLUMNS=80 FZF_PREVIEW_LINES=24 \
  setsid bash "$PREVIEW" '-dash.pdf' >"$TMP_ROOT/fail.out" 2>"$TMP_ROOT/err.log"
grep -Fq 'pdftoppm failed' "$TMP_ROOT/fail.out"
[[ -z "$(find "$TMPDIR" -maxdepth 1 -name 'fzfpdf.*' -print)" ]]

SLEEP_KITTEN=1 KITTY_WINDOW_ID=1 FZF_PREVIEW_COLUMNS=80 FZF_PREVIEW_LINES=24 \
  bash "$PREVIEW" '-dash.pdf' >/dev/null 2>&1 &
preview_pid=$!
for _ in $(seq 1 40); do
  [[ -n "$(find "$TMPDIR" -maxdepth 1 -name 'fzfpdf.*' -print)" ]] && break
  sleep 0.05
done
kill -TERM "$preview_pid" 2>/dev/null || true
wait "$preview_pid" 2>/dev/null || true
[[ -z "$(find "$TMPDIR" -maxdepth 1 -name 'fzfpdf.*' -print)" ]]

printf 'fzf-preview test passed\n'
