# Manual test plan

`./test/agent-bus.test.sh` runs the CLI with a pinned identity. It cannot show
that a host fires its hooks, that hook output reaches the model, or that an idle
session wakes. Every delivery bug this project has shipped lived in that gap,
and none of them errored. Run this plan on each surface before a release and
after any host upgrade that touches hooks, plugins or sessions.

Both tests need two seats: the **target** under test and a **sender** in
another window. The sender cannot be the target: a seat never receives its own
posts.

Start with the headless run: `./test/e2e.sh` drives real `claude -p`,
`opencode run` and `codex exec` sessions on a throwaway bus. It covers the
digest and handoff loop, reply-and-close, `ask`, and `post --resume`. It needs
the version under test installed (`brew upgrade agent-bus` or
`./install.sh --from .`). What it can't reach is below: the desktop apps and
idle wakes.

## Before

```sh
./test/agent-bus.test.sh   # green first
agent-bus doctor           # both hosts "ok", target listed with "hooks firing"
```

Restart any host whose config the installer rewrote.

## T1 — digest reaches the model

From the sender:

```sh
agent-bus post --to <target-seat> -m "reply with this nonce and nothing else: <nonce>"
```

Then type any prompt into the target.

**Pass:** the target's reply carries the nonce. It can only know the nonce from
the injected digest. **Fail:** no nonce. First check the post reached the right
seat: `agent-bus log` on the sender, against `agent-bus who`.

## T2 — idle wake

Leave the target idle, with no turn running. From the sender:

```sh
agent-bus post --to <target-seat> --state question \
  -m "reply on the bus with this nonce and nothing else: <nonce>"
```

Touch nothing in the target. On the sender, `agent-bus read --peek` until a
reply arrives.

**Pass:** a reply carrying the nonce, and nobody typed in the target.

A model cannot report this reliably: a resume arrives as an ordinary turn, so
an agent asked "were you woken?" may say no in good faith. Only the nonce
counts.

Which path delivered it:

- **Claude:** `post` reports submission to the Claude inbox; only a read/reply proves pickup.
  If it doesn't, the target recorded no socket (`agent-bus doctor` says
  "wakeable by socket" when it has one).
- **OpenCode:** the target's `agent-bus whoami` shows `wake 1/3`; the plugin
  resumed the session from `stop-hook`.

## Surfaces

| Surface | Wake | Gotcha |
|---|---|---|
| `claude` CLI | inbox socket, Stop hook | Reference surface; a failure here is the install, not the host. |
| Claude.app | inbox socket, Stop hook | Does not inherit a login shell: check `agent-bus` and `jq` are on the app's PATH. |
| `opencode` TUI | plugin resume | The plugin cannot list sessions that already exist, so a chat idle when the plugin loads is invisible until it takes one more turn. Send one message first, and don't reinstall mid-test. |
| `opencode run` | none | Headless one-shot. T1 only. |

## After

The wake budget is three per seat and resets only when the seat closes
something. Close the test items, or a third run goes quiet for that reason
alone:

```sh
agent-bus resolve <id> --reason done
agent-bus release --all
```

## T5 — v0.3.2+ in the desktop apps

Each row is one action from a sender seat and what the target must show.

