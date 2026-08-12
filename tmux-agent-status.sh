#!/bin/bash
# tmux-agent-status: reflect a coding agent's state (Claude Code hooks,
# OpenCode plugin) in the tmux window name with an icon prefix, and provide
# a popup picker to jump between agent sessions. Icons come from icons.conf
# (defaults: 🔴 working, 🟡 waiting, 🟢 idle, ⚪ idle a long time).
#
# Hook states (read the hook JSON from stdin; no-op outside tmux):
#   working  set the working prefix
#   waiting  set the waiting prefix (skipped for the 60s "waiting for your
#            input" idle reminder, which would wrongly override the idle
#            icon set by Stop)
#   idle     set the idle prefix (skipped when SessionStart fires for a
#            compact, which happens mid-turn while Claude is still working)
#            and arm a background watcher that swaps the icon to paused
#            after IDLE_PAUSE_SECONDS
#   clear    remove the prefix and restore the window's automatic-rename
#
# Picker (bind a key to `popup`; see install.sh --binding):
#   inventory  print live agent windows sorted waiting, idle, working,
#              paused, then unglyphed, shortest idle first within each
#              state; one per line, tab-separated:
#              sortkey session index id name path (name is the icon plus
#              the @agent_name rename, falling back to the agent's live
#              session title, then to the repo name, plus the time since
#              the last state change for non-working windows; path is the
#              pane's working directory, $HOME shown as ~);
#              optional arg: only list windows of that session
#   popup      compute popup geometry from the inventory and open the picker
#              in a top-right popup, showing only the windows of the
#              session the invoking client is attached to; optional arg:
#              client name
#   picker     the interactive list itself (runs inside the popup); each
#              entry is two lines, the name line (cropped before the idle
#              time, which stays visible) and a dim line with the pane's
#              working directory (middle-cropped so the last dir stays
#              visible): up/down or j/k move, Enter switches to the window,
#              r renames (stored in the @agent_name window option),
#              R refreshes, q quits

set -u

# How long a session may sit idle before the watcher swaps its icon to
# paused. Override with CLAUDE_TMUX_IDLE_PAUSE_SECONDS; 0 disables.
IDLE_PAUSE_SECONDS="${CLAUDE_TMUX_IDLE_PAUSE_SECONDS:-1800}"

# Opt-in debug trace: set CLAUDE_TMUX_STATUS_DEBUG to a file path.
if [[ -n "${CLAUDE_TMUX_STATUS_DEBUG:-}" ]]; then
  printf '%s state=%s TMUX=%s TMUX_PANE=%s\n' "$(date +%T)" "${1:-}" \
    "${TMUX:-unset}" "${TMUX_PANE:-unset}" >> "$CLAUDE_TMUX_STATUS_DEBUG"
fi

# State icons: built-in defaults, overridden by the first icons.conf found
# next to this script (repo checkout) or in the XDG config dir (installed;
# seeded by install.sh). A config may set any subset of the keys.
ICON_WORKING="🔴"
ICON_WAITING="🟡"
ICON_IDLE="🟢"
ICON_PAUSE="⚪"
ICON_NONE="▫"
for _conf in "$(cd "$(dirname "$0")" && pwd)/icons.conf" \
             "${XDG_CONFIG_HOME:-$HOME/.config}/tmux-agent-status/icons.conf"; do
  if [[ -r "$_conf" ]]; then . "$_conf"; break; fi
done

# Field separator. Tab is the only control char tmux does NOT octal-escape in
# list-* output (\x1f would arrive as the literal text "\037"), and the OSC
# title parser rejects control chars, so a tab in the output is always ours.
TAB=$'\t'

STATE="${1:-}"

# --------------------------------------------------------------- picker

