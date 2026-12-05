// Drives plugins/agent-bus-pi/index.ts with a stand-in for Pi's ExtensionAPI,
// so the real extension runs against the real CLI without a model.
//
//   node test/pi-extension.driver.mjs <index.ts> <session-id> <cwd> < steps
//
// One step per line:
//   start | before | before-wake | settled | settled-aborted | busy | idle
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
const pi = {
  on: (ev, h) => { handlers[ev] = h; return () => {} },
  sendMessage: (message, opts) => {
    console.log(JSON.stringify({ sent: message, opts: opts ?? {} }))
    if (opts?.triggerTurn) idle = false
  },
}
const ctx = { cwd, sessionManager: { getSessionId: () => sessionID }, isIdle: () => idle }
const ext = await import(pathToFileURL(file).href)
ext.default(pi)

const fire = async (ev, event) => {
  const r = await handlers[ev]?.(event, ctx)
  if (r !== undefined) console.log(JSON.stringify({ returned: r }))
}
for await (const line of createInterface({ input: process.stdin })) {
  const [step, ...rest] = line.trim().split(" ")
  const arg = rest.join(" ")
  switch (step) {
    case "start": await fire("session_start", { type: "session_start", reason: arg || "startup" }); break
    case "before": idle = false; await fire("before_agent_start", { type: "before_agent_start", messageType: "user", prompt: "hi" }); break
    case "before-wake": idle = false; await fire("before_agent_start", { type: "before_agent_start", messageType: "custom", message: { customType: "agent-bus-wake" } }); break
    case "settled": idle = true; await fire("agent_settled", { type: "agent_settled", aborted: false }); break
    case "settled-aborted": idle = true; await fire("agent_settled", { type: "agent_settled", aborted: true }); break
    case "busy": idle = false; break
    case "idle": idle = true; break
    case "wait": await new Promise((r) => setTimeout(r, Number(arg))); break
    case "shutdown": await fire("session_shutdown", { type: "session_shutdown", reason: arg }); break
    case "sh": execSync(arg, { stdio: ["ignore", "ignore", "inherit"], shell: "/bin/bash" }); break
  }
  console.log(JSON.stringify({ done: step }))
}
process.exit(0)
