#!/usr/bin/env bash
# Shared paths + helpers for Clatter. Sourced by every bus-*.sh and the relay.
#
# Identity model: the STABLE key for a session is its Claude **sessionId** (a UUID) — used for the
# registry filename and the mailbox directory, so it never changes. The human **name** is resolved
# LIVE from Claude's own per-session file (~/.claude/sessions/<pid>.json, which Claude updates on
# /rename), so names can change in real time without re-keying any mailbox.

BUS_ROOT="${CLATTER_ROOT:-$HOME/.claude/clatter}"
BUS_REG="$BUS_ROOT/registry"          # <sessionId>.json  (stable key)
BUS_MBX="$BUS_ROOT/mailbox"           # <sessionId>/
BUS_SELF_MACHINE="${CLATTER_MACHINE:-$(hostname -s)}"
# Claude Code's live per-session files (name/sessionId/status), keyed by pid. Overridable for tests.
BUS_CC_SESSIONS="${CLATTER_SESSIONS_DIR:-$HOME/.claude/sessions}"
# Claude Code's transcripts (projects/<escaped-cwd>/<sessionId>.jsonl). Renames — local AND from the
# web UI — are appended here as {"type":"custom-title","customTitle":"…"} records, so the latest
# such record is the authoritative live name (the session file's .name lags on web renames).
BUS_CC_PROJECTS="${CLATTER_PROJECTS_DIR:-$HOME/.claude/projects}"
# ssh for cross-machine ops; timeout tolerates a cold Tailscale connect. Never prompts.
BUS_SSH="ssh -o BatchMode=yes -o ConnectTimeout=${CLATTER_SSH_TIMEOUT:-8}"

# Walk up the process tree from $1 (default $$) to the nearest `claude` process; echo its pid.
bus_find_claude_pid() {
  local pid="${1:-$$}" args ppid
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    case "$args" in
      claude|claude\ *|*/claude|*/claude\ *) echo "$pid"; return 0 ;;
    esac
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -z "$ppid" ] && break
    pid="$ppid"
  done
  return 1
}

# Walk up from $1 (default $$) to the nearest bus participant and echo "<harness> <pid>": a `claude`
# process ("claude"), a `pi` process ("pi", the pi coding agent; its Clatter extension registers
# that pid) or an `antigravity` process ("agy", the Antigravity CLI: its `agy` wrapper execs that
# binary, and its shell tool's commands are its children), or a `codex` process ("codex", the Codex CLI
# pane: it runs its hooks and its unsandboxed commands; its shared `codex app-server` daemon matches
# too, but no entry holds that pid). The NEAREST ancestor wins, so a claude started inside pi (or agy
# inside claude) keeps its own identity. Identity is never taken from an env var or flag: callers
# can't choose who they are.
bus_find_self() {
  local pid="${1:-$$}" args prog ppid
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    # Match the program name only (or the script a `node` runs, e.g. pi's #!/usr/bin/env node), never
    # text further along: bus.sh's own args carry the message, which may mention any path.
    prog="${args%% *}"
    case "$prog" in node|*/node) prog="${args#"$prog"}"; prog="${prog# }"; prog="${prog%% *}" ;; esac
    case "$prog" in
      claude|*/claude) echo "claude $pid"; return 0 ;;
      pi|*/pi) echo "pi $pid"; return 0 ;;
      antigravity|*/antigravity) echo "agy $pid"; return 0 ;;
      codex|*/codex) echo "codex $pid"; return 0 ;;
    esac
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -z "$ppid" ] && break
    pid="$ppid"
  done
  return 1
}

# pid -> /dev/pts/N ; empty/fail if none
bus_pid_to_tty() {
  local t; t=$(ps -o tty= -p "$1" 2>/dev/null | tr -d ' ')
  if [ -z "$t" ] || [ "$t" = "?" ]; then return 1; fi
  echo "/dev/$t"
}

# tty -> tmux pane id (%N), resolved live
bus_tty_to_pane() {
  tmux list-panes -a -F '#{pane_tty} #{pane_id}' 2>/dev/null | awk -v t="$1" '$1==t{print $2; exit}'
}

bus_alive() { kill -0 "$1" 2>/dev/null; }

