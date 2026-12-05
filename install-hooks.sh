#!/usr/bin/env bash
# Wire agent-bus into Claude Code (hooks), OpenCode (plugin), and Codex (lifecycle + queue).
#
# Idempotent: every managed hook command carries the agent-bus-managed marker
# and is stripped before re-adding. Each config is backed up once, next to
# itself, before the first write.
#
# Usage: install-hooks.sh [--claude] [--opencode] [--codex] [--antigravity] [--pi] [--uninstall] [--remove-legacy]
#   Each host also gets the /agent-bus skill (linked from skills/agent-bus).
#   default: --claude --opencode
#   --remove-legacy strips hooks a v1 install left in Codex and Cursor configs.
set -euo pipefail

MARKER='# agent-bus-managed'
CODEX_MARKER='# agent-bus-codex-managed'
ROOT="$(cd "$(dirname "$0")" && pwd)"
# Hooks and skills must outlive an upgrade: when this copy is the installer's
# current version, or a Homebrew keg, point them at the stable path instead.
stable_root() {
  local real share="${AGENT_BUS_INSTALL_DIR:-$HOME/.local/share/agent-bus}"
  real=$(cd "$ROOT" && pwd -P)
  if [ -d "$share/current" ] && [ "$(cd "$share/current" && pwd -P)" = "$real" ]; then
    printf '%s' "$share/current"
  elif [[ "$real" == */Cellar/agent-bus/*/libexec ]]; then
    printf '%s' "${real%%/Cellar/*}/opt/agent-bus/libexec"
  else printf '%s' "$ROOT"; fi
}
ROOT=$(stable_root)
if [ -n "${AGENT_BUS_BIN:-}" ]; then BIN="$AGENT_BUS_BIN"
elif [ -x "$ROOT/bin/agent-bus" ]; then BIN="$ROOT/bin/agent-bus"
else BIN="$(command -v agent-bus || echo "$HOME/.local/bin/agent-bus")"; fi
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_SETTINGS="$CLAUDE_DIR/settings.json"
OPENCODE_DIR="$HOME/.config/opencode"
PLUGIN_SRC="$ROOT/plugins/agent-bus"
CODEX_SETTINGS="${AGENT_BUS_CODEX_SETTINGS:-${CODEX_HOME:-$HOME/.codex}/hooks.json}"
ANTIGRAVITY_DIR="${AGENT_BUS_ANTIGRAVITY_DIR:-$HOME/.gemini/config}"
PI_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"

# The agents on this machine, as flags. The one place hosts are detected: the
# CLI (`agent-bus hooks`, `init`) and install.sh ask here with --detect.
detect_hosts() {
  local f=''
  { [ -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" ] || command -v claude >/dev/null 2>&1; } && f="$f --claude"
  { [ -d "$HOME/.config/opencode" ] || command -v opencode >/dev/null 2>&1; } && f="$f --opencode"
  { [ -d "${CODEX_HOME:-$HOME/.codex}" ] && command -v python3 >/dev/null 2>&1; } && f="$f --codex"
  { [ -d "$ANTIGRAVITY_DIR" ] || [ -d /Applications/Antigravity.app ] || command -v agy >/dev/null 2>&1; } && f="$f --antigravity"
  { [ -d "$PI_DIR" ] || command -v pi >/dev/null 2>&1; } && f="$f --pi"
  printf '%s' "$f"
}
case " $* " in *" --detect "*) detect_hosts; echo; exit 0 ;; esac

do_claude=0 do_opencode=0 do_codex=0 do_antigravity=0 do_pi=0 uninstall=0 legacy=0
for a in "$@"; do
  case "$a" in
    --claude) do_claude=1 ;;
    --opencode) do_opencode=1 ;;
    --codex) do_codex=1 ;;
    --antigravity) do_antigravity=1 ;;
    --pi) do_pi=1 ;;
    --uninstall) uninstall=1 ;;
    --remove-legacy) legacy=1 ;;
    *) echo "unknown flag: $a" >&2; exit 1 ;;
  esac
done
((do_claude || do_opencode || do_codex || do_antigravity || do_pi || legacy)) || { do_claude=1; do_opencode=1; }

# Configs are often symlinks into a dotfiles repo; write through the link.
real() { [ -L "$1" ] && python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$1" || printf '%s' "$1"; }
backup() { [ -f "$1.agent-bus.bak" ] || cp "$1" "$1.agent-bus.bak"; }
sh_quote() {
  case "$1" in
    ''|*[!A-Za-z0-9_./:@%+=,-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}
write_json() {
  local tmp mode=''
  mkdir -p "$(dirname "$1")"
  tmp=$(mktemp "$(dirname "$1")/.$(basename "$1").tmp.XXXXXX")
  if ! jq -s 'if length == 1 and (.[0] | type == "object") then .[0] else error("expected JSON object") end' >"$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
    rm -f "$tmp"; echo "install-hooks: refusing to write empty or invalid JSON to $1" >&2; return 1
  fi
  if [ -e "$1" ]; then mode=$(stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || true)
  else mode=$(printf '%03o' $(( 8#666 & ~8#$(umask) ))); fi
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] && chmod "$mode" "$tmp"
  mv -f "$tmp" "$1"
}

# Wrapped so a bus failure can never break the host turn. VIA=hook lets
# `doctor` see that hooks fire; the tool pin keeps hooks and shell on one seat.
# The marker goes last: anywhere earlier it would comment out the fallback.
hook() { printf 'AGENT_BUS_VIA=hook AGENT_BUS_TOOL=claude %s %s %s' "$(sh_quote "$BIN")" "$1" "$MARKER"; }

strip_marked() { jq -s --arg m "$MARKER" '
  if length == 1 and (.[0] | type == "object") then .[0] else error("expected JSON object") end
  | if (.hooks != null) and (.hooks | type != "object") then error("hooks must be an object") else . end
  | if .hooks then .hooks |= with_entries(
      if (.value | type != "array") then error("hook event must be an array") else . end
      | .value |= (map(if .hooks then .hooks |= map(select((.command // "") | contains($m) | not)) else . end)
                   | map(select(((.command // "") | contains($m) | not) and ((.hooks // [1]) | length > 0)))))
    | .hooks |= with_entries(select(.value | length > 0))
  else . end'; }

add_group() { # <event> <command>
  jq --arg e "$1" --arg c "$2" '.hooks //= {} | .hooks[$e] = ((.hooks[$e] // []) + [{hooks: [{type: "command", command: $c}]}])'
}

install_claude() {
  local f out in='{}'
  f=$(real "$CLAUDE_SETTINGS")
  [ -f "$f" ] && in=$(cat "$f")
  out=$(strip_marked <<<"$in" 2>/dev/null) || { echo "claude: $f is not valid JSON — left untouched" >&2; return 1; }
  if ((!uninstall)); then
    # SessionStart and UserPromptSubmit stdout is injected into the model, so
    # the digest delivers; Stop continues the seat on work it owns.
    out=$(add_group SessionStart "AGENT_BUS_ACTIVITY=idle $(hook "digest 2>/dev/null || true")" <<<"$out")
    out=$(add_group UserPromptSubmit "$(hook "digest 2>/dev/null || true")" <<<"$out")
    out=$(add_group Stop "$(hook "stop-hook 2>/dev/null || echo '{}'")" <<<"$out")
    out=$(add_group SessionEnd "$(hook "offboard >/dev/null 2>&1 || true")" <<<"$out")
    # Live activity: a permission or question prompt means the agent waits on
    # you in its window. PostToolUse only runs the CLI while that marker exists,
    # so ordinary tool calls cost a file test, not a bus call.
    out=$(add_group Notification "$(hook "activity notify >/dev/null 2>&1 || true")" <<<"$out")
    out=$(add_group PostToolUse "[ ! -e \"\${AGENT_BUS_HOME:-\$HOME/.agents/bus}/state/waiting.\$PPID\" ] || $(hook "activity working >/dev/null 2>&1 || true")" <<<"$out")
  fi
  [ -f "$f" ] && backup "$f"
  write_json "$f" <<<"$out"
  echo "claude:   $( ((uninstall)) && echo removed || echo installed ) ($f)"
}

# OpenCode has no shell hooks; the plugin shells out to the same CLI. It is
# copied as a snapshot, so re-run after upgrading agent-bus.
install_opencode() {
  local cfg="$OPENCODE_DIR/opencode.json" dest="$OPENCODE_DIR/plugins/agent-bus" real_cfg in='{}' out
  real_cfg=$(real "$cfg")
  [ -f "$real_cfg" ] && in=$(cat "$real_cfg")
  out=$(jq -s --arg dir "$OPENCODE_DIR" --argjson add "$((!uninstall))" '
    def managed:
      ["./plugins/agent-bus","./plugins/agent-bus/","plugins/agent-bus","plugins/agent-bus/",
       "./plugins/agent-bus.ts","plugins/agent-bus.ts",
       ($dir+"/plugins/agent-bus"),($dir+"/plugins/agent-bus/"),($dir+"/plugins/agent-bus.ts"),
       ("file://"+$dir+"/plugins/agent-bus"),("file://"+$dir+"/plugins/agent-bus/"),("file://"+$dir+"/plugins/agent-bus.ts")];
    if length == 1 and (.[0] | type == "object") then .[0] else error("expected JSON object") end
    | if (.plugin != null) and (.plugin | type != "array") then error("plugin must be an array") else . end
    | managed as $m
    | .plugin = (((.plugin // []) | map(select((type == "string" and (. as $v | $m | index($v) != null)) | not)))
                 + (if $add == 1 then ["./plugins/agent-bus"] else [] end))
  ' <<<"$in" 2>/dev/null) || { echo "opencode: $real_cfg is not valid JSON — left untouched" >&2; return 1; }
  if ((!uninstall)); then
    [ -f "$PLUGIN_SRC/index.ts" ] && [ -f "$PLUGIN_SRC/package.json" ] || { echo "opencode: plugin source missing in $PLUGIN_SRC" >&2; return 1; }
  fi
  [ -f "$real_cfg" ] && backup "$real_cfg"
  write_json "$real_cfg" <<<"$out"
  rm -rf "$dest" "$OPENCODE_DIR/plugins/agent-bus.ts"
  if ((uninstall)); then echo "opencode: removed ($real_cfg)"; return 0; fi
  mkdir -p "$dest"
  cp "$PLUGIN_SRC/index.ts" "$PLUGIN_SRC/package.json" "$dest/"
  echo "opencode: installed ($dest) — restart OpenCode; config is read once at startup"
}

install_codex() {
  command -v python3 >/dev/null 2>&1 || { echo 'codex: python3 is required' >&2; return 1; }
  local f out in='{}' command event timeout
  f=$(real "$CODEX_SETTINGS")
  [ -f "$f" ] && in=$(cat "$f")
  out=$(strip_marked <<<"$in" 2>/dev/null) || { echo "codex: $f is not valid JSON — left untouched" >&2; return 1; }
  out=$(MARKER="$CODEX_MARKER" strip_marked <<<"$out" 2>/dev/null) || { echo "codex: $f is not valid JSON — left untouched" >&2; return 1; }
  if ((!uninstall)); then
    printf -v command '%q codex-hook %s' "$BIN" "$CODEX_MARKER"
    for event in SessionStart UserPromptSubmit Stop SessionEnd; do
      timeout=20; [ "$event" != SessionEnd ] || timeout=3
      out=$(jq --arg e "$event" --arg c "$command" --argjson t "$timeout" '
        .hooks //= {} | .hooks[$e] = ((.hooks[$e] // []) +
          [{hooks:[{type:"command",command:$c,timeout:$t}]}])' <<<"$out")
    done
  fi
  [ -f "$f" ] && backup "$f"
  write_json "$f" <<<"$out"
  if ((uninstall)); then
    AGENT_BUS_TOOL=codex "$BIN" codex disable-all
    echo "codex:    hooks removed and existing Codex queue registrations disabled ($f)"
  else
    echo "codex:    installed ($f) — review/trust the four agent-bus hooks in Codex /hooks"
    echo '          Existing unrelated hooks and Codex trust settings were preserved.'
  fi
}

remove_legacy() {
  local f out
  for f in "$HOME/.codex/hooks.json" "$HOME/.cursor/hooks.json"; do
    [ -f "$f" ] || continue
    f=$(real "$f")
    grep -q 'agent-bus' "$f" || continue
    out=$(strip_marked <"$f" 2>/dev/null) || { echo "legacy: $f is not valid JSON — left untouched" >&2; return 1; }
    backup "$f"; write_json "$f" <<<"$out"
    echo "legacy:   removed agent-bus hooks from $f"
  done
}

is_our_skill_link() { # dir/name name
  local dest="$1" name="$2" target real_src share cand='' root p
  [ -L "$dest" ] || return 1
  target=$(readlink "$dest") || return 1
  target="${target%/}"
  share="${AGENT_BUS_INSTALL_DIR:-$HOME/.local/share/agent-bus}"; share="${share%/}"
  [ "$target" = "$ROOT/skills/$name" ] && return 0
  real_src=$(cd "$ROOT/skills/$name" 2>/dev/null && pwd -P || true)
  [ -d "$dest" ] && cand=$(cd "$dest" 2>/dev/null && pwd -P || true)
  [ -n "$real_src" ] && { [ "$target" = "$real_src" ] || [ "$cand" = "$real_src" ]; } && return 0
  case "$target" in
    "$share/current/skills/$name"|"$share/versions/"*"/skills/$name") return 0 ;;
    */opt/agent-bus/libexec/skills/"$name"|*/Cellar/agent-bus/*/libexec/skills/"$name") return 0 ;;
  esac
  for p in "$target" "$cand"; do
    case "$p" in
      /*/skills/"$name")
        root="${p%/skills/"$name"}"
        [ -f "$root/install-hooks.sh" ] && [ -x "$root/bin/agent-bus" ] && return 0 ;;
    esac
  done
  return 1
}

# The /agent-bus skill, linked (not copied) so `git pull` keeps it current.
# Claude Code reads its config dir's skills (CLAUDE_CONFIG_DIR, else ~/.claude);
# OpenCode reads ~/.claude/skills; Codex reads its own.
# The old `handoff` name is linked too, but never over something already there.
link_skill() { # dir name
  local dest="$1/$2" src="$ROOT/skills/$2"
  [ -d "$src" ] || return 0
  if ((uninstall)); then
    if is_our_skill_link "$dest" "$2"; then rm -f "$dest"; echo "skill:    removed $dest"; fi
    return 0
  fi
  mkdir -p "$1"
  if [ -L "$dest" ]; then
    if is_our_skill_link "$dest" "$2"; then ln -sfn "$src" "$dest"
    else [ "$2" = agent-bus ] && echo "skill:    $dest exists and is not ours — left alone" >&2; return 0; fi
  elif [ -e "$dest" ]; then
    [ "$2" = agent-bus ] && echo "skill:    $dest exists and is not ours — left alone" >&2
    return 0
  else ln -s "$src" "$dest"; fi
  [ "$2" = agent-bus ] && echo "skill:    /agent-bus installed ($dest)"
  return 0
}
# Antigravity (desktop app, IDE and agy CLI) discovers plugins in
# ~/.gemini/config/plugins/<name>/ by their plugin.json. Hooks run via sh -c
# with the app's environment, so the command carries this PATH and the CLI's
# absolute path.
install_antigravity() {
  local dest="$ANTIGRAVITY_DIR/plugins/agent-bus" ev cmd
  rm -rf "$dest"
  if ((uninstall)); then echo "antigravity: removed ($dest)"; return 0; fi
  mkdir -p "$dest/skills/agent-bus"
  jq -n --arg v "$("$BIN" version 2>/dev/null | awk '{print $2; exit}')" '{name: "agent-bus", version: ($v | if . == "" then "0.0.0" else . end), description: "agent-bus delivery: packets for this agent at session start, before model calls, and when a turn ends with work waiting"}' >"$dest/plugin.json"
  cp "$ROOT/skills/agent-bus/SKILL.md" "$dest/skills/agent-bus/SKILL.md" 2>/dev/null || true
  sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }   # POSIX sh quoting
  # A clean PATH: where jq and git live, then the usual system dirs.
  local p='' t
  for t in jq git; do t=$(command -v "$t" 2>/dev/null) && p="$p${p:+:}$(dirname "$t")"; done
  p="$p${p:+:}/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  cmd() { printf 'PATH=%s %s antigravity-hook %s || echo "{}"' "$(sq "$p")" "$(sq "$BIN")" "$1"; }
  jq -n --arg s "$(cmd session-start)" --arg p "$(cmd pre-invocation)" --arg t "$(cmd stop)" '{
    "agent-bus": {
      SessionStart: [{type: "command", command: $s, timeout: 20}],
      PreInvocation: [{type: "command", command: $p, timeout: 20}],
      Stop: [{type: "command", command: $t, timeout: 20}]
    }}' >"$dest/hooks.json"
  # The waker sidecar: run by the app, it wakes idle conversations with
  # agentapi send-message when a packet waits for them.
  mkdir -p "$dest/sidecars/waker"
  jq -n --arg c "PATH=$(sq "$p") exec $(sq "$BIN") antigravity-waker" '{
    command: "/bin/sh", args: ["-c", $c], restart_policy: "always",
    display_name: "agent-bus waker",
    description: "Wakes an idle conversation when an agent-bus packet waits for it (agentapi send-message).",
    agent_permissions: {allows_user_interactions: false}}' >"$dest/sidecars/waker/sidecar.json"
  echo "antigravity: installed ($dest) — new conversations pick it up"
}

