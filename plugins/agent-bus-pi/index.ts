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
//   delivery confirmed          message_end        -> agent-bus ack <ids>
//   stand down                  session_shutdown   -> offboard (not on reload)
//
// Delivery is acknowledged, not assumed. Every CLI call runs with
// AGENT_BUS_DEFER_ACK: digest and stop-hook report the ids they showed instead
// of marking them read, and the ids ride in the message's details. They are
// acked when Pi reports the message in the session (message_end), or, for the
// no-turn digest at start, once Pi has appended it. A message lost to a prompt
// race, a reload or a stale runtime is never acked, so its packets stay unread
// and the next digest, turn end or poll delivers them.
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
import { readFileSync, statSync, unlinkSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

const BIN = process.env.AGENT_BUS_BIN || "agent-bus"
const num = (v: string | undefined, def: number, min: number) => {
  const n = Number(v ?? def)
  return Number.isFinite(n) && n >= min ? n : def
}
// digest runs before the user's own run starts; a wedged bus must not hold it.
const RUN_TIMEOUT_MS = num(process.env.AGENT_BUS_PI_TIMEOUT_MS, 5000, 500)
// A poll tick is a stat of the ledger, not a CLI run: the CLI runs only when the
// ledger changed since this session last asked successfully, and at most once
// per POLL_MIN.
const POLL_MS = num(process.env.AGENT_BUS_PI_POLL_MS, 5000, 250)
const POLL_MIN_MS = num(process.env.AGENT_BUS_PI_POLL_MIN, 10, 0) * 1000
// A wake Pi never reported in the session is asked for again after this long.
const ACK_WAIT_MS = num(process.env.AGENT_BUS_PI_ACK_WAIT_MS, 30000, 0)
const LEDGER = `${process.env.AGENT_BUS_HOME || `${process.env.HOME}/.agents/bus`}/ledger.jsonl`

function ledgerChangedAt(): number {
  try {
    return statSync(LEDGER).mtimeMs
  } catch {
    return Number.MAX_SAFE_INTEGER // unknown: ask
  }
}

type Result = { ok: boolean; out: string; ids: string[] }
let seq = 0

function run(cwd: string, sessionID: string, args: string[], extra: Record<string, string> = {}): Promise<Result> {
  const ackFile = join(tmpdir(), `agent-bus-pi-${process.pid}-${++seq}.json`)
  const take = () => {
    try {
      const ids = JSON.parse(readFileSync(ackFile, "utf8"))
      unlinkSync(ackFile)
      return Array.isArray(ids) ? ids.filter((i) => typeof i === "string") : []
    } catch {
      return []
    }
  }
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
            AGENT_BUS_DEFER_ACK: ackFile,
            ...extra,
          },
        },
        (err, stdout) => {
          const ids = take()
          resolve(err ? { ok: false, out: "", ids: [] } : { ok: true, out: String(stdout).trim(), ids })
        },
      ).stdin?.end()
    } catch {
      take()
      resolve({ ok: false, out: "", ids: [] })
    }
  })
}

