# tmux-agent-status

Hooks for Claude Code and OpenCode that prefix the tmux window name with an
icon reflecting the agent's state:

| Icon | State | Meaning |
|------|---------|----------------------------------------------|
| 🔴 | working | The agent is processing |
| 🟡 | waiting | The agent needs you (permission dialog, question, plan approval) |
| 🟢 | idle | Turn finished, ready for input |
| ⚪ | paused | Idle for a while (default 30 min); nudges stale sessions |

When the session ends, the icon is removed and the window's
`automatic-rename` setting is restored to whatever it was before.

An optional popup picker (bound to `C-a`) lists every live agent window in
the current tmux session, sorted by status, and jumps between them.

## Custom icons

The icons above are the defaults from `icons.conf`. The installer seeds a
copy to `~/.config/tmux-agent-status/icons.conf` (once; your edits survive
reinstalls and upgrades), and the script resolves the first file found: next
to the script (a repo checkout), then the XDG config path, then built-in
defaults. Set any subset of `ICON_WORKING`, `ICON_WAITING`, `ICON_IDLE`,
`ICON_PAUSE`, `ICON_NONE`; missing keys keep their defaults. Note there is
no grey circle emoji, so paused defaults to ⚪, which renders light grey on
most terminals. Windows renamed with a previous icon set keep the old prefix
until that session's next state change; rename by hand to clean up sooner.

## Idle → paused

After a turn ends (🟢) and the session sits untouched for
`IDLE_PAUSE_SECONDS` (default `1800`, i.e. 30 minutes), a background watcher
swaps the icon to ⚪ so you can spot sessions you have walked away from. Any
activity before then (a new prompt, a tool run, a permission dialog) cancels
it, and the next idle re-arms a fresh one. Override the delay by exporting
`CLAUDE_TMUX_IDLE_PAUSE_SECONDS` in the environment the agent starts from; set
it to `0` to disable the swap entirely.

## Session picker

`C-a` (installed with `--binding`, see below) opens a popup in the top-right
corner listing every window of the current tmux session whose first pane
runs a Claude Code or OpenCode process, sorted 🟡 → 🟢 → 🔴 → ⚪ (waiting,
idle, working, paused), with live agents whose window carries no status icon
last (▫); within each group, the shortest-idle window comes first. Each entry
is two lines: the name you gave the session (via `r`,
falling back to the agent's live session title, then to the repo name) with
the time since the agent's last state change (`(now)`, `(34 minutes)`,
`(2 hours)`, ...; cropping never hides it), then a dim line with the agent's
working directory (`$HOME` as `~`, middle-cropped so the last dir stays
visible).

| Key | Action |
|-----------|----------------------------------------------------------|
| ↑/↓ or k/j | move |
| Enter | switch to that window |
| r | rename the session (stored in the `@agent_name` window option) |
| R | refresh the list (the popup reopens if the count changed) |
| q / Esc | close |

Names live in tmux window options, so they follow the window and vanish with
it; there is no state file. Note the binding is in the root table (no
prefix): a single keystroke, but it takes `C-a` (beginning-of-line) away from
shells and REPLs inside tmux. Edit the `bind-key` line in `~/.tmux.conf` to
pick another key. The binding takes effect after
`tmux source-file ~/.tmux.conf` or a server restart.

## Requirements

- **tmux**, the whole point (macOS: `brew install tmux`, Debian/Ubuntu:
  `sudo apt-get install tmux`)
- **jq**, used by the installer to merge Claude Code settings and by the hook
  script to filter notification payloads (macOS: `brew install jq`,
  Debian/Ubuntu: `sudo apt-get install jq`); not needed for an OpenCode-only
  install

## Install

```sh
git clone https://github.com/partner0/tmux-agent-status.git
cd tmux-agent-status
./install.sh                    # prompts for claude / opencode / both + binding
./install.sh claude             # or pick a target explicitly
./install.sh opencode
./install.sh both --binding     # --binding also adds the C-a picker key
```

