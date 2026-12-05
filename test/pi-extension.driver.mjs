// Drives plugins/agent-bus-pi/index.ts with a stand-in for Pi's ExtensionAPI,
// so the real extension runs against the real CLI without a model.
//
//   node test/pi-extension.driver.mjs <index.ts> <session-id> <cwd> < steps
//
// Like Pi, the stand-in reports message_end to the extension for a message
// that starts or joins a run (a triggerTurn send, a before_agent_start
// result), and not for a no-turn send while idle.
//
// One step per line:
//   start | before | before-wake | settled | settled-aborted | busy | idle
//   drop-next          the next triggerTurn send never reaches the session
//   race               a prompt starts while the turn-end ask is in flight
//   reload-race        a reload lands while the turn-end ask is in flight
//   wait <ms> | shutdown <reason> | sh <shell command>
// Each step prints what the extension did as JSON lines:
//   {"sent": {...message}, "opts": {...}}   pi.sendMessage
//   {"returned": {...}}                      a before_agent_start result
import { execSync } from "node:child_process"
import { createInterface } from "node:readline"
import { pathToFileURL } from "node:url"

const [file, sessionID, cwd] = process.argv.slice(2)
const handlers = {}
let idle = true
let dropNext = false
let stale = false
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const pi = {
  on: (ev, h) => { handlers[ev] = h; return () => {} },
  sendMessage: (message, opts) => {
    if (stale) throw new Error("This extension ctx is stale after session replacement or reload.")
    console.log(JSON.stringify({ sent: message, opts: opts ?? {} }))
    if (opts?.triggerTurn) {
      idle = false
      if (dropNext) { dropNext = false; idle = true; return }
      void handlers.message_end?.({ type: "message_end", message: { role: "custom", ...message } }, ctx)
    }
  },
}
const ctx = { cwd, sessionManager: { getSessionId: () => sessionID }, isIdle: () => idle }
const ext = await import(pathToFileURL(file).href)
ext.default(pi)

const fire = async (ev, event) => {
  const r = await handlers[ev]?.(event, ctx)
  if (r !== undefined) console.log(JSON.stringify({ returned: r }))
  if (ev === "before_agent_start" && r?.message) await handlers.message_end?.({ type: "message_end", message: { role: "custom", ...r.message } }, ctx)
  return r
}
const before = () => fire("before_agent_start", { type: "before_agent_start", messageType: "user", prompt: "hi" })
for await (const line of createInterface({ input: process.stdin })) {
  const [step, ...rest] = line.trim().split(" ")
  const arg = rest.join(" ")
  switch (step) {
    case "start": stale = false; await fire("session_start", { type: "session_start", reason: arg || "startup" }); break
    case "before": idle = false; await before(); break
    case "before-wake": idle = false; await fire("before_agent_start", { type: "before_agent_start", messageType: "custom", message: { customType: "agent-bus-wake" } }); break
    case "settled": idle = true; await fire("agent_settled", { type: "agent_settled", aborted: false }); break
    case "settled-aborted": idle = true; await fire("agent_settled", { type: "agent_settled", aborted: true }); break
    case "busy": idle = false; break
    case "idle": idle = true; break
    case "drop-next": dropNext = true; break
    case "race": {
      idle = true
      const p = fire("agent_settled", { type: "agent_settled", aborted: false })
      await sleep(Number(arg) || 300); idle = false; await before(); await p; break
    }
    case "reload-race": {
      idle = true
      const p = fire("agent_settled", { type: "agent_settled", aborted: false })
      await sleep(Number(arg) || 300)
      await fire("session_shutdown", { type: "session_shutdown", reason: "reload" }); stale = true
      await p; break
    }
    case "wait": await sleep(Number(arg)); break
    case "shutdown": await fire("session_shutdown", { type: "session_shutdown", reason: arg }); break
    case "sh": execSync(arg, { stdio: ["ignore", "ignore", "inherit"], shell: "/bin/bash" }); break
  }
  console.log(JSON.stringify({ done: step }))
}
process.exit(0)
