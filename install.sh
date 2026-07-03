#!/bin/bash
# Install (or remove) the claude-tmux-status hook globally.
#
# Copies claude-tmux-status.sh to ~/.claude/hooks/ and registers the hook
# entries in ~/.claude/settings.json, so this repo is no longer needed
# afterwards and can be deleted. Re-running is safe: any existing entry
# referencing claude-tmux-status.sh (old paths included) is replaced, which
# also makes this the upgrade path.
#
# Usage: ./install.sh [--uninstall]
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOKS_DIR="$HOME/.claude/hooks"
TARGET="$HOOKS_DIR/claude-tmux-status.sh"
SETTINGS="$HOME/.claude/settings.json"

MODE="install"
case "${1:-}" in
  "") ;;
  --uninstall) MODE="uninstall" ;;
  *) printf 'Usage: %s [--uninstall]\n' "$0" >&2; exit 2 ;;
esac

if ! command -v jq >/dev/null 2>&1; then
  printf 'jq is required (macOS: brew install jq, Debian/Ubuntu: sudo apt-get install jq).\n' >&2
  exit 1
fi
if [[ "$MODE" == "install" ]] && ! command -v tmux >/dev/null 2>&1; then
  printf 'warning: tmux not found; the hook is a no-op outside tmux (macOS: brew install tmux).\n' >&2
fi

# Write through symlinks (e.g. stow-managed dotfiles): mv-ing a temp file onto
# ~/.claude/settings.json directly would replace the symlink with a plain file.
if [[ -e "$SETTINGS" ]]; then
  SETTINGS_REAL="$(realpath "$SETTINGS" 2>/dev/null || printf '%s' "$SETTINGS")"
  if ! jq empty "$SETTINGS_REAL" 2>/dev/null; then
    printf '%s is not valid JSON; aborting.\n' "$SETTINGS" >&2
    exit 1
  fi
else
  mkdir -p "$(dirname "$SETTINGS")"
  SETTINGS_REAL="$SETTINGS"
  printf '{}\n' > "$SETTINGS_REAL"
fi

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

if [[ "$MODE" == "install" ]]; then
  JQ_PROG="$JQ_COMMON"'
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
else
  JQ_PROG="$JQ_COMMON"'
    .hooks = (.hooks | strip_ours)
    | if .hooks == {} then del(.hooks) else . end
  '
fi

TMP="${SETTINGS_REAL}.tmp"
jq --arg cmd "$TARGET" "$JQ_PROG" "$SETTINGS_REAL" > "$TMP"
mv "$TMP" "$SETTINGS_REAL"

if [[ "$MODE" == "install" ]]; then
  mkdir -p "$HOOKS_DIR"
  cp "$SRC_DIR/claude-tmux-status.sh" "$TARGET"
  chmod 755 "$TARGET"
  printf 'Installed:\n'
  printf '  script: %s\n' "$TARGET"
  printf '  hooks:  8 events registered in %s\n' "$SETTINGS"
  printf 'New Claude Code sessions inside tmux will show the status circle.\n'
  printf 'This repo is no longer referenced and can be deleted.\n'
else
  rm -f "$TARGET"
  printf 'Uninstalled: hook entries and %s removed.\n' "$TARGET"
fi
printf 'Already-running sessions keep their previous hook config until restarted.\n'
