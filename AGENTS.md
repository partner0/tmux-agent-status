# AGENTS.md

Claude Code hook that sets a colored circle prefix (🔴 working, 🟡 waiting,
🟢 idle) on the tmux window name. Human-facing docs live in README.md; this
file records the gotchas you cannot infer from the code.

## Design constraints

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

## install.sh

- Idempotency keys on the literal filename `claude-tmux-status.sh` inside
  hook commands: every entry referencing it (any path) is stripped before
  fresh entries are added. That makes reinstall the upgrade path and migrates
  installs that used to point at a repo checkout.
- Settings are always written through `realpath`: `~/.claude/settings.json`
  is commonly a stow symlink, and `mv tmp -> symlink` would silently detach
  it from the dotfiles repo. Same reason the copied script may physically
  land inside `~/.dotfiles` when `~/.claude/hooks/` is a folded stow dir.

## Testing

- `./test.sh` must run inside tmux (it drives scratch windows on the running
  server and scratch `$HOME` dirs for the installer). Pane ids are
  server-global, so targeting a scratch session's pane from another session
  works.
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
