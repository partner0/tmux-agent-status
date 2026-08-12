# AGENTS.md

Claude Code hook and OpenCode plugin that set an icon prefix (defaults: 🔴
working, 🟡 waiting, 🟢 idle, ⚪ idle-too-long; configurable via icons.conf)
on the tmux window name, plus a popup picker (`C-a`) over all agent sessions.
One script, one installed copy at `~/.local/bin/tmux-agent-status.sh`,
referenced by the Claude hooks, the OpenCode plugin, and the tmux binding.
Editing the repo copy deploys NOTHING: after changing the script, re-run
`./install.sh both --binding` (idempotent, it is the upgrade path) or the
hooks and picker keep running the stale `~/.local/bin` copy. Claude hooks
pick the new copy up immediately (commands re-resolve at event time);
running OpenCode sessions keep the old plugin until restarted.
Human-facing docs live in README.md; this file records the gotchas you
cannot infer from the code.

## Icon config (icons.conf)

- Icons are sourced as shell from the first file found: `icons.conf` next to
  the script (repo checkout), then
  `${XDG_CONFIG_HOME:-~/.config}/tmux-agent-status/icons.conf` (installed),
  then the built-in defaults above. Sourcing means a config may set any
  subset of keys; unset ones keep their defaults.
- The script-dir file deliberately wins: repo runs (and test.sh, which
  sources the same repo file for its expected values) stay deterministic
  even when the user has a customized XDG config. Changing the default icons
  therefore requires NO test edits.
- install.sh seeds the XDG copy once and never overwrites it (user edits
  survive upgrades); it is removed with the shared script on last uninstall.
- The prefix-strip loop only knows the CURRENTLY configured icons: after an
  icon-set switch, the next state change STACKS the new icon in front of the
  stale one (seen live: `🔴🧠sts`), it does not heal it. Clean up with a
  manual rename or a one-off sweep over `tmux list-windows -a`.
- There is no grey circle emoji; ⚪ is the paused default because it renders
  light grey on most terminals.

## Design constraints (Claude Code)

- Claude Code has no "permission resolved" hook. The catch-all
  `PostToolUse -> working` registration is what flips the window back to red
  after an approved tool finishes. Do not remove it as redundant.
- The `Notification` registration deliberately excludes `idle_prompt` (fires
  ~60s after `Stop` already set green; subscribing would flip 🟢 to 🟡). The
  in-script stdin filters (message containing "waiting for your input",
  SessionStart `source == "compact"`) are defense-in-depth for setups that
  register these hooks without matchers; they look dead but are not.
- tmux `rename-window` permanently sets the window option `automatic-rename`
  to `off` (verified empirically). The script saves the pre-existing value in
  the `@claude_status_autorename` window user option on first rename and
  restores it on `clear`. In `clear`, rename BEFORE restoring the option,
  because the rename itself re-disables it.
- Target bash 3.2 (macOS default). The emoji prefix stripping via POSIX
  parameter expansion works bytewise and is intentional.
- The script drains stdin unconditionally so the hook pipe never blocks
  Claude Code, and only when stdin is not a tty so manual runs do not hang.
- Claude Code re-resolves hook commands from settings.json at event time; it
  does NOT snapshot them at session start (verified live: a session started
  before the ~/.local/bin consolidation began invoking the new path the
  moment the installer rewrote settings.json, even though its old path had
  just been deleted). Installer changes therefore hit RUNNING Claude
  sessions immediately. OpenCode is the opposite: the plugin runs
  in-process, so a running session keeps the old plugin code and old script
  path until restarted.

## Idle → pause watcher (shared by both integrations)

- There is no "idle for N minutes" event from either tool, so setting the
  idle icon also forks a background watcher (`spawn_watcher`) that sleeps
  `IDLE_PAUSE_SECONDS` (env `CLAUDE_TMUX_IDLE_PAUSE_SECONDS`, default 1800,
  `0` disables) and then swaps the idle icon for the paused one. It lives in
  the shell script, so OpenCode gets it for free by delegating.
