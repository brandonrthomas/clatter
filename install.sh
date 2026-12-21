#!/usr/bin/env bash
# Clatter installer — idempotent, safe to re-run.
# Installs to ~/.claude/clatter, adds the /clat command + SessionStart/End hooks, and
# enables the relay + cleanup timer as systemd --user services.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${CLATTER_ROOT:-$HOME/.claude/clatter}"
CMDS="$HOME/.claude/commands"
UNITS="$HOME/.config/systemd/user"
SETTINGS="$HOME/.claude/settings.json"

say() { printf '  %s\n' "$*"; }
echo "Clatter installer"

# --- dependencies ---
missing=""
for c in jq tmux; do command -v "$c" >/dev/null 2>&1 || missing="$missing $c"; done
if [ -n "$missing" ]; then
  echo "Missing dependencies:$missing" >&2
  echo "Install them first, e.g.:  sudo apt install jq tmux" >&2
  exit 1
fi
command -v inotifywait >/dev/null 2>&1 || echo "  note: inotify-tools absent — the relay will poll (slightly higher latency)."
command -v systemctl >/dev/null 2>&1 || { echo "systemctl not found (this installer targets systemd --user)." >&2; exit 1; }

# --- 1) code ---
mkdir -p "$DEST/scripts" "$DEST/relay" "$DEST/mailbox" "$DEST/registry" "$CMDS" "$UNITS"
cp "$SRC"/scripts/*.sh "$DEST/scripts/"
cp "$SRC"/relay/*.sh   "$DEST/relay/"
chmod +x "$DEST"/scripts/*.sh "$DEST"/relay/*.sh
cp "$SRC"/commands/clat.md "$CMDS/"
cp "$SRC"/systemd/clatter-*.service "$SRC"/systemd/clatter-*.timer "$UNITS/"
[ -f "$DEST/manual-patterns" ] || cp "$SRC/manual-patterns.example" "$DEST/manual-patterns"
[ -f "$DEST/peers" ]           || cp "$SRC/peers.example"           "$DEST/peers"
say "code -> $DEST"

# --- 1b) pi coding agent (optional): copy the extension and register it with pi, if pi is here ---
mkdir -p "$DEST/pi"; cp "$SRC"/pi/clatter.ts "$DEST/pi/"
if command -v pi >/dev/null 2>&1; then
  if pi install "$DEST/pi/clatter.ts" >/dev/null; then
    say "pi extension -> $DEST/pi/clatter.ts (pi sessions join the bus in manual mode)"
  else
    say "WARN: 'pi install' failed — pi sessions will NOT join the bus. Retry: pi install $DEST/pi/clatter.ts"
  fi
fi

# --- 1c) agy / Antigravity CLI (optional, if ~/.gemini/config exists): /clat skill + SessionStart hook ---
GEM="$HOME/.gemini/config"
if [ -d "$GEM" ]; then
  mkdir -p "$GEM/skills/clat"; cp "$SRC"/gemini/skills/clat/SKILL.md "$GEM/skills/clat/"
  [ -f "$GEM/hooks.json" ] || echo '{}' > "$GEM/hooks.json"
  cp "$GEM/hooks.json" "$GEM/hooks.json.bak-$(date +%Y%m%d-%H%M%S)"
  # agy hooks fail closed; bus-hook-register.sh always exits 0 with valid JSON.
  jq --arg reg "bash $DEST/scripts/bus-hook-register.sh" \
    '.clatter = {"SessionStart":[{"type":"command","command":$reg}]}' \
    "$GEM/hooks.json" > "$GEM/hooks.json.tmp" && mv "$GEM/hooks.json.tmp" "$GEM/hooks.json"
  say "agy: /clat skill + SessionStart hook -> $GEM (backup saved alongside)"
fi

# --- 2) hooks (merge into settings.json, preserving everything else; back up first) ---
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp "$SETTINGS" "$SETTINGS.bak-$(date +%Y%m%d-%H%M%S)"
REG="bash $DEST/scripts/bus-hook-register.sh"
DEREG="bash $DEST/scripts/bus-hook-deregister.sh"
# Append our hooks WITHOUT clobbering the user's other SessionStart/End hooks; dedup on re-run.
HOOKS_JQ='
  def put($ev; $c):
    .hooks[$ev] = (((.hooks[$ev] // [])
      | map(select(.hooks | map(.command) | index($c) | not)))
      + [{"hooks":[{"type":"command","command":$c}]}]);
  put("SessionStart"; $reg) | put("SessionEnd"; $dereg)'
jq --arg reg "$REG" --arg dereg "$DEREG" "$HOOKS_JQ" "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
say "hooks -> $SETTINGS (backup saved alongside)"

# --- 2b) Codex (optional, if ~/.codex exists): the same hooks, in its Claude-shaped hooks.json ---
CX="${CODEX_HOME:-$HOME/.codex}"
if [ -d "$CX" ]; then
  [ -f "$CX/hooks.json" ] || echo '{}' > "$CX/hooks.json"
  cp "$CX/hooks.json" "$CX/hooks.json.bak-$(date +%Y%m%d-%H%M%S)"
  jq --arg reg "$REG" --arg dereg "$DEREG" "$HOOKS_JQ" "$CX/hooks.json" > "$CX/hooks.json.tmp" && mv "$CX/hooks.json.tmp" "$CX/hooks.json"
  say "codex: hooks -> $CX/hooks.json (backup saved; Codex asks you to trust them at its next start)"
  mkdir -p "$CX/skills/clat"; cp "$SRC"/codex/skills/clat/SKILL.md "$CX/skills/clat/"
  say "codex: \$clat skill -> $CX/skills/clat"
  say "codex: bus.sh must run outside Codex's sandbox, so Codex asks before each bus.sh command;"
  say "       answer 'don't ask again' (p) once per subcommand to stop the prompts."
fi

# --- 3) services ---
systemctl --user daemon-reload
systemctl --user enable --now clatter-relay.service
systemctl --user enable --now clatter-cleanup.timer
say "enabled clatter-relay.service + clatter-cleanup.timer"

echo
echo "Done. New sessions auto-register; existing ones join when you restart or 'claude -c' them."
echo "Try it:  open two Claude Code sessions, then in one run  /clat peers  and  /clat ask <other> \"hi\""
echo "Sensitive workspaces: add globs to  $DEST/manual-patterns  (see manual-patterns.example)."
