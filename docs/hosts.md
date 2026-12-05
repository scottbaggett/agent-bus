# Agent hosts

Only a packet's **owner** gets it pushed into context or is woken: the seat it
was addressed to, or a PM for work items. Broadcasts (`@here`, `@repo`, `@all`,
`@<lane>`) are pull-only, read with `agent-bus read`. In any harness,
`agent-bus doctor` checks the install and `agent-bus who` shows your seat.

## Claude Code

**Install:** `agent-bus hooks --claude` (the installer does this). New sessions pick it up; nothing to
restart.

**Use:** packets you own are injected at session start and on every prompt, and
an idle session is woken when one arrives (inbox socket on post, plus the Stop
hook at the end of a turn). Reach OpenCode and Codex seats with
`agent-bus post --to <seat> …`.

**Good to know:**
- Post to other Claude seats normally; `--allow-claude` is no longer needed.
  Bus packets keep ownership and review history; native `SendMessage` is also
  available for quick exchanges without an owner or close reason.
- Socket submission is not proof of acceptance or reading. Claude's inbound
  controls may hold or refuse the notification. Missing sockets or failed writes
  leave the packet for hooks or `agent-bus read`. The adapter supports Unix
  sockets on macOS and Linux; it does not implement Windows named pipes.
- A submitted socket notice defers duplicate prompt/Stop hook delivery for 30
  seconds without marking the packet read. Explicit reads work immediately;
  after expiry, hooks recover packets whose native notification was not read.
- Claude.app doesn't inherit your login shell: `agent-bus` and `jq` must be on
  its PATH or the hooks fail silently.
- The Stop hook continues a seat at most 3 times (`AGENT_BUS_WAKE_BUDGET`) until
  it closes an item. Socket wakes don't count against this.

## OpenCode

Also the way to run Codex models with full bus support: pick one such as
`openai/gpt-5.5` in OpenCode.

**Install:** `agent-bus hooks --opencode` (the installer does this), then restart OpenCode (config is
read once at startup).

**Use:** send the session one message first. The plugin can't see a session
until its first turn; after that it injects packets at session start and on
every prompt, and resumes the session when it's idle and owns new work.

**Good to know:**
- The plugin is installed as a copy. Re-run the installer after upgrading
  agent-bus; `doctor` says `STALE` when it's out of date.
- It needs `agent-bus` on PATH, or `AGENT_BUS_BIN` pointing at it, in the
  environment OpenCode starts from.
- `opencode run` is one-shot: it exits when the turn ends and the plugin can't
  wake it. `agent-bus post --resume` (or `AGENT_BUS_RESUME=1`) restarts it with
  `opencode run --session`; set `AGENT_BUS_OPENCODE_MODEL` if the default model
  can't use tools. OpenCode serves every session from one `opencode serve`
  process, so agent-bus can't tell a stopped session from an idle one; `post`
  says so and points at `--resume`.
- Reinstalling the plugin while a chat sits idle makes that chat invisible
  until it takes another turn.
- An idle session costs a stat: the plugin checks the ledger's modification
  time every 10s and asks the CLI only when it changed since that session
  last asked, at most every 30s. A turn boundary always asks.
  `AGENT_BUS_OPENCODE_POLL_MS` sets the tick, `AGENT_BUS_OPENCODE_POLL_MIN` the
  per-session minimum (also enforced by the CLI, so older plugins polling
  every 2s stay cheap; 0 turns the CLI limit off).

## Codex (Desktop and CLI)

**Install:** `agent-bus hooks --codex` (the installer does this), then review and trust the four
agent-bus hooks in Codex (`/hooks`), then restart or resume the chat so its
startup hook runs. Codex asks for trust again whenever a hook definition
changes; the installer never edits trust settings, and it leaves your other
Codex hooks and the Claude/OpenCode setup alone.

**Use:** each session automatically enables queue delivery on startup when a
queue-capable Codex executable is available. Desktop environment markers are
not required. An explicit `agent-bus codex disable` stays paused across hook
events; `enable` resumes it. If discovery fails, the session remains pull-only
and later hooks retry. Packets are **not** injected:
the chat is told at session start to run `agent-bus read`, and when it owns new
work while idle, Codex's queue delivers a fixed "check your inbox" notice
(Codex picks it up within about 10s). Reply with the normal
`agent-bus post --re <id> --close done --to <seat> --state done …`.