- Correctness rests on a per-pane generation counter (`@claude_status_gen`).
  Every state change calls `retire_watcher`, which kills the tracked watcher
  PID and bumps the generation. A watcher captures the generation at spawn and
  only renames if it still matches on wake AND the name still starts with the
  idle icon, so a missed kill or a kill/flip race can never clobber a fresh
  working icon.
- Accumulation guard is kill-on-spawn, not lingering sleepers: at most one
  live watcher per pane. The watcher unsets `@claude_status_watcher_pid` after
  it fires (generation still matched → it is the current one), so a later
  `retire_watcher` never `kill`s a stale/recycled PID. We do NOT poll.
- Do not switch to tmux `window_activity` for the timer: the TUI redraws
  (spinner, cursor, "esc to interrupt") count as activity and keep resetting
  it. Tying the timer to our explicit idle event is what makes it precise.
- Detach caveats: macOS has no `setsid`, so the watcher is detached with a
  plain `disown` plus `</dev/null >/dev/null 2>&1` (its own fds, not the hook
  pipe). bash 3.2 has no `$BASHPID`, so a subshell cannot learn its own PID;
  that is why cleanup is generation-guarded from the parent-stored `$!`, not
  self-identified. Non-interactive bash does not SIGHUP bg jobs on exit, so
  the watcher survives the hook process exiting.
## Picker (inventory / popup / picker subcommands)

- tmux octal-escapes control characters in `list-*` output: a `\x1f` field
  separator in the format string comes back as the literal text `\037`. Tab
  is the one control char that passes through, and the OSC title parser
  rejects control chars, so a tab in the output is always ours. But tab is
  IFS whitespace in bash (runs collapse, empty fields shift the rest), hence
  the `x` sentinel prefixed to every field and stripped after `read`.
- `pane_current_command` is the kernel's `p_comm` (executable image name):
  symlinks and `exec -a` cannot fake it, and copies of macOS platform
  binaries (e.g. `/bin/sleep`) are killed by code signing. The tests fake an
  agent by copying `jq` (not a platform binary; already a dependency) to a
  file named `opencode`/`claude` and running `jq .` on a tty, which blocks
  forever.
- Popups cannot resize once open: the binding runs `popup`, which computes
  the geometry from the inventory BEFORE `display-popup`. On `R`, if the
  count changed, the picker schedules `tmux run-shell -b "sleep 0.2; ...
  popup"` and exits so the popup reopens at the new size.
- The binding passes `#{client_name}` (run-shell format-expands it) and the
  script forwards it to `display-popup -c` and `switch-client -c`, so the
  popup and the jump land on the client that pressed the key even with
  several attached clients.
- bash 3.2 (macOS): `read -t` takes whole seconds only, so a bare Esc in the
  picker quits after a 1s disambiguation wait (arrow keys are instant).
- Inside `display-popup`, `tput cols` returns the terminfo default (80), not
  the popup's width, even though tmux sets `COLUMNS` and sizes the pty
  correctly (verified live: 46-wide popup -> tput 80, stty/COLUMNS 44).
  Anything width-sensitive must use `stty size` on the popup tty. A scratch
  window smoke test does NOT catch this: tput works fine there.
- The idle time on the name line counts from `@claude_status_since` (stamped
  on every hook state change, cleared by `clear`), NOT from
  `#{window_activity}`: any pane output bumps activity, including Claude's
  spinner and periodic statusline redraws, so activity cannot distinguish an
  idle agent from a working one. Windows never touched by the hooks simply
  show no time.
- The root-table `bind -n C-a` (stealing shell beginning-of-line inside
  tmux) is a deliberate user choice over `prefix C-a`; do not "fix" it.
- Rename register is the `@agent_name` window option, by design no state
  file: names follow the window and die with it (agent sessions die with the
  tmux server anyway).
- Title cleanup strips everything up to the first ASCII alphanumeric. That
  removes `OC | `, Claude's spinner/✳ prefix, AND leading markdown like
  `**`; a word-based strip loses the first word of `**Review ...` titles
  (hit live).
