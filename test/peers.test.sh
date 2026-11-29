#!/usr/bin/env bash
# Two Macs, one bus each, linked: every way a seat on one reaches, is judged
# by, or is routed from the other. A fake ssh runs the other bus's
# `peer serve`, so the real sync code runs end to end.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/bin/agent-bus"
pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n%s\n' "$1" "$2"; fail=$((fail + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "  want: $2
  got:  $3"; fi; }
assert_has() { if grep -Fq -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "  missing: $2
  in: $3"; fi; }
assert_lacks() { if grep -Fq -- "$2" <<<"$3"; then bad "$1" "  unexpected: $2"; else ok "$1"; fi; }
unset CODEX_THREAD_ID CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_MESSAGING_SOCKET OPENCODE OPENCODE_SESSION_ID HC_TERMINAL_ID
for _v in $(env | sed -n 's/^\(AGENT_BUS_[A-Z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
T=$(mktemp -d); T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT
export AGENT_BUS_NO_PUSH=1 AGENT_BUS_NO_AUTO_GC=1 AGENT_BUS_POLICY_OWNER=pm AGENT_BUS_POLICY_REVIEW=none AGENT_BUS_BRANCH=develop
export AGENT_BUS_REPO_ID=sharedrepo000001   # the same checkout path on both Macs

# Two Macs: amac and bmac. ssh <host> <args> runs that Mac's `peer serve`.
for m in amac bmac; do mkdir -p "$T/$m/home" "$T/$m/bus/state"; done
echo bmac.local >"$T/amac/bus/state/peers"; echo amac.local >"$T/bmac/bus/state/peers"
mkdir -p "$T/bin"
cat >"$T/bin/ssh" <<SH
#!/bin/bash
host=''; args=()
while [ \$# -gt 0 ]; do
  case "\$1" in -i|-o) shift 2; continue ;; -*) shift; continue ;; esac
  if [ -z "\$host" ]; then host="\$1"; else args+=("\$1"); fi; shift
done
m=\${host%.local}
exec env HOME="$T/\$m/home" AGENT_BUS_HOME="$T/\$m/bus" AGENT_BUS_PEER_NAME="\$m" AGENT_BUS_NO_PUSH=1 \\
  SSH_ORIGINAL_COMMAND="\${args[*]}" "$BIN" peer serve
SH
chmod +x "$T/bin/ssh"
export PATH="$T/bin:$PATH"
R="$T/repo"; mkdir -p "$R"; (cd "$R" && git init -q && git commit -q --allow-empty -m init)
on() { local m="$1" s="$2" t="$3" w="$4"; shift 4
  (cd "$R" && HOME="$T/$m/home" AGENT_BUS_HOME="$T/$m/bus" AGENT_BUS_PEER_NAME="$m" \
     AGENT_BUS_SESSION="$s" AGENT_BUS_TOOL="$t" AGENT_BUS_WT="$w" "$BIN" "$@"); }
addr() { on "$@" whoami | awk '/^seat/{print $2}'; }
idof() { sed -n 's/.*id=//p' | tail -1; }
sync_both() { on amac x shell s peer sync >/dev/null 2>&1 || true; on bmac x shell s peer sync >/dev/null 2>&1 || true; }

# Seats: a worker on each Mac, a PM on bmac, and one worktree name on both.
on amac wa claude wa who >/dev/null; WA=$(addr amac wa claude wa)
on bmac wb opencode wb who >/dev/null; WB=$(addr bmac wb opencode wb)
on bmac pm claude main role pm >/dev/null; PMB=$(addr bmac pm claude main)
on bmac dup opencode wdup who >/dev/null; DUPB=$(addr bmac dup opencode wdup)
on amac dup2 opencode wdup who >/dev/null; DUPA=$(addr amac dup2 opencode wdup)
sync_both

# 1. A packet to a seat on the other Mac gets there, and so does the reply.
out=$(AGENT_BUS_NO_PUSH=0 on amac wa claude wa post --to "$WB" --state handoff -m "# across" 2>&1)
assert_has "a post to the other Mac's seat says where it is" "is on bmac" "$out"
id=$(idof <<<"$out")
assert_lacks "and isn't called gone" "recipient gone" "$out"
sync_both
assert_has "the seat there gets it" "across" "$(on bmac wb opencode wb read --peek)"
on bmac wb opencode wb read >/dev/null
on bmac wb opencode wb reply "$id" -m "done there" >/dev/null 2>&1
sync_both
assert_has "the answer comes back" "done there" "$(on amac wa claude wa read --peek)"

# 2. Never rerouted to a local seat that shares the remote seat's worktree name
# (the remote seat has posted, so its repo is known here).
on bmac dup opencode wdup post --to "$WA" -m "# hello from bmac wdup" >/dev/null; sync_both
out=$(on amac wa claude wa post --to "$DUPB" -m "# for bmac's wdup" 2>&1)
assert_lacks "a remote seat is not 'gone' just because it isn't here" "is gone; sending to" "$out"
assert_eq "it stays addressed to the remote seat" "$DUPB" \
  "$(jq -Rr 'fromjson? // empty | select(.kind == "msg" and .subject == "for bmac'"'"'s wdup") | .to' "$T/amac/bus/ledger.jsonl")"