# Pi loads ~/.pi/agent/extensions/<name>/ by its package.json, and skills from
# ~/.pi/agent/skills/. Copied as a snapshot: re-run after upgrading agent-bus.
install_pi() {
  local dest="$PI_DIR/extensions/agent-bus"
  rm -rf "$dest"
  if ((uninstall)); then echo "pi:       removed ($dest)"; return 0; fi
  mkdir -p "$dest"
  cp "$ROOT/plugins/agent-bus-pi/index.ts" "$ROOT/plugins/agent-bus-pi/package.json" "$dest/"
  echo "pi:       installed ($dest) — new sessions load it; /reload in a running one"
}

install_skills() {
  local dirs=() d
  ((do_claude)) && dirs+=("$CLAUDE_DIR/skills")
  ((do_opencode)) && { ((!do_claude)) || [ "$CLAUDE_DIR" != "$HOME/.claude" ]; } && dirs+=("$HOME/.claude/skills")
  ((do_codex)) && dirs+=("${CODEX_HOME:-$HOME/.codex}/skills")
  ((do_pi)) && dirs+=("$PI_DIR/skills")
  for d in "${dirs[@]+"${dirs[@]}"}"; do link_skill "$d" agent-bus; link_skill "$d" handoff; done
}

((do_claude)) && install_claude
((do_opencode)) && install_opencode
((do_codex)) && install_codex
((do_antigravity)) && install_antigravity
((do_pi)) && install_pi
install_skills
((legacy)) && remove_legacy
exit 0