- Windows with a live agent but no status icon (hook not installed there)
  are listed last under `ICON_NONE` (default ▫, padded with an extra space:
  ▫ is 1 column, emoji are 2). Stale `OC | ...` titles on plain shells are
  excluded by the `pane_current_command` check, not the title.

## Design constraints (OpenCode, verified on v1.17)

- Plugins load from `{plugin,plugins}/*.{js,ts}` in every config dir
  (`$XDG_CONFIG_HOME/opencode` respected); the installer prefers an existing
  `plugins/` dir, else creates `plugin/`. Plugins run in-process (Bun), no
  sandbox, full `process.env` (TMUX/TMUX_PANE inherited).
- The `permission.ask` PLUGIN HOOK is vestigial (typed in @opencode-ai/plugin
  but never triggered in v1.17 source); use the `permission.asked` /
  `permission.replied` EVENTS instead. Same story for the
  `experimental.hook` config (`session_completed`/`file_edited`): still in
  the schema, no call sites. Do not build on either.
- `message.updated` RE-FIRES for a user message when its record is finalized
  at turn end, which flips the fresh idle back to working. Dedupe by
  `properties.info.id` (first sighting only). This bug was hit live.
- `session.status` payload shape varies across versions (`status` string vs
  `{type}` object); map only known values (busy/retry/idle) and ignore the
  rest, never default unknown shapes to working.
- Cleanup: use the `dispose` hook AND `process.on("exit")`; in an exit
  handler only synchronous work runs, so use `execFileSync`, not `spawn`
  (async spawn never launched, verified live). Nothing fires on SIGKILL.
- Subagent/child sessions are real sessions (`session.created` with
  `properties.info.parentID`) and emit their own `session.idle`; without
  filtering, a child finishing flips the window green mid-work.
- The TUI sets the terminal title (`OC | <session title>`) on every route
  change; under tmux that renames the window only if `allow-rename` is on
  (off by default). `OPENCODE_DISABLE_TERMINAL_TITLE=1` disables it.

## install.sh

- Idempotency keys on the literal filenames `tmux-agent-status.sh` AND the
  pre-consolidation `claude-tmux-status.sh` inside hook commands and
  tmux.conf lines: every entry referencing either (any path) is stripped
  before fresh entries are added. That makes reinstall the upgrade path and
  migrates old installs (per-target copies in `~/.claude/hooks/` and the
  OpenCode plugin bundle dir are also deleted on install).
- Settings and `~/.tmux.conf` are always written through `realpath`: both
  are commonly stow symlinks, and `mv tmp -> symlink` would silently detach
  them from the dotfiles repo.
- The shared `~/.local/bin` copy and the C-a binding are removed only when
  the LAST target is uninstalled (`claude_installed`/`opencode_installed`
  probes). The interactive binding prompt only appears in the no-argument
  flow; scripted installs must pass `--binding` (this keeps test.sh, which
  passes explicit targets from a tty, prompt-free).

## Testing

- `./test.sh` must run inside tmux (it drives scratch windows on the running
  server and scratch `$HOME` dirs for the installer). Pane ids are
  server-global, so targeting a scratch session's pane from another session
  works.
- Driving a real `opencode` in a scratch tmux pane: same paste gotcha as
  claude (send prompt text and Enter separately); quit with two C-c; use
  `CLAUDE_TMUX_STATUS_DEBUG` to see exactly which states the plugin set and
  when, it is how the message.updated re-fire bug was found.
- Driving a real `claude` in a scratch tmux pane for e2e:
  - Sleep ~3s after `tmux new-session`; zsh init can swallow early
    `send-keys`.
  - Send prompt text and Enter as two `send-keys` calls ~2s apart; sent
    together the TUI treats them as a paste and inserts a newline instead of
    submitting.
  - `claude -p` (print mode) does fire hooks and inherits
    `TMUX`/`TMUX_PANE`.
  - Permissive "auto" permission mode auto-approves nearly everything (even
    `sudo -n true`); use `claude --permission-mode default` to exercise the
    yellow/permission path.
- `CLAUDE_TMUX_STATUS_DEBUG=<file>` traces every hook invocation with state
  and env; set it in the environment Claude Code starts from.