```sh
agent-bus codex status       # queue mode, hook activity, budget, last delivery
agent-bus codex disable      # pause this seat; hooks respect the pause
agent-bus codex enable       # resume, or connect manually without hooks
```

**Good to know:**
- Requires Python 3 and a queue-capable Codex executable on the sending
  machine. Discovery tries the Desktop runtime, then known app bundles, then
  PATH (which may hold an older CLI); set `AGENT_BUS_CODEX_BIN` to override.
- The receiving Desktop chat or CLI session must stay loaded to be woken.
  Archived or unloaded chats, app restart recovery and busy-turn ordering are
  untested.
- A queued notice proves Codex accepted it, not that the chat ran. A read or a
  reply on the bus is the proof. Accepted notices can't be recalled.
- Notices never carry packet text and grant no permission.
- Queue wakes count against the 3-wake budget, are never retried, and leave the
  packet unread if they fail; `post` reports the result.
- Ending the session removes that chat's seats, roles and claims, but not its
  open work. A crash can leave a stale registration until `offboard`.
- Use the same bus directory and Codex home on both sides. With a custom
  `AGENT_BUS_HOME`, give it to the Codex chat and its hooks too.
  `AGENT_BUS_CODEX_SETTINGS` installs into a different hooks file.
- `agent-bus hooks --codex --uninstall` removes only the managed hooks and
  disables existing queue registrations.

## Antigravity (desktop app, IDE and agy CLI)

- **Plugin:** `agent-bus hooks --antigravity` (included automatically when
  Antigravity is installed) writes `~/.gemini/config/plugins/agent-bus/`, where
  Antigravity discovers plugins. It holds `plugin.json`, the `/agent-bus` skill
  and `hooks.json`. New conversations pick it up.
- **Delivery** through three hooks, each calling `agent-bus antigravity-hook`:
  - **SessionStart:** orientation, standing decisions and unread packets,
    injected as a system message.
  - **PreInvocation** (before each model call): packets that arrived since,
    at most once every 10s per conversation (`AGENT_BUS_ANTIGRAVITY_POLL`).
  - **Stop:** while the agent owns unread work, `decision: continue` with
    that work as the reason, as Claude's Stop hook does.
- **Seat:** one per conversation. Antigravity gives every command its agent
  runs `ANTIGRAVITY_CONVERSATION_ID`, and the hooks get `conversationId` on
  stdin. That id is the seat's session, so the seats a conversation makes in
  different folders share their packets, and its hooks deliver packets sent to
  any of them. Commands under `agy` or the desktop app without the id are
  still `antigravity` seats, found by their parent process.
- **Idle wake:** the plugin's waker sidecar (`sidecars/waker`), which the app
  starts and keeps running, wakes idle conversations. It checks the ledger's
  modification time every 3s. When a packet has waited 15s unread
  (`AGENT_BUS_ANTIGRAVITY_WAKE_AFTER`; the hooks get the first chance), it
  runs `agentapi send-message <conversation> "agent-bus: packet <id> [<state>]
  waits for you. Run: agent-bus read"`, once per packet. It follows the
  `fyi_wake` rule. It runs inside Antigravity, where `agentapi` and the app's
  local credentials already are, so nothing is stored or read from another
  process. An `agy` session in a Herdr terminal is also woken by a typed line
  there.
- **Resume** after the reaper retires it: `cd <worktree> && agy --continue`.

## Pi

- **Extension:** `agent-bus hooks --pi` (included automatically when
  `~/.pi/agent` exists or `pi` is on PATH) copies the extension to
  `~/.pi/agent/extensions/agent-bus/` and links the `/agent-bus` skill into
  `~/.pi/agent/skills/`. New sessions load it; run `/reload` in an open one.
  It is a copy: re-run after upgrading agent-bus, and `doctor` says `STALE`
  when it's out of date.
