// OpenCode plugin: reflect OpenCode's state in the tmux window name with an
// icon prefix (defaults: 🔴 working, 🟡 waiting, 🟢 idle, ⚪ idle a long
// time; configurable via icons.conf), by delegating to the shared
// tmux-agent-status.sh (which also arms the idle->pause watcher, so this
// plugin gets the paused icon for free).
//
// Installed by install.sh, which copies this file into the OpenCode plugin
// directory and the script to ~/.local/bin (the single copy also used by the
// Claude Code hooks and the popup picker binding). No-op outside tmux.
import { spawn, execFileSync } from "node:child_process"

const SCRIPT = `${process.env.HOME}/.local/bin/tmux-agent-status.sh`

export const TmuxStatusPlugin = async () => {
  if (!process.env.TMUX || !process.env.TMUX_PANE) return {}

  // Cache the last state so event storms don't spawn a process per event.
  let last = null
  const setState = (state) => {
    if (state === last) return
    last = state
    try {
      spawn(SCRIPT, [state], { stdio: "ignore" }).on("error", () => {})
    } catch {}
  }
  // Synchronous variant: dispose/exit handlers can't wait on spawn().
  const clear = () => {
    last = null
    try {
      execFileSync(SCRIPT, ["clear"], { stdio: "ignore" })
    } catch {}
  }

  // Subagent sessions publish their own lifecycle events (session.idle fires
  // when a child finishes while the main session is still busy); ignore them.
  // Permission/question events stay unfiltered: a child asking still needs you.
  const children = new Set()
  const isChild = (id) => id != null && children.has(id)

  // message.updated re-fires for a user message when its record is finalized
  // at turn end, which would flip the fresh idle back to working; only the
  // first sighting of a message id counts as "user submitted a prompt".
  const seenUserMessages = new Set()

  process.on("exit", clear)
  setState("idle")

  return {
    event: async ({ event }) => {
      const p = event.properties ?? {}
      switch (event.type) {
        case "session.created":
          if (p.info?.parentID) children.add(p.info.id)
          break
        case "message.updated": {
          const info = p.info ?? {}
          if (info.role === "user" && !isChild(info.sessionID) && !seenUserMessages.has(info.id)) {
            seenUserMessages.add(info.id)
            setState("working")
          }
          break
        }
        case "session.status": {
          // Payload shape varies across versions; ignore anything unknown.
          const t = typeof p.status === "string" ? p.status : p.status?.type
          if (isChild(p.sessionID)) break
          if (t === "idle") setState("idle")
          else if (t === "busy" || t === "retry") setState("working")
          break
        }
        case "permission.asked":
        case "question.asked":
          setState("waiting")
          break
        case "permission.replied":
        case "question.replied":
        case "question.rejected":
          setState("working")
          break
        case "session.idle":
        case "session.error":
          if (!isChild(p.sessionID)) setState("idle")
          break
        case "server.instance.disposed":
          clear()
          break
      }
    },
    "tool.execute.before": async (input) => {
      if (input?.tool === "question") setState("waiting")
    },
    dispose: async () => {
      clear()
    },
  }
}