# --- Claude session-file lookups (the live source of truth for name + sessionId) ---
# NB: `|| true` so a missing/unreadable session file yields empty (never a non-zero exit that would
# abort a caller running under `set -e`, e.g. `from="$(bus_name_of_pid …)"`).
bus_name_of_pid()      { jq -r '.name // empty'      "$BUS_CC_SESSIONS/$1.json" 2>/dev/null || true; }
bus_sessionid_of_pid() { jq -r '.sessionId // empty' "$BUS_CC_SESSIONS/$1.json" 2>/dev/null || true; }

# Is $1 a sessionId (UUID) rather than a human name?  (36-ish chars, only hex + hyphen)
bus_is_uuid() {
  local s="$1"
  [ ${#s} -ge 32 ] && [ -z "${s//[0-9a-fA-F-]/}" ] && case "$s" in *-*-*-*-*) return 0 ;; esac
  return 1
}

# An agy process's conversation lock: <data dir>/presence/<conversation id>.lock, which it holds open
# from its first message on (also after -c). Echoes the lock's path; fails if it holds none yet.
bus_agy_lock_of_pid() {
  local fd t
  for fd in /proc/"$1"/fd/*; do
    t="$(readlink "$fd" 2>/dev/null)" || continue
    case "$t" in */presence/*.lock) bus_is_uuid "$(basename "$t" .lock)" && { printf '%s\n' "$t"; return 0; } ;; esac
  done
  return 1
}

# This session's own sessionId: via its claude pid's Claude session file, else its registry entry.
# Under pi (see bus_find_self) it's the registry entry the pi extension wrote for that pid. Under agy
# it's the conversation id of the lock the agy process holds (so it needs no registry entry). Under
# codex it's the registered thread that ran the command (bus_codex_thread). (A command inside Codex's
# sandbox has its own pid namespace, so it finds no codex ancestor and has no identity: bus.sh must
# run outside that sandbox, where its commands are the codex process's children.)

# The Codex thread that ran process $1, whose codex ancestor is $2. From codex-cli 0.179 one shared
# `codex app-server` daemon runs every pane's hooks and commands, so its pid says nothing about which
# session is calling. Codex puts CODEX_THREAD_ID on each command it launches; read it from that command
# (codex's direct child), not from our own env, which another harness started under Codex would inherit.
bus_codex_thread() {
  local pid="$1" pp t
  while pp="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"; [ -n "$pp" ] && [ "$pp" -gt 1 ]; do
    if [ "$pp" = "$2" ]; then
      t="$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ" | sed -n 's/^CODEX_THREAD_ID=//p' | head -1)"
      case "$t" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
      echo "$t"; return 0
    fi
    pid="$pp"
  done
  return 1
}
bus_codex_is_daemon() { local sub; read -r _ sub _ < <(ps -o args= -p "$1" 2>/dev/null) || true; [ "${sub:-}" = app-server ]; }
# Thread $1's rollout (its log): the one written last, as a long thread has several.
bus_codex_rollout() {
  find "${CODEX_HOME:-$HOME/.codex}/sessions" \( -name "rollout-*-$1.jsonl" -o -name "rollout-*-$1_*.jsonl" \) \
    -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-
}
# Is thread $1 in the middle of a turn? Only a clear yes counts: no log, or one silent for 30 minutes
# (a crash, or a very long command), is a no.
bus_codex_mid_turn() {
  local f last; f="$(bus_codex_rollout "$1")"
  [ -n "$f" ] && [ -n "$(find "$f" -mmin -30 2>/dev/null)" ] || return 1
  last="$(tac "$f" 2>/dev/null | grep -am1 -oE '"payload":\{"type":"(task_started|task_complete|turn_aborted)"' || true)"
  case "$last" in *task_started*) return 0 ;; *) return 1 ;; esac
}
# Subagent threads (Guardian, spawned agents) aren't sessions. $1 = the thread's rollout file.
bus_codex_is_subagent() { head -n1 "$1" 2>/dev/null | jq -e '.payload.source | objects | has("subagent")' >/dev/null 2>&1; }

bus_self_sid() {
  local self harness pid sid f
  self="$(bus_find_self "${1:-$$}" || true)"; [ -n "$self" ] || return 1
  harness="${self%% *}"; pid="${self#* }"
  if [ "$harness" = "agy" ]; then
    f="$(bus_agy_lock_of_pid "$pid")" || return 1
    basename "$f" .lock; return 0
  fi
  if [ "$harness" = "codex" ]; then
    if sid="$(bus_codex_thread "${1:-$$}" "$pid")"; then
      [ "$(jq -r '.harness // ""' "$BUS_REG/$sid.json" 2>/dev/null)" = codex ] || return 1
      echo "$sid"; return 0
    fi
    bus_codex_is_daemon "$pid" && return 1   # shared by every pane: its pid can't say who's calling
  fi
  if [ "$harness" = "pi" ] || [ "$harness" = "codex" ]; then
    for f in "$BUS_REG"/*.json; do
      [ -e "$f" ] || continue
      [ "$(jq -r '.pid' "$f" 2>/dev/null)" = "$pid" ] || continue
      [ "$(jq -r '.harness // "claude"' "$f" 2>/dev/null)" = "$harness" ] || continue
      jq -r '.sessionId' "$f"; return 0
    done
    return 1
  fi
  sid="$(bus_sessionid_of_pid "$pid")"; [ -n "$sid" ] && { echo "$sid"; return 0; }
  for f in "$BUS_REG"/*.json; do
    [ -e "$f" ] || continue
    [ "$(jq -r '.pid' "$f" 2>/dev/null)" = "$pid" ] && { jq -r '.sessionId' "$f"; return 0; }
  done
  return 1
}

# Latest custom-title (the current name) from a session's transcript, keyed by sessionId. Empty if
# none. Captures both local /rename and web-UI renames. Only genuine records count: `fromjson?`
# parses each candidate line and `select(.type=="custom-title")` ignores prose that merely mentions
# the string (and skips any truncated tail line). Reads the tail first (renames are recent) for
# speed, falling back to the whole file only if the tail has no title.
_bus_titles() {   # stdin: transcript lines -> stdout: custom-title values, in order
  grep -a '"type":"custom-title"' | jq -Rrc 'fromjson? | select(.type=="custom-title") | .customTitle' 2>/dev/null
}
bus_title_of_sid() {
  local sid="$1" g t
  [ -n "$sid" ] || return 0
  for g in "$BUS_CC_PROJECTS"/*/"$sid.jsonl"; do
    [ -e "$g" ] || continue
    t="$(tail -c 262144 "$g" 2>/dev/null | _bus_titles | tail -1 || true)"
    [ -n "$t" ] || t="$(_bus_titles < "$g" 2>/dev/null | tail -1 || true)"
    printf '%s' "$t"
    return 0
  done
}

# A pi session's current name: the latest `session_info` record in its session file (pi writes one
# on /name or setSessionName; a record with no name clears it). Empty if unnamed.
bus_pi_name_of_file() {
  [ -f "$1" ] || return 0
  grep -a '"type":"session_info"' "$1" 2>/dev/null \
    | jq -Rr 'fromjson? | select(.type=="session_info") | (.name // "")' 2>/dev/null | tail -1 || true
}

# An agy conversation's title: title:"…" in its annotations/<id>.pbtxt (empty if none yet).
bus_agy_title_of_file() {
  [ -f "$1" ] || return 0
  head -c 65536 "$1" 2>/dev/null | grep -ao 'title:"\([^"\\]\|\\.\)*"' | head -1 \
    | sed 's/^title:"//; s/"$//; s/\\\(["\\]\)/\1/g' || true
}

# A Codex thread's name (Codex's title, or /rename's): the last session_index.jsonl record for it.
bus_codex_name_of_sid() {
  local idx="${CODEX_HOME:-$HOME/.codex}/session_index.jsonl"
  [ -n "$1" ] && [ -f "$idx" ] || return 0
  grep -aF "\"$1\"" "$idx" 2>/dev/null \
    | jq -Rr --arg id "$1" 'fromjson? | select(.id==$id) | (.thread_name // "")' 2>/dev/null | tail -1 || true
}

# CLATTER_NAME from the environment process $1 was started with (set by whoever launched the pane;
# the session's own commands can't change it). Only that one variable is ever read out.
bus_launch_name_of_pid() {
  tr '\0' '\n' 2>/dev/null < "/proc/$1/environ" | sed -n 's/^CLATTER_NAME=//p' | head -1 || true
}

# Live name resolution order: transcript custom-title > Claude session-file .name > cwd basename.
# pi sessions (registry harness=="pi"): pi session-file name > cwd basename.
# agy sessions: CLATTER_NAME at launch > conversation title (sessionFile = its .pbtxt) > cwd basename.
# codex sessions: CLATTER_NAME at launch > thread name in $CODEX_HOME/session_index.jsonl > cwd basename.
# For a registry entry file:
bus_display_name() {   # $1 = path to registry <sessionId>.json
  local sid pid cwd harness n=""
  sid="$(jq -r '.sessionId' "$1" 2>/dev/null || true)"
  pid="$(jq -r '.pid' "$1" 2>/dev/null || true)"
  cwd="$(jq -r '.cwd // ""' "$1" 2>/dev/null || true)"
  harness="$(jq -r '.harness // "claude"' "$1" 2>/dev/null || true)"
  if [ "$harness" = "pi" ]; then
    n="$(bus_pi_name_of_file "$(jq -r '.sessionFile // ""' "$1" 2>/dev/null || true)")"
  elif [ "$harness" = "agy" ]; then
    n="$(bus_launch_name_of_pid "$pid")"
    [ -n "$n" ] || n="$(bus_agy_title_of_file "$(jq -r '.sessionFile // ""' "$1" 2>/dev/null || true)")"
  elif [ "$harness" = "codex" ]; then
    n="$(bus_launch_name_of_pid "$pid")"
    [ -n "$n" ] || n="$(bus_codex_name_of_sid "$sid")"
  else
    [ -n "$sid" ] && n="$(bus_title_of_sid "$sid")"
    [ -n "$n" ] || n="$(bus_name_of_pid "$pid")"
  fi
  [ -n "$n" ] || { [ -n "$cwd" ] && n="$(basename "$cwd")"; }
  [ -n "$n" ] || n="$sid"
  printf '%s\n' "$n"
}

# This session's own live name (same resolution order).
bus_self_name() {
  local pid sid n=""
  sid="$(bus_self_sid || true)"
  case "$(bus_find_self "$$" || true)" in
    pi\ *|agy\ *|codex\ *)
      [ -n "$sid" ] && [ -f "$BUS_REG/$sid.json" ] && { bus_display_name "$BUS_REG/$sid.json"; return 0; }
      basename "$(pwd)"; return 0 ;;
  esac
  pid="$(bus_find_claude_pid "$$" || true)"
  [ -n "$sid" ] && n="$(bus_title_of_sid "$sid")"
  [ -n "$n" ] || n="$(bus_name_of_pid "$pid")"
  [ -n "$n" ] || n="$(basename "$(pwd)")"
  printf '%s\n' "$n"
}

# --- manual-mode guard helpers -------------------------------------------------------------
# Does cwd $1 match any glob in the manual-patterns file? 0 = yes. Shared by the register hook
# and `clat doctor` so they can never disagree about what the guard covers.
bus_manual_pattern_match() {
  local cwd="$1" pat_file="$BUS_ROOT/manual-patterns" pat
  [ -f "$pat_file" ] || return 1
  while IFS= read -r pat; do
    [ -z "$pat" ] && continue; case "$pat" in \#*) continue ;; esac
    # shellcheck disable=SC2254  # glob from a trusted local config, matched against a path
    case "$cwd" in $pat) return 0 ;; esac
  done < "$pat_file"
  return 1
}

