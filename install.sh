#!/bin/bash
# Install (or remove) the tmux status hook for Claude Code and/or OpenCode.
#
# Either way the script is copied once to ~/.local/bin/tmux-agent-status.sh:
# Claude Code hook entries in ~/.claude/settings.json, the OpenCode plugin,
# and the optional C-a picker binding in ~/.tmux.conf all point at that copy.
# Afterwards this repo is no longer needed and can be deleted.
# Re-running is safe: existing entries and files are replaced, which also
# makes this the upgrade path (including from the old per-target copies of
# claude-tmux-status.sh).
#
# Usage: ./install.sh [claude|opencode|both] [--binding] [--uninstall]
#   --binding  also bind C-a (root table, no prefix) to the agent session
#              picker popup in ~/.tmux.conf; with --uninstall, remove it.
#              The interactive prompt offers it when no target is given.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

MODE="install"
TARGET=""
BINDING=0
for arg in "$@"; do
  case "$arg" in
    claude|opencode|both) TARGET="$arg" ;;
    --binding) BINDING=1 ;;
    --uninstall) MODE="uninstall" ;;
    *) printf 'Usage: %s [claude|opencode|both] [--binding] [--uninstall]\n' "$0" >&2; exit 2 ;;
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
    if [[ "$MODE" == "install" && "$BINDING" -eq 0 ]]; then
      read -r -p 'Also bind C-a to the session picker popup in ~/.tmux.conf? [y/N] ' CHOICE
      case "$CHOICE" in y|Y|yes) BINDING=1 ;; esac
    fi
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

# --------------------------------------------------------------- shared copy

BIN_TARGET="$HOME/.local/bin/tmux-agent-status.sh"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/tmux-agent-status"
CONF_TARGET="$CONF_DIR/icons.conf"

install_shared() {
  mkdir -p "$(dirname "$BIN_TARGET")"
  cp "$SRC_DIR/tmux-agent-status.sh" "$BIN_TARGET"
  chmod 755 "$BIN_TARGET"
  # Seed the icon config once; user edits survive reinstalls and upgrades.
  if [[ ! -e "$CONF_TARGET" ]]; then
    mkdir -p "$CONF_DIR"
    cp "$SRC_DIR/icons.conf" "$CONF_TARGET"
  fi
}

# ---------------------------------------------------------------- Claude Code

LEGACY_CLAUDE="$HOME/.claude/hooks/claude-tmux-status.sh"
CLAUDE_SETTINGS="$HOME/.claude/settings.json"

# Shared jq helpers: drop every hook entry that references our script (either
# the current name or the pre-consolidation one), then drop matcher groups and
# events left empty by that.
JQ_COMMON='
  def is_ours: (.command // "")
    | (contains("tmux-agent-status.sh") or contains("claude-tmux-status.sh"));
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
  jq --arg cmd "$BIN_TARGET" "$JQ_COMMON $1" "$real" > "$tmp"
  mv "$tmp" "$real"
}

claude_installed() {
  [[ -f "$CLAUDE_SETTINGS" ]] && command -v jq >/dev/null 2>&1 || return 1
  [[ "$(jq "$JQ_COMMON"' [.hooks // {} | .[][] | .hooks[] | select(is_ours)] | length' \
        "$CLAUDE_SETTINGS" 2>/dev/null)" -gt 0 ]]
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
  install_shared
  rm -f "$LEGACY_CLAUDE"
  printf 'Claude Code: script at %s, 8 events registered in %s\n' \
    "$BIN_TARGET" "$CLAUDE_SETTINGS"
}