# 3. By name, to a seat on the other Mac.
BNAME=$(on amac wa claude wa avatar "$WB" | tail -1 | sed 's/^ *//; s/ ·.*//')
out=$(on amac wa claude wa post --to "$BNAME" -m "# by name across" 2>&1)
assert_has "a display name on the other Mac resolves" "is $WB" "$out"

# 4. @pm with the PM on the other Mac.
out=$(on amac wa claude wa post --to @pm --state question -m "# for whichever PM" 2>&1 || true)
assert_lacks "@pm is accepted when the PM is on the other Mac" "no PM registered" "$out"
sync_both
assert_has "and the PM there owns it" "for whichever PM" "$(on bmac pm claude main read --peek)"

# 5. This Mac's triage and who don't call the other Mac's seats ownerless.
iq=$(on amac wa claude wa post --to "$WB" --state question -m "# still open" | idof)
assert_lacks "triage doesn't call a remote owner GONE" "GONE" "$(on amac wa claude wa triage)"
assert_has "who counts it as owned" "0 with no live owner" "$(on amac wa claude wa who)"

# 6. This Mac's watch leaves the other Mac's seats to that Mac.
jq -c --arg id "$iq" 'if .id == $id then .epoch -= 1300 else . end' "$T/amac/bus/ledger.jsonl" >"$T/l" && mv "$T/l" "$T/amac/bus/ledger.jsonl"
out=$(AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_WATCH_SINCE=1 AGENT_BUS_NO_PUSH=0 on amac wa claude wa watch --here 2>&1)
assert_lacks "this Mac's watch sends no alert about the other Mac's seat" "alert ->" "$out"
assert_lacks "nor wakes it" "wake $WB" "$out"

# 6b. ...and that Mac's watch does chase it, for its own seat.
sync_both
jq -c --arg id "$iq" 'if .id == $id then .epoch -= 1300 else . end' "$T/bmac/bus/ledger.jsonl" >"$T/l" && mv "$T/l" "$T/bmac/bus/ledger.jsonl"
out=$(AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_WATCH_SINCE=1 AGENT_BUS_NO_PUSH=0 on bmac x shell s watch --here 2>&1)
assert_has "the owner's own Mac wakes it" "wake $WB for $iq" "$out"

# 6c. Closing on one Mac closes on the other.
on bmac wb opencode wb resolve "$iq" --reason done >/dev/null; sync_both
assert_lacks "an item closed on the other Mac is closed here" "$iq" "$(on amac wa claude wa triage 2>&1)"

# 7. The other Mac's seat list is refreshed when who finds it old.
f="$T/amac/bus/state/peer.bmac.local.seats.json"; touch -t 202001010000 "$f"
on bmac late claude wlate who >/dev/null; LATE=$(addr bmac late claude wlate)
assert_has "who refreshes a stale seat list from the other Mac" "$LATE" "$(on amac wa claude wa who)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
