#!/usr/bin/env bash
# install.sh, update, uninstall: against a local tarball and a throwaway HOME.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0 fail=0
ok() { printf 'ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'FAIL %s\n%s\n' "$1" "$2"; fail=$((fail + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "  want: $2
  got:  $3"; fi; }
assert_has() { if grep -Fq -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "  missing: $2
  in: $3"; fi; }
assert_lacks() { if grep -Fq -- "$2" <<<"$3"; then bad "$1" "  unexpected: $2"; else ok "$1"; fi; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
for _v in $(env | sed -n 's/^\(AGENT_BUS_[A-Z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
# Every override that points an installer at a real config dir goes, or a
# run from inside an agent writes to the user's own config (CLAUDE_CONFIG_DIR
# did: it rewrote the real Claude hooks to this temp dir).
unset CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR XDG_CONFIG_HOME AGENT_BUS_ANTIGRAVITY_DIR AGENT_BUS_CODEX_SETTINGS AGENT_BUS_BIN
for _v in $(env | sed -n 's/^\(AGENT_BUS_[A-Z0-9_]*\)=.*/\1/p'); do unset "$_v"; done
export HOME="$T/home" CODEX_HOME="$T/home/.codex"
export AGENT_BUS_HOME="$T/bus"
export AGENT_BUS_TUI_URL="file://$T/no-such-tui"   # no network: no TUI asset unless a test makes one
mkdir -p "$HOME/.claude" "$AGENT_BUS_HOME"
echo keep >"$AGENT_BUS_HOME/ledger.jsonl"
SHARE="$HOME/.local/share/agent-bus" BINDIR="$HOME/.local/bin"
# Only Claude is "on this machine": hide opencode and codex binaries.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$(dirname "$(command -v jq)")"

# A release tarball of this working tree, laid out like GitHub's archives.
tarball() { # name
  mkdir -p "$T/pkg"
  rm -rf "$T/pkg/agent-bus-$1"
  rsync -a --exclude .git --exclude 'agent-bus-tui' "$ROOT/" "$T/pkg/agent-bus-$1/"
  tar -czf "$T/$1.tar.gz" -C "$T/pkg" "agent-bus-$1"
}
tarball 9.9.1; tarball 9.9.2

inst() { AGENT_BUS_DOWNLOAD_URL="file://$T/$1.tar.gz" "$ROOT/install.sh" --version "v$1" "${@:2}"; }

out=$(inst 9.9.1 2>&1)
assert_has "installs the release" "installed agent-bus v9.9.1" "$out"
assert_eq "cli link points at current" "$SHARE/current/bin/agent-bus" "$(readlink "$BINDIR/agent-bus")"
assert_eq "current points at the version" "$SHARE/versions/v9.9.1" "$(readlink "$SHARE/current")"
assert_has "version names the release" "(v9.9.1)" "$("$BINDIR/agent-bus" version)"
hooks=$(jq -r '[.hooks[][].hooks[].command] | join("\n")' "$HOME/.claude/settings.json")
assert_has "claude hooks use the stable path" "$SHARE/current/bin/agent-bus digest" "$hooks"
assert_lacks "claude hooks never pin a version" "versions/" "$hooks"
assert_eq "skill links through current" "$SHARE/current/skills/agent-bus" "$(readlink "$HOME/.claude/skills/agent-bus")"
assert_lacks "opencode not wired when absent" "opencode:" "$out"
assert_has "PATH hint when bin dir is missing from PATH" "fish_add_path" "$out"
assert_eq "no TUI asset, nothing installed for it" "no" "$([ -e "$SHARE/current/bin/agent-bus-tui" ] && echo yes || echo no)"

printf '#!/bin/sh\necho fake-tui\n' >"$T/tui-asset"
out=$(AGENT_BUS_TUI_URL="file://$T/tui-asset" AGENT_BUS_INSTALLER="$ROOT/install.sh" AGENT_BUS_DOWNLOAD_URL="file://$T/9.9.2.tar.gz" \
  "$BINDIR/agent-bus" update --version v9.9.2 2>&1)
assert_has "update installs the new release" "installed agent-bus v9.9.2" "$out"
assert_eq "update flips current" "$SHARE/versions/v9.9.2" "$(readlink "$SHARE/current")"
assert_eq "the release's TUI binary is installed beside the CLI" "fake-tui" "$("$SHARE/current/bin/agent-bus-tui" 2>&1)"
assert_eq "hooks unchanged by update" "$hooks" "$(jq -r '[.hooks[][].hooks[].command] | join("\n")' "$HOME/.claude/settings.json")"
n=$(jq '[.hooks[][].hooks[].command | select(contains("agent-bus-managed"))] | length' "$HOME/.claude/settings.json")
assert_eq "re-install does not duplicate hooks" 6 "$n"

"$BINDIR/agent-bus" hooks --claude >/dev/null
assert_eq "agent-bus hooks keeps the stable path" "$hooks" "$(jq -r '[.hooks[][].hooks[].command] | join("\n")' "$HOME/.claude/settings.json")"
assert_eq "agent-bus hooks keeps the skill on current" "$SHARE/current/skills/agent-bus" "$(readlink "$HOME/.claude/skills/agent-bus")"

tarball 9.9.3; inst 9.9.3 >/dev/null 2>&1
assert_eq "keeps only the two newest versions" "v9.9.2 v9.9.3" "$(ls "$SHARE/versions" | sort | tr '\n' ' ' | sed 's/ $//')"

out=$("$ROOT/bin/agent-bus" update 2>&1 || true)
assert_has "a checkout refuses update" "git pull" "$out"

out=$(PATH="$BINDIR:$PATH" "$BINDIR/agent-bus" uninstall 2>&1)
assert_has "uninstall removes the install" "removed $SHARE" "$out"
[ ! -e "$BINDIR/agent-bus" ] && ok "uninstall removes the cli link" || bad "uninstall removes the cli link" "still there"
[ ! -e "$SHARE" ] && ok "uninstall removes the install dir" || bad "uninstall removes the install dir" "still there"
assert_eq "uninstall removes claude hooks" 0 "$(jq '[.hooks // {} | .. | .command? // empty | select(contains("agent-bus"))] | length' "$HOME/.claude/settings.json")"
[ ! -e "$HOME/.claude/skills/agent-bus" ] && ok "uninstall removes the skill" || bad "uninstall removes the skill" "still there"
assert_eq "uninstall never touches the bus" keep "$(cat "$AGENT_BUS_HOME/ledger.jsonl")"

out=$("$ROOT/install.sh" --from "$ROOT" --no-hooks 2>&1)
assert_has "--from uses a checkout in place" "(local checkout)" "$out"
assert_eq "--from points current at the checkout" "$ROOT" "$(readlink "$SHARE/current")"

out=$(AGENT_BUS_DOWNLOAD_URL="file://$T/missing.tar.gz" "$ROOT/install.sh" --version v0 2>&1 || true)
assert_has "a failed download says so" "download failed" "$out"

# A fresh machine: claude is on PATH but has never run (no ~/.claude yet).
H2="$T/home2"; mkdir -p "$H2" "$T/fakebin"; printf '#!/bin/sh\n' >"$T/fakebin/claude"; chmod +x "$T/fakebin/claude"
out=$(HOME="$H2" PATH="$T/fakebin:$PATH" AGENT_BUS_DOWNLOAD_URL="file://$T/9.9.1.tar.gz" "$ROOT/install.sh" --version v9.9.1 2>&1) \
  && ok "installs before claude has ever run" || bad "installs before claude has ever run" "$out"
assert_eq "creates claude settings with hooks" 6 "$(jq '[.hooks[][].hooks[].command] | length' "$H2/.claude/settings.json" 2>/dev/null || echo 0)"

# Pi: found by ~/.pi/agent; gets the extension and the skill.
mkdir -p "$HOME/.pi/agent"
out=$("$ROOT/bin/agent-bus" hooks 2>&1)
assert_has "agent-bus hooks wires Pi when it is here" "pi:       installed" "$out"
PX="$HOME/.pi/agent/extensions/agent-bus"
assert_eq "the extension is a copy of this checkout's" yes "$(cmp -s "$ROOT/plugins/agent-bus-pi/index.ts" "$PX/index.ts" && echo yes)"
assert_eq "its package.json names it for Pi" "./index.ts" "$(jq -r '.pi.extensions[0]' "$PX/package.json")"
assert_eq "Pi gets the /agent-bus skill" "$SHARE/current/skills/agent-bus" "$(readlink "$HOME/.pi/agent/skills/agent-bus")"
assert_has "doctor sees it" "pi        ok (extension)" "$("$ROOT/bin/agent-bus" doctor 2>&1)"
echo '// old' >"$PX/index.ts"
assert_has "and says when it is stale" "pi        STALE" "$("$ROOT/bin/agent-bus" doctor 2>&1)"
"$ROOT/install-hooks.sh" --uninstall --pi >/dev/null
assert_eq "uninstall removes the extension and skill" "no no" "$([ -e "$PX" ] && echo yes || echo no) $([ -e "$HOME/.pi/agent/skills/agent-bus" ] && echo yes || echo no)"
rm -rf "$HOME/.pi"

# Homebrew: the keg path changes every upgrade; hooks must use opt/.
B="$(cd "$T" && pwd -P)/brew"
mkdir -p "$B/Cellar/agent-bus/1.0" "$B/bin" "$B/opt"
rsync -a --exclude .git "$ROOT/" "$B/Cellar/agent-bus/1.0/libexec/"
ln -s ../Cellar/agent-bus/1.0 "$B/opt/agent-bus"
ln -s ../Cellar/agent-bus/1.0/libexec/bin/agent-bus "$B/bin/agent-bus"
"$B/bin/agent-bus" hooks --claude >/dev/null
assert_has "brew hooks use the opt path" "$B/opt/agent-bus/libexec/bin/agent-bus digest" \
  "$(jq -r '[.hooks[][].hooks[].command] | join("\n")' "$HOME/.claude/settings.json")"
assert_eq "brew skill uses the opt path" "$B/opt/agent-bus/libexec/skills/agent-bus" "$(readlink "$HOME/.claude/skills/agent-bus")"
assert_has "brew refuses update" "brew upgrade agent-bus" "$("$B/bin/agent-bus" update 2>&1 || true)"

# A release install and uninstall cover Pi too (install.sh asks install-hooks.sh).
mkdir -p "$HOME/.pi/agent"
out=$(inst 9.9.3 2>&1)
assert_has "a release install wires Pi when it is here" "pi:       installed" "$out"
assert_eq "with the extension in place" yes "$([ -f "$HOME/.pi/agent/extensions/agent-bus/index.ts" ] && echo yes)"
"$ROOT/install.sh" --uninstall >/dev/null 2>&1
assert_eq "a release uninstall removes it" "no no" \
  "$([ -e "$HOME/.pi/agent/extensions/agent-bus" ] && echo yes || echo no) $([ -e "$HOME/.pi/agent/skills/agent-bus" ] && echo yes || echo no)"

# F04: invalid JSON leaves settings and existing plugins untouched; exact plugin match.
F04="$T/f04"; mkdir -p "$F04/.config/opencode/plugins/agent-bus" "$F04/.claude"
bad_oc=$'{\n  // jsonc comment\n  "plugin": []\n}'
printf '%s\n' "$bad_oc" >"$F04/.config/opencode/opencode.json"
echo '// existing plugin' >"$F04/.config/opencode/plugins/agent-bus/index.ts"
HOME="$F04" "$ROOT/install-hooks.sh" --opencode >/dev/null 2>&1 && bad "F04: opencode refuses bad JSON" "exit 0" || ok "F04: opencode refuses bad JSON"
assert_eq "F04: bad opencode.json left intact" "$bad_oc" "$(cat "$F04/.config/opencode/opencode.json")"
assert_eq "F04: existing opencode plugin kept on failed install" "// existing plugin" "$(cat "$F04/.config/opencode/plugins/agent-bus/index.ts")"
printf '{"hooks":[]}\n' >"$F04/.claude/settings.json"
HOME="$F04" "$ROOT/install-hooks.sh" --claude >/dev/null 2>&1 && bad "F04: claude refuses malformed hooks" "exit 0" || ok "F04: claude refuses malformed hooks"
assert_eq "F04: malformed claude settings left intact" '{"hooks":[]}' "$(cat "$F04/.claude/settings.json")"
printf '{"plugin":["./plugins/agent-bus-extra","./plugins/agent-bus.ts"]}\n' >"$F04/.config/opencode/opencode.json"
HOME="$F04" "$ROOT/install-hooks.sh" --opencode >/dev/null
assert_eq "F04: exact match keeps ./plugins/agent-bus-extra" '["./plugins/agent-bus-extra","./plugins/agent-bus"]' "$(jq -c .plugin "$F04/.config/opencode/opencode.json")"
HOME="$F04" "$ROOT/install-hooks.sh" --opencode --uninstall >/dev/null
assert_eq "F04: uninstall keeps ./plugins/agent-bus-extra" '["./plugins/agent-bus-extra"]' "$(jq -c .plugin "$F04/.config/opencode/opencode.json")"

# F11: replacing mode-0600 settings preserves 0600 (including through symlinks).
modeof() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
F11="$T/f11"; mkdir -p "$F11/.claude" "$F11/.config/opencode" "$F11/.codex" "$F11/dot" "$F11/sym"
for f in "$F11/.claude/settings.json" "$F11/.config/opencode/opencode.json" "$F11/.codex/hooks.json" "$F11/dot/settings.json"; do
  printf '{}\n' >"$f"; chmod 600 "$f"
done
ln -s "$F11/dot/settings.json" "$F11/sym/settings.json"
(umask 022; HOME="$F11" CODEX_HOME="$F11/.codex" "$ROOT/install-hooks.sh" --claude --opencode --codex >/dev/null
 HOME="$F11" CLAUDE_CONFIG_DIR="$F11/sym" "$ROOT/install-hooks.sh" --claude >/dev/null)
assert_eq "F11: claude/opencode/codex/symlink keep mode 600" "600 600 600 600 yes" \
  "$(modeof "$F11/.claude/settings.json") $(modeof "$F11/.config/opencode/opencode.json") $(modeof "$F11/.codex/hooks.json") $(modeof "$F11/dot/settings.json") $([ -L "$F11/sym/settings.json" ] && echo yes || echo no)"

# F19: unrelated skill symlinks are never replaced on install or removed on uninstall.
F19="$T/f19"; mkdir -p "$F19/.claude/skills" "$F19/custom" "$F19/cwd/sub"
ln -s "$ROOT" "$F19/cwd/ab"
ln -s "$F19/custom" "$F19/.claude/skills/agent-bus"
ln -s "../ab/skills/handoff" "$F19/.claude/skills/handoff"
(cd "$F19/cwd/sub" && HOME="$F19" "$ROOT/install-hooks.sh" --claude >/dev/null 2>&1)
assert_eq "F19: unrelated symlinks kept on install" "$F19/custom ../ab/skills/handoff" \
  "$(readlink "$F19/.claude/skills/agent-bus") $(readlink "$F19/.claude/skills/handoff")"
(cd "$F19/cwd/sub" && HOME="$F19" "$ROOT/install-hooks.sh" --claude --uninstall >/dev/null 2>&1)
assert_eq "F19: unrelated symlinks kept on uninstall" "$F19/custom ../ab/skills/handoff" \
  "$(readlink "$F19/.claude/skills/agent-bus" 2>/dev/null || echo missing) $(readlink "$F19/.claude/skills/handoff" 2>/dev/null || echo missing)"

# F10: spaces in executable path and CLAUDE_CONFIG_DIR work without splitting.
F10="$T/f10"; mkdir -p "$F10/my bin" "$F10/cfg with space"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >"%s/ran.txt"\n' "$F10" >"$F10/my bin/agent-bus"
chmod +x "$F10/my bin/agent-bus"
(cd "$F10" && HOME="$F10" CLAUDE_CONFIG_DIR="$F10/cfg with space" AGENT_BUS_BIN="$F10/my bin/agent-bus" "$ROOT/install-hooks.sh" --claude >/dev/null)
/bin/sh -c "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$F10/cfg with space/settings.json")"
assert_eq "F10: claude hook runs binary whose path has spaces" "digest" "$(cat "$F10/ran.txt" 2>/dev/null || echo missing)"
assert_eq "F10: skill lands in spaced config dir" "$ROOT/skills/agent-bus" "$(readlink "$F10/cfg with space/skills/agent-bus" 2>/dev/null || echo missing)"
assert_eq "F10: no stray word-split dirs created" "no" "$([ -e "$F10/cfg" ] || [ -e "$F10/with" ] && echo yes || echo no)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
((fail == 0))