| Check | Do | Pass |
|---|---|---|
| Delivery line, idle Claude | `agent-bus post --to <idle Claude.app seat> -m "nonce <n>"` | post reports inbox submission; separately verify the session wakes and answers with the nonce |
| Claude to Claude | from one Claude seat, post to another with no `--allow-claude` | packet is recorded, recipient reads it, and a reply references its ID |
| Claude socket/hook deduplication | post to a Claude seat, then run its digest and Stop hook before the 30-second notice window expires | neither hook includes that packet ID; `read --peek` still retrieves it without setting read state |
| Claude unread notice fallback | leave a submitted packet unread for more than 30 seconds, then trigger a prompt/Stop hook | the hook delivers the packet and records read state; repeat from a sibling worktree of the same session |
| Claude inbound hold/refuse | in a disposable Claude session, set `crossSessionInbound` to `hold`, then `refuse`, and post a fresh nonce for each | submission alone never claims acceptance/read; verify native holding/refusal separately, and packet retention on the bus |
| Codex automatic registration without Desktop markers | start a fresh CLI on the branch with its four lifecycle hooks, unset `CODEX_INTERNAL_ORIGINATOR_OVERRIDE`, `CODEX_APP_RUNTIME_CLI_PATH` and `AGENT_BUS_CODEX_BIN`; do not run `codex enable` | status is `queue_ready`; after its initial turn finishes, a nonce packet wakes the session, is read, and gets a reply referencing the packet ID |
| One Codex notice | post three fyi packets to an idle Codex Desktop chat seat | post prints `queued` once, then `already has an unread notice` twice; the chat gets one notice and reads all three |
| OpenCode app idle | `agent-bus post --to <idle opencode TUI seat> --state question -m "nonce <n>"` | post prints `its plugin picks this up`; the TUI resumes and replies |
| One inbox, two folders | in one Claude session, run `agent-bus who` from the main checkout and from a worktree; post to the main-checkout seat | `agent-bus read` from the worktree shows it |
| Send as the user | in your own terminal: `agent-bus send --to <seat> -m "nonce <n>"`, answer `y` | the target's digest labels it "from your user"; from an agent's shell, `send` is refused |
| First run, new repo | in a repo with no `.agent-bus.json` and no posts, type `/agent-bus` in an agent | a short plain-words intro naming the other agents and one thing to try; no setup questions, no jargon |
| First handoff tip | then ask it to hand something to another agent | it tells you once who checks the finished work and that `agent-bus init` changes it; a second handoff says nothing |
| Quieter digest | claim a file from one seat; prompt another seat that hasn't touched it | the digest doesn't list the claim; `agent-bus read` counts it |
| Link two Macs | Remote Login on both; on one: `agent-bus peer add <other>.local` | one password prompt at most, then `linked: a <-> b`; `doctor` lists the peer as ok on both |
| Peer key is sync-only | `ssh -i ~/.agents/bus/peer_key -o IdentitiesOnly=yes <other>.local whoami` | `peer serve: refused` |
| Handoff across Macs | open an agent on the other Mac; here, `agent-bus who` and post to it | post reports remote inbox submission (or plugin delivery); it answers, and the reply arrives here |
| Asleep Mac catches up | sleep the other Mac, post to it, wake it, open an agent | the packet is in its digest within a minute |

## Record

A surface that was not run is not a pass.

### v0.3.2 headless (`test/e2e.sh`) — 2026-11-05

claude 2.1.317 · opencode 2.2.5 · codex-cli 0.159.0. 12 of 12 passed: handoff picked up from the
digest, `reply` closes it (Claude, OpenCode, Codex); delivery lines for a seat
not yet running and an exited OpenCode session; `post --resume` restarted the
OpenCode session and `ask` got its answer. Found and fixed on the way: the
team-rules nudge stalled a headless OpenCode worker; OpenCode's recorded pid
was the shared `opencode serve` process, so a stopped session looked alive;
a packet read from one folder showed as unread in the session's other folder.
OpenCode needs a tool-capable model (`E2E_OPENCODE_MODEL`, default
`openai/gpt-6.1-sol`). T5 (desktop apps) not yet run.

### v2 — not yet run

| Surface | T1 | T2 | Notes |
|---|---|---|---|
| `claude` CLI | | | |
| Claude.app | | | |
| `opencode` TUI | | | |

### v0.2.0 — 2026-09-19 (v1 CLI)

claude 2.1.278 · opencode 2.0.8. Claude.app T2 passed in 3s (socket);
`opencode` TUI T2 passed in 4s (`session.synthetic({resume:true})`).

## T6 — Pi

The suite runs the extension against the real CLI with a stand-in Pi. This
checks what it can't: Pi loads the extension, the messages reach the model,
and session switches keep one seat per session.

1. `agent-bus hooks --pi`, start `pi` in a worktree. `agent-bus doctor`:
   `pi ok (extension)`; the target listed with `hooks firing`.
2. **Startup:** an `agent-bus` message shows in the transcript before the
   first prompt.
3. **Prompt:** from the sender, `post --to <pi seat> --state question`, then
   prompt Pi "what's waiting for you?". It answers from the packet.
4. **Idle wake:** leave Pi idle, post a `handoff`. Within ~15s an
   `agent-bus-wake` message starts a turn on its own.
5. **Shell seat:** in Pi, `agent-bus whoami` names the same seat as `doctor`.
6. **`/reload`:** the seat and its claims stay; an idle wake still works.
7. **`/new`, `/resume`, `/fork`:** each lands on the new session's seat; the
   old seat's claims are released.
8. **Exit** (Ctrl-D): the seat's claims and PM role are released.
9. **Two Pi sessions in one worktree:** two seats; a post to each reaches only
   that one.

### Pi 1.8.0 — 2026-12-05

Real Pi on gpt-6.1-sol, throwaway bus, checkout extension only. RPC mode:
startup digest, prompt digest (model quoted the packet), shell seat, idle wake
in 14s with a bus reply, `/new`, `/resume`, `/fork`, two sessions in one
worktree, exit: all passed. Interactive TUI: `/reload` kept the seat and its
claim, an idle wake 12s later replied and closed as the Pi seat, Ctrl-D
released the claim. Found and fixed: a Pi started from a Claude shell ran its
commands as a Claude seat.