self_path() {
  case "$0" in
    /*) printf '%s' "$0" ;;
    *) printf '%s/%s' "$(pwd)" "$0" ;;
  esac
}

# One agent window per line, sorted for display; an optional session
# argument restricts the list to that session. Only windows whose FIRST
# pane runs an agent count; a leftover "OC | ..." title on a plain shell is a
# dead session and is excluded by the command check.
run_inventory() { # run_inventory [session]
  local filter="${1:-}" wid sess widx wname cmd title cname path act prev key glyph label t now delta idle
  prev=""
  now=$(date +%s)
  # Tab is IFS whitespace in bash, so runs of it collapse and empty fields
  # (title, @agent_name) would shift the ones after them. The "x" sentinel
  # prefixed to every field keeps them non-empty; it is stripped after read.
  tmux list-panes -a -F "#{window_id}${TAB}x#{session_name}${TAB}x#{window_index}${TAB}x#{window_name}${TAB}x#{pane_current_command}${TAB}x#{pane_title}${TAB}x#{@agent_name}${TAB}x#{pane_current_path}${TAB}x#{@claude_status_since}" 2>/dev/null |
  while IFS="$TAB" read -r wid sess widx wname cmd title cname path act; do
    # list-panes emits panes in index order, so the first line per window id
    # is the first pane.
    [[ "$wid" == "$prev" ]] && continue
    prev="$wid"
    sess="${sess#x}"; widx="${widx#x}"; wname="${wname#x}"
    cmd="${cmd#x}"; title="${title#x}"; cname="${cname#x}"; path="${path#x}"
    act="${act#x}"
    [[ -n "$filter" && "$sess" != "$filter" ]] && continue
    case "$cmd" in claude*|opencode*) ;; *) continue ;; esac
    # Session title cleanup: OpenCode prefixes "OC | " (and often markdown
    # like "**"), Claude Code prefixes a spinner/✳ glyph. Strip everything up
    # to the first ASCII alphanumeric; keep the original if nothing remains.
    t="${title#OC | }"
    t="${t#"${t%%[A-Za-z0-9]*}"}"
    [[ -n "$t" ]] || t="$title"
    case "$wname" in
      "$ICON_WAITING"*) key=0 glyph="$ICON_WAITING" ;;
      "$ICON_IDLE"*)    key=1 glyph="$ICON_IDLE" ;;
      "$ICON_WORKING"*) key=2 glyph="$ICON_WORKING" ;;
      "$ICON_PAUSE"*)   key=3 glyph="$ICON_PAUSE" ;;
      *)                key=4 glyph="$ICON_NONE " ;;  # pad: ▫ is 1 column, emoji are 2
    esac
    # Name line: a custom @agent_name wins, then the live session title,
    # then the repo name (basename of the pane's cwd) as a last resort.
    if [[ -n "$cname" ]]; then
      label="$glyph $cname"
    elif [[ -n "$t" ]]; then
      label="$glyph $t"
    else
      label="$glyph ${path##*/}"
    fi
    # Time since the last state change (@claude_status_since, stamped on
    # every icon rename). #{window_activity} is useless here: agent TUIs
    # redraw constantly, so it is always "now".
    delta=0
    if [[ "$act" =~ ^[0-9]+$ ]]; then
      delta=$(( now - act ))
      (( delta < 0 )) && delta=0
    fi
    # Appended to the name line for non-working windows; a working window is
    # active right now, a duration there is noise.
    if [[ "$key" != 2 && "$act" =~ ^[0-9]+$ ]]; then
      if (( delta >= 86400 )); then
        idle=$(( delta / 86400 )); idle="$idle day$( (( idle > 1 )) && printf s )"
      elif (( delta >= 3600 )); then
        idle=$(( delta / 3600 )); idle="$idle hour$( (( idle > 1 )) && printf s )"
      elif (( delta >= 60 )); then
        idle=$(( delta / 60 )); idle="$idle minute$( (( idle > 1 )) && printf s )"
      else
        idle="now"
      fi
      label="$label ($idle)"
    fi
    # Path line: the pane's full working directory, $HOME shortened to ~.
    case "$path" in
      "$HOME") path="~" ;;
      "$HOME"/*) path="~${path#"$HOME"}" ;;
    esac
    # All six output fields are non-empty by construction (pane_current_path
    # is always absolute, but guard anyway), so plain tab-separation is safe
    # to read back.
    [[ -n "$path" ]] || path="-"
    # The idle delta rides along as a sort-only second field so that within
    # each state group the shortest-idle window comes first; cut strips it,
    # keeping the public 6-field format.
    printf '%s%s%s%s%s%s%s%s%s%s%s%s%s\n' \
      "$key" "$TAB" "$delta" "$TAB" "$sess" "$TAB" "$widx" "$TAB" "$wid" "$TAB" "$label" "$TAB" "$path"
  done | sort -t "$TAB" -k1,1n -k2,2n -k3,3 -k4,4n | cut -f1,3-
}

load_inventory() { # restricted to $CURSESS when set (popup/picker context)
  local key sess widx wid label path
  IDS=()
  SESSIONS=()
  LABELS=()
  PATHS=()
  while IFS="$TAB" read -r key sess widx wid label path; do
    IDS+=("$wid")
    SESSIONS+=("$sess")
    LABELS+=("$label")
    PATHS+=("$path")
  done < <(run_inventory "${CURSESS:-}")
}

# Session of the client that triggered us; empty (no filtering) if there is
# no resolvable client, e.g. run-shell on a detached server.
resolve_session() { # resolve_session <client>
  tmux display-message -p ${1:+-c "$1"} '#{client_session}' 2>/dev/null || true
}

# Launcher for the key binding. Popups cannot resize once open, so the size
# is computed here, before display-popup.
run_popup() {
  local client="$1" count max w h lbl self
  command -v tmux >/dev/null 2>&1 || exit 0
  self=$(self_path)
  CURSESS=$(resolve_session "$client")
  load_inventory
  count=${#IDS[@]}
  if (( count == 0 )); then
    w=26; h=3
  else
    max=0
    for lbl in "${LABELS[@]}" "${PATHS[@]}"; do
      (( ${#lbl} > max )) && max=${#lbl}
    done
    # ${#lbl} counts an emoji as 1 char but it renders 2 columns wide; +6
    # covers that, the title indent, and padding. Clamp to something sane.
    w=$((max + 6)); (( w < 44 )) && w=44; (( w > 80 )) && w=80
    h=$((count * 2 + 3))  # two lines per item + help line + border
  fi
  exec tmux display-popup ${client:+-c "$client"} -x R -y 0 -w "$w" -h "$h" \
    -T ' Agents sessions ' -E "$(printf '%q picker %q' "$self" "$client")"
}

draw_list() { # uses caller's sel/count/LABELS/PATHS (dynamic scoping)
  local i cols maxlen lbl pth suffix stem keep head tail
  # Inside display-popup, tput cols reports the terminfo default (80), not
  # the popup pty's real width; stty size on stdin (the popup tty) is right.
  cols=$(stty size 2>/dev/null); cols="${cols##* }"
  [[ "$cols" =~ ^[0-9]+$ && "$cols" -gt 0 ]] || cols=$(tput cols 2>/dev/null)
  [[ "$cols" =~ ^[0-9]+$ && "$cols" -gt 0 ]] || cols=60
  maxlen=$((cols - 3))
  printf '\033[H\033[2J'
  for (( i = 0; i < count; i++ )); do
    lbl="${LABELS[i]}"
    pth="   ${PATHS[i]}"
    if (( ${#lbl} > maxlen )); then
      # Crop the name, never the trailing "(idle time)" suffix.
      suffix=""
      case "$lbl" in
        *" ("*")") suffix=" (${lbl##* (}" ;;
      esac
      stem="${lbl%"$suffix"}"
      keep=$(( maxlen - ${#suffix} - 1 ))
      if (( keep < 1 )); then
        lbl="${lbl:0:maxlen-1}…"
      else
        lbl="${stem:0:keep}…$suffix"
      fi
    fi
    if (( ${#pth} > maxlen )); then
      # Crop the path in the middle so the last dir stays visible.
      keep=$(( maxlen - 1 ))
      head=$(( keep / 2 ))
      tail=$(( keep - head ))
      pth="${pth:0:head}…${pth:$(( ${#pth} - tail ))}"
    fi
    if (( i == sel )); then
      printf ' \033[7m%s\033[0m\n' "$lbl"
    else
      printf ' %s\n' "$lbl"
    fi
    printf '\033[2m %s\033[0m\n' "$pth"
  done
  printf '\033[2m ⏎ switch  r rename  R refresh  q quit\033[0m'
}

rename_selected() { # uses caller's sel/count/IDS (dynamic scoping)
  local n
  printf '\033[%d;1H\033[2K\033[?25h name: ' "$((count * 2 + 2))"
  IFS= read -er n
  if [[ -n "$n" ]]; then
    tmux set-option -w -t "${IDS[sel]}" @agent_name "$n"
  else
    tmux set-option -w -t "${IDS[sel]}" -u @agent_name 2>/dev/null
  fi
  printf '\033[?25l'
  load_inventory
  count=${#IDS[@]}
}

run_picker() {
  local client="$1" self sel count oldcount k k2 k3
  command -v tmux >/dev/null 2>&1 || exit 0
  self=$(self_path)
  CURSESS=$(resolve_session "$client")
  printf '\033[?25l'
  trap 'printf "\033[?25h"' EXIT
  load_inventory
  count=${#IDS[@]}
  if (( count == 0 )); then
    printf ' no agent sessions'
    IFS= read -rsn1 k
    exit 0
  fi
  sel=0
  draw_list
  while :; do
    IFS= read -rsn1 k || break
    case "$k" in
      $'\e')
        # Arrow keys arrive as ESC [ A/B; a bare ESC quits. bash 3.2 read -t
        # only takes whole seconds, so a lone ESC takes effect after 1s.
        k2=""
        IFS= read -rsn1 -t 1 k2 || exit 0
        [[ "$k2" == "[" || "$k2" == "O" ]] || continue
        IFS= read -rsn1 k3 || continue
        case "$k3" in
          A) (( sel > 0 )) && sel=$((sel - 1)); draw_list ;;
          B) (( sel < count - 1 )) && sel=$((sel + 1)); draw_list ;;
        esac
        ;;
      k) (( sel > 0 )) && sel=$((sel - 1)); draw_list ;;
      j) (( sel < count - 1 )) && sel=$((sel + 1)); draw_list ;;
      "") # Enter: jump to the window (window ids are server-global)
        tmux select-window -t "${IDS[sel]}"
        tmux switch-client ${client:+-c "$client"} -t "${SESSIONS[sel]}"
        exit 0
        ;;
      r) rename_selected; draw_list ;;
      R)
        oldcount=$count
        load_inventory
        count=${#IDS[@]}
        if (( count != oldcount )); then
          # The popup cannot resize itself: schedule a relaunch on the server
          # for right after this popup closes, then close it.
          tmux run-shell -b "sleep 0.2; $(printf '%q popup %q' "$self" "$client")"
          exit 0
        fi
        (( sel >= count )) && sel=$((count - 1))
        draw_list
        ;;
      q) exit 0 ;;
    esac
  done
}

case "$STATE" in
  inventory) run_inventory "${2:-}"; exit 0 ;;
  popup) run_popup "${2:-}" ;;
  picker) run_picker "${2:-}" ;;
esac

# ----------------------------------------------------------- hook states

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

# Fork a detached watcher that swaps the idle icon for the paused one after
# the idle timeout, unless a newer state change bumped the generation (or the
# window was renamed away from the idle icon) meanwhile. One sleep, no
# polling; retire_watcher kills it on any activity. stdio is fully redirected
# so the backgrounded process never holds the hook pipe open (macOS has no
# setsid, so we detach with a plain disown).
spawn_watcher() { # spawn_watcher <gen>
  local gen pid
  gen="$1"
  (
    sleep "$IDLE_PAUSE_SECONDS" || exit 0
    cur=$(tmux show-option -w -t "$TMUX_PANE" -qv @claude_status_gen 2>/dev/null) || exit 0
    [[ "$cur" == "$gen" ]] || exit 0
    name=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}' 2>/dev/null) || exit 0
    case "$name" in
      "$ICON_IDLE"*) tmux rename-window -t "$TMUX_PANE" "$ICON_PAUSE${name#"$ICON_IDLE"}" 2>/dev/null || true ;;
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
  working) CIRCLE="$ICON_WORKING" ;;
  waiting)
    if printf '%s' "$INPUT" | jq -e '(.message // "") | test("waiting for your input")' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$ICON_WAITING"
    ;;
  idle)
    if printf '%s' "$INPUT" | jq -e '.source == "compact"' >/dev/null 2>&1; then
      exit 0
    fi
    CIRCLE="$ICON_IDLE"
    ;;
  clear) ;;
  *) exit 0 ;;
esac

WINDOW_NAME=$(tmux display-message -p -t "$TMUX_PANE" '#{window_name}') || exit 0

# Strip any existing status prefix to get the bare window name. Both the
# spaced and unspaced forms are handled so a stray prefix is cleaned up too.
BASE="$WINDOW_NAME"
for c in "$ICON_WORKING" "$ICON_WAITING" "$ICON_IDLE" "$ICON_PAUSE"; do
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
  tmux set-option -w -t "$TMUX_PANE" -u @claude_status_since 2>/dev/null || true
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
  # Stamp the state-change time for the picker's idle duration. Only on a
  # real transition: a re-fired identical state keeps the original stamp.
  tmux set-option -w -t "$TMUX_PANE" @claude_status_since "$(date +%s)"
fi

# Arm the watcher that swaps the idle icon for the paused one after the
# session sits idle.
if [[ "$STATE" == "idle" && "$IDLE_PAUSE_SECONDS" =~ ^[0-9]+$ && "$IDLE_PAUSE_SECONDS" -gt 0 ]]; then
  spawn_watcher "$GEN"
fi