uninstall_claude() {
  claude_settings_write '
    .hooks = (.hooks | strip_ours)
    | if .hooks == {} then del(.hooks) else . end
  '
  rm -f "$LEGACY_CLAUDE"
  printf 'Claude Code: hook entries removed from %s\n' "$CLAUDE_SETTINGS"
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

opencode_installed() {
  [[ -f "$OC_CONFIG/plugins/tmux-status.js" || -f "$OC_CONFIG/plugin/tmux-status.js" ]]
}

remove_opencode_legacy_bundle() {
  # Pre-consolidation installs bundled the script next to the plugin.
  local d
  for d in "$OC_CONFIG/plugins" "$OC_CONFIG/plugin"; do
    rm -f "$d/tmux-status/claude-tmux-status.sh"
    rmdir "$d/tmux-status" 2>/dev/null || true
  done
}

install_opencode() {
  local plugdir
  plugdir="$(opencode_plugin_dir)"
  mkdir -p "$plugdir"
  cp "$SRC_DIR/tmux-status.js" "$plugdir/tmux-status.js"
  install_shared
  remove_opencode_legacy_bundle
  printf 'OpenCode: plugin at %s (script at %s)\n' "$plugdir/tmux-status.js" "$BIN_TARGET"
}

uninstall_opencode() {
  local d
  for d in "$OC_CONFIG/plugins" "$OC_CONFIG/plugin"; do
    rm -f "$d/tmux-status.js"
  done
  remove_opencode_legacy_bundle
  printf 'OpenCode: plugin removed.\n'
}

# -------------------------------------------------------------- tmux binding

TMUX_CONF="$HOME/.tmux.conf"

tmux_conf_real() {
  # Write through symlinks, same reason as settings.json.
  if [[ -e "$TMUX_CONF" ]]; then
    realpath "$TMUX_CONF" 2>/dev/null || printf '%s' "$TMUX_CONF"
  else
    printf '%s' "$TMUX_CONF"
  fi
}

strip_binding() { # strip_binding <real-conf-path> <tmp-path>
  if [[ -e "$1" ]]; then
    grep -v -e 'tmux-agent-status\.sh' -e 'claude-tmux-status\.sh' "$1" > "$2" || true
  else
    : > "$2"
  fi
}

install_binding() {
  local real tmp
  real="$(tmux_conf_real)"
  tmp="${real}.tmp"
  strip_binding "$real" "$tmp"
  printf 'bind-key -n C-a run-shell -b "%s popup '\''#{client_name}'\''"\n' "$BIN_TARGET" >> "$tmp"
  mv "$tmp" "$real"
  printf 'tmux: C-a binding added to %s; run `tmux source-file ~/.tmux.conf` to activate now.\n' \
    "$TMUX_CONF"
}

uninstall_binding() {
  local real tmp
  [[ -e "$TMUX_CONF" ]] || return 0
  real="$(tmux_conf_real)"
  tmp="${real}.tmp"
  strip_binding "$real" "$tmp"
  mv "$tmp" "$real"
  printf 'tmux: C-a binding removed from %s\n' "$TMUX_CONF"
}

# ----------------------------------------------------------------------- main

if [[ "$TARGET" == "claude" || "$TARGET" == "both" ]]; then
  if [[ "$MODE" == "install" ]]; then install_claude; else uninstall_claude; fi
fi
if [[ "$TARGET" == "opencode" || "$TARGET" == "both" ]]; then
  if [[ "$MODE" == "install" ]]; then install_opencode; else uninstall_opencode; fi
fi

if [[ "$MODE" == "install" ]]; then
  if [[ "$BINDING" -eq 1 ]]; then install_binding; fi
  printf 'New sessions inside tmux will show the status icon.\n'
  printf 'This repo is no longer referenced and can be deleted.\n'
else
  if [[ "$BINDING" -eq 1 ]]; then uninstall_binding; fi
  # The shared copy, the icon config, and the binding go when the last target
  # is uninstalled.
  if ! claude_installed && ! opencode_installed; then
    rm -f "$BIN_TARGET" "$CONF_TARGET"
    rmdir "$CONF_DIR" 2>/dev/null || true
    [[ "$BINDING" -eq 0 ]] && uninstall_binding
    printf 'Shared script %s and icon config removed.\n' "$BIN_TARGET"
  fi
fi
printf 'Running Claude Code sessions pick up hook changes immediately; running OpenCode sessions after a restart.\n'
