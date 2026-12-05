// agent-bus extension for Pi: packets for this session at its start and
// before each run, a continuation when a run ends with work waiting, and a
// wake for an idle session when a packet arrives.
//
// Design rule, as in the OpenCode plugin: no bus logic here. The agent-bus CLI
// decides what is unread, what wakes a seat and how often; this file only
// moves its output into Pi. Every failure is swallowed: the extension must
// never break or delay a Pi turn.
//
// The bindings:
//   digest at session start     session_start      -> pi.sendMessage (no turn)
//   digest before a run         before_agent_start -> returned message
//   continuation at turn end    agent_settled      -> stop-hook -> sendMessage(triggerTurn)
//   idle wake                   ledger poll        -> stop-hook -> sendMessage(triggerTurn)
//   stand down                  session_shutdown   -> offboard (not on reload)
//
// Identity: every CLI call here carries AGENT_BUS_TOOL=pi and the Pi session
// id. Commands the agent runs in its bash tool need nothing from us: Pi sets
// AI_AGENT=pi in its process and PI_SESSION_ID in the tool's environment, and
// the CLI reads both, so hooks and shell land on one seat.
//
// Imports are type-only: the installer copies this one file into
// ~/.pi/agent/extensions/agent-bus/, and node: built-ins are all it loads.

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"
import { execFile } from "node:child_process"
import { statSync } from "node:fs"

const BIN = process.env.AGENT_BUS_BIN || "agent-bus"
const num = (v: string | undefined, def: number, min: number) => {
  const n = Number(v ?? def)
  return Number.isFinite(n) && n >= min ? n : def
}
// digest runs before the user's own run starts; a wedged bus must not hold it.
const RUN_TIMEOUT_MS = num(process.env.AGENT_BUS_PI_TIMEOUT_MS, 5000, 500)
// A poll tick is a stat of the ledger, not a CLI run: the CLI runs only when the
// ledger changed since this session last asked, and at most once per POLL_MIN.
const POLL_MS = num(process.env.AGENT_BUS_PI_POLL_MS, 5000, 250)
const POLL_MIN_MS = num(process.env.AGENT_BUS_PI_POLL_MIN, 10, 0) * 1000
const LEDGER = `${process.env.AGENT_BUS_HOME || `${process.env.HOME}/.agents/bus`}/ledger.jsonl`

function ledgerChangedAt(): number {
  try {
    return statSync(LEDGER).mtimeMs
  } catch {
    return Number.MAX_SAFE_INTEGER // unknown: ask
  }
}

function run(cwd: string, sessionID: string, args: string[], extra: Record<string, string> = {}): Promise<string> {
  return new Promise((resolve) => {
    try {
      execFile(
        BIN,
        args,
        {
          cwd,
          timeout: RUN_TIMEOUT_MS,
          env: {
            ...process.env,
            // VIA=hook is what lets `agent-bus doctor` see lifecycle delivery firing.
            AGENT_BUS_VIA: "hook",
            AGENT_BUS_TOOL: "pi",
            AGENT_BUS_SESSION: sessionID,
            AGENT_BUS_PID: String(process.pid),
            ...extra,
          },
        },
        (err, stdout) => resolve(err ? "" : String(stdout).trim()),
      ).stdin?.end()
    } catch {
      resolve("")
    }
  })
}

export default function agentBus(pi: ExtensionAPI) {
  let ctx: ExtensionContext | undefined
  let sessionID = ""
  let cwd = process.cwd()
  let idle = true
  let asking = false
  let checkedAt = 0
  let timer: ReturnType<typeof setInterval> | undefined

  const call = (args: string[], extra?: Record<string, string>) =>
    sessionID ? run(cwd, sessionID, args, extra) : Promise.resolve("")

  /**
   * Ask stop-hook whether this session should go on, and start the run if so.
   * stop-hook spends a wake and marks the items read before Pi has the text;
   * if sendMessage throws, it is tried once more. Items that still miss stay
   * open and show under this seat in `agent-bus triage`.
   */
  async function wake(poll: boolean) {
    if (!idle || asking || !sessionID) return
    if (poll) {
      if (ctx && !ctx.isIdle()) return
      const now = Date.now()
      if (checkedAt && ledgerChangedAt() <= checkedAt) return
      if (now - checkedAt < POLL_MIN_MS) return
    }
    checkedAt = Date.now()
    asking = true
    try {
      const out = await call(["stop-hook"])
      if (!out) return
      let verdict: { decision?: string; reason?: string }
      try {
        verdict = JSON.parse(out)
      } catch {
        return
      }
      if (verdict.decision !== "block" || !verdict.reason) return
      if (poll && ctx && !ctx.isIdle()) return // a run started while we asked
      const msg = { customType: "agent-bus-wake", content: verdict.reason, display: true }
      idle = false
      try {
        pi.sendMessage(msg, { triggerTurn: true })
      } catch {
        try {
          pi.sendMessage(msg, { triggerTurn: true })
        } catch {
          // Budget already spent; the items stay open for triage.
        }
      }
    } finally {
      asking = false
    }
  }

  pi.on("session_start", async (_event, c) => {
    try {
      ctx = c
      sessionID = c.sessionManager.getSessionId() || ""
      cwd = c.cwd || cwd
      idle = true
      checkedAt = Date.now()
      // A new seat starts idle. The digest goes into the session without
      // starting a run; the model reads it with the next prompt.
      const digest = await call(["digest"], { AGENT_BUS_ACTIVITY: "idle" })
      if (digest) pi.sendMessage({ customType: "agent-bus", content: digest, display: true })
      if (!timer) {
        timer = setInterval(() => void wake(true).catch(() => {}), POLL_MS)
        ;(timer as { unref?: () => void }).unref?.()
      }
    } catch {
      // Never break session start.
    }
  })

  pi.on("before_agent_start", async (event, c) => {
    try {
      ctx = c
      idle = false
      // A run our own wake started already carries what stop-hook delivered.
      if (event.messageType === "custom" && event.message.customType.startsWith("agent-bus")) return
      const digest = await call(["digest"], { AGENT_BUS_ACTIVITY: "working" })
      if (digest) return { message: { customType: "agent-bus", content: digest, display: true } }
    } catch {
      // Never block a run.
    }
  })

  pi.on("agent_settled", async (event, c) => {
    try {
      ctx = c
      idle = true
      // Esc means the person is at the keyboard: leave the turn to them. The
      // poll still wakes the session for anything that arrives later.
      if (event.aborted) {
        checkedAt = Date.now()
        return
      }
      await wake(false)
    } catch {
      // Never break the end of a run.
    }
  })

  pi.on("session_shutdown", async (event) => {
    try {
      if (timer) clearInterval(timer)
      timer = undefined
      // A reload keeps the same session; quitting or switching to another
      // session stands this one's seat down (claims, PM role).
      if (event.reason !== "reload") await call(["offboard"])
    } catch {
      // Never block shutdown.
    }
  })
}
