#!/bin/bash
# Integration test for claude-tmux-status.sh.
# Drives scratch tmux windows and asserts window names and options after each
# state transition. Must run from inside tmux (uses the running server).
set -u

SCRIPT="$(cd "$(dirname "$0")" && pwd)/claude-tmux-status.sh"
SESSION="ccstatus-test-$$"
FAILURES=0

if [[ -z "${TMUX:-}" ]]; then
  printf 'This test must run inside tmux.\n' >&2
  exit 1
fi

cleanup() {
  tmux kill-session -t "$SESSION" 2>/dev/null
  rm -rf "${FAKEHOME:-}" "${FAKEHOME2:-}" "${FAKEHOME3:-}"
}
trap cleanup EXIT

# Window 1: fixed name (automatic-rename already off), used for name checks.
tmux new-session -d -s "$SESSION" -n testwin
PANE=$(tmux list-panes -t "$SESSION" -F '#{pane_id}' | head -1)

run() { # run <pane> <state> [stdin-json]
  printf '%s' "${3:-}" | TMUX_PANE="$1" "$SCRIPT" "$2"
}

assert() { # assert <label> <expected> <actual>
  if [[ "$3" == "$2" ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: expected [%s], got [%s]\n' "$1" "$2" "$3"
    FAILURES=$((FAILURES + 1))
  fi
}

name() { tmux display-message -p -t "$1" '#{window_name}'; }

run "$PANE" working
assert "working sets 🧠" "🧠testwin" "$(name "$PANE")"

run "$PANE" working
assert "working is idempotent" "🧠testwin" "$(name "$PANE")"

run "$PANE" waiting '{"message":"Claude needs your permission to use Bash"}'
assert "permission notification sets 💬" "💬testwin" "$(name "$PANE")"

run "$PANE" idle
assert "idle sets 📦" "📦testwin" "$(name "$PANE")"

run "$PANE" waiting '{"message":"Claude is waiting for your input"}'
assert "idle reminder does not override 📦" "📦testwin" "$(name "$PANE")"

run "$PANE" working
run "$PANE" idle '{"source":"compact"}'
assert "compact SessionStart does not override 🧠" "🧠testwin" "$(name "$PANE")"

run "$PANE" clear
assert "clear restores bare name" "testwin" "$(name "$PANE")"
assert "clear keeps automatic-rename off (was off before)" "off" \
  "$(tmux show-option -w -t "$PANE" -qv automatic-rename)"
assert "clear removes saved marker" "" \
  "$(tmux show-option -w -t "$PANE" -qv @claude_status_autorename)"

# A prefix followed by a space is stripped like the unspaced form.
tmux rename-window -t "$PANE" "📦 testwin"
run "$PANE" working
assert "spaced prefix is stripped" "🧠testwin" "$(name "$PANE")"
run "$PANE" clear

# Window 2: default name (automatic-rename active), used for option restore.
tmux new-window -t "$SESSION"
PANE2=$(tmux list-panes -t "$SESSION" -F '#{pane_id}' | sort | tail -1)

assert "fresh window has automatic-rename unset" "" \
  "$(tmux show-option -w -t "$PANE2" -qv automatic-rename)"

run "$PANE2" working
assert "first rename saves prior setting as default" "default" \
  "$(tmux show-option -w -t "$PANE2" -qv @claude_status_autorename)"
assert "rename disabled automatic-rename" "off" \
  "$(tmux show-option -w -t "$PANE2" -qv automatic-rename)"

run "$PANE2" clear
assert "clear restores automatic-rename to unset" "" \
  "$(tmux show-option -w -t "$PANE2" -qv automatic-rename)"
assert "clear removes saved marker (window 2)" "" \
  "$(tmux show-option -w -t "$PANE2" -qv @claude_status_autorename)"

# Window 3: the idle->pause watcher, with a short timeout so the test is fast.
tmux new-window -t "$SESSION" -n watchwin
PANEW=$(tmux list-panes -t "$SESSION" -F '#{pane_id}' | sort | tail -1)

printf '' | CLAUDE_TMUX_IDLE_PAUSE_SECONDS=1 TMUX_PANE="$PANEW" "$SCRIPT" idle
assert "idle arms watcher, still 📦 immediately" "📦watchwin" "$(name "$PANEW")"
sleep 2
assert "watcher swaps 📦 -> 💤 after timeout" "💤watchwin" "$(name "$PANEW")"

# Activity before the timeout retires the watcher, so it never fires.
printf '' | CLAUDE_TMUX_IDLE_PAUSE_SECONDS=2 TMUX_PANE="$PANEW" "$SCRIPT" idle
printf '' | TMUX_PANE="$PANEW" "$SCRIPT" working
sleep 3
assert "activity retires the watcher (stays 🧠)" "🧠watchwin" "$(name "$PANEW")"

# Disabled with 0: idle never arms a watcher.
printf '' | CLAUDE_TMUX_IDLE_PAUSE_SECONDS=0 TMUX_PANE="$PANEW" "$SCRIPT" idle
assert "watcher pid unset when disabled" "" \
  "$(tmux show-option -w -t "$PANEW" -qv @claude_status_watcher_pid)"

run "$PANEW" clear

# Outside tmux: must be a silent no-op.
OUT=$(printf '' | TMUX= TMUX_PANE= "$SCRIPT" working 2>&1)
assert "no-op outside tmux" "" "$OUT"

# --- Installer tests, against scratch HOME directories ---
INSTALL="$(dirname "$SCRIPT")/install.sh"

count_ours() { # count_ours <settings-file>
  jq '[.hooks // {} | .[][] | .hooks[] | select(.command | contains("claude-tmux-status.sh"))] | length' "$1"
}

# Fresh HOME: no settings.json at all.
FAKEHOME=$(mktemp -d)
HOME="$FAKEHOME" "$INSTALL" claude >/dev/null
assert "install copies executable script" "yes" \
  "$([[ -x "$FAKEHOME/.claude/hooks/claude-tmux-status.sh" ]] && printf 'yes')"
assert "install registers 8 hook entries" "8" "$(count_ours "$FAKEHOME/.claude/settings.json")"
assert "install points entries at installed copy" "8" \
  "$(jq --arg p "$FAKEHOME/.claude/hooks/claude-tmux-status.sh " \
     '[.hooks[][] | .hooks[] | select(.command | startswith($p))] | length' \
     "$FAKEHOME/.claude/settings.json")"

HOME="$FAKEHOME" "$INSTALL" claude >/dev/null
assert "reinstall is idempotent" "8" "$(count_ours "$FAKEHOME/.claude/settings.json")"

HOME="$FAKEHOME" "$INSTALL" claude --uninstall >/dev/null
assert "uninstall removes empty hooks key" "false" \
  "$(jq 'has("hooks")' "$FAKEHOME/.claude/settings.json")"
assert "uninstall removes script" "yes" \
  "$([[ ! -e "$FAKEHOME/.claude/hooks/claude-tmux-status.sh" ]] && printf 'yes')"

# Existing settings behind a symlink, with foreign hooks and an old-path entry.
FAKEHOME2=$(mktemp -d)
mkdir -p "$FAKEHOME2/dotfiles" "$FAKEHOME2/.claude"
printf '%s' '{"permissions":{"allow":["Bash(ls *)"]},"hooks":{"PreToolUse":[{"matcher":"Read","hooks":[{"type":"command","command":"/x/guard.sh"}]}],"Stop":[{"hooks":[{"type":"command","command":"/old/path/claude-tmux-status.sh idle","timeout":5}]}]}}' \
  > "$FAKEHOME2/dotfiles/settings.json"
ln -s "$FAKEHOME2/dotfiles/settings.json" "$FAKEHOME2/.claude/settings.json"

HOME="$FAKEHOME2" "$INSTALL" claude >/dev/null
assert "settings symlink is preserved" "yes" \
  "$([[ -L "$FAKEHOME2/.claude/settings.json" ]] && printf 'yes')"
assert "foreign hooks survive install" "1" \
  "$(jq '[.hooks.PreToolUse[] | .hooks[] | select(.command == "/x/guard.sh")] | length' \
     "$FAKEHOME2/.claude/settings.json")"
assert "old-path entry is replaced, not duplicated" "1" \
  "$(jq '.hooks.Stop | length' "$FAKEHOME2/.claude/settings.json")"
assert "other settings keys survive" "true" \
  "$(jq '.permissions.allow == ["Bash(ls *)"]' "$FAKEHOME2/.claude/settings.json")"
assert "install registers 8 entries when merging" "8" "$(count_ours "$FAKEHOME2/.claude/settings.json")"

HOME="$FAKEHOME2" "$INSTALL" claude --uninstall >/dev/null
assert "uninstall keeps foreign hooks" "1" \
  "$(jq '.hooks.PreToolUse | length' "$FAKEHOME2/.claude/settings.json")"
assert "uninstall removes only our entries" "0" "$(count_ours "$FAKEHOME2/.claude/settings.json")"

# OpenCode and both targets.
FAKEHOME3=$(mktemp -d)
OC="$FAKEHOME3/.config/opencode"

HOME="$FAKEHOME3" "$INSTALL" opencode >/dev/null
assert "opencode install creates plugin" "yes" \
  "$([[ -f "$OC/plugin/tmux-status.js" ]] && printf 'yes')"
assert "opencode install copies executable script" "yes" \
  "$([[ -x "$OC/plugin/tmux-status/claude-tmux-status.sh" ]] && printf 'yes')"
assert "opencode install leaves claude alone" "yes" \
  "$([[ ! -e "$FAKEHOME3/.claude/settings.json" ]] && printf 'yes')"

HOME="$FAKEHOME3" "$INSTALL" opencode --uninstall >/dev/null
assert "opencode uninstall removes plugin and script" "yes" \
  "$([[ ! -e "$OC/plugin/tmux-status.js" && ! -e "$OC/plugin/tmux-status" ]] && printf 'yes')"

# An existing plural plugins/ dir is preferred (some setups use it).
mkdir -p "$OC/plugins"
HOME="$FAKEHOME3" "$INSTALL" opencode >/dev/null
assert "opencode install prefers existing plugins dir" "yes" \
  "$([[ -f "$OC/plugins/tmux-status.js" ]] && printf 'yes')"

HOME="$FAKEHOME3" "$INSTALL" both >/dev/null
assert "both installs claude too" "8" "$(count_ours "$FAKEHOME3/.claude/settings.json")"

HOME="$FAKEHOME3" "$INSTALL" claude --uninstall >/dev/null
assert "claude uninstall leaves opencode plugin" "yes" \
  "$([[ -f "$OC/plugins/tmux-status.js" ]] && printf 'yes')"

RC=0
HOME="$FAKEHOME3" "$INSTALL" </dev/null >/dev/null 2>&1 || RC=$?
assert "no target non-interactively fails" "2" "$RC"

if [[ "$FAILURES" -gt 0 ]]; then
  printf '%d failure(s)\n' "$FAILURES"
  exit 1
fi
printf 'all tests passed\n'
