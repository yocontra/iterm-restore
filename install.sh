#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/iterm-restore"
TARGET="$CONFIG_DIR/lib.zsh"
ZSHRC="$HOME/.zshrc"

LINK=0
CONFIGURE_ITERM=0
NO_ZSHRC=0
UNINSTALL=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [OPTIONS]

Options:
  --link             Symlink ~/.config/iterm-restore/lib.zsh to this repo
  --configure-iterm  Set iTerm2 defaults for window/session restoration
  --no-zshrc         Do not modify ~/.zshrc
  --uninstall        Remove installed lib.zsh (keeps recorded panes/)
  -h, --help         Show this help
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --link)            LINK=1 ;;
    --configure-iterm) CONFIGURE_ITERM=1 ;;
    --no-zshrc)        NO_ZSHRC=1 ;;
    --uninstall)       UNINSTALL=1 ;;
    -h|--help)         usage; exit 0 ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if (( UNINSTALL )); then
  if [[ -e "$TARGET" || -L "$TARGET" ]]; then
    rm -f -- "$TARGET"
    printf 'Removed %s (kept %s/panes)\n' "$TARGET" "$CONFIG_DIR"
  else
    printf 'Nothing installed at %s\n' "$TARGET"
  fi
  printf 'Remove the iterm-restore block from %s manually if present.\n' "$ZSHRC"
  exit 0
fi

mkdir -p "$CONFIG_DIR"
rm -f -- "$TARGET"
if (( LINK )); then
  ln -s "$REPO_DIR/lib.zsh" "$TARGET"
  printf 'Linked %s -> %s/lib.zsh\n' "$TARGET" "$REPO_DIR"
else
  cp "$REPO_DIR/lib.zsh" "$TARGET"
  printf 'Installed %s\n' "$TARGET"
fi

if (( CONFIGURE_ITERM )); then
  defaults write com.googlecode.iterm2 NSQuitAlwaysKeepsWindows -bool true
  defaults write com.googlecode.iterm2 OpenNoWindowsAtStartup -bool false
  printf 'Updated iTerm2 preferences (NSQuitAlwaysKeepsWindows=true, OpenNoWindowsAtStartup=false)\n'
fi

if (( ! NO_ZSHRC )); then
  touch "$ZSHRC"
  if grep -q '_itr_maybe_resume' "$ZSHRC"; then
    printf '%s already sources iterm-restore (make sure it stays at the very end).\n' "$ZSHRC"
  else
    {
      printf '\n'
      if ! grep -q 'iterm2_shell_integration\.zsh' "$ZSHRC"; then
        cat <<'EOF'
# iTerm2 shell integration (tracks working directory across restarts).
if [[ -r "$HOME/.iterm2_shell_integration.zsh" ]]; then
  source "$HOME/.iterm2_shell_integration.zsh"
fi

EOF
      fi
      cat <<'EOF'
# iterm-restore — relaunch agent conversations after a reboot.
# MUST STAY LAST: do not place exports, PATH edits, or functions below this block.
if [[ -r "${XDG_CONFIG_HOME:-$HOME/.config}/iterm-restore/lib.zsh" ]]; then
  source "${XDG_CONFIG_HOME:-$HOME/.config}/iterm-restore/lib.zsh"
  _itr_maybe_resume
fi
EOF
    } >> "$ZSHRC"
    printf 'Appended iterm-restore block to %s\n' "$ZSHRC"
  fi
fi

cat <<'EOF'

Next steps:
  1. Reload your shell:  source ~/.zshrc
  2. Check your setup:   itr-doctor
  3. Capture open panes: itr-snapshot
EOF
