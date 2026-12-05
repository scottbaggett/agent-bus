#!/usr/bin/env bash
# agent-bus watch: the supervisor's wake ladder, stale seats, PM roles that
# stick to a lane, fyi_wake and thread_reports. Every switch is off by default.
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

unset CODEX_THREAD_ID CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_MESSAGING_SOCKET OPENCODE OPENCODE_SESSION_ID
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE
for _v in $(env | sed -n 's/^\(AGENT_BUS_[A-Z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
trap 'rm -rf "$T"' EXIT
export AGENT_BUS_HOME="$T/bus" AGENT_BUS_NO_PUSH=1 AGENT_BUS_NO_AUTO_GC=1 AGENT_BUS_NO_PEERS=1
export AGENT_BUS_POLICY_OWNER=pm AGENT_BUS_POLICY_REVIEW=none AGENT_BUS_BRANCH=develop
mkdir -p "$AGENT_BUS_HOME"

# One repo, committed long ago, so its own history never looks like activity.
R="$T/repo"; mkdir -p "$R"
( cd "$R" && git init -q && git config user.email t@t && git config user.name t && echo a >a.txt && git add a.txt \
  && GIT_AUTHOR_DATE=2020-01-01T00:00:00Z GIT_COMMITTER_DATE=2020-01-01T00:00:00Z git commit -qm init )

# A fake Herdr: `ls --json` from a file, `send` appends to a log.
mkdir -p "$T/bin"
cat >"$T/bin/hc" <<SH
#!/bin/sh
case "\$1" in
  ls) cat "$T/hc.json" ;;
  send) echo "\$2 \$3" >>"$T/hc.sends" ;;
esac
SH
chmod +x "$T/bin/hc"
export AGENT_BUS_HC="$T/bin/hc"
hcs() { printf '{"terminals":[%s]}' "$1" >"$T/hc.json"; }
hcs ''

seat() { local s="$1" t="$2" w="$3"; shift 3; (cd "$R" && AGENT_BUS_SESSION="$s" AGENT_BUS_TOOL="$t" AGENT_BUS_WT="$w" "$BIN" "$@"); }
addr() { "$@" whoami | awk '/^seat/{print $2}'; }
idof() { sed -n 's/.*id=//p' | tail -1; }
L="$AGENT_BUS_HOME/ledger.jsonl"
# The fixtures backdate items, so they pin the switch-on time far back; the
# switch-on test below runs without it.
SON=(env AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_NO_PUSH=0 AGENT_BUS_WATCH_SINCE=1)
watch() { (cd "$R" && "${SON[@]}" "$BIN" watch --here); }
# Age a packet, a seat or a ladder stage by N seconds.
age_msg() { jq -c --arg id "$1" --argjson d "$2" 'if .id == $id then .epoch -= $d else . end' "$L" >"$L.t" && mv "$L.t" "$L"; }
seatf() { printf '%s/seats/%s.json' "$AGENT_BUS_HOME" "$(printf '%s' "$1" | tr '/:@ ' '____')"; }
age_seat() { local f; f=$(seatf "$1"); jq -c --argjson d "$2" '.epoch -= $d' "$f" >"$f.t" && mv "$f.t" "$f"; }
WF="$AGENT_BUS_HOME/state/watch.json"
age_stage() { jq -c --arg id "$1" --argjson d "$2" '.items[$id].at -= $d' "$WF" >"$WF.t" && mv "$WF.t" "$WF"; }
alerts_to() { jq -c --arg t "$1" 'select(.kind == "msg" and (.alert // null) != null and .to == $t)' "$L"; }

# Fixtures: a lane PM, a worker in Herdr terminal t9, a sender.
lp() { AGENT_BUS_LANE=feat seat lp claude main "$@"; }
w() { AGENT_BUS_LANE=feat HC_TERMINAL_ID=t9 seat w opencode wkr "$@"; }
s() { AGENT_BUS_LANE=feat seat s claude snd "$@"; }
lp role pm --lane feat >/dev/null
w who >/dev/null; s who >/dev/null
LP=$(addr lp); W=$(addr w); S=$(addr s)
assert_eq "an OpenCode seat never claims a Herdr terminal (its daemon's env names another)" null "$(jq -r .hc_terminal "$(seatf "$W")")"
HC_TERMINAL_ID=t3 seat cl claude cl who >/dev/null
assert_eq "a Claude seat records its Herdr terminal" t3 "$(jq -r .hc_terminal "$(seatf "$(addr seat cl claude cl)")")"
assert_eq "a PM role file keeps the address on line 1" "$LP" "$(head -1 "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm)"
assert_eq "and what it is bound to on line 2" feat "$(sed -n 2p "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm | jq -r .lane)"

# --- off by default ---
i1=$(s post --to "$W" --state needs-review -m "# review one" | idof)
age_msg "$i1" 700
out=$(cd "$R" && AGENT_BUS_NO_PUSH=0 "$BIN" watch --here)
assert_eq "watch does nothing while supervise is off" "" "$out"
assert_eq "and keeps no state" no "$([ -f "$WF" ] && echo yes || echo no)"

