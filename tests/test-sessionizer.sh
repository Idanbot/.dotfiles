#!/usr/bin/env bash
set -euo pipefail

DOTFILES_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP_HOME="$(mktemp -d)"
trap 'rm -rf "$TMP_HOME"' EXIT
export HOME="$TMP_HOME"
mkdir -p "$HOME/Code/alpha" "$HOME/Scripts/beta"
rendered="$HOME/tmux-sessionizer"
sed 's#{{ .sessionizer_dirs | quote }}#"~/Code ~/Scripts"#' \
  "$DOTFILES_DIR/dot_local/bin/executable_tmux-sessionizer.tmpl" >"$rendered"
chmod +x "$rendered"

[[ "$($rendered --print "$HOME/Code/alpha")" == "$HOME/Code/alpha" ]]
[[ "$($rendered -s 1 --print "$HOME/Scripts/beta")" == "$HOME/Scripts/beta" ]]
set +e
"$rendered" -s 9 --print >/dev/null 2>&1
status=$?
set -e
[[ "$status" -eq 2 ]]
grep -Fq 'tmux-sessionizer -s 0' "$DOTFILES_DIR/dot_zshrc.tmpl"

# Preserve declared -s N root indices even when earlier roots do not exist.
mkdir -p "$HOME/bin"
cat >"$HOME/bin/fzf" <<'EOF'
#!/bin/sh
head -n 1
EOF
chmod +x "$HOME/bin/fzf"
sed 's#{{ .sessionizer_dirs | quote }}#"~/Missing ~/Code ~/Scripts"#' \
  "$DOTFILES_DIR/dot_local/bin/executable_tmux-sessionizer.tmpl" >"$rendered"
chmod +x "$rendered"
[[ -z "$(PATH="$HOME/bin:$PATH" "$rendered" -s 0 --print)" ]]
[[ "$(PATH="$HOME/bin:$PATH" "$rendered" -s 1 --print)" == "$HOME/Code/alpha" ]]
[[ "$(PATH="$HOME/bin:$PATH" "$rendered" -s 2 --print)" == "$HOME/Scripts/beta" ]]
for bad_args in '-s 3' '-s' '--search-root='; do
  read -r -a bad_argv <<<"$bad_args"
  set +e
  "$rendered" "${bad_argv[@]}" --print >/dev/null 2>&1
  status=$?
  set -e
  [[ "$status" -eq 2 ]]
done

printf 'Sessionizer test passed\n'