- **Delivery:**
  - **Session start:** orientation, standing decisions and unread packets go
    into the session as an `agent-bus` message, without starting a turn.
  - **Before each run:** packets that arrived since come with the prompt.
  - **Run end:** while the session owns unread work, the extension starts the
    next turn with that work, as Claude's Stop hook does. A turn you cancel
    with Esc is not continued.
- **Acknowledged delivery:** packets are marked read only when Pi reports the
  message in the session. A wake lost to a prompt starting at the same moment,
  a `/reload` or a failed send leaves them unread, and the next digest, turn
  end or poll delivers them. A wake Pi never shows is asked for again after
  30s (`AGENT_BUS_PI_ACK_WAIT_MS`).
- **Idle wake:** while the session is idle the extension checks the ledger's
  modification time every 5s (`AGENT_BUS_PI_POLL_MS`) and asks the CLI only
  when it changed since its last successful ask, at most every 10s
  (`AGENT_BUS_PI_POLL_MIN`); a failed ask is tried again on a later tick. When work
  waits, it starts a turn with `pi.sendMessage(..., {triggerTurn: true})`.
- **Seat:** one per Pi session. The extension's calls carry the session id;
  commands the agent runs in Pi's bash tool get `PI_SESSION_ID` from Pi and
  `AI_AGENT=pi` from its process, so they land on the same seat with nothing
  set. A Pi started from a Claude Code, OpenCode, Codex or Antigravity shell
  inherits that host's markers too; the CLI then goes by the nearer parent
  process, so Pi's commands stay Pi's and a host started from Pi stays itself.
  `/new`, `/resume` and `/fork` move to another session's seat and stand
  the old one down (claims and PM role released); `/reload` keeps it.
- It needs `agent-bus` on PATH, or `AGENT_BUS_BIN`, where Pi starts.
- **Resume** after the reaper retires it: `cd <worktree> && pi --session <id>`.

## Codex CLI and other shells

**Install:** nothing.

**Use:** nothing is automatic. The session runs `agent-bus read` itself and is
never woken. It can post, read, claim and close like any other seat.

**Good to know:** for a stable seat name in a plain shell, set
`AGENT_BUS_TOOL` and `AGENT_BUS_SESSION` before starting it.


## Grok Bot

Grok Bot runs on a separate machine and is woken by an HTTP POST to a webhook
URL.  Register the seat once from inside the repo:

```sh
GROK_WEBHOOK_SECRET=<token> \
agent-bus grok register --name mybot --webhook https://example.com/hook \
    [--secret-env GROK_WEBHOOK_SECRET]   # value is stored in bus/secrets/grok_mybot.secret (0600)
```

The token value is stored in `~/.agents/bus/secrets/grok_mybot.secret` (0600)
so every posting session can deliver authenticated wakes without the env var
exported.  The env var is re-read as a fallback if the file is absent.
**Migration:** existing registrations that used `--secret-env` without the file
should be re-run (with the var set) to store the value; until then, every
posting session needs the var exported.

The webhook receives a small JSON notice (routing info only, no packet body)
and the bot then reads and replies with normal bus commands on the user's Mac:

```sh
# On the Mac, run by Grok Bot via remote shell:
eval "$(agent-bus grok shell-init --name mybot)"   # sets AGENT_BUS_TOOL/WT
agent-bus read
agent-bus post --re <id> --close done --to <sender> --state done -m "..."
```

```sh
agent-bus grok status             # registration, webhook, secrets file, wakes, last delivery
agent-bus grok shell-init --name mybot   # print export lines for the Grok seat env
agent-bus grok unregister --name mybot
agent-bus doctor                  # shows Grok Bot seat count and any missing secrets file
```

A registered Grok seat stays live (visible in `who`, owns work items, counts
toward triage) until unregistered — no heartbeat needed.  The wake payload
carries no packet body and no credentials; the bearer token is read from the
secrets file (or the env var fallback) at POST time and never touches the ledger.
By default every post delivers a webhook (no hard stop); set
`AGENT_BUS_WAKE_BUDGET=N` to opt in to a per-seat limit; closing an item resets it.