# --- the wake ladder ---
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
out=$(watch)
assert_has "10m unread wakes the owner" "wake $W for $i1: herdr" "$out"
assert_eq "through its own Herdr terminal, fixed text only" "t9 agent-bus: packet $i1 [needs-review] waits for you. Run: agent-bus read" "$(cat "$T/hc.sends")"
out=$(watch)
assert_eq "a wake fires once per item" 1 "$(wc -l <"$T/hc.sends" | tr -d ' ')"
age_stage "$i1" 700
out=$(watch)
assert_has "still unread 10m later: the lane PM hears" "alert -> $LP" "$out"
a1=$(alerts_to "$LP" | jq -r .id | tail -1)
assert_eq "the alert names the item" "$i1" "$(alerts_to "$LP" | jq -r '.alert.items[0]')"
assert_eq "and is a work item the PM owns" blocked "$(alerts_to "$LP" | jq -r .state)"
age_stage "$i1" 700
out=$(watch)
assert_has "still unread after that: the lead hears" "alert -> @lead" "$out"
i2=$(s post --to "$W" --state question -m "# second" | idof)
age_msg "$i2" 700; watch >/dev/null; age_stage "$i2" 700; watch >/dev/null; age_stage "$i2" 700
out=$(watch)
assert_has "a second item updates the lead's one packet in place" "updated the lead packet" "$out"
assert_eq "so the lead has one packet" 1 "$(alerts_to @lead | grep -c .)"
lid=$(alerts_to @lead | jq -r .id)
assert_has "listing both items" "$i2" "$(cat "$AGENT_BUS_HOME/msg/$lid.md")"
assert_has "and the first" "$i1" "$(cat "$AGENT_BUS_HOME/msg/$lid.md")"
w read >/dev/null
out=$(watch)
assert_has "once the owner reads, alerts close themselves" "closed alert $a1" "$out"
assert_has "the lead packet closes when nothing is left for the lead" "closed the lead packet $lid" "$out"
assert_eq "every PM alert and the lead packet (two PM, one lead)" 3 "$(jq -c 'select(.kind == "resolve" and .reason == "superseded")' "$L" | grep -c .)"
assert_eq "and the items stop being tracked" 0 "$(jq '.items | length' "$WF")"

# Backlog older than max_age is triage's, not the ladder's.
old=$(s post --to "$W" --state needs-review -m "# last week" | idof); age_msg "$old" 200000
out=$(watch)
assert_lacks "an item older than max_age is not woken" "for $old" "$out"
s resolve "$old" --reason canceled >/dev/null

# Herdr safety: never type into a shell, never interrupt a turn.
: >"$T/hc.sends"
i3=$(s post --to "$W" --state needs-review -m "# three" | idof); age_msg "$i3" 700
hcs '{"address":"t9","agent":"fish","status":"idle","state":"live","cwd":"'"$R"'"}'
out=$(watch)
assert_eq "a terminal whose agent exited gets no text" "" "$(cat "$T/hc.sends")"
i4=$(s post --to "$W" --state needs-review -m "# four" | idof); age_msg "$i4" 700
hcs '{"address":"t9","agent":"opencode","status":"working","state":"live","cwd":"'"$R"'"}'
out=$(watch)
assert_has "a terminal mid-turn is left alone" "wake $W for $i4: busy" "$out"
w read >/dev/null; watch >/dev/null
s resolve "$i1" "$i2" "$i3" "$i4" --reason done >/dev/null

# A terminal a person types in is never typed into.
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
: >"$T/hc.sends"
i8=$(s post --to "$W" --state needs-review -m "# lead terminal" | idof); age_msg "$i8" 700
out=$(cd "$R" && AGENT_BUS_WATCH_NO_TYPE=t9 "${SON[@]}" "$BIN" watch --here)
assert_eq "watch.no_type: no text typed into that terminal" "" "$(cat "$T/hc.sends")"
assert_lacks "and it is not reported as a Herdr wake" "for $i8: herdr" "$out"
i9=$(s post --to "$W" --state needs-review -m "# lead seat" | idof); age_msg "$i9" 700
out=$(cd "$R" && AGENT_BUS_WATCH_LEAD="$W" "${SON[@]}" "$BIN" watch --here)
assert_eq "the lead's own seat is never typed into either" "" "$(cat "$T/hc.sends")"
w read >/dev/null; s resolve "$i8" "$i9" --reason done >/dev/null; watch >/dev/null

# Two OpenCode terminals in one worktree: neither is typed into.
: >"$T/hc.sends"
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"},{"address":"t8","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
i10=$(s post --to "$W" --state needs-review -m "# ambiguous" | idof); age_msg "$i10" 700
out=$(watch)
assert_eq "an OpenCode seat with two terminals in its worktree gets no typed wake" "" "$(cat "$T/hc.sends")"
# A terminal recorded by a seat but now running another tool: not typed into.
hcs '{"address":"t3","agent":"opencode","status":"idle","state":"live","cwd":"/elsewhere"}'
CL=$(addr seat cl claude cl)
i11=$(s post --to "$CL" --state needs-review -m "# wrong tool" | idof); age_msg "$i11" 700
out=$(watch)
assert_eq "a terminal running a different tool than the seat is not typed into" "" "$(cat "$T/hc.sends")"
w read >/dev/null; seat cl claude cl read >/dev/null; s resolve "$i10" "$i11" --reason done >/dev/null; watch >/dev/null

# Gone owner (< 1d): straight to the PM.
g() { AGENT_BUS_LANE=feat seat g claude gone "$@"; }
g who >/dev/null; G=$(addr g); age_seat "$G" 10000
i5=$(s post --to "$G" --state handoff -m "# to a gone seat" | idof); age_msg "$i5" 700
out=$(watch)
assert_lacks "a gone owner is not woken" "wake $G" "$out"
assert_has "its item goes to the PM" "alert -> $LP" "$out"
s resolve "$i5" --reason canceled >/dev/null; watch >/dev/null