export default function agentBus(pi: ExtensionAPI) {
  let ctx: ExtensionContext | undefined
  let sessionID = ""
  let cwd = process.cwd()
  let idle = true
  let closed = false
  let asking = false
  let askedAt = 0 // throttle: when the CLI was last asked
  let handled = 0 // the ledger state the last successful ask covered
  let pendingAt = 0 // a wake sent and not yet seen in the session
  let timer: ReturnType<typeof setInterval> | undefined

  const call = (args: string[], extra?: Record<string, string>) =>
    sessionID ? run(cwd, sessionID, args, extra) : Promise.resolve<Result>({ ok: false, out: "", ids: [] })
  const ack = (ids: string[]) => (ids.length ? call(["ack", ...ids]) : Promise.resolve(undefined))
  const isIdle = () => idle && (!ctx || ctx.isIdle())

  /**
   * Ask stop-hook whether this session should go on, and start the run if so.
   * Nothing is marked read until Pi reports the message (see message_end), so
   * every early return below leaves the packets for the next attempt.
   */
  async function wake(poll: boolean) {
    if (closed || asking || !sessionID) return
    const now = Date.now()
    if (pendingAt) {
      if (now - pendingAt < ACK_WAIT_MS) return
      // The last wake never reached the session, so no run started and no
      // agent_settled will come: if Pi is idle, ask again.
      if (ctx && !ctx.isIdle()) return
      pendingAt = 0
      handled = 0
      idle = true
    }
    if (!isIdle()) return
    const ledgerAt = ledgerChangedAt()
    if (poll) {
      if (handled && ledgerAt <= handled) return
      if (now - askedAt < POLL_MIN_MS) return
    }
    askedAt = now
    asking = true
    try {
      const r = await call(["stop-hook"])
      if (!r.ok) return // a failed or timed-out ask is retried on the next tick
      let verdict: { decision?: string; reason?: string }
      try {
        verdict = JSON.parse(r.out)
      } catch {
        return
      }
      if (verdict.decision !== "block" || !verdict.reason) {
        handled = ledgerAt
        return
      }
      // A prompt that started while we asked reads the same unread packets in
      // its own digest; a reload or quit leaves them for the next runtime.
      if (closed || !isIdle()) return
      idle = false
      pendingAt = Date.now()
      handled = ledgerAt
      pi.sendMessage(
        { customType: "agent-bus-wake", content: verdict.reason, display: true, details: { ids: r.ids } },
        { triggerTurn: true },
      )
    } catch {
      // Stale runtime or a send that threw: nothing acked, retried later.
      pendingAt = 0
      handled = 0
      idle = true
    } finally {
      asking = false
    }
  }

  pi.on("session_start", async (_event, c) => {
    try {
      ctx = c
      closed = false
      sessionID = c.sessionManager.getSessionId() || ""
      cwd = c.cwd || cwd
      idle = true
      // A new seat starts idle. The digest goes into the session without
      // starting a run; the model reads it with the next prompt.
      const d = await call(["digest"], { AGENT_BUS_ACTIVITY: "idle" })
      if (d.out && !closed) {
        pi.sendMessage({ customType: "agent-bus", content: d.out, display: true, details: { ids: d.ids } })
        // Appended at once when Pi is idle, and Pi reports no message_end for
        // it, so it is acked here. Mid-run it is deferred to the turn's end.
        if (c.isIdle()) await ack(d.ids)
      }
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
      const d = await call(["digest"], { AGENT_BUS_ACTIVITY: "working" })
      if (d.out) return { message: { customType: "agent-bus", content: d.out, display: true, details: { ids: d.ids } } }
    } catch {
      // Never block a run.
    }
  })

  // Pi reports each message as it enters the session: that is delivery.
  pi.on("message_end", async (event) => {
    try {
      const m = event.message as { role?: string; customType?: string; details?: { ids?: unknown } }
      if (m.role !== "custom" || !m.customType?.startsWith("agent-bus")) return
      const ids = Array.isArray(m.details?.ids) ? (m.details.ids as unknown[]).filter((i): i is string => typeof i === "string") : []
      if (m.customType === "agent-bus-wake") pendingAt = 0
      await ack(ids)
    } catch {
      // Unacked packets are delivered again; never break the message.
    }
  })

  pi.on("agent_settled", async (event, c) => {
    try {
      ctx = c
      idle = true
      // Esc means the person is at the keyboard: leave the turn to them. The
      // poll still wakes the session for anything that arrives later.
      if (event.aborted) {
        askedAt = Date.now()
        return
      }
      await wake(false)
    } catch {
      // Never break the end of a run.
    }
  })

  pi.on("session_shutdown", async (event) => {
    try {
      closed = true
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
