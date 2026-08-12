#!/bin/bash
# Integration test for tmux-agent-status.sh.
# Drives scratch tmux windows and asserts window names and options after each
# state transition. Must run from inside tmux (uses the running server).
set -u

SCRIPT="$(cd "$(dirname "$0")" && pwd)/tmux-agent-status.sh"
SESSION="ccstatus-test-$$"
FAILURES=0

# Expected icons come from the same config the script itself resolves first
# (the repo icons.conf next to the script), so the assertions below track
# whatever the config says instead of hardcoding icons.
. "$(dirname "$SCRIPT")/icons.conf"

if [[ -z "${TMUX:-}" ]]; then
  printf 'This test must run inside tmux.\n' >&2
  exit 1
fi

cleanup() {
  tmux kill-session -t "$SESSION" 2>/dev/null
  rm -rf "${FAKEHOME:-}" "${FAKEHOME2:-}" "${FAKEHOME3:-}" "${FAKEBIN:-}"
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
assert "working sets the working icon" "${ICON_WORKING}testwin" "$(name "$PANE")"

run "$PANE" working
assert "working is idempotent" "${ICON_WORKING}testwin" "$(name "$PANE")"

run "$PANE" waiting '{"message":"Claude needs your permission to use Bash"}'
assert "permission notification sets the waiting icon" "${ICON_WAITING}testwin" "$(name "$PANE")"

run "$PANE" idle
assert "idle sets the idle icon" "${ICON_IDLE}testwin" "$(name "$PANE")"

run "$PANE" waiting '{"message":"Claude is waiting for your input"}'
assert "idle reminder does not override the idle icon" "${ICON_IDLE}testwin" "$(name "$PANE")"

run "$PANE" working
run "$PANE" idle '{"source":"compact"}'
assert "compact SessionStart does not override the working icon" "${ICON_WORKING}testwin" "$(name "$PANE")"

run "$PANE" clear
assert "clear restores bare name" "testwin" "$(name "$PANE")"
assert "clear keeps automatic-rename off (was off before)" "off" \
  "$(tmux show-option -w -t "$PANE" -qv automatic-rename)"
assert "clear removes saved marker" "" \
  "$(tmux show-option -w -t "$PANE" -qv @claude_status_autorename)"

# A prefix followed by a space is stripped like the unspaced form.
tmux rename-window -t "$PANE" "$ICON_IDLE testwin"
run "$PANE" working
assert "spaced prefix is stripped" "${ICON_WORKING}testwin" "$(name "$PANE")"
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
assert "idle arms watcher, still the idle icon immediately" "${ICON_IDLE}watchwin" "$(name "$PANEW")"
sleep 2
assert "watcher swaps idle -> paused after timeout" "${ICON_PAUSE}watchwin" "$(name "$PANEW")"

# Activity before the timeout retires the watcher, so it never fires.
printf '' | CLAUDE_TMUX_IDLE_PAUSE_SECONDS=2 TMUX_PANE="$PANEW" "$SCRIPT" idle
printf '' | TMUX_PANE="$PANEW" "$SCRIPT" working
sleep 3
assert "activity retires the watcher (stays working)" "${ICON_WORKING}watchwin" "$(name "$PANEW")"

# Disabled with 0: idle never arms a watcher.
printf '' | CLAUDE_TMUX_IDLE_PAUSE_SECONDS=0 TMUX_PANE="$PANEW" "$SCRIPT" idle
assert "watcher pid unset when disabled" "" \
  "$(tmux show-option -w -t "$PANEW" -qv @claude_status_watcher_pid)"

run "$PANEW" clear

# --- picker inventory, against fake agent processes ---
# pane_current_command reports the executable image's name (p_comm), so
# neither symlinks nor `exec -a` can fake it, and copied SYSTEM binaries get
# killed by macOS code signing. A copy of jq (a test dependency, and not a
# platform binary) named like an agent works: `jq .` on a tty blocks forever.
FAKEBIN=$(mktemp -d)
cp "$(command -v jq)" "$FAKEBIN/opencode"
cp "$(command -v jq)" "$FAKEBIN/claude"

PQ=$(tmux new-window -t "$SESSION" -n "${ICON_WAITING}qwin" -P -F '#{pane_id}' "$FAKEBIN/opencode .")
PS=$(tmux new-window -t "$SESSION" -n "${ICON_PAUSE}swin" -P -F '#{pane_id}' "$FAKEBIN/opencode .")
PC=$(tmux new-window -t "$SESSION" -n "cwin" -P -F '#{pane_id}' "$FAKEBIN/claude .")
sleep 1  # let the fake agents start so pane_current_command settles
tmux select-pane -t "$PQ" -T "OC | **Question session"
tmux select-pane -t "$PS" -T "OC | Sleeping session"
tmux select-pane -t "$PC" -T "✳ Fixing bugs"

inv() { "$SCRIPT" inventory | awk -F'\t' -v s="$SESSION" '$2 == s'; }

# The path field is the pane's cwd, which the fake agents inherit from the
# session; the script shortens $HOME to ~.
PATHDISP=$(tmux display-message -p -t "$PQ" '#{pane_current_path}')
case "$PATHDISP" in
  "$HOME") PATHDISP="~" ;;
  "$HOME"/*) PATHDISP="~${PATHDISP#"$HOME"}" ;;
esac

assert "inventory lists only agent windows" "3" "$(inv | grep -c .)"
assert "inventory session arg filters" "$(inv)" "$("$SCRIPT" inventory "$SESSION")"
assert "inventory sorts waiting first, title on the name line" \
  "$ICON_WAITING Question session" \
  "$(inv | awk -F'\t' 'NR==1{print $5}')"
assert "inventory path field is the cwd with ~" "$PATHDISP" \
  "$(inv | awk -F'\t' 'NR==1{print $6}')"
assert "inventory sorts paused second" "$ICON_PAUSE Sleeping session" \
  "$(inv | awk -F'\t' 'NR==2{print $5}')"
assert "unglyphed agent last, spinner stripped" "$ICON_NONE  Fixing bugs" \
  "$(inv | awk -F'\t' 'NR==3{print $5}')"

tmux set-option -w -t "$PQ" @agent_name "custom"
assert "custom @agent_name replaces the title" "$ICON_WAITING custom" \
  "$(inv | awk -F'\t' 'NR==1{print $5}')"
tmux set-option -w -t "$PQ" -u @agent_name

# Idle duration comes from @claude_status_since (stamped by the hook states);
# without the option the label stays bare (covered by the asserts above).
tmux set-option -w -t "$PS" @claude_status_since "$(( $(date +%s) - 2040 ))"
assert "idle duration from @claude_status_since" "$ICON_PAUSE Sleeping session (34 minutes)" \
  "$(inv | awk -F'\t' 'NR==2{print $5}')"
tmux set-option -w -t "$PS" @claude_status_since "$(( $(date +%s) - 5 ))"
assert "fresh state change shows (now)" "$ICON_PAUSE Sleeping session (now)" \
  "$(inv | awk -F'\t' 'NR==2{print $5}')"
tmux set-option -w -t "$PS" -u @claude_status_since

# Within a state group, the shortest-idle window sorts first.
PQ2=$(tmux new-window -t "$SESSION" -n "${ICON_WAITING}q2win" -P -F '#{pane_id}' "$FAKEBIN/opencode .")
sleep 1  # let the fake agent start so pane_current_command settles
tmux select-pane -t "$PQ2" -T "OC | Newer question"
tmux set-option -w -t "$PQ" @claude_status_since "$(( $(date +%s) - 600 ))"
tmux set-option -w -t "$PQ2" @claude_status_since "$(( $(date +%s) - 60 ))"
assert "within a state, shortest idle first" "$ICON_WAITING Newer question (1 minute)" \
  "$(inv | awk -F'\t' 'NR==1{print $5}')"
tmux set-option -w -t "$PQ" -u @claude_status_since
tmux kill-window -t "$PQ2"

# Outside tmux: must be a silent no-op.
OUT=$(printf '' | TMUX= TMUX_PANE= "$SCRIPT" working 2>&1)
assert "no-op outside tmux" "" "$OUT"

# --- Installer tests, against scratch HOME directories ---
INSTALL="$(dirname "$SCRIPT")/install.sh"

count_ours() { # count_ours <settings-file>
  jq '[.hooks // {} | .[][] | .hooks[] | select(.command | contains("tmux-agent-status.sh"))] | length' "$1"
}

# Fresh HOME: no settings.json at all; a legacy per-target copy is migrated.
FAKEHOME=$(mktemp -d)
mkdir -p "$FAKEHOME/.claude/hooks"
touch "$FAKEHOME/.claude/hooks/claude-tmux-status.sh"
HOME="$FAKEHOME" XDG_CONFIG_HOME="$FAKEHOME/.config" "$INSTALL" claude --binding >/dev/null
assert "install copies executable script to ~/.local/bin" "yes" \
  "$([[ -x "$FAKEHOME/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"
assert "install removes legacy hooks-dir copy" "yes" \
  "$([[ ! -e "$FAKEHOME/.claude/hooks/claude-tmux-status.sh" ]] && printf 'yes')"
assert "install registers 8 hook entries" "8" "$(count_ours "$FAKEHOME/.claude/settings.json")"
assert "install points entries at installed copy" "8" \
  "$(jq --arg p "$FAKEHOME/.local/bin/tmux-agent-status.sh " \
     '[.hooks[][] | .hooks[] | select(.command | startswith($p))] | length' \
     "$FAKEHOME/.claude/settings.json")"
assert "binding line added to tmux.conf" "1" \
  "$(grep -c 'tmux-agent-status.sh popup' "$FAKEHOME/.tmux.conf")"
assert "install seeds icon config" "yes" \
  "$([[ -f "$FAKEHOME/.config/tmux-agent-status/icons.conf" ]] && printf 'yes')"

# Reinstall must not clobber a user-edited icon config.
printf 'ICON_WORKING="W"\n' > "$FAKEHOME/.config/tmux-agent-status/icons.conf"
HOME="$FAKEHOME" XDG_CONFIG_HOME="$FAKEHOME/.config" "$INSTALL" claude --binding >/dev/null
assert "reinstall is idempotent" "8" "$(count_ours "$FAKEHOME/.claude/settings.json")"
assert "binding reinstall is idempotent" "1" \
  "$(grep -c 'tmux-agent-status.sh popup' "$FAKEHOME/.tmux.conf")"
assert "reinstall preserves edited icon config" "1" \
  "$(grep -c 'ICON_WORKING="W"' "$FAKEHOME/.config/tmux-agent-status/icons.conf")"

# The installed copy has no icons.conf next to it, so it must fall back to
# the XDG config and pick up the override (unset keys keep their defaults).
printf '' | HOME="$FAKEHOME" XDG_CONFIG_HOME="$FAKEHOME/.config" TMUX_PANE="$PANE" "$FAKEHOME/.local/bin/tmux-agent-status.sh" working
assert "installed script reads XDG icon override" "Wtestwin" "$(name "$PANE")"
printf '' | HOME="$FAKEHOME" XDG_CONFIG_HOME="$FAKEHOME/.config" TMUX_PANE="$PANE" "$FAKEHOME/.local/bin/tmux-agent-status.sh" clear
assert "clear strips the overridden icon" "testwin" "$(name "$PANE")"

HOME="$FAKEHOME" XDG_CONFIG_HOME="$FAKEHOME/.config" "$INSTALL" claude --uninstall >/dev/null
assert "uninstall removes empty hooks key" "false" \
  "$(jq 'has("hooks")' "$FAKEHOME/.claude/settings.json")"
assert "uninstall of last target removes shared script" "yes" \
  "$([[ ! -e "$FAKEHOME/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"
assert "uninstall of last target removes binding" "0" \
  "$(grep -c 'tmux-agent-status.sh popup' "$FAKEHOME/.tmux.conf")"
assert "uninstall of last target removes icon config" "yes" \
  "$([[ ! -e "$FAKEHOME/.config/tmux-agent-status/icons.conf" ]] && printf 'yes')"

# Existing settings and tmux.conf behind symlinks, with foreign content and an
# old-path entry from a pre-consolidation install.
FAKEHOME2=$(mktemp -d)
mkdir -p "$FAKEHOME2/dotfiles" "$FAKEHOME2/.claude"
printf '%s' '{"permissions":{"allow":["Bash(ls *)"]},"hooks":{"PreToolUse":[{"matcher":"Read","hooks":[{"type":"command","command":"/x/guard.sh"}]}],"Stop":[{"hooks":[{"type":"command","command":"/old/path/claude-tmux-status.sh idle","timeout":5}]}]}}' \
  > "$FAKEHOME2/dotfiles/settings.json"
ln -s "$FAKEHOME2/dotfiles/settings.json" "$FAKEHOME2/.claude/settings.json"
printf 'set -g status-style bg=black\n' > "$FAKEHOME2/dotfiles/tmux.conf"
ln -s "$FAKEHOME2/dotfiles/tmux.conf" "$FAKEHOME2/.tmux.conf"

HOME="$FAKEHOME2" XDG_CONFIG_HOME="$FAKEHOME2/.config" "$INSTALL" claude --binding >/dev/null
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
assert "tmux.conf symlink is preserved" "yes" \
  "$([[ -L "$FAKEHOME2/.tmux.conf" ]] && printf 'yes')"
assert "foreign tmux.conf lines survive" "1" \
  "$(grep -c 'status-style' "$FAKEHOME2/.tmux.conf")"

HOME="$FAKEHOME2" XDG_CONFIG_HOME="$FAKEHOME2/.config" "$INSTALL" claude --uninstall >/dev/null
assert "uninstall keeps foreign hooks" "1" \
  "$(jq '.hooks.PreToolUse | length' "$FAKEHOME2/.claude/settings.json")"
assert "uninstall removes only our entries" "0" "$(count_ours "$FAKEHOME2/.claude/settings.json")"
assert "uninstall keeps foreign tmux.conf lines" "1" \
  "$(grep -c 'status-style' "$FAKEHOME2/.tmux.conf")"
assert "uninstall removes binding line" "0" \
  "$(grep -c 'tmux-agent-status.sh popup' "$FAKEHOME2/.tmux.conf")"

# OpenCode and both targets.
FAKEHOME3=$(mktemp -d)
OC="$FAKEHOME3/.config/opencode"
mkdir -p "$OC/plugin/tmux-status"
touch "$OC/plugin/tmux-status/claude-tmux-status.sh"

HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" opencode >/dev/null
assert "opencode install creates plugin" "yes" \
  "$([[ -f "$OC/plugin/tmux-status.js" ]] && printf 'yes')"
assert "opencode install copies shared script" "yes" \
  "$([[ -x "$FAKEHOME3/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"
assert "opencode install removes legacy bundle" "yes" \
  "$([[ ! -e "$OC/plugin/tmux-status" ]] && printf 'yes')"
assert "opencode install leaves claude alone" "yes" \
  "$([[ ! -e "$FAKEHOME3/.claude/settings.json" ]] && printf 'yes')"

HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" opencode --uninstall >/dev/null
assert "opencode uninstall removes plugin and shared script" "yes" \
  "$([[ ! -e "$OC/plugin/tmux-status.js" && ! -e "$FAKEHOME3/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"

# An existing plural plugins/ dir is preferred (some setups use it).
mkdir -p "$OC/plugins"
HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" opencode >/dev/null
assert "opencode install prefers existing plugins dir" "yes" \
  "$([[ -f "$OC/plugins/tmux-status.js" ]] && printf 'yes')"

HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" both >/dev/null
assert "both installs claude too" "8" "$(count_ours "$FAKEHOME3/.claude/settings.json")"

HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" claude --uninstall >/dev/null
assert "claude uninstall leaves opencode plugin" "yes" \
  "$([[ -f "$OC/plugins/tmux-status.js" ]] && printf 'yes')"
assert "claude uninstall keeps shared script while opencode remains" "yes" \
  "$([[ -x "$FAKEHOME3/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"

HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" opencode --uninstall >/dev/null
assert "last uninstall removes shared script" "yes" \
  "$([[ ! -e "$FAKEHOME3/.local/bin/tmux-agent-status.sh" ]] && printf 'yes')"

RC=0
HOME="$FAKEHOME3" XDG_CONFIG_HOME="$FAKEHOME3/.config" "$INSTALL" </dev/null >/dev/null 2>&1 || RC=$?
assert "no target non-interactively fails" "2" "$RC"

if [[ "$FAILURES" -gt 0 ]]; then
  printf '%d failure(s)\n' "$FAILURES"
  exit 1
fi
printf 'all tests passed\n'
