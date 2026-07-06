#!/bin/bash
# Claude Code hook: reflect Claude's state in the tmux window name with an
# emoji prefix: 🧠 working, 💬 waiting for the user, 📦 idle (turn delivered),
# and 💤 once the session has sat idle for IDLE_PAUSE_SECONDS (default 30 min).
#
# Usage (from Claude Code hooks): claude-tmux-status.sh <working|waiting|idle|clear>
#   working  set the 🧠 prefix
#   waiting  set the 💬 prefix (skipped for the 60s "waiting for your input"
#            idle reminder, which would wrongly override the 📦 set by Stop)
#   idle     set the 📦 prefix (skipped when SessionStart fires for a compact,
#            which happens mid-turn while Claude is still working) and arm a
#            background watcher that swaps 📦 -> 💤 after IDLE_PAUSE_SECONDS
#   clear    remove the prefix and restore the window's automatic-rename
#
# Reads the hook JSON from stdin. No-op when not running inside tmux.

set -u

# How long a session may sit idle (📦) before the watcher swaps it to 💤.
# Override per-environment with CLAUDE_TMUX_IDLE_PAUSE_SECONDS; 0 disables.
IDLE_PAUSE_SECONDS="${CLAUDE_TMUX_IDLE_PAUSE_SECONDS:-1800}"

# Opt-in debug trace: set CLAUDE_TMUX_STATUS_DEBUG to a file path.
if [[ -n "${CLAUDE_TMUX_STATUS_DEBUG:-}" ]]; then
  printf '%s state=%s TMUX=%s TMUX_PANE=%s\n' "$(date +%T)" "${1:-}" \
    "${TMUX:-unset}" "${TMUX_PANE:-unset}" >> "$CLAUDE_TMUX_STATUS_DEBUG"
fi

WORKING="🧠"
WAITING="💬"
IDLE="📦"
PAUSE="💤"

STATE="${1:-}"

# Always drain stdin first so the hook pipe never blocks Claude Code.
INPUT=""
if [ ! -t 0 ]; then
  INPUT=$(cat)
fi

if [[ -z "${TMUX:-}" || -z "${TMUX_PANE:-}" ]] || ! command -v tmux >/dev/null 2>&1; then
  exit 0
fi

# Retire any pending idle->pause watcher for this pane and advance the
# generation counter. A watcher captures the generation at spawn time and only
# acts if it still matches on wake, so bumping it here turns every superseded
# watcher into a no-op even if the kill missed. Echoes the new generation.
retire_watcher() {
  local pid gen
  pid=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_watcher_pid)
  if [[ -n "$pid" ]]; then
    kill "$pid" 2>/dev/null || true
    tmux set-option -w -t "$TMUX_PANE" -u @claude_status_watcher_pid
  fi
  gen=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_gen)
  gen=$(( ${gen:-0} + 1 ))
  tmux set-option -w -t "$TMUX_PANE" @claude_status_gen "$gen"
  printf '%s' "$gen"
}

# Fork a detached watcher that swaps 📦 -> 💤 after the idle timeout, unless a
# newer state change bumped the generation (or the window was renamed away from
# 📦) meanwhile. One sleep, no polling; retire_watcher kills it on any activity.
# stdio is fully redirected so the backgrounded process never holds the hook
# pipe open (macOS has no setsid, so we detach with a plain disown).
spawn_watcher() { # spawn_watcher <gen>
  local gen pid
  gen="$1"
  (
    sleep "$IDLE_PAUSE_SECONDS" || exit 0
    cur=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_gen 2>/dev/null) || exit 0
    [[ "$cur" == "$gen" ]] || exit 0
    name=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}' 2>/dev/null) || exit 0
    case "$name" in
      "$IDLE"*) tmux rename-window -t "$TMUX_PANE" "$PAUSE${name#"$IDLE"}" 2>/dev/null || true ;;
    esac
    # Still the current watcher (gen matched): release our PID slot so a later
    # state change never kills a stale or recycled PID.
    tmux set-option -w -t "$TMUX_PANE" -u @claude_status_watcher_pid 2>/dev/null || true
  ) </dev/null >/dev/null 2>&1 &
  pid=$!
  disown 2>/dev/null || true
  tmux set-option -w -t "$TMUX_PANE" @claude_status_watcher_pid "$pid"
}

CIRCLE=""
case "$STATE" in
  working) CIRCLE="$WORKING" ;;
  waiting)
    if printf '%s' "$INPUT" | jq -e '(.message // "") | test("waiting for your input")' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$WAITING"
    ;;
  idle)
    if printf '%s' "$INPUT" | jq -e '.source == "compact"' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$IDLE"
    ;;
  clear) ;;
  *) exit 0 ;;
esac

WINDOW_NAME=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}') || exit 0

# Strip any existing status prefix to get the bare window name. Both the
# spaced and unspaced forms are handled so a stray prefix is cleaned up too.
BASE="$WINDOW_NAME"
for c in "$WORKING" "$WAITING" "$IDLE" "$PAUSE"; do
  BASE="${BASE#"$c" }"
  BASE="${BASE#"$c"}"
done

SAVED=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_autorename)

# Any state change supersedes a pending idle->pause watcher.
GEN="$(retire_watcher)"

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
  tmux set-option -w -t "$TMUX_PANE" -u @claude_status_gen 2>/dev/null || true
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

# Arm the watcher that swaps 📦 -> 💤 after the session sits idle.
if [[ "$STATE" == "idle" && "$IDLE_PAUSE_SECONDS" =~ ^[0-9]+$ && "$IDLE_PAUSE_SECONDS" -gt 0 ]]; then
  spawn_watcher "$GEN"
fi