## T3 — Claude to idle Codex Desktop and back

1. Run both automated suites. From a dedicated Codex Desktop chat, explicitly
   authorize one test challenge and bus reply. Run `agent-bus codex enable` and
   `agent-bus read` in that chat's directory, then let the turn finish.
2. Record native Desktop status **idle**. Generate a fresh nonce only afterward.
3. In the actual Claude session, post a `question` to the exact Codex seat with
   the nonce and two integers. Capture the ledger ID and queue delivery row.
4. Do not send any native follow-up, start a listener, or run a periodic model
   task in Codex. Its queue notice must contain no challenge data.
5. Codex must read the packet and post a `done` reply, addressed to the Claude
   sender, with `--re <id> --close done`, the nonce, sum, and retained chat context.
6. Verify the real Codex transcript and ledger sender/session. Verify the actual
   Claude session receives the matching bus reply. Record those as separate
   gates: ledger reply, Claude socket delivery, and Claude model receipt.
7. Disable the Codex test registration, close remaining test work, and archive
   the test chat. No custom service or polling process should remain.

The installed executable may differ from `codex` on PATH. Record its version.
Do not label an unrun OpenCode live test as a pass; preserve and run its automated
routing/Stop-hook coverage and note whether a live session was separately tested.

### Codex queue integration — 2026-10-24

T3 passed with real Claude Desktop and an existing idle Codex Desktop chat.
Codex `0.164.0-alpha.11.1` accepted one fixed inbox notice, started a turn about
8 seconds after the Claude post, and committed a correct bus reply at about
15 seconds. Claude read and verified it, then committed a receipt at about
23 seconds. The original question was closed. The queue text contained no
challenge data; the agent fetched it through `agent-bus read`. No bus polling
loop, recurring model task, or native follow-up delivered the challenge.

Both automated suites passed (110 existing checks, 10 Codex cases). The
OpenCode plugin and installer are unchanged; a fresh live OpenCode session was
not exercised in this run. Unloaded/archived chats, restart recovery, and busy
turn ordering remain unqualified. Codex's own external queue scan still has
an approximately ten-second cadence.

## T4 — Codex lifecycle integration

Install with `agent-bus hooks --codex`, then review/trust the four hooks in
Codex. Preserve unrelated hook definitions and trust settings. With a disposable
chat, verify actual startup registration without running `codex enable`, a
nonzero `last_hook`, and a valid queue binary in `codex status`. Verify a queued
notice produces a bus reply as in T3. Pause and check that later prompt/stop
hooks leave it paused. After re-enabling, archive the chat and verify SessionEnd
removes its seats/roles/claims without closing unfinished work. Resume it and
verify automatic registration returns; intentional pauses must survive resume.
Record actual hook observations separately from hermetic callback tests.

### Trusted Desktop lifecycle — 2026-10-24

T4 passed after the user reviewed all four hooks. Codex hooks/list reported
four enabled, trusted definitions and no configuration errors. Resuming the
existing test chat automatically populated its queue binding and last_hook
before any model command executed. Archiving removed its seat and queue
binding. Reopening restored them automatically; a tool-free reply completed,
and last_hook refreshed at turn completion. A final archive removed the seat
and binding again. No polling task or manual registration ran in this check.

The initial diagnostic status command encountered the chat's normal approval
policy and was canceled on archive. Lifecycle proof used real host callbacks
and bus records, not that command. Hook trust does not alter model command
permissions. The earlier T3 bus roundtrip and 126 automated checks remain green.

### Codex automatic registration — 2026-11-14

On `fix/codex-auto-enable`, a fresh interactive Codex CLI 0.169.0 used the
branch's four lifecycle hooks via invocation-only inline configuration. Hook
trust was bypassed only for that invocation after inspecting those commands;
user hook definitions and persisted trust were unchanged. The test bus was
isolated with `AGENT_BUS_HOME`. No manual `codex enable` or `codex sync` was run.

With Desktop markers and `AGENT_BUS_CODEX_BIN` absent, the startup hook found
the installed ChatGPT Codex runtime and registered seat
`codex/agent-bus-codex-auto.5696` as `queue_ready`. After the initial turn ended,
packet `20261114T050211Z-ae1c06dc` queued the fixed notification. The idle CLI
woke, read it and returned the exact nonce in reply
`20261114T050219Z-97abc4cb`, closing it as `done` eight seconds after posting.
Read state and reply body were checked against the isolated ledger. A separate
fresh session also passed using an explicit queue-capable PATH binary.
Both disposable CLI sessions were stopped after verification.