# 0 (true) if manual-patterns has at least one active glob but NONE match any live session's cwd
# — i.e. the guard is set yet protecting nothing (it fails OPEN, silently). Used to warn loudly.
bus_manual_patterns_orphaned() {
  local pat_file="$BUS_ROOT/manual-patterns" f cwd
  [ -f "$pat_file" ] || return 1
  grep -qE '^[[:space:]]*[^#[:space:]]' "$pat_file" || return 1   # any non-comment glob?
  for f in "$BUS_REG"/*.json; do
    [ -e "$f" ] || continue
    bus_alive "$(jq -r '.pid' "$f" 2>/dev/null)" || continue
    cwd="$(jq -r '.cwd // ""' "$f" 2>/dev/null)"
    bus_manual_pattern_match "$cwd" && return 1                   # something matches -> not orphaned
  done
  return 0
}

# --- name disambiguation -------------------------------------------------------------------
# Emit one line per LIVE LOCAL session:  <sid>\t<pid>\t<mode>\t<unique-name>
# When several live sessions resolve to the same name, the earliest (by started, then sessionId)
# keeps the bare name and the rest get -2/-3/... suffixes. These suffixes are display/addressing
# only — delivery is always keyed by sessionId, so a shifting suffix never misroutes a message.
bus_local_roster() {
  local f sid pid mode started base
  {
    for f in "$BUS_REG"/*.json; do
      [ -e "$f" ] || continue
      pid="$(jq -r '.pid' "$f" 2>/dev/null)"; bus_alive "$pid" || continue
      sid="$(jq -r '.sessionId' "$f" 2>/dev/null)"
      mode="$(jq -r '.mode // "auto"' "$f" 2>/dev/null)"
      started="$(jq -r '.started // ""' "$f" 2>/dev/null)"
      base="$(bus_display_name "$f")"; base="${base//$'\t'/ }"; base="${base//$'\n'/ }"
      printf '%s\t%s\t%s\t%s\t%s\n' "$started" "$sid" "$pid" "$mode" "$base"
    done
  } | sort -t"$(printf '\t')" -k1,1 -k2,2 | awk -F'\t' '
    { n = ++cnt[$5]; name = (n==1 ? $5 : $5 "-" n)
      printf "%s\t%s\t%s\t%s\n", $2, $3, $4, name }'
}

# This session's own disambiguated (unique) bus name, given its sessionId. Empty if not live.
bus_unique_name_of_sid() {
  bus_local_roster | awk -F'\t' -v s="$1" '$1==s{print $4; exit}'
}

# --- pane state (relay safety: never press Enter on a dialog or on someone's draft) ---------
# Claude Code's input box is a `❯` line at column 0 with a full-width `─` rule directly above AND
# below it (the top rule may carry the session name: "──── clatter ─"). Dialogs — tool-permission
# prompts, /model, etc. — REPLACE that box; their option cursor is indented (" ❯ 1. Yes") and has no
# rule beneath it. Verified live 2026-09-30 against busy, idle, half-typed, /model and permission
# screens. stdin: `tmux capture-pane -p` text. Prints the input line's text ("" for an empty prompt)
# and returns 0, or returns 1 if no clean single-line input box is on screen. The prompt is drawn as
# `❯` + NO-BREAK SPACE (U+00A0), so NBSPs are normalized to plain spaces first.
bus_screen_input_line() {
  awk '
    function rule(s) { return (s ~ /^───/ && s ~ /─$/) }
    { gsub(/\302\240/, " "); sub(/[ \t]+$/, ""); l[NR] = $0 }
    END {
      for (i = NR - 1; i >= 2; i--)
        if ((l[i] ~ /^❯$/ || l[i] ~ /^❯ /) && rule(l[i-1]) && rule(l[i+1])) {
          t = l[i]; sub(/^❯ ?/, "", t); print t; exit 0
        }
      exit 1
    }'
}

# agy's input box, from agy 1.5.8 screens (captures in test/fixtures/tui/): a ">"
# line at column 0 between two `─` rules. Unlike Claude's, the box stays drawn while agy works, so
# a braille spinner row ("⣾  Generating...") anywhere means busy; a live menu (approval, trust,
# /model, the slash list) shows a "↑/↓ Navigate" hint below the box, or replaces it. An empty box
# shows a placeholder, printed as "". With $1 = "idle" the bottom row must also be agy's idle hint
# ("? for shortcuts"; busy and menus show "esc to cancel"). Same output contract as
# bus_screen_input_line. Run bytewise (C locale) so the UTF-8 byte patterns match in any locale.
bus_agy_screen_input_line() {
  LC_ALL=C awk -v want_idle="${1:-}" '
    function rule(s) { return (s ~ /^───/ && s ~ /─$/) }
    { gsub(/\302\240/, " "); sub(/[ \t]+$/, ""); l[NR] = $0 }
    END {
      for (i = NR - 1; i >= 2; i--)
        if ((l[i] == ">" || l[i] ~ /^> /) && rule(l[i-1]) && rule(l[i+1])) break
      if (i < 2) exit 1
      for (j = 1; j <= NR; j++) if (l[j] ~ /^\342[\240-\243][\200-\277]  [^ ]/) exit 1
      for (j = i + 2; j <= NR; j++) if (index(l[j], "↑/↓ Navigate")) exit 1
      if (want_idle != "") {
        for (j = NR; j > i + 1 && l[j] == ""; j--) ;
        if (j <= i + 1 || l[j] !~ /^\? for shortcuts/) exit 1
      }
      t = l[i]; sub(/^> ?/, "", t)
      # shortcut: only the Auto-mode placeholder is known; other modes read as a draft (defer), add them when seen
      if (t == "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)") t = ""
      print t; exit 0
    }'
}

# --- registration lifecycle ----------------------------------------------------------------
# Classify a session's mode: manual if its cwd matches a manual-pattern OR it isn't in a tmux pane
# (nothing for the relay to wake); auto otherwise. $1 = cwd, $2 = claude pid. Shared by the
# SessionStart hook and the self-heal path so they always agree.
bus_classify_mode() {
  local cwd="$1" pid="$2" tty pane
  bus_manual_pattern_match "$cwd" && { printf 'manual\n'; return 0; }
  bus_codex_is_daemon "$pid" && { printf 'auto\n'; return 0; }   # woken by `codex queue`: needs no pane
  tty="$(bus_pid_to_tty "$pid" 2>/dev/null || true)"
  pane=""; [ -n "$tty" ] && pane="$(bus_tty_to_pane "$tty" 2>/dev/null || true)"
  [ -n "$pane" ] && printf 'auto\n' || printf 'manual\n'
}

# Mode for an agy session: keep any mode saved for this conversation (its dead entry's, else
# mailbox/<id>/.mode written by bus-mode.sh), otherwise classify like Claude (auto in tmux unless
# cwd matches manual-patterns). Shared by the SessionStart hook and bus.sh self-heal.
bus_agy_mode() {
  local sid="$1" cwd="$2" pid="$3" m=""
  if [ -n "$sid" ]; then
    m="$(jq -r '.mode // empty' "$BUS_REG/$sid.json" 2>/dev/null || true)"
    [ -n "$m" ] || m="$(head -1 "$BUS_MBX/$sid/.mode" 2>/dev/null || true)"
  fi
  case "$m" in
    auto|manual) printf '%s\n' "$m"; return 0 ;;
  esac
  bus_classify_mode "$cwd" "$pid"
}

# Remove a session's registry entry on SessionEnd — but ONLY if no other LIVE process still has the
# same sessionId. Two concurrent `claude -c` of one session share a sessionId (one registry entry);
# this must not orphan the still-live sibling. If a live sibling exists, keep the entry and repoint
# it at that live pid. $1 = sessionId, $2 = the exiting pid (may be empty).
bus_deregister_sid() {
  local sid="$1" my_pid="${2:-}" reg="$BUS_REG/$1.json" sf p sibling="" tmp
  [ -f "$reg" ] || return 0
  shopt -s nullglob
  for sf in "$BUS_CC_SESSIONS"/*.json; do
    p="$(basename "$sf" .json)"
    [ -n "$my_pid" ] && [ "$p" = "$my_pid" ] && continue
    [ "$(jq -r '.sessionId // empty' "$sf" 2>/dev/null)" = "$sid" ] || continue
    bus_alive "$p" && { sibling="$p"; break; }
  done
  if [ -n "$sibling" ]; then
    tmp="$reg.tmp.$$"
    jq --argjson pid "$sibling" '.pid=$pid' "$reg" > "$tmp" 2>/dev/null && mv "$tmp" "$reg" || rm -f "$tmp"
  else
    rm -f "$reg"
  fi
}
