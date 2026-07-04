#!/bin/bash
# Install (or remove) the tmux status hook for Claude Code and/or OpenCode.
#
# Claude Code: copies claude-tmux-status.sh to ~/.claude/hooks/ and registers
# the hook entries in ~/.claude/settings.json.
# OpenCode: copies the tmux-status.js plugin into the OpenCode plugin
# directory and the script next to it.
# Either way this repo is no longer needed afterwards and can be deleted.
# Re-running is safe: existing entries and files are replaced, which also
# makes this the upgrade path.
#
# Usage: ./install.sh [claude|opencode|both] [--uninstall]
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

MODE="install"
TARGET=""
for arg in "$@"; do
  case "$arg" in
    claude|opencode|both) TARGET="$arg" ;;
    --uninstall) MODE="uninstall" ;;
    *) printf 'Usage: %s [claude|opencode|both] [--uninstall]\n' "$0" >&2; exit 2 ;;
  esac
done

if [[ -z "$TARGET" ]]; then
  if [[ -t 0 ]]; then
    printf 'Which tool do you want to %s for?\n' "$MODE"
    printf '  1) Claude Code\n  2) OpenCode\n  3) both\n'
    read -r -p '> ' CHOICE
    case "$CHOICE" in
      1) TARGET="claude" ;;
      2) TARGET="opencode" ;;
      3) TARGET="both" ;;
      *) printf 'Invalid choice.\n' >&2; exit 2 ;;
    esac
  else
    printf 'No target given; pass claude, opencode, or both.\n' >&2
    exit 2
  fi
fi

if [[ "$TARGET" != "opencode" ]] && ! command -v jq >/dev/null 2>&1; then
  printf 'jq is required (macOS: brew install jq, Debian/Ubuntu: sudo apt-get install jq).\n' >&2
  exit 1
fi
if [[ "$MODE" == "install" ]] && ! command -v tmux >/dev/null 2>&1; then
  printf 'warning: tmux not found; the hook is a no-op outside tmux (macOS: brew install tmux).\n' >&2
fi

# ---------------------------------------------------------------- Claude Code

CLAUDE_TARGET="$HOME/.claude/hooks/claude-tmux-status.sh"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"

# Shared jq helpers: drop every hook entry that references our script, then
# drop matcher groups and events left empty by that.
JQ_COMMON='
  def is_ours: (.command // "") | contains("claude-tmux-status.sh");
  def strip_ours:
    (. // {})
    | with_entries(.value |= (map(.hooks = ((.hooks // []) | map(select(is_ours | not))))
                              | map(select(.hooks | length > 0))))
    | with_entries(select(.value | length > 0));
'

claude_settings_write() { # claude_settings_write <jq-program>
  local real tmp
  # Write through symlinks (e.g. stow-managed dotfiles): mv-ing a temp file
  # onto ~/.claude/settings.json would replace the symlink with a plain file.
  if [[ -e "$CLAUDE_SETTINGS" ]]; then
    real="$(realpath "$CLAUDE_SETTINGS" 2>/dev/null || printf '%s' "$CLAUDE_SETTINGS")"
    if ! jq empty "$real" 2>/dev/null; then
      printf '%s is not valid JSON; aborting.\n' "$CLAUDE_SETTINGS" >&2
      exit 1
    fi
  else
    mkdir -p "$(dirname "$CLAUDE_SETTINGS")"
    real="$CLAUDE_SETTINGS"
    printf '{}\n' > "$real"
  fi
  tmp="${real}.tmp"
  jq --arg cmd "$CLAUDE_TARGET" "$JQ_COMMON $1" "$real" > "$tmp"
  mv "$tmp" "$real"
}

install_claude() {
  claude_settings_write '
    def entry(state): {hooks: [{type: "command", command: "\($cmd) \(state)", timeout: 5}]};
    .hooks = ((.hooks | strip_ours)
      | .SessionStart      += [entry("idle")]
      | .UserPromptSubmit  += [entry("working")]
      | .PermissionRequest += [entry("waiting")]
      | .Notification      += [{matcher: "permission_prompt|elicitation_dialog|agent_needs_input"} + entry("waiting")]
      | .PreToolUse        += [{matcher: "AskUserQuestion|ExitPlanMode"} + entry("waiting")]
      | .PostToolUse       += [entry("working")]
      | .Stop              += [entry("idle")]
      | .SessionEnd        += [entry("clear")])
  '
  mkdir -p "$(dirname "$CLAUDE_TARGET")"
  cp "$SRC_DIR/claude-tmux-status.sh" "$CLAUDE_TARGET"
  chmod 755 "$CLAUDE_TARGET"
  printf 'Claude Code: script at %s, 8 events registered in %s\n' \
    "$CLAUDE_TARGET" "$CLAUDE_SETTINGS"
}

uninstall_claude() {
  claude_settings_write '
    .hooks = (.hooks | strip_ours)
    | if .hooks == {} then del(.hooks) else . end
  '
  rm -f "$CLAUDE_TARGET"
  printf 'Claude Code: hook entries and %s removed.\n' "$CLAUDE_TARGET"
}

# ------------------------------------------------------------------- OpenCode

OC_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"

opencode_plugin_dir() {
  # Prefer whichever plugin directory already exists (both are loaded).
  if [[ -d "$OC_CONFIG/plugins" ]]; then
    printf '%s' "$OC_CONFIG/plugins"
  else
    printf '%s' "$OC_CONFIG/plugin"
  fi
}

install_opencode() {
  local plugdir
  plugdir="$(opencode_plugin_dir)"
  mkdir -p "$plugdir/tmux-status"
  cp "$SRC_DIR/claude-tmux-status.sh" "$plugdir/tmux-status/claude-tmux-status.sh"
  chmod 755 "$plugdir/tmux-status/claude-tmux-status.sh"
  cp "$SRC_DIR/tmux-status.js" "$plugdir/tmux-status.js"
  printf 'OpenCode: plugin at %s\n' "$plugdir/tmux-status.js"
}

uninstall_opencode() {
  local d
  for d in "$OC_CONFIG/plugins" "$OC_CONFIG/plugin"; do
    rm -f "$d/tmux-status.js" "$d/tmux-status/claude-tmux-status.sh"
    rmdir "$d/tmux-status" 2>/dev/null || true
  done
  printf 'OpenCode: plugin removed.\n'
}

# ----------------------------------------------------------------------- main

if [[ "$TARGET" == "claude" || "$TARGET" == "both" ]]; then
  if [[ "$MODE" == "install" ]]; then install_claude; else uninstall_claude; fi
fi
if [[ "$TARGET" == "opencode" || "$TARGET" == "both" ]]; then
  if [[ "$MODE" == "install" ]]; then install_opencode; else uninstall_opencode; fi
fi

if [[ "$MODE" == "install" ]]; then
  printf 'New sessions inside tmux will show the status circle.\n'
  printf 'This repo is no longer referenced and can be deleted.\n'
fi
printf 'Already-running sessions keep their previous config until restarted.\n'