# --- stale seats ---
i6=$(s post --to "$W" --state handoff -m "# long job" | idof)
w read >/dev/null
w claim a.txt >/dev/null
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
out=$(watch)
assert_lacks "a seat active just now is not stale" "is stale" "$out"
age_seat "$W" 1300; age_msg "$i6" 1300
jq -c '.epoch -= 1300' "$AGENT_BUS_HOME"/claims/*.json >"$T/c" && for f in "$AGENT_BUS_HOME"/claims/*.json; do cp "$T/c" "$f"; done
w wait --until 30m -m "CI" >/dev/null
age_seat "$LP" 1300
out=$(watch)
assert_lacks "a declared wait is not stale" "is stale" "$out"
assert_lacks "a PM idle between items it owns by role is not stale" "$LP is stale" "$out"
w wait --clear >/dev/null
age_seat "$W" 1300
echo dirty >>"$R/a.txt"; touch -t 202001010000 "$R/a.txt"
out=$(watch)
assert_has "20m quiet while holding work: stale, PM told" "alert -> $LP: watch: $W is stale" "$out"
assert_has "with uncommitted changes the claim stays" "a.txt" "$(cd "$R" && AGENT_BUS_SESSION=lp AGENT_BUS_TOOL=claude AGENT_BUS_WT=main "$BIN" claims)"
assert_has "who marks it" "STALE (watch)" "$(lp who)"
out=$(watch)
assert_lacks "a stale seat is reported once" "is stale" "$out"
# A flicker (the flag cleared, nothing new happened) does not re-report.
jq -c --arg a "$W" 'del(.seats[$a])' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
out=$(watch)
assert_lacks "the same quiet spell is never reported twice" "is stale" "$out"
jq -c --arg a "$W" 'del(.seats[$a]) | .reported[$a].last = 1' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
out=$(watch)
assert_lacks "nor again within the hour after a report" "is stale" "$out"
w heartbeat >/dev/null 2>&1 || w who >/dev/null
out=$(watch)
assert_has "activity clears it and closes the alert" "closed alert" "$out"
# Its other worktree counts: one session working in two places is one agent.
w2() { AGENT_BUS_LANE=feat seat w opencode wkr2 "$@"; }
age_seat "$W" 1300
w2 who >/dev/null
out=$(watch)
assert_lacks "activity in the same session's other worktree counts" "$W is stale" "$out"
rm -f "$(seatf "$(addr w2)")"
# Clean worktree: claims move aside, never deleted.
(cd "$R" && git checkout -q a.txt)
jq -c 'del(.reported)' "$WF" >"$WF.t" && mv "$WF.t" "$WF"   # an hour later
age_seat "$W" 1300
out=$(watch)
assert_has "with a clean worktree the claims are moved aside" "claim(s) were moved aside" "$(alerts_to "$LP" | tail -1 | jq -r .subject; cat "$AGENT_BUS_HOME/msg/$(alerts_to "$LP" | tail -1 | jq -r .id).md")"
assert_eq "into archive/claims" 1 "$(find "$AGENT_BUS_HOME/archive/claims" -name '*.json' | grep -c .)"
s resolve "$i6" --reason done >/dev/null

# Never started (assignment unread) is the wake ladder's, not stale; claims
# alone (a finished worker's leftovers) are not holding work.
u() { AGENT_BUS_LANE=feat seat u opencode unst "$@"; }
u who >/dev/null; U=$(addr u)
u claim a.txt >/dev/null 2>&1 || true
iu=$(s post --to "$U" --state handoff -m "# never started" | idof)
age_seat "$U" 1300; age_msg "$iu" 300
out=$(watch)
assert_lacks "a seat that has not read its assignment is not stale" "$U is stale" "$out"
assert_eq "and its claims are not moved" 1 "$(find "$AGENT_BUS_HOME/archive/claims" -name '*.json' | grep -c .)"
s resolve "$iu" --reason canceled >/dev/null
age_seat "$U" 1300
out=$(watch)
assert_lacks "claims alone do not make a seat stale" "$U is stale" "$out"

# Grok bots and watch.exempt seats are never stale.
gk() { AGENT_BUS_LANE=feat seat gk grok gbot "$@"; }
gk who >/dev/null; GK=$(addr gk)
ig=$(s post --to "$GK" --state handoff -m "# phone bot" | idof)
gk read >/dev/null; age_seat "$GK" 1300; age_msg "$ig" 1300
out=$(watch)
assert_lacks "a Grok bot is never stale" "$GK is stale" "$out"
s resolve "$ig" --reason done >/dev/null
ie=$(s post --to "$W" --state handoff -m "# exempt me" | idof)
w read >/dev/null; age_seat "$W" 1300; age_msg "$ie" 1300
jq -c 'del(.reported)' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
out=$(cd "$R" && AGENT_BUS_WATCH_EXEMPT="$W" "${SON[@]}" "$BIN" watch --here)
assert_lacks "a seat in watch.exempt is never stale" "$W is stale" "$out"
s resolve "$ie" --reason done >/dev/null

# Overnight bugs: flags that outlive the reason, answered work, PMs, and a
# resolved lead packet re-opening.
iq=$(s post --to "$W" --state handoff -m "# quiet work" | idof)
w read >/dev/null; age_seat "$W" 1300; age_msg "$iq" 1300
jq -c 'del(.reported)' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
out=$(watch)
assert_has "set up: the seat is flagged" "$W is stale" "$out"
out=$(cd "$R" && AGENT_BUS_WATCH_EXEMPT="$W" "${SON[@]}" "$BIN" watch --here)
assert_eq "exempting a flagged seat clears its flag" null "$(jq -c --arg a "$W" '.seats[$a]' "$WF")"
age_seat "$W" 1300
out=$(cd "$R" && AGENT_BUS_WATCH_STALE_AFTER=43200 "${SON[@]}" "$BIN" watch --here)
assert_eq "so does a longer stale_after" null "$(jq -c --arg a "$W" '.seats[$a]' "$WF")"
w post --to "$S" -m "# done, over to you" >/dev/null
age_seat "$W" 1300
jq -c --arg a "$W" '(.seats // {}) |= del(.[$a]) | del(.reported)' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
jq -c --arg a "$W" 'if .kind == "msg" and .from == $a then .epoch -= 1300 else . end' "$L" >"$L.t" && mv "$L.t" "$L"
out=$(watch)
assert_lacks "a seat that answered its item since is not holding it" "$W is stale" "$out"
s resolve "$iq" --reason done >/dev/null
ip=$(s post --to "$LP" --state needs-review -m "# for the PM" | idof)
lp read >/dev/null; age_seat "$LP" 1300; age_msg "$ip" 1300
out=$(watch)
assert_lacks "a PM holding items sent to it is not stale" "$LP is stale" "$out"
s resolve "$ip" --reason done >/dev/null
# The lead closes its packet; the same list does not reopen it.
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
il=$(s post --to "$W" --state needs-review -m "# lead will see this" | idof); age_msg "$il" 700
watch >/dev/null; age_stage "$il" 700; age_seat "$LP" 10000; watch >/dev/null
out=$(watch)
lid=$(jq -c 'select(.kind == "msg" and (.alert.kind // "") == "lead")' "$L" | tail -1 | jq -r .id)
seat ld lead ldw resolve "$lid" --reason done >/dev/null 2>&1 || (cd "$R" && AGENT_BUS_SESSION=ld AGENT_BUS_TOOL=lead AGENT_BUS_WT=ldw "$BIN" resolve "$lid" --reason done >/dev/null)
out=$(watch)
assert_lacks "a lead packet the lead closed is not reopened for the same list" "alert -> @lead" "$out"
i2l=$(s post --to "$W" --state question -m "# something new" | idof); age_msg "$i2l" 700
watch >/dev/null; age_stage "$i2l" 700
out=$(watch)
assert_has "something new reopens it" "alert -> @lead" "$out"
w read >/dev/null; s resolve "$il" "$i2l" --reason done >/dev/null; watch >/dev/null
lp who >/dev/null

# --- PM roles stick to the lane ---
age_seat "$LP" 99999
lp2() { AGENT_BUS_LANE=feat seat lp2 claude main "$@"; }
out=$(lp2 who 2>&1)
assert_eq "without the switch a restarted PM does not take the role" "$LP" "$(head -1 "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm)"
out=$(AGENT_BUS_POLICY_SUPERVISE=on lp2 who 2>&1)
LP2=$(addr lp2)
assert_has "the only live seat with the PM's tool, worktree and lane takes it back" "taken back by $LP2" "$out"
assert_eq "the role file now names it" "$LP2" "$(head -1 "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm)"
# Same Herdr terminal wins even without a lane match.
HC_TERMINAL_ID=t7 AGENT_BUS_POLICY_SUPERVISE=on lp2 role pm --lane feat >/dev/null
age_seat "$LP2" 99999
out=$(HC_TERMINAL_ID=t7 AGENT_BUS_POLICY_SUPERVISE=on seat lp3 claude elsewhere who 2>&1)
assert_has "a PM restarted in its Herdr terminal takes the role back" "taken back by" "$out"
# Ambiguous: two live candidates, neither takes it.
age_seat "$(head -1 "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm)" 99999
AGENT_BUS_LANE=feat seat c1 codex amb who >/dev/null; AGENT_BUS_LANE=feat seat c2 codex amb who >/dev/null
printf 'codex/amb.dead\n' >"$(ls "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm)"
out=$(AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_LANE=feat seat c1 codex amb who 2>&1)
assert_lacks "two possible successors: nobody takes it" "taken back" "$out"
# A lane whose PM is gone: listed in the lead's packet until parked.
out=$(watch)
lid=$(alerts_to @lead | jq -r 'select(.alert.kind == "lead") | .id' | tail -1)
assert_has "a lane with no live PM is listed in the lead's packet, with its repo" "repo:@feat has no live PM" "$(cat "$AGENT_BUS_HOME/msg/$lid.md")"
assert_has "and where to park it from" "cd $R && agent-bus lane park feat" "$(cat "$AGENT_BUS_HOME/msg/$lid.md")"
LDS() { (cd "$R" && AGENT_BUS_SESSION=ldseat AGENT_BUS_TOOL=claude AGENT_BUS_WT=ldwt "$BIN" "$@"); }
LDA=$(LDS whoami | awk '/^seat/{print $2}')
assert_has "a plain seat may not park a lane" "may change its lifecycle" "$(LDS lane park feat 2>&1 || true)"
out=$(AGENT_BUS_WATCH_LEAD="$LDA" LDS lane park feat --reason "stopped on purpose" 2>&1)
assert_lacks "the lead seat (watch.lead) may, verb first" "may change its lifecycle" "$out"
assert_lacks "and the verb is not read as a lane" "@park" "$out"
out=$(watch)
assert_has "lane park silences it (the packet closes: nothing left)" "closed the lead packet $lid" "$out"
touch "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm; sleep 1; touch "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm
out=$(watch)
assert_lacks "a park holds when the role file is touched (an idle PM's hooks)" "@feat has no live PM" "$(jq -c '.lead_lines' "$WF")"

# --- fyi_wake and thread_reports ---
lp2 role pm --lane feat --force >/dev/null
out=$(AGENT_BUS_POLICY_FYI_WAKE=off AGENT_BUS_NO_PUSH=0 s post --to "$W" -m "# just so you know")
assert_has "fyi_wake=off: an fyi wakes nobody" "wakes nobody (team rule fyi_wake=off)" "$out"
assert_has "but it is still in the digest" "just so you know" "$(w read --peek)"
q=$(s post --to "$W" --state question -m "# which one?" | idof)
out=$(AGENT_BUS_POLICY_FYI_WAKE=off AGENT_BUS_NO_PUSH=0 w reply "$q" -m "this one")
assert_lacks "an answer to a question always wakes the asker" "wakes nobody" "$out"
out=$(AGENT_BUS_POLICY_FYI_WAKE=named AGENT_BUS_NO_PUSH=0 s post --to "$W" -m "# by name")
assert_lacks "fyi_wake=named: an fyi to one seat by name still wakes it" "wakes nobody" "$out"
out=$(AGENT_BUS_POLICY_FYI_WAKE=named AGENT_BUS_NO_PUSH=0 s post --to @feat -m "# to the lane")
assert_has "but an fyi to a lane stays quiet" "fyi_wake=named: only a packet to one seat by name wakes it" "$out"
out=$(AGENT_BUS_NO_PUSH=0 s post --to "$W" -m "# default")
assert_lacks "with the default an fyi still delivers" "wakes nobody" "$out"
w read >/dev/null
asg=$(s post --to "$W" --state handoff -m "# do the thing" | idof)
out=$(AGENT_BUS_POLICY_THREAD_REPORTS=on w post --to "$S" --state needs-review -m "# done the thing")
assert_has "thread_reports: a report rides on its assignment" "threaded on $asg" "$out"
r1=$(idof <<<"$out")
assert_eq "as re" "$asg" "$(jq -r --arg id "$r1" 'select(.id == $id) | .re' "$L")"
out=$(AGENT_BUS_POLICY_THREAD_REPORTS=on AGENT_BUS_NO_PUSH=0 w post --to "$S" --state needs-review -m "# done the thing (again)")
assert_has "a second report right behind an unread first folds into it" "folded into $r1" "$out"
out=$(AGENT_BUS_POLICY_THREAD_REPORTS=on w post --to "$S" -m "# fyi right after")
assert_lacks "a post of another kind is not folded into it" "folded into" "$out"
out=$(w post --to "$S" --state needs-review -m "# no rule")
assert_lacks "without the switch posts stay as they were" "threaded on" "$out"
out=$(AGENT_BUS_POLICY_THREAD_REPORTS=on w post --to "$S" --new-thread -m "# fresh")
assert_lacks "--new-thread opts out" "threaded on" "$out"

# --- a packet from another repo: its owner is found where it sits ---
R2="$T/other"; mkdir -p "$R2"
( cd "$R2" && git init -q && git config user.email t@t && git config user.name t && echo b >b.txt && git add b.txt \
  && GIT_AUTHOR_DATE=2020-01-01T00:00:00Z GIT_COMMITTER_DATE=2020-01-01T00:00:00Z git commit -qm init )
ld() { (cd "$R2" && AGENT_BUS_SESSION=ld AGENT_BUS_TOOL=claude AGENT_BUS_WT=main "$BIN" "$@"); }
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
: >"$T/hc.sends"; w read >/dev/null
x1=$(ld post --to "$W" --state handoff -m "# from the lead's repo" | idof); age_msg "$x1" 700
out=$(cd "$R2" && "${SON[@]}" "$BIN" watch --here)
assert_has "an owner in another repo is woken, not reported missing" "wake $W for $x1: herdr" "$out"
x2=$(ld post --to "$W" --state question -m "# answered, not read" | idof); age_msg "$x2" 700
w post --to "$(cd "$R2" && AGENT_BUS_SESSION=ld AGENT_BUS_TOOL=claude AGENT_BUS_WT=main "$BIN" whoami | awk '/^seat/{print $2}')" --re "$x2" -m "# my answer" >/dev/null
jq -c --arg a "$W" --arg id "$x2" 'if .read then .read -= [$id] else . end' "$AGENT_BUS_HOME/state/$(printf '%s' "$W" | tr '/' '_').json" >"$T/st" \
  && mv "$T/st" "$AGENT_BUS_HOME/state/$(printf '%s' "$W" | tr '/' '_').json"
out=$(cd "$R2" && "${SON[@]}" "$BIN" watch --here)
assert_lacks "an owner that replied to an item has read it" "$x2" "$out"
ld resolve "$x1" "$x2" --reason done >/dev/null

# --- launchd mode: from anywhere, every repo ---
: >"$T/hc.sends"
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
w read >/dev/null
i7=$(s post --to "$W" --state needs-review -m "# from launchd" | idof); age_msg "$i7" 700
out=$(cd "$T" && "${SON[@]}" "$BIN" watch)
assert_has "watch with no flags finds the repo from its seats" "wake $W for $i7: herdr" "$out"
mkdir "$AGENT_BUS_HOME/state/watch.lockd"; sleep 30 & live_pid=$!
echo "$live_pid" >"$AGENT_BUS_HOME/state/watch.lockd/pid"
assert_has "two passes never overlap" "another pass is running (pid $live_pid)" "$(cd "$T" && "${SON[@]}" "$BIN" watch)"
kill "$live_pid" 2>/dev/null; wait "$live_pid" 2>/dev/null || true
assert_has "a killed pass's lock is taken at once" "took over the lock from $live_pid" "$(cd "$T" && "${SON[@]}" "$BIN" watch)"
assert_eq "and released after the pass" no "$([ -d "$AGENT_BUS_HOME/state/watch.lockd" ] && echo yes || echo no)"

# --- nested lanes and the lead seat elsewhere ---
FPM=$(head -1 "$AGENT_BUS_HOME"/state/roles/*.lane.feat.pm); seat_live_ok=$(lp2 who >/dev/null; echo ok)
(cd "$R" && AGENT_BUS_SESSION=ld AGENT_BUS_TOOL=lead AGENT_BUS_WT=ldw "$BIN" lane sub under feat >/dev/null)
sb() { AGENT_BUS_LANE=sub seat sb opencode subwt "$@"; }
sb who >/dev/null; SB=$(addr sb)
isb=$(s post --to "$SB" --state handoff -m "# sub-lane work" | idof)
sb read >/dev/null; age_seat "$SB" 1300; age_msg "$isb" 1300
out=$(watch)
assert_has "a seat in a sub-lane is reported to the parent lane's PM" "alert -> $FPM: watch: $SB is stale" "$out"
s resolve "$isb" --reason done >/dev/null
# The lead's own session working in another worktree is still the lead seat.
(cd "$R" && AGENT_BUS_SESSION=leadsess AGENT_BUS_TOOL=claude AGENT_BUS_WT=main "$BIN" who >/dev/null)
LEADA=$(cd "$R" && AGENT_BUS_SESSION=leadsess AGENT_BUS_TOOL=claude AGENT_BUS_WT=main "$BIN" whoami | awk '/^seat/{print $2}')
out=$(cd "$R" && AGENT_BUS_WATCH_LEAD="$LEADA" AGENT_BUS_SESSION=leadsess AGENT_BUS_TOOL=claude AGENT_BUS_WT=website "$BIN" lane park feat --reason x 2>&1)
assert_lacks "the lead seat's session in another worktree may park a lane" "may change its lifecycle" "$out"

# --- an unread answer wakes like work; an idle poll is not activity ---
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
: >"$T/hc.sends"; w read >/dev/null
qq=$(w post --to "$S" --state question -m "# which file?" | idof)
s read >/dev/null
ans=$(s reply "$qq" -m "a.txt" | idof)
age_msg "$qq" 800; age_msg "$ans" 10
out=$(cd "$R" && AGENT_BUS_WATCH_WAKE_AFTER=5 "${SON[@]}" "$BIN" watch --here)
assert_has "an unread answer to an OpenCode seat enters the wake ladder" "wake $W for $ans: herdr" "$out"
age_stage "$ans" 700
out=$(cd "$R" && AGENT_BUS_WATCH_WAKE_AFTER=5 "${SON[@]}" "$BIN" watch --here)
assert_lacks "an unread answer never climbs to a PM or the lead" "alert ->" "$out"
w read >/dev/null; watch >/dev/null
ib=$(s post --to "$W" --state handoff -m "# build it" | idof)
w read >/dev/null
w stop-hook </dev/null >/dev/null            # the plugin's idle poll
f=$(seatf "$W"); jq -c '.activity_at -= 1300' "$f" >"$f.t" && mv "$f.t" "$f"
age_msg "$ib" 1300
jq -c --arg a "$W" 'if .kind == "msg" and .from == $a then .epoch -= 1300 else . end' "$L" >"$L.t" && mv "$L.t" "$L"
jq -c 'del(.reported)' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
w stop-hook </dev/null >/dev/null            # polling again, still idle
assert_eq "an idle poll does not move when the seat went idle" yes \
  "$(jq -r --argjson now "$(date +%s)" 'if $now - .activity_at >= 1200 then "yes" else "no" end' "$f")"
out=$(watch)
assert_has "a builder that read its work and sits idle is reported" "$W is stale" "$out"
s resolve "$ib" --reason done >/dev/null

# --- regression (#82): history never wakes anyone ---
hcs '{"address":"t9","agent":"opencode","status":"idle","state":"live","cwd":"'"$R"'"}'
: >"$T/hc.sends"; w read >/dev/null
q3=$(w post --to "$S" --state question -m "# q3" | idof); s read >/dev/null
a3=$(s reply "$q3" -m "closed answer" | idof)
s resolve "$a3" --reason done >/dev/null 2>&1 || w resolve "$a3" --reason done >/dev/null 2>&1 || true
age_msg "$a3" 700
out=$(watch)
assert_lacks "a closed answer never wakes anyone" "$a3" "$out"
q4=$(w post --to "$S" --state question -m "# q4" | idof); s read >/dev/null
a4=$(s reply "$q4" -m "answered back" | idof)
w post --to "$S" -m "# thanks, done" >/dev/null
age_msg "$a4" 700; jq -c --arg a "$W" --arg id "$a4" '.read -= [$id]' "$AGENT_BUS_HOME/state/$(printf '%s' "$W" | tr '/' '_').json" >"$T/st" && mv "$T/st" "$AGENT_BUS_HOME/state/$(printf '%s' "$W" | tr '/' '_').json"
jq -c --arg a "$W" 'if .kind == "msg" and .from == $a and (.subject // "") == "thanks, done" then .epoch -= 100 else . end' "$L" >"$L.t" && mv "$L.t" "$L"
out=$(watch)
assert_lacks "an answer its recipient wrote back after is read" "$a4" "$out"
# Switching the watch on (or back on) never wakes anyone about what came before.
(cd "$R" && AGENT_BUS_NO_PUSH=0 "$BIN" watch --here >/dev/null)           # supervise off: forgets switch-on
old1=$(s post --to "$W" --state needs-review -m "# from before" | idof); age_msg "$old1" 700
q5=$(w post --to "$S" --state question -m "# q5" | idof); s read >/dev/null
old2=$(s reply "$q5" -m "old answer" | idof); age_msg "$old2" 700
out=$(cd "$R" && AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_NO_PUSH=0 "$BIN" watch --here)
assert_lacks "an open item older than the switch-on never wakes anyone" "$old1" "$out"
assert_lacks "nor an answer older than the switch-on" "$old2" "$out"
assert_eq "and nothing was typed" "" "$(cat "$T/hc.sends")"
new1=$(s post --to "$W" --state needs-review -m "# after" | idof)
jq -c --arg id "$new1" 'if .id == $id then .epoch += 0 else . end' "$L" >/dev/null
f="$WF"; jq -c --arg id "$new1" '.since |= with_entries(.value -= 700)' "$f" >"$f.t" && mv "$f.t" "$f"
age_msg "$new1" 650
out=$(cd "$R" && AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_NO_PUSH=0 "$BIN" watch --here)
assert_has "work that arrives after the switch-on still wakes" "wake $W for $new1" "$out"
w read >/dev/null; s resolve "$old1" "$new1" --reason done >/dev/null 2>&1 || true

# --- the lead seat closes others' packets; a flicker doesn't make old news new ---
xo=$(s post --to "$W" --state question -m "# between two other seats" | idof)
LDS2() { (cd "$R" && AGENT_BUS_SESSION=leadsess2 AGENT_BUS_TOOL=claude AGENT_BUS_WT=ldwt2 "$BIN" "$@"); }
LDS2 who >/dev/null; LD2=$(LDS2 whoami | awk '/^seat/{print $2}')
assert_has "a plain seat may not close others' packets" "is not its sender" "$(seat zz claude zzz resolve "$xo" 2>&1 || true)"
assert_has "the lead seat (watch.lead) may" "resolved $xo" "$(AGENT_BUS_WATCH_LEAD="$LD2" LDS2 resolve "$xo" --reason done 2>&1)"
jq -c '.lead_sent = {"unread:20990101T000000Z-aaaaaaaa": 1}' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
jq -c --argjson now "$(date +%s)" '.lead_lines = {"x": {at: $now, lines: ["unread\t- 20990101T000000Z-bbbbbbbb [question] to someone"]}}' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
out=$(cd "$R" && "${SON[@]}" "$BIN" watch --here 2>&1 | grep 'lead packet\|alert -> @lead' || true)
lp1=$(jq -c 'select(.kind == "msg" and (.alert.kind // "") == "lead")' "$L" | tail -1 | jq -r .id)
jq -c --argjson now "$(date +%s)" '.lead_lines = {"x": {at: $now, lines: []}}' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
watch_digest_only() { (cd "$R" && "${SON[@]}" "$BIN" watch --here >/dev/null 2>&1); }
jq -c '.lead_lines = {}' "$WF" >"$WF.t" && mv "$WF.t" "$WF"
watch_digest_only
assert_eq "an empty list keeps what the lead has seen" yes "$(jq -r '.lead_sent | if type == "object" and has("unread:20990101T000000Z-bbbbbbbb") then "yes" else "no" end' "$WF")"

# --- gone owners (watch.gone_after) ---
# Clean slate for gone-owner tests: fresh lane PM, gone workers, live & gone lead seats.
hcs ''
lp2 who >/dev/null
LP_LIVE=$(addr lp2)
lp2 role pm --lane feat --force >/dev/null

# Guard 2: a seat aged > 1d with a live Herdr terminal counts as alive.
gh() { AGENT_BUS_LANE=feat HC_TERMINAL_ID=t42 seat gh claude gherdr "$@"; }
gh who >/dev/null; GH=$(addr gh); age_seat "$GH" 90000
hcs '{"address":"t42","agent":"claude-code","status":"working","state":"live","cwd":"'"$R"'"}'
igh=$(s post --to "$GH" --state handoff -m "# long-running worker" | idof)
watch >/dev/null
assert_eq "gone seat with live Herdr terminal keeps its item open" 0 \
  "$(jq -c --arg id "$igh" 'select((.kind == "resolve" and .msg == $id) or (.kind == "msg" and .re == $id and .close != null))' "$L" | grep -c . || true)"
s resolve "$igh" --reason done >/dev/null
hcs ''

# 1) Moved to live PM (including a reviewed item under review=requester) + 2) Closed when older than 3d + 3) Role released + 4) Guards + 5) One summary fyi + 6) Second pass is a no-op.
gw1() { AGENT_BUS_LANE=feat seat gw1 claude gonew1 "$@"; }
gw1 who >/dev/null; GW1=$(addr gw1); age_seat "$GW1" 90000
gpm() { AGENT_BUS_LANE=stale-lane seat gpm claude gonepm "$@"; }
gpm role pm --lane stale-lane --force >/dev/null; GPM=$(addr gpm); age_seat "$GPM" 90000
# Lead-tool owner aged > 1d: must be untouched.
gld() { seat gld lead gonelead "$@"; }
gld who >/dev/null; GLD=$(addr gld); age_seat "$GLD" 90000
# watch.lead seat aged > 1d: must be untouched.
oldld() { seat oldld claude oldlead "$@"; }
oldld who >/dev/null; OLDLD=$(addr oldld); age_seat "$OLDLD" 90000
printf '{"watch":{"lead":"%s"}}\n' "$OLDLD" >"$AGENT_BUS_HOME/config.json"
# Exempt seat aged > 1d: must be untouched.
gex() { AGENT_BUS_LANE=feat seat gex claude goneex "$@"; }
gex who >/dev/null; GEX=$(addr gex); age_seat "$GEX" 90000

ig_move=$(s post --to "$GW1" --state handoff -m "# move me to PM" | idof)
ig_old=$(s post --to "$GW1" --state handoff -m "# too old to move" | idof); age_msg "$ig_old" 260000
ig_atlead=$(s post --to @lead --state question -m "# for @lead" | idof); age_msg "$ig_atlead" 260000
ig_leadtool=$(s post --to "$GLD" --state question -m "# for lead-tool seat" | idof); age_msg "$ig_leadtool" 260000
ig_oldld=$(s post --to "$OLDLD" --state question -m "# question for watch.lead" | idof); age_msg "$ig_oldld" 260000
# Peer seat on a linked Mac: known to peer_of_seat, must be untouched.
printf 'other.local\n' >"$AGENT_BUS_HOME/state/peers"
printf '[{"addr":"claude/remote.cafe","tool":"claude","wt":"remote","repo_id":"other"}]\n' >"$AGENT_BUS_HOME/state/peer.other.local.seats.json"
ig_peer=$(s post --to claude/remote.cafe --state handoff -m "# on another Mac" | idof); age_msg "$ig_peer" 260000
# Owner with no local seat row (gc/Codex SessionEnd deleted it) and no peer: must be handled by item age.
ig_norow=$(s post --to claude/gcdeleted.dead --state handoff -m "# seat file deleted" | idof); age_msg "$ig_norow" 90000
ig_watch=$(s post --to watch/supervisor --state question -m "# to watch itself" | idof); age_msg "$ig_watch" 260000
ig_ex=$(s post --to "$GEX" --state handoff -m "# for exempt seat" | idof)
# Item older than watch.since: must be untouched.
ig_presince=$(s post --to "$GW1" --state handoff -m "# before watch.since" | idof)
now_s=$(date -u +%s)
age_msg "$ig_presince" 400000
ig_rev=$(AGENT_BUS_POLICY_REVIEW=requester s post --to "$GW1" --state handoff -m "# reviewed handoff" | idof)

watch_gone() { (cd "$R" && env AGENT_BUS_POLICY_SUPERVISE=on AGENT_BUS_NO_PUSH=0 AGENT_BUS_WATCH_EXEMPT="$GEX" AGENT_BUS_WATCH_SINCE="$((now_s - 300000))" "$BIN" watch --here); }
fyi_before=$(jq -c 'select(.kind == "msg" and .from == "watch/supervisor" and .state == "fyi")' "$L" | grep -c . || true)
out=$(watch_gone)
fyi_after=$(jq -c 'select(.kind == "msg" and .from == "watch/supervisor" and .state == "fyi")' "$L" | grep -c . || true)

# Moved to live PM (post --re <id> --close handed-off, body names gone owner).
moved_row=$(jq -c --arg id "$ig_move" 'select(.kind == "msg" and .re == $id and .close == "handed-off")' "$L" | tail -1)
assert_eq "gone owner item (<3d) is handed off to live PM" "$LP_LIVE" "$(jq -r '.to // ""' <<<"$moved_row")"
moved_id=$(jq -r '.id // ""' <<<"$moved_row")
assert_has "handoff note names the gone owner" "$GW1" "$([ -n "$moved_id" ] && cat "$AGENT_BUS_HOME/msg/$moved_id.md" || true)"

# Reviewed item hands off without crashing on bash 3.2 and keeps its reviewer.
rev_row=$(jq -c --arg id "$ig_rev" 'select(.kind == "msg" and .re == $id and .close == "handed-off")' "$L" | tail -1)
assert_eq "reviewed item hands off to live PM" "$LP_LIVE" "$(jq -r '.to // ""' <<<"$rev_row")"
assert_eq "reviewed item keeps its reviewer" "$S" "$(jq -r '.review // ""' <<<"$rev_row")"

# Closed when older than 3 days.
assert_eq "gone owner item (>3d) is closed as owner gone" "owner gone" \
  "$(jq -r --arg id "$ig_old" 'select(.kind == "resolve" and .msg == $id) | .reason' "$L" | tail -1)"

# Role released.
assert_eq "gone PM role file is released" no "$([ -f "$AGENT_BUS_HOME"/state/roles/*.lane.stale-lane.pm ] && echo yes || echo no)"

# Owner with no local seat row and no peer is handled (aged > 1d, < 3d -> handed off to live PM).
norow_row=$(jq -c --arg id "$ig_norow" 'select(.kind == "msg" and .re == $id and .close == "handed-off")' "$L" | tail -1)
assert_eq "gone owner with no seat row and no peer is handed off to live PM" "$LP_LIVE" "$(jq -r '.to // ""' <<<"$norow_row")"

# Untouched guards: @lead, lead-tool, watch.lead, peer-owned, watch/*, exempt, pre-since.
is_closed() { jq -c --arg id "$1" 'select((.kind == "resolve" and .msg == $id) or (.kind == "msg" and .re == $id and .close != null))' "$L" | grep -c . || true; }
assert_eq "@lead item (>3d) never auto-closes" 0 "$(is_closed "$ig_atlead")"
assert_eq "lead-tool owner item is untouched" 0 "$(is_closed "$ig_leadtool")"
assert_eq "watch.lead owner item is untouched" 0 "$(is_closed "$ig_oldld")"
assert_eq "owner known to a peer is untouched" 0 "$(is_closed "$ig_peer")"
rm -f "$AGENT_BUS_HOME/state/peers" "$AGENT_BUS_HOME/state/peer.other.local.seats.json"
assert_eq "item to watch/* is untouched" 0 "$(is_closed "$ig_watch")"
assert_eq "exempt owner item is untouched" 0 "$(is_closed "$ig_ex")"
assert_eq "item older than watch.since is untouched" 0 "$(is_closed "$ig_presince")"

# One summary fyi per pass.
assert_eq "one summary fyi posted for the pass" 1 "$((fyi_after - fyi_before))"
fyi_id=$(jq -r 'select(.kind == "msg" and .from == "watch/supervisor" and .state == "fyi") | .id' "$L" | tail -1)
fyi_body=$([ -n "$fyi_id" ] && cat "$AGENT_BUS_HOME/msg/$fyi_id.md" || true)
assert_has "summary fyi reports moved items" "$LP_LIVE" "$fyi_body"
assert_has "summary fyi reports closed items (owner gone)" "closed (owner gone)" "$fyi_body"
assert_has "summary fyi reports roles released" "roles released:" "$fyi_body"

# Second pass is a no-op.
fyi_before2=$(jq -c 'select(.kind == "msg" and .from == "watch/supervisor" and .state == "fyi")' "$L" | grep -c . || true)
ledger_lines_before=$(wc -l <"$L" | tr -d ' ')
out2=$(watch_gone)
fyi_after2=$(jq -c 'select(.kind == "msg" and .from == "watch/supervisor" and .state == "fyi")' "$L" | grep -c . || true)
ledger_lines_after=$(wc -l <"$L" | tr -d ' ')
assert_eq "second pass posts no fyi" 0 "$((fyi_after2 - fyi_before2))"
assert_eq "second pass writes nothing to ledger" "$ledger_lines_before" "$ledger_lines_after"

# Closed when no PM is live (item < 3d).
rm -f "$AGENT_BUS_HOME"/state/roles/*.pm
ig_nopm=$(s post --to "$GW1" --state handoff -m "# no live pm" | idof)
watch_gone >/dev/null
assert_eq "gone owner item (<3d) with no live PM closes as owner gone" "owner gone" \
  "$(jq -r --arg id "$ig_nopm" 'select(.kind == "resolve" and .msg == $id) | .reason' "$L" | tail -1)"
rm -f "$AGENT_BUS_HOME/config.json"

# --- status and wait ---
assert_has "watch --status says it is off" "supervise: off" "$(cd "$R" && "$BIN" watch --status)"
assert_has "watch --status prints gone_after" "gone after 86400s" "$(cd "$R" && "$BIN" watch --status)"
assert_has "wait rejects nonsense" "takes 30m" "$(cd "$R" && "$BIN" wait --until soon 2>&1 || true)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