The installer copies `tmux-agent-status.sh` once to `~/.local/bin/`; the
Claude Code hook entries in `~/.claude/settings.json` (merged with whatever
hooks you already have), the OpenCode `tmux-status.js` plugin
(`~/.config/opencode/plugins/` or `plugin/`, whichever exists), and the
optional `C-a` binding in `~/.tmux.conf` all point at that single copy. After
that the clone is not referenced anymore, you can delete it. Running Claude
Code sessions pick up the new hook commands immediately (hook commands are
re-resolved from `settings.json` at event time); running OpenCode sessions
keep the previous plugin until restarted.

Re-running `./install.sh` is safe and is also the upgrade path: existing
entries and files are replaced, never duplicated, and installs from the
older per-target layout (script copies inside `~/.claude/hooks/` and the
plugin dir) are migrated. To remove everything:

```sh
./install.sh both --uninstall
```

The shared script and the binding are removed when the last target is
uninstalled.

If your `~/.claude` is symlinked into a dotfiles repo (stow and friends), the
installer writes through the symlinks instead of replacing them; copied files
land inside your dotfiles tree, where you may want to track them.

## How it works

`tmux-agent-status.sh <working|waiting|idle|clear>` renames the tmux window
containing the agent process (via the inherited `$TMUX_PANE`). It is a no-op
outside tmux. The same script also implements the picker: `inventory` prints
the sorted agent list, `popup` sizes and opens the popup (this is what `C-a`
runs), and `picker` is the interactive list inside it.

### Claude Code

Hook registrations in `settings.json` drive the state machine:

| Hook event | Matcher | State |
|-----------------|--------------------------------------------------|---------|
| `SessionStart` | | idle |
| `UserPromptSubmit` | | working |
| `PermissionRequest` | | waiting |
| `Notification` | `permission_prompt\|elicitation_dialog\|agent_needs_input` | waiting |
| `PreToolUse` | `AskUserQuestion\|ExitPlanMode` | waiting |
| `PostToolUse` | | working |
| `Stop` | | idle |
| `SessionEnd` | | clear |

`PostToolUse` doubles as the "back to work" signal after a permission is
approved, since no hook fires on approval itself. The exact JSON entries are
generated by `install.sh` if you prefer to register them by hand.

### OpenCode

The `tmux-status.js` plugin subscribes to the event bus:

| Event | State |
|--------------------------------------------------|---------|
| plugin load | idle |
| `message.updated` (first sighting of a user message) | working |
| `session.status` busy/retry | working |
| `permission.asked`, `question.asked` | waiting |
| `permission.replied`, `question.replied`/`rejected` | working |
| `session.idle`, `session.error`, `session.status` idle | idle |
| `dispose` hook, process exit, `server.instance.disposed` | clear |

Subagent (child) sessions are filtered out so a background agent finishing
does not flip the window to idle while the main session is still working.
The idle → paused watcher lives in `tmux-agent-status.sh`, so OpenCode
inherits it too (plugin load and every idle event delegate to the script).

## Development

`./test.sh` covers the state machine (against scratch tmux windows) and the
installer (against scratch `$HOME` directories). It must run from inside
tmux. For live tracing, set `CLAUDE_TMUX_STATUS_DEBUG=/some/file` in the
environment the agent starts from; every hook invocation appends a line.

## Limitations

- Claude Code: after you approve a permission, the window stays 🟡 until that
  tool call finishes (no hook fires on approval); the next `PostToolUse`
  flips it back to 🔴.
- In permissive/auto permission modes most commands run without a dialog, so
  🟡 mainly appears for questions and plan approvals.
- Two agent sessions in the same tmux window race on the name; last writer
  wins.
- The OpenCode TUI sets the terminal title (`OC | <session>`); tmux ignores
  that unless the window's `allow-rename` option is on (it is off by
  default). If your titles fight, set `OPENCODE_DISABLE_TERMINAL_TITLE=1` or
  keep `allow-rename` off.
- If a process is killed hard (SIGKILL, closed pane), the icon can go stale
  and a pending pause watcher is orphaned (it wakes, finds nothing to do,
  and exits); the next session in that window fixes the name.
- The picker only inspects each window's first pane; an agent running in a
  secondary split is not listed.
