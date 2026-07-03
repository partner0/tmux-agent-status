#!/bin/bash
# Claude Code hook: reflect Claude's state in the tmux window name with a
# colored circle prefix: 🔴 working, 🟡 waiting for the user, 🟢 idle.
#
# Usage (from Claude Code hooks): claude-tmux-status.sh <working|waiting|idle|clear>
#   working  set the 🔴 prefix
#   waiting  set the 🟡 prefix (skipped for the 60s "waiting for your input"
#            idle reminder, which would wrongly override the 🟢 set by Stop)
#   idle     set the 🟢 prefix (skipped when SessionStart fires for a compact,
#            which happens mid-turn while Claude is still working)
#   clear    remove the prefix and restore the window's automatic-rename
#
# Reads the hook JSON from stdin. No-op when not running inside tmux.

set -u

# Opt-in debug trace: set CLAUDE_TMUX_STATUS_DEBUG to a file path.
if [[ -n "${CLAUDE_TMUX_STATUS_DEBUG:-}" ]]; then
  printf '%s state=%s TMUX=%s TMUX_PANE=%s\n' "$(date +%T)" "${1:-}" \
    "${TMUX:-unset}" "${TMUX_PANE:-unset}" >> "$CLAUDE_TMUX_STATUS_DEBUG"
fi

RED="🔴"
YELLOW="🟡"
GREEN="🟢"

STATE="${1:-}"

# Always drain stdin first so the hook pipe never blocks Claude Code.
INPUT=""
if [ ! -t 0 ]; then
  INPUT=$(cat)
fi

if [[ -z "${TMUX:-}" || -z "${TMUX_PANE:-}" ]] || ! command -v tmux >/dev/null 2>&1; then
  exit 0
fi

CIRCLE=""
case "$STATE" in
  working) CIRCLE="$RED" ;;
  waiting)
    if printf '%s' "$INPUT" | jq -e '(.message // "") | test("waiting for your input")' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$YELLOW"
    ;;
  idle)
    if printf '%s' "$INPUT" | jq -e '.source == "compact"' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$GREEN"
    ;;
  clear) ;;
  *) exit 0 ;;
esac

WINDOW_NAME=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}') || exit 0

# Strip any existing status prefix to get the bare window name.
BASE="$WINDOW_NAME"
for c in "$RED" "$YELLOW" "$GREEN"; do
  BASE="${BASE#"$c" }"
  BASE="${BASE#"$c"}"
done

SAVED=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_autorename)

if [[ "$STATE" == "clear" ]]; then
  if [[ "$BASE" != "$WINDOW_NAME" ]]; then
    tmux rename-window -t "$TMUX_PANE" "$BASE"
  fi
  # rename-window disables automatic-rename on the window; put back what was
  # there before we first touched it.
  case "$SAVED" in
    default) tmux set-option -w -t "$TMUX_PANE" -u automatic-rename ;;
    on) tmux set-option -w -t "$TMUX_PANE" automatic-rename on ;;
  esac
  if [[ -n "$SAVED" ]]; then
    tmux set-option -w -t "$TMUX_PANE" -u @claude_status_autorename
  fi
  exit 0
fi

# First rename for this window: remember the automatic-rename setting so
# clear can restore it ("default" = window option unset, inherits global).
if [[ -z "$SAVED" ]]; then
  CURRENT=$(tmux show-option -w -t "$TMUX_PANE" -qv automatic-rename)
  tmux set-option -w -t "$TMUX_PANE" @claude_status_autorename "${CURRENT:-default}"
fi

NEW_NAME="$CIRCLE$BASE"
if [[ "$NEW_NAME" != "$WINDOW_NAME" ]]; then
  tmux rename-window -t "$TMUX_PANE" "$NEW_NAME"
fi
