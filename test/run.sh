#!/usr/bin/env bash
# Zero-dependency test suite for Clatter (needs only bash + jq). Run: ./test/run.sh
#
# Model: sessions are keyed by their Claude sessionId (stable). The human name is resolved LIVE,
# preferring the latest `custom-title` record in the session transcript (which captures BOTH local
# /rename and web-UI renames), then the session file's .name, then the cwd basename.
# Tests use fake session files + fake transcripts + fake pids (sleep) — no tmux/ssh.
set -u
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)"
MACH="$(hostname -s)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
no(){ FAIL=$((FAIL+1)); printf '  FAIL %s -- %s\n' "$1" "$2"; }
eq(){ if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "want[$3] got[$2]"; fi; }
has(){ case "$2" in *"$3"*) ok "$1";; *) no "$1" "missing[$3]";; esac; }
hasnt(){ case "$2" in *"$3"*) no "$1" "unexpected[$3]";; *) ok "$1";; esac; }
n_json(){ set -- "$1"/*.json; printf '%s\n' "$#"; }

export CLATTER_ROOT="$(mktemp -d)"
export CLATTER_SESSIONS_DIR="$(mktemp -d)"
export CLATTER_PROJECTS_DIR="$(mktemp -d)"; mkdir -p "$CLATTER_PROJECTS_DIR/p"
PIDS=()
trap 'for p in "${PIDS[@]:-}"; do kill "$p" 2>/dev/null; done; rm -rf "$CLATTER_ROOT" "$CLATTER_SESSIONS_DIR" "$CLATTER_PROJECTS_DIR"' EXIT
titlerec(){ jq -nc --arg t "$1" --arg s "$2" '{type:"custom-title",customTitle:$t,sessionId:$s}'; }
# mksess <sessionId> <name> <cwd> [--no-transcript] -> pid. Session file gets .name="SF-<name>" so
# tests prove the transcript title wins; transcript gets custom-title=<name> unless --no-transcript.
mksess(){ sleep 600 >/dev/null 2>&1 & local p=$!; PIDS+=("$p")
  jq -n --argjson pid "$p" --arg n "SF-$2" --arg s "$1" --arg c "$3" \
    '{pid:$pid,name:$n,sessionId:$s,cwd:$c,status:"idle"}' > "$CLATTER_SESSIONS_DIR/$p.json"
  [ "${4:-}" = "--no-transcript" ] || titlerec "$2" "$1" > "$CLATTER_PROJECTS_DIR/p/$1.jsonl"
  echo "$p"; }
shopt -s nullglob

echo "Clatter test suite (root: $CLATTER_ROOT)"
A="aaaaaaaa-1111-1111-1111-111111111111"; B="bbbbbbbb-2222-2222-2222-222222222222"
C="cccccccc-3333-3333-3333-333333333333"
pa=$(mksess "$A" "alpha" "/x/alpha"); pb=$(mksess "$B" "beta" "/x/beta")
pc=$(mksess "$C" "gamma" "/x/gamma" --no-transcript)   # no transcript -> falls back to session file

"$R/bus-register.sh" --pid "$pa" --mode auto   >/dev/null
"$R/bus-register.sh" --pid "$pb" --mode manual >/dev/null
"$R/bus-register.sh" --pid "$pc" --mode auto   >/dev/null
eq "register: keyed by sessionId"   "$([ -f "$CLATTER_ROOT/registry/$A.json" ] && echo y)" y
eq "register: no name stored"       "$(jq 'has("name")' "$CLATTER_ROOT/registry/$A.json")" false
eq "register: mode persisted"       "$(jq -r .mode "$CLATTER_ROOT/registry/$B.json")" manual

peers="$("$R/bus-peers.sh")"
has "name from transcript title"    "$peers" alpha
hasnt "session-file name NOT used when transcript exists" "$peers" SF-alpha
has "fallback to session-file name" "$peers" SF-gamma
eq  "peers --json alive"            "$("$R/bus-peers.sh" --json | jq -rs 'map(select(.name=="alpha"))[0].alive')" true
eq  "resolve alpha -> A"            "$("$R/bus-resolve.sh" alpha)" "$A"
eq  "resolve unknown -> empty"      "$("$R/bus-resolve.sh" nobody)" ""

# send (notify) by name + recv + send-side body safety (bus-send stores the body inertly)
mk="$CLATTER_ROOT/PWN"
"$R/bus-send.sh" alpha notify "hi" 'x; touch '"$mk"' $(touch '"$mk"'2) `touch '"$mk"'3`' >/dev/null
eq  "send: delivered to A's mailbox" "$(n_json "$CLATTER_ROOT/mailbox/$A")" 1
eq  "send: to_session=A"             "$(jq -r .to_session "$CLATTER_ROOT"/mailbox/$A/*.json)" "$A"
eq  "safety: body executed nothing"  "$(set -- "$mk"*; printf '%s\n' "$#")" 0
rout="$("$R/bus-recv.sh" "$A")"
has "recv: renders body"             "$rout" "x; touch"

# recv renders reply-to as <from_session>@<machine> — craft a message with a known sender sid
RF="ref00000-1111-2222-3333-444444444444"; mkdir -p "$CLATTER_ROOT/mailbox/$RF/archive"
jq -nc --arg to "$RF" --arg fs "$B" --arg m "$MACH" \
  '{id:"t1",from:"x",from_session:$fs,to_session:$to,machine:$m,type:"query",subject:"q",body:"b",reply_to:null,timestamp:"t"}' \
  > "$CLATTER_ROOT/mailbox/$RF/t1.json"
has "recv: reply-to is sessionId@machine" "$("$R/bus-recv.sh" "$RF")" "reply to: $B@$MACH"

# the sender is always the live session (no --from/--from-session to spoof it): a query from an
# unregistered context is refused, an invalid type is rejected, and bus.sh refuses a '-'-leading
# target (which bus-send would otherwise parse as a flag)
"$R/bus-send.sh" "$A" query s b   >/dev/null 2>&1; eq "query w/o repliable sender refused" "$?" 1
"$R/bus-send.sh" "$A" bogus s b   >/dev/null 2>&1; eq "send: rejects invalid message type"  "$?" 1
"$R/bus.sh"      send --reply-to x msg >/dev/null 2>&1; eq "dispatch: refuses '-'-leading target" "$?" 1

# reply path: address by sessionId directly (response needs no sender)
"$R/bus-send.sh" "$B" response "re" "answer" --reply-to "1-a" >/dev/null
eq  "send: sessionId target delivers" "$(n_json "$CLATTER_ROOT/mailbox/$B")" 1

# LIVE RENAME via a new custom-title (exactly what a local /rename or web rename appends)
titlerec "alpha2" "$A" >> "$CLATTER_PROJECTS_DIR/p/$A.jsonl"
peers2="$("$R/bus-peers.sh")"
has "rename: peers shows new title"  "$peers2" alpha2
eq  "rename: new name resolves -> A" "$("$R/bus-resolve.sh" alpha2)" "$A"
eq  "rename: old name stops resolving" "$("$R/bus-resolve.sh" alpha)" ""

# --- fail-open manual-patterns guard + clat doctor ---
. "$R/_bus_common.sh"
printf '*emr*\n*legal*\n' > "$CLATTER_ROOT/manual-patterns"
eq "guard: category globs MISS a real dir (the fail-open bug)" "$(bus_manual_pattern_match /home/x/workspace/acme && echo y || echo n)" n
printf '*acme*\n' > "$CLATTER_ROOT/manual-patterns"
eq "guard: a real-name glob COVERS the dir"                    "$(bus_manual_pattern_match /home/x/workspace/acme && echo y || echo n)" y
eq "doctor: orphaned guard detected"        "$(bus_manual_patterns_orphaned && echo y || echo n)" y
"$R/bus-doctor.sh" >/dev/null 2>&1; eq "doctor: orphaned guard exits 1" "$?" 1
has "peers: warns on an orphaned guard"     "$("$R/bus-peers.sh")" "protect nothing"
pk=$(mksess "ffffffff-1111-1111-1111-111111111111" "acmesess" "/home/x/workspace/acme")
"$R/bus-register.sh" --pid "$pk" --cwd /home/x/workspace/acme --mode manual >/dev/null
eq "doctor: covered guard not orphaned"     "$(bus_manual_patterns_orphaned && echo y || echo n)" n
"$R/bus-doctor.sh" >/dev/null 2>&1; eq "doctor: covered guard exits 0" "$?" 0
rm -f "$CLATTER_ROOT/manual-patterns"

# --- duplicate live names get -2 in display + addressing (delivery still keyed by sessionId) ---
D1="dddddddd-1111-1111-1111-111111111111"; D2="dddddddd-2222-2222-2222-222222222222"
pd1=$(mksess "$D1" "dup" "/x/dup"); pd2=$(mksess "$D2" "dup" "/x/dup2")
"$R/bus-register.sh" --pid "$pd1" --mode auto >/dev/null
"$R/bus-register.sh" --pid "$pd2" --mode auto >/dev/null
dpeers="$("$R/bus-peers.sh")"
has "dup: a -2 suffix appears for the collision" "$dpeers" "dup-2"
r1="$("$R/bus-resolve.sh" dup)"; r2="$("$R/bus-resolve.sh" dup-2)"
inset(){ case " $D1 $D2 " in *" $1 "*) return 0 ;; esac; return 1; }
eq "dup: 'dup' and 'dup-2' resolve to the two distinct sessions" "$([ "$r1" != "$r2" ] && inset "$r1" && inset "$r2" && echo ok)" ok

# --- rename-into-collision notifies the mover (bus-namecheck), start-collisions do not ---
G1="99999999-1111-1111-1111-111111111111"; G2="99999999-2222-2222-2222-222222222222"
pg1=$(mksess "$G1" "foo" "/x/foo"); pg2=$(mksess "$G2" "bar" "/x/bar")
"$R/bus-register.sh" --pid "$pg1" --mode auto >/dev/null
"$R/bus-register.sh" --pid "$pg2" --mode auto >/dev/null
"$R/bus-namecheck.sh"                                    # baseline snapshot: foo, bar (distinct)
eq "namecheck: no false notify at baseline"      "$(n_json "$CLATTER_ROOT/mailbox/$G2")" 0
titlerec "foo" "$G2" >> "$CLATTER_PROJECTS_DIR/p/$G2.jsonl"   # bar -> foo : a rename into a collision
"$R/bus-namecheck.sh"
eq "namecheck: the renamer is notified"          "$(n_json "$CLATTER_ROOT/mailbox/$G2")" 1
eq "namecheck: the earlier holder is NOT"        "$(n_json "$CLATTER_ROOT/mailbox/$G1")" 0
has "namecheck: notice says name collision"      "$(jq -r '.subject' "$CLATTER_ROOT"/mailbox/$G2/*.json)" "name collision"
"$R/bus-namecheck.sh"                                    # idempotent — no second notice
eq "namecheck: not re-notified on the next run"  "$(n_json "$CLATTER_ROOT/mailbox/$G2")" 1
"$R/bus-recv.sh" "$G2" >/dev/null                        # drain so it doesn't skew later counts

# --- clear inbox: archive pending without reading ---
CS="abcdef00-1111-2222-3333-444444444444"
"$R/bus-send.sh" "$CS" notify n1 b1 >/dev/null
"$R/bus-send.sh" "$CS" notify n2 b2 >/dev/null
eq "clear: two messages pending"    "$(n_json "$CLATTER_ROOT/mailbox/$CS")" 2
"$R/bus-clear.sh" "$CS" >/dev/null
eq "clear: inbox emptied"           "$(n_json "$CLATTER_ROOT/mailbox/$CS")" 0
eq "clear: archived, not deleted"   "$(set -- "$CLATTER_ROOT/mailbox/$CS/archive"/*.json; printf '%s' "$#")" 2

# --- /clat mode: flip a session's mode in the registry (live) ---
"$R/bus-mode.sh" manual "$C" >/dev/null
eq "mode: flipped to manual"       "$(jq -r .mode "$CLATTER_ROOT/registry/$C.json")" manual
"$R/bus-mode.sh" auto "$C" >/dev/null
eq "mode: flipped back to auto"    "$(jq -r .mode "$CLATTER_ROOT/registry/$C.json")" auto
"$R/bus-mode.sh" bogus "$C" >/dev/null 2>&1; eq "mode: rejects invalid value" "$?" 1

# --- /clat desc: set / show in peers / clear ---
"$R/bus-desc.sh" --sid "$C" working on the relay >/dev/null
eq  "desc: stored on the entry"    "$(jq -r '.desc' "$CLATTER_ROOT/registry/$C.json")" "working on the relay"
has "desc: shown in /clat peers"     "$("$R/bus-peers.sh")" "working on the relay"
"$R/bus-desc.sh" --sid "$C" --clear >/dev/null
eq  "desc: cleared"                "$(jq -r '.desc' "$CLATTER_ROOT/registry/$C.json")" ""

# --- bus_classify_mode (shared by the SessionStart hook and the self-heal path) ---
printf '*acme*\n' > "$CLATTER_ROOT/manual-patterns"
eq "classify: manual-pattern -> manual" "$(bus_classify_mode /home/x/workspace/acme 999999)" manual
rm -f "$CLATTER_ROOT/manual-patterns"
eq "classify: no tmux pane -> manual"   "$(bus_classify_mode /home/x/plain 999999)" manual

# --- SessionEnd must NOT orphan a still-live sibling (two processes share one sessionId) ---
DUPS="deadbeef-1111-1111-1111-111111111111"
sleep 600 >/dev/null 2>&1 & qa=$!; PIDS+=("$qa")
sleep 600 >/dev/null 2>&1 & qb=$!; PIDS+=("$qb")
for p in "$qa" "$qb"; do
  jq -n --argjson pid "$p" --arg s "$DUPS" --arg c /x/dupe '{pid:$pid,name:"SF-dupe",sessionId:$s,cwd:$c,status:"idle"}' > "$CLATTER_SESSIONS_DIR/$p.json"
done
"$R/bus-register.sh" --pid "$qa" --mode auto >/dev/null
eq "dereg: entry present before"      "$([ -f "$CLATTER_ROOT/registry/$DUPS.json" ] && echo y)" y
kill "$qa" 2>/dev/null; wait "$qa" 2>/dev/null || true      # instance qa ends; qb still alive
bus_deregister_sid "$DUPS" "$qa"
eq "dereg: kept while a sibling is live" "$([ -f "$CLATTER_ROOT/registry/$DUPS.json" ] && echo y)" y
eq "dereg: repointed to live sibling"    "$(jq -r .pid "$CLATTER_ROOT/registry/$DUPS.json")" "$qb"
kill "$qb" 2>/dev/null; wait "$qb" 2>/dev/null || true      # last instance ends
bus_deregister_sid "$DUPS" "$qb"
eq "dereg: removed when none live"       "$([ -f "$CLATTER_ROOT/registry/$DUPS.json" ] && echo present || echo gone)" gone

# --- pane-state detection: Enter only on a clean input box (screen shapes captured live 2026-09-30) ---
RL="────────────────────────────────────────"; RLN="───────────────────────────────── clatter ─"
scr(){ local o; o=$(printf '%s\n' "$@" | bus_screen_input_line); printf 'rc=%s [%s]' "$?" "$o"; }
eq "screen: idle prompt -> empty input"    "$(scr '✻ Crunched for 26s' "$RL" '❯ ' "$RL" '  user@host:/x' '  ⏵⏵ auto mode on')" "rc=0 []"
eq "screen: busy, named rule -> empty"     "$(scr '✢ Hashing… (3m 22s)' "$RLN" '❯ ' "$RL" '  user@host:/x')" "rc=0 []"
eq "screen: half-typed draft -> its text"  "$(scr "$RL" '❯ hello world' "$RL" '  x')" "rc=0 [hello world]"
eq "screen: our /clat recv reads back"     "$(scr "$RL" '❯ /clat recv' "$RL" '  x')" "rc=0 [/clat recv]"
eq "screen: permission prompt -> no box"   "$(scr '● Write(/x/probe.txt)' "$RL" ' Create file' ' probe.txt' '╌╌╌╌╌╌' '  1 hi' '╌╌╌╌╌╌' ' Do you want to create probe.txt?' ' ❯ 1. Yes' '   2. Yes, and switch to accept edits' '   3. No' '' ' Esc to cancel · Tab to amend')" "rc=1 []"
eq "screen: /model picker -> no box"       "$(scr '     1.  Default (recommended)' '   ❯ 2.  Opus 5.5 ✔' '     3.  Fable 5.1' '' '   Enter to set as default · Esc to cancel')" "rc=1 []"
eq "screen: multi-line draft -> no box"    "$(scr "$RL" '❯ first line' '  second line' "$RL")" "rc=1 []"
NB=$'\xc2\xa0'   # the real TUI draws the prompt as ❯ + NO-BREAK SPACE
eq "screen: real NBSP idle -> empty"      "$(scr "$RL" "❯$NB" "$RL")" "rc=0 []"
eq "screen: real NBSP + our text"         "$(scr "$RL" "❯$NB/clat recv" "$RL")" "rc=0 [/clat recv]"
eq "screen: C locale, NBSP idle -> empty" "$(LC_ALL=C; export LC_ALL; scr "$RL" "❯$NB" "$RL")" "rc=0 []"
eq "screen: C locale, idle -> empty"       "$(LC_ALL=C; export LC_ALL; scr "$RL" '❯ ' "$RL")" "rc=0 []"
eq "screen: C locale, prompt -> no box"    "$(LC_ALL=C; export LC_ALL; scr "$RL" ' Do you want to proceed?' ' ❯ 1. Yes' '   3. No')" "rc=1 []"

# broadcast
"$R/bus-recv.sh" "$B" >/dev/null
"$R/bus-send.sh" _ broadcast "b" "hi all" >/dev/null
eq  "broadcast: reached A"          "$(n_json "$CLATTER_ROOT/mailbox/$A")" 1
eq  "broadcast: reached B"          "$(n_json "$CLATTER_ROOT/mailbox/$B")" 1

# --- pi harness -----------------------------------------------------------------------------
# A pi session is registered by its pi extension (harness "pi", the pi process's pid, its session
# file). Scripts find it by walking their ancestry to a process named `pi`; `exec -a pi` fakes one.
# `; s=$?; exit $s` stops bash from exec'ing the last command, which would drop the `pi` ancestor.
P="dddddddd-4444-4444-4444-444444444444"; PF="$CLATTER_PROJECTS_DIR/pi-session.jsonl"
jq -nc '{type:"session",id:"x",cwd:"/x/piwork"}' > "$PF"
inpi(){ ( exec -a pi bash -c '"$1"/bus-register.sh --sessionid "$2" --pid $$ --cwd /x/piwork --mode manual --harness pi --session-file "$3" >/dev/null; shift 3; "$@"; s=$?; exit $s' _ "$R" "$P" "$PF" "$@" ); }
bus_display_name_of(){ ( . "$R/_bus_common.sh"; bus_display_name "$CLATTER_ROOT/registry/$1.json" ); }
inpi true
eq  "pi: registry records harness"   "$(jq -r '.harness' "$CLATTER_ROOT/registry/$P.json")" pi
eq  "pi: registry records session file" "$(jq -r '.sessionFile' "$CLATTER_ROOT/registry/$P.json")" "$PF"
eq  "claude entries carry no harness" "$(jq -r '.harness // "none"' "$CLATTER_ROOT/registry/$A.json")" none
eq  "pi: unnamed -> cwd basename"     "$(bus_display_name_of "$P")" piwork
jq -nc '{type:"session_info",name:"pie"}' >> "$PF"
eq  "pi: name from session_info"      "$(bus_display_name_of "$P")" pie
jq -nc '{type:"session_info"}' >> "$PF"
eq  "pi: cleared name -> cwd basename" "$(bus_display_name_of "$P")" piwork
jq -nc '{type:"session_info",name:"pie"}' >> "$PF"
# sender identity comes from the `pi` ancestor's registry entry
inpi "$R/bus-send.sh" "$A" query "q" "from pi" >/dev/null
eq  "pi: query sent"               "$?" 0
pm="$(ls "$CLATTER_ROOT/mailbox/$A"/*.json | tail -1)"
eq  "pi: sender session resolved"     "$(jq -r '.from_session' "$pm")" "$P"
eq  "pi: sender name resolved"        "$(jq -r '.from' "$pm")" pie
"$R/bus-recv.sh" "$A" >/dev/null
# no identity by env var (489b7ac removed --from for the same reason)
CLATTER_SELF_SID="$P" CLATTER_SELF_PID="$$" "$R/bus-send.sh" "$A" query s b >/dev/null 2>&1
eq  "pi: env vars can't set identity" "$?" 1
# a `pi` process with no registry entry has no identity
( exec -a pi bash -c '"$1"/bus-send.sh "$2" query s b >/dev/null 2>&1; s=$?; exit $s' _ "$R" "$A" )
eq  "pi: unregistered pi can't query" "$?" 1
# from here on, a live fake pi process holds the entry (peers + relay need a live pid)
( exec -a pi sleep 600 ) & ppi=$!; PIDS+=("$ppi")
"$R/bus-register.sh" --sessionid "$P" --pid "$ppi" --cwd /x/piwork --mode manual --harness pi --session-file "$PF" >/dev/null
"$R/bus-mode.sh" auto "$P" >/dev/null 2>&1; eq "pi: mode auto refused" "$?" 1
has "pi: tagged in /clat peers"       "$("$R/bus-peers.sh")" "[pi]"
# the relay never wakes a pi session, even if its entry says auto
jq '.mode="auto"' "$CLATTER_ROOT/registry/$P.json" > "$CLATTER_ROOT/registry/.p.tmp" && mv "$CLATTER_ROOT/registry/.p.tmp" "$CLATTER_ROOT/registry/$P.json"
"$R/bus-send.sh" "$P" notify n b >/dev/null
RL="$(mktemp)"; CLATTER_RELAY_LOG="$RL" CLATTER_NAMECHECK_INTERVAL=0 CLATTER_WAKE_RETRY=0 timeout 3 "$R/../relay/clatter-relay.sh" >/dev/null 2>&1
has "relay: skips pi session"         "$(cat "$RL")" "'$P' is not a Claude, agy or Codex session"
eq  "relay: pi message stays queued"  "$(n_json "$CLATTER_ROOT/mailbox/$P")" 1
rm -f "$RL"

# --- agy harness (Antigravity CLI TUI) --------------------------------------------------------
# A fake agy is a process whose argv[0] is `antigravity` holding <data>/presence/<id>.lock open (as
# the real one does from its first message on); its shell tool's commands are its children.
G="eeeeeeee-5555-5555-5555-555555555555"; GD="$(mktemp -d)"; AW="$GD/work/orch"
mkdir -p "$AW" "$GD/data/presence" "$GD/data/annotations"
GL="$GD/data/presence/$G.lock"; : > "$GL"; GP="$GD/data/annotations/$G.pbtxt"
printf 'title:"Magic \\"squares\\""\nother:1\n' > "$GP"
inagy(){ ( cd "$AW"; exec -a antigravity bash -c 'exec 7<"$1"; shift; "$@"; s=$?; exit $s' _ "$GL" "$@" ); }
out="$(inagy "$R/bus.sh" status)"
eq  "agy: first bus.sh call registers it" "$(jq -r '.harness' "$CLATTER_ROOT/registry/$G.json")" agy
eq  "agy: registers manual"           "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G.json")" manual
eq  "agy: cwd is the agy process's"   "$(jq -r '.cwd' "$CLATTER_ROOT/registry/$G.json")" "$AW"
eq  "agy: session file is its pbtxt"  "$(jq -r '.sessionFile' "$CLATTER_ROOT/registry/$G.json")" "$GP"
has "agy: told it's manual"           "$out" "MANUAL mode"
has "agy: told the PHI rule"          "$out" "Never put PHI"
has "agy: named by conversation title" "$out" '"Magic "squares""'
has "agy: re-registers over a dead pid" "$(inagy "$R/bus.sh" status)" "MANUAL mode"
inagy "$R/bus-send.sh" "$A" query "q" "from agy" >/dev/null
gm="$(ls "$CLATTER_ROOT/mailbox/$A"/*.json | tail -1)"
eq  "agy: sender session = conversation id" "$(jq -r '.from_session' "$gm")" "$G"
eq  "agy: sender name = title"        "$(jq -r '.from' "$gm")" 'Magic "squares"'
"$R/bus-recv.sh" "$A" >/dev/null
( exec -a antigravity bash -c '"$1"/bus-send.sh "$2" query s b >/dev/null 2>&1; s=$?; exit $s' _ "$R" "$A" )
eq  "agy: no conversation lock -> no identity" "$?" 1
( cd "$AW"; CLATTER_NAME=analyst exec -a antigravity sleep 600 7<"$GL" ) & gp=$!; PIDS+=("$gp")
"$R/bus-register.sh" --sessionid "$G" --pid "$gp" --cwd "$AW" --mode manual --harness agy --session-file "$GP" >/dev/null
eq  "agy: CLATTER_NAME at launch wins" "$(bus_display_name_of "$G")" analyst
hasnt "agy: live holder not re-registered" "$(inagy "$R/bus.sh" status)" "MANUAL mode"
eq  "agy: live holder's pid kept"     "$(jq -r '.pid' "$CLATTER_ROOT/registry/$G.json")" "$gp"
has "agy: tagged in /clat peers"      "$("$R/bus-peers.sh")" "[agy]"
"$R/bus-mode.sh" auto "$G" >/dev/null 2>&1; eq "agy: mode auto allowed" "$?" 0
"$R/bus-mode.sh" manual "$G" >/dev/null
has "recv: PHI rule in the preamble"  "$( "$R/bus-send.sh" "$A" notify n b >/dev/null; "$R/bus-recv.sh" "$A")" "Never put PHI"
# resume (agy -c: same conversation, its old pid dead): the first bus.sh call takes over the entry
# and keeps the mode set for this conversation, even if cleanup pruned the entry in between
"$R/bus-mode.sh" auto "$G" >/dev/null
kill "$gp"; wait "$gp" 2>/dev/null
out="$(inagy "$R/bus.sh" status)"
eq  "agy resume: takes over a dead entry, keeps auto" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G.json")" auto
has "agy resume: told it's auto"      "$out" "AUTO mode"
"$R/bus-cleanup.sh" >/dev/null
eq  "agy resume: dead entry pruned"   "$([ -f "$CLATTER_ROOT/registry/$G.json" ] && echo y || echo n)" n
inagy "$R/bus.sh" status >/dev/null
eq  "agy resume: after a prune, keeps auto" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G.json")" auto
"$R/bus-mode.sh" manual "$G" >/dev/null; "$R/bus-cleanup.sh" >/dev/null; inagy "$R/bus.sh" status >/dev/null
eq  "agy resume: keeps manual too"    "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G.json")" manual
G2="ffffffff-6666-6666-6666-666666666666"; GL2="$GD/data/presence/$G2.lock"; : > "$GL2"
( cd "$AW"; exec -a antigravity bash -c 'exec 7<"$1"; shift; "$@"; s=$?; exit $s' _ "$GL2" "$R/bus.sh" status >/dev/null )
eq  "agy: a new conversation outside tmux registers manual" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G2.json")" manual
# an entry made auto some other way (no .mode yet): setting the same mode still saves it
jq '.mode="auto"' "$CLATTER_ROOT/registry/$G2.json" > "$CLATTER_ROOT/registry/.g2.tmp" && mv "$CLATTER_ROOT/registry/.g2.tmp" "$CLATTER_ROOT/registry/$G2.json"
"$R/bus-mode.sh" auto "$G2" >/dev/null
eq  "agy: 'already auto' still saves .mode" "$(cat "$CLATTER_ROOT/mailbox/$G2/.mode" 2>/dev/null)" auto

# agy SessionStart hook + bus.sh auto-mode in a fake tmux pane
AF="$(mktemp -d)"
printf '#!/usr/bin/env bash\n[ "$1 $2" = "-o tty=" ] && { echo pts/fake; exit 0; }\nexec %s "$@"\n' "$(command -v ps)" > "$AF/ps"; chmod +x "$AF/ps"
printf '#!/usr/bin/env bash\n[ "$1" = list-panes ] && echo "/dev/pts/fake %%9"\n' > "$AF/tmux"; chmod +x "$AF/tmux"
G3="11111111-7777-7777-7777-777777777777"; GP3="$GD/data/annotations/$G3.pbtxt"
printf 'title:"Hooked"\n' > "$GP3"
hp="$(jq -nc --arg id "$G3" --arg cwd "$AW" --arg art "$GD/data/brain/$G3" '{conversationId:$id,cwd:$cwd,artifactDirectoryPath:$art,hookEventName:"SessionStart"}')"
hout="$(PATH="$AF:$PATH" bash -c 'exec -a antigravity bash -c "printf %s \"\$1\" | \"\$2\"/bus-hook-register.sh; s=\$?; exit \$s" _ "$1" "$2"' _ "$hp" "$R")"
eq  "agy hook: registers harness=agy"  "$(jq -r '.harness' "$CLATTER_ROOT/registry/$G3.json")" agy
eq  "agy hook: registers auto in tmux" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G3.json")" auto
eq  "agy hook: sessionFile from brain" "$(jq -r '.sessionFile' "$CLATTER_ROOT/registry/$G3.json")" "$GP3"
hmsg="$(printf '%s' "$hout" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty')"
has "agy hook: emits injectSteps AUTO" "$hmsg" "AUTO mode"
has "agy hook: named by title"         "$hmsg" '"Hooked"'
has "agy hook: includes PHI rule"      "$hmsg" "Never put PHI"
# manual-patterns still forces manual at SessionStart
printf '*orch*\n' > "$CLATTER_ROOT/manual-patterns"
G4="22222222-8888-8888-8888-888888888888"
hp4="$(jq -nc --arg id "$G4" --arg cwd "$AW" '{conversationId:$id,cwd:$cwd,hookEventName:"SessionStart"}')"
hout4="$(PATH="$AF:$PATH" bash -c 'exec -a antigravity bash -c "printf %s \"\$1\" | \"\$2\"/bus-hook-register.sh; s=\$?; exit \$s" _ "$1" "$2"' _ "$hp4" "$R")"
eq  "agy hook: manual-pattern -> manual" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G4.json")" manual
has "agy hook: emits MANUAL mode"      "$(printf '%s' "$hout4" | jq -r '.injectSteps[0].systemMessage.systemMessage // empty')" "MANUAL mode"
rm -f "$CLATTER_ROOT/manual-patterns"
# saved manual .mode is kept on SessionStart resume even inside tmux
"$R/bus-mode.sh" manual "$G3" >/dev/null
rm -f "$CLATTER_ROOT/registry/$G3.json"
PATH="$AF:$PATH" bash -c 'exec -a antigravity bash -c "printf %s \"\$1\" | \"\$2\"/bus-hook-register.sh >/dev/null; s=\$?; exit \$s" _ "$1" "$2"' _ "$hp" "$R"
eq  "agy hook: resume keeps saved manual" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G3.json")" manual
# bus.sh self-heal for a new agy conversation in tmux also registers auto
G5="33333333-9999-9999-9999-999999999999"; GL5="$GD/data/presence/$G5.lock"; : > "$GL5"
( cd "$AW"; PATH="$AF:$PATH" exec -a antigravity bash -c 'exec 7<"$1"; shift; "$@"; s=$?; exit $s' _ "$GL5" "$R/bus.sh" status >/dev/null )
eq  "agy bus.sh: new conversation in tmux registers auto" "$(jq -r '.mode' "$CLATTER_ROOT/registry/$G5.json")" auto
rm -rf "$AF"

# agy screen detector, against real agy 1.5.8 captures (test/fixtures/tui)
FX="$(dirname "${BASH_SOURCE[0]}")/fixtures/tui"
ascr(){ local o; o=$(bus_agy_screen_input_line "${2:-}" < "$1"); printf 'rc=%s [%s]' "$?" "$o"; }
eq "agy screen: idle, placeholder -> empty" "$(ascr "$FX/intro.txt" idle)" "rc=0 []"
eq "agy screen: busy (spinner, box drawn)"  "$(ascr "$FX/streaming.txt")" "rc=1 []"
eq "agy screen: busy with a queued message" "$(ascr "$FX/queued.txt")" "rc=1 []"
eq "agy screen: approval menu -> no box"    "$(ascr "$FX/approval.txt")" "rc=1 []"
eq "agy screen: slash list under the box"   "$(ascr "$FX/slash.txt")" "rc=1 []"
eq "agy screen: /model picker -> no box"    "$(ascr "$FX/model.txt")" "rc=1 []"
sed 's/^> Auto mode.*/> hello world/' "$FX/intro.txt" > "$GD/draft.txt"
eq "agy screen: draft -> its text"          "$(ascr "$GD/draft.txt" idle)" "rc=0 [hello world]"
grep -v '^⣾' "$FX/streaming.txt" > "$GD/nohint.txt"   # no spinner, but bottom row isn't the idle hint
eq "agy screen: no idle hint -> not idle"   "$(ascr "$GD/nohint.txt" idle)" "rc=1 []"
eq "agy screen: read-back ignores the hint" "$(ascr "$GD/nohint.txt")" "rc=0 []"
{ cat "$FX/approval.txt"; tail -4 "$FX/intro.txt"; } > "$GD/stale.txt"   # a closed menu above the box
eq "agy screen: closed menu above box"      "$(ascr "$GD/stale.txt" idle)" "rc=0 []"
eq "agy screen: C.UTF-8 locale too"         "$(LC_ALL=C.UTF-8; export LC_ALL; ascr "$FX/streaming.txt")" "rc=1 []"

# relay wake end to end, against a fake tmux on PATH (the real tmux is never called): exact keys
# typed per harness, and none on a busy agy screen or a draft.
FT="$(mktemp -d)"; FR="$(mktemp -d)"
# fake ps answers only the relay's tty lookup, so the test needs no terminal
printf '#!/usr/bin/env bash\n[ "$1 $2" = "-o tty=" ] && { echo pts/fake; exit 0; }\nexec %s "$@"\n' "$(command -v ps)" > "$FT/ps"; chmod +x "$FT/ps"
cat > "$FT/tmux" <<'EOF'
#!/usr/bin/env bash
S="$(dirname "$0")"
case "$1" in
  list-panes) printf '%s %%9\n' "$(cat "$S/tty")" ;;
  capture-pane) cat "$S/screen" ;;
  display) echo 0 ;;
  send-keys) shift 3; printf '%s\n' "$*" >> "$S/keys"
    if [ "$1" = -l ]; then
      awk -v n="$(cat "$S/boxline")" -v t="$2" 'NR==n{sub(/ .*/, ""); $0 = $0 " " t} {print}' "$S/screen" > "$S/s.tmp" && mv "$S/s.tmp" "$S/screen"
    fi ;;
esac
EOF
chmod +x "$FT/tmux"
sleep 600 & fp=$!; PIDS+=("$fp")
fake_wake(){   # $1 harness ("" = claude)  $2 screen file  $3 box line number -> keys typed
  rm -rf "$FT/keys" "$FT/log" "$FR"/registry "$FR"/mailbox "$FR/.deferred"; mkdir -p "$FR/registry" "$FR/mailbox/F"
  cp "$2" "$FT/screen"; echo "$3" > "$FT/boxline"; echo /dev/pts/fake > "$FT/tty"
  jq -n --arg h "$1" --argjson pid "$fp" '{sessionId:"F",pid:$pid,machine:"m",cwd:"/x",mode:"auto"} + (if $h == "" then {} else {harness:$h} end)' > "$FR/registry/F.json"
  echo '{}' > "$FR/mailbox/F/1-a.json"
  CLATTER_ROOT="$FR" PATH="$FT:$PATH" CLATTER_RELAY_LOG="$FT/log" CLATTER_NAMECHECK_INTERVAL=0 CLATTER_WAKE_RETRY=0 \
    timeout 2 "$R/../relay/clatter-relay.sh" >/dev/null 2>&1
  cat "$FT/keys" 2>/dev/null; }
CR="────────────────────────────────────────"; printf '%s\n' "$CR" '❯' "$CR" '  x' > "$GD/claude.txt"
eq "relay: claude wake keys unchanged" "$(fake_wake "" "$GD/claude.txt" 2)" "$(printf '%s\n' '-l /clat recv' Enter)"
eq "relay: agy wake = /clat recv, Enter" "$(fake_wake agy "$FX/intro.txt" 18)" "$(printf '%s\n' '-l /clat recv' Enter)"
eq "relay: busy agy -> no keys"        "$(fake_wake agy "$FX/streaming.txt" 24)" ""
has "relay: busy agy deferred"         "$(cat "$FT/log")" "deferred 'F': no idle input box"
eq "relay: agy draft -> no keys"       "$(fake_wake agy "$GD/draft.txt" 18)" ""
has "relay: agy draft deferred"        "$(cat "$FT/log")" "someone is typing"
rm -rf "$GD" "$FT" "$FR"

# --- codex harness (Codex CLI TUI) ------------------------------------------------------------
# Up to 0.177 Codex ran its hooks, and commands outside its sandbox, as children of the pane's own
# `codex` process; from 0.179 one shared `codex app-server` daemon runs them all (tested further down).
# The fake codex below runs each command it reads from a fifo as its child, so all share its pid.
X="01a27000-0000-7000-8000-00000000c0de"; X2="01a27000-0000-7000-8000-00000000c0d2"; XD="$(mktemp -d)"
export CODEX_HOME="$XD/home"; mkdir -p "$CODEX_HOME" "$XD/w/cxwork"
{ jq -nc --arg i "$X" '{id:$i,thread_name:"old title"}'; jq -nc --arg i "$X2" '{id:$i,thread_name:"other"}'
  jq -nc --arg i "$X" '{id:$i,thread_name:"Prime sieve"}'; } > "$CODEX_HOME/session_index.jsonl"
XF="$(mktemp -d)"   # fake ps (tty lookup) + tmux (one pane): the fake codex sits in a tmux pane
printf '#!/usr/bin/env bash\n[ "$1 $2" = "-o tty=" ] && { echo pts/fake; exit 0; }\nexec %s "$@"\n' "$(command -v ps)" > "$XF/ps"; chmod +x "$XF/ps"
printf '#!/usr/bin/env bash\n[ "$1" = list-panes ] && echo "/dev/pts/fake %%9"\n' > "$XF/tmux"; chmod +x "$XF/tmux"
mkfifo "$XD/cmd"
( cd "$XD/w/cxwork"; PATH="$XF:$PATH" exec -a codex bash -c 'exec 3<>"$1"; while read -r c <&3; do eval "$c"; done' _ "$XD/cmd" ) & xp=$!; PIDS+=("$xp")
incx(){ rm -f "$XD/done"; printf '%s; touch %s\n' "$1" "$XD/done" > "$XD/cmd"
  for _ in $(seq 100); do [ -e "$XD/done" ] && return 0; sleep 0.05; done; no "incx" "timeout: $1"; }
xpay(){ jq -nc --arg s "$1" --arg c "$XD/w/cxwork" --arg e "${2:-SessionStart}" '{session_id:$s,cwd:$c,transcript_path:"/x/rollout.jsonl",hook_event_name:$e,source:"startup"}' > "$XD/pay"; }
xreg(){ [ -f "$CLATTER_ROOT/registry/$1.json" ] && echo y || echo n; }
xpay "$X"; incx "'$R/bus-hook-register.sh' < '$XD/pay' > '$XD/o1'"
eq  "codex hook: registers harness=codex" "$(jq -r '.harness' "$CLATTER_ROOT/registry/$X.json")" codex
eq  "codex hook: pid = the pane's codex"  "$(jq -r '.pid' "$CLATTER_ROOT/registry/$X.json")" "$xp"
eq  "codex hook: auto in tmux"            "$(jq -r '.mode' "$CLATTER_ROOT/registry/$X.json")" auto
xmsg="$(jq -r '.hookSpecificOutput.additionalContext // empty' "$XD/o1")"
has "codex hook: named by latest thread name" "$xmsg" '"Prime sieve"'
has "codex hook: told it's auto"          "$xmsg" "AUTO mode"
has "codex hook: told to leave the sandbox" "$xmsg" "outside Codex's sandbox"
has "codex hook: told the PHI rule"       "$xmsg" "Never put PHI"
has "codex: tagged in /clat peers"        "$("$R/bus-peers.sh")" "[codex]"
incx "'$R/bus-send.sh' '$A' query q 'from codex' >/dev/null 2>&1"
cm="$(grep -l '"from codex"' "$CLATTER_ROOT/mailbox/$A"/*.json | head -1)"
eq  "codex: sender session = thread id"   "$(jq -r '.from_session' "$cm")" "$X"
eq  "codex: sender name = thread name"    "$(jq -r '.from' "$cm")" "Prime sieve"
"$R/bus-send.sh" "$X" notify hi there >/dev/null
incx "'$R/bus.sh' recv > '$XD/o2' 2>&1"
has "codex: recv reads its mail"          "$(cat "$XD/o2")" "1 message"
out="$( exec -a "/x/bin/codex app-server --listen unix://" bash -c '"$1"/bus-recv.sh' _ "$R" )"
has "codex: the app-server daemon is no session" "$out" "isn't registered"
# harness = program name only (bus.sh's own args carry the message, which may mention any path)
out="$(bash -c '. "$1"/_bus_common.sh; bus_find_self $$ || echo none' _ "$R" 'send peer look in fixtures/codex and /usr/bin/pi now')"
hasnt "identity: a message naming .../codex isn't codex" "$out" "codex "
hasnt "identity: a message naming .../pi isn't pi"       "$out" "pi "
mkdir -p "$XD/bin"; printf '. "$1"/_bus_common.sh; bus_find_self $$\n' > "$XD/bin/pi"
eq  "identity: node running .../bin/pi is pi" "$( ( exec -a node bash "$XD/bin/pi" "$R" ) | cut -d' ' -f1)" pi
"$R/bus-mode.sh" manual "$X" >/dev/null; "$R/bus-mode.sh" auto "$X" >/dev/null 2>&1
eq  "codex: mode auto allowed, saved"     "$?/$(cat "$CLATTER_ROOT/mailbox/$X/.mode")" 0/auto
# one TUI moving to another thread (/new, /resume): the old thread's entry goes
xpay "$X2"; incx "'$R/bus-hook-register.sh' < '$XD/pay' >/dev/null"
eq  "codex new thread: registered"        "$(xreg "$X2")/$(jq -r '.pid' "$CLATTER_ROOT/registry/$X2.json")" "y/$xp"
eq  "codex new thread: old entry removed" "$(xreg "$X")" n
"$R/bus-mode.sh" manual "$X2" >/dev/null; rm -f "$CLATTER_ROOT/registry/$X2.json"
incx "'$R/bus-hook-register.sh' < '$XD/pay' >/dev/null"
eq  "codex resume: keeps saved manual"    "$(jq -r '.mode' "$CLATTER_ROOT/registry/$X2.json")" manual
xpay "$X2" SessionEnd; incx "'$R/bus-hook-deregister.sh' < '$XD/pay'"
eq  "codex SessionEnd: entry removed"     "$(xreg "$X2")" n
# the $clat skill ships, and names only bus.sh subcommands that exist
SK="$(cd "$R/.." && pwd)/codex/skills/clat/SKILL.md"
has "codex skill: invoked as \$clat"       "$(sed -n '/^name:/p' "$SK")" "name: clat"
has "codex skill: runs outside the sandbox" "$(cat "$SK")" "outside Codex's sandbox"
has "codex skill: unregistered text matches bus.sh" "$(cat "$R/bus.sh")" "not registered on the bus"
for c in peers status recv clear doctor mode desc ask send broadcast; do
  grep -q "^ *$c)\|[|( ]$c[|)]" "$R/bus.sh" || no "codex skill: bus.sh has $c" "missing"
done
# Codex's Guardian (auto-review of escalations) is a subagent thread in the same codex process
G=01a2feed-0000-7000-8000-00000000a11d
xpay "$X"; incx "'$R/bus-hook-register.sh' < '$XD/pay' >/dev/null"
printf '{"type":"session_meta","payload":{"id":"%s","source":{"subagent":{"other":"guardian"}}}}\n' "$G" > "$XD/g.jsonl"
jq -nc --arg s "$G" --arg c "$XD/w/cxwork" --arg t "$XD/g.jsonl" '{session_id:$s,cwd:$c,transcript_path:$t,hook_event_name:"SessionStart",source:"startup"}' > "$XD/pay"
incx "'$R/bus-hook-register.sh' < '$XD/pay' > '$XD/og'"
eq  "codex subagent start: not registered" "$(xreg "$G")" n
eq  "codex subagent start: session stays"  "$(xreg "$X")" y
eq  "codex subagent start: no bus note"    "$(cat "$XD/og")" ""
xpay "$G" SessionEnd; incx "'$R/bus-hook-deregister.sh' < '$XD/pay'"
eq  "codex subagent end: session stays"    "$(xreg "$X")" y
xpay "$X" SessionEnd; incx "'$R/bus-hook-deregister.sh' < '$XD/pay'"
eq  "codex SessionEnd: own thread removed" "$(xreg "$X")" n
( CLATTER_NAME=cxanalyst exec -a codex sleep 600 ) & xp2=$!; PIDS+=("$xp2")
"$R/bus-register.sh" --sessionid "$X" --pid "$xp2" --cwd /x/cx --mode manual --harness codex >/dev/null
eq  "codex: CLATTER_NAME at launch wins"  "$(bus_display_name_of "$X")" cxanalyst
# codex-cli 0.179: one `codex app-server` daemon runs every pane's hooks and commands
mkfifo "$XD/dcmd"; printf 'exec 3<>"$1"; while read -r c <&3; do eval "$c"; done\n' > "$XD/app-server"
( cd "$XD"; exec -a codex bash app-server "$XD/dcmd" ) & xd=$!; PIDS+=("$xd")
ind(){ rm -f "$XD/ddone"; printf 'export CODEX_THREAD_ID=%s; %s; touch %s\n' "$1" "$2" "$XD/ddone" > "$XD/dcmd"
  for _ in $(seq 200); do [ -e "$XD/ddone" ] && return 0; sleep 0.05; done; no "ind" "timeout: $2"; }
D1=01a29000-0000-7000-8000-0000000000d1; D2=01a29000-0000-7000-8000-0000000000d2; D3=01a29000-0000-7000-8000-0000000000d3
for d in $D1 $D2; do xpay $d; ind $d "'$R/bus-hook-register.sh' < '$XD/pay' >/dev/null"; done
eq  "codex daemon: two panes both stay registered" "$(xreg $D1)$(xreg $D2)" yy
eq  "codex daemon: entries share its pid" "$(jq -r .pid "$CLATTER_ROOT/registry/$D1.json" "$CLATTER_ROOT/registry/$D2.json" | uniq)" "$xd"
eq  "codex daemon: auto by default" "$(jq -r .mode "$CLATTER_ROOT/registry/$D1.json")" auto
for d in $D1 $D2; do ind $d "'$R/bus.sh' ask '$A' 'q from $d' >/dev/null 2>&1"
  eq "codex daemon: sender is the calling thread (${d: -2})" "$(jq -r --arg b "q from $d" 'select(.body==$b)|.from_session' "$CLATTER_ROOT/mailbox/$A"/*.json)" "$d"; done
jq -nc --arg s "$G" --arg c "$XD" '{session_id:$s,cwd:$c,transcript_path:null,hook_event_name:"SessionStart",source:"fork"}' > "$XD/pay"
ind $G "'$R/bus-hook-register.sh' < '$XD/pay' > '$XD/og'"
eq  "codex daemon: ephemeral fork not registered" "$(xreg "$G")$(cat "$XD/og")" n
xpay $D2 SessionEnd; ind $D2 "'$R/bus-hook-deregister.sh' < '$XD/pay'"
eq  "codex daemon: SessionEnd ends only its thread" "$(xreg $D1)$(xreg $D2)" yn
ind "" "'$R/bus.sh' status > '$XD/od' 2>&1"
has "codex daemon: no thread id -> nobody" "$(cat "$XD/od")" "not registered on the bus"
mkdir -p "$CODEX_HOME/sessions/2026/12/21"
roll(){ printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/x/healed","source":%s}}\n' "$1" "$2" > "$CODEX_HOME/sessions/2026/12/21/rollout-2026-12-21T00-00-00-$1$3.jsonl"; }
roll $D3 '"vscode"' _seg; roll "$G" '{"subagent":{"other":"guardian"}}' ""
cp "$CLATTER_ROOT/manual-patterns" "$XD/mp" 2>/dev/null; echo '*/healed' >> "$CLATTER_ROOT/manual-patterns"
ind $D3 "'$R/bus.sh' status > '$XD/od' 2>&1"
rm -f "$CLATTER_ROOT/manual-patterns"; [ -f "$XD/mp" ] && mv "$XD/mp" "$CLATTER_ROOT/manual-patterns"
eq  "codex daemon: manual-patterns still means manual" "$(jq -r .mode "$CLATTER_ROOT/registry/$D3.json")" manual
has "codex self-heal: a lost session rejoins" "$(cat "$XD/od")" "session $D3"
eq  "codex self-heal: cwd from its rollout" "$(jq -r .cwd "$CLATTER_ROOT/registry/$D3.json")" /x/healed
jq '.pid=1' "$CLATTER_ROOT/registry/$D3.json" > "$XD/t" && mv "$XD/t" "$CLATTER_ROOT/registry/$D3.json"
ind $D3 "'$R/bus.sh' status >/dev/null 2>&1"
eq  "codex self-heal: a stale pid is replaced" "$(jq -r .pid "$CLATTER_ROOT/registry/$D3.json")" "$xd"
ind "$G" "'$R/bus.sh' status > '$XD/od' 2>&1"
eq  "codex self-heal: not a subagent" "$(xreg "$G")" n
out="$(CODEX_THREAD_ID=$D1 "$R/bus-recv.sh" 2>&1)"
hasnt "codex: an inherited CODEX_THREAD_ID is no identity" "$out" "$D1"

# relay wakes codex with `codex queue` (a fake codex on PATH records its args), never via tmux keys
FR="$(mktemp -d)"; printf '#!/usr/bin/env bash\n[ -e "%s/hang" ] && sleep 5\nprintf "%%s\\n" "$@" >> "%s/queued"; exit "$(cat "%s/rc" 2>/dev/null || echo 0)"\n' "$XF" "$XF" "$XF" > "$XF/codex"
printf '#!/usr/bin/env bash\n[ "$1" = send-keys ] && echo "$*" >> "%s/keys"; exit 0\n' "$XF" > "$XF/tmux"; chmod +x "$XF/codex" "$XF/tmux"
xrelay(){ rm -f "$XF/queued"; CLATTER_ROOT="$FR" PATH="$XF:$PATH" CLATTER_RELAY_LOG="$XF/log" CLATTER_NAMECHECK_INTERVAL=0 CLATTER_WAKE_RETRY=0 CLATTER_CODEX_TIMEOUT=1 \
  timeout 2 "$R/../relay/clatter-relay.sh" >/dev/null 2>&1; cat "$XF/queued" 2>/dev/null; }
mkdir -p "$FR/registry" "$FR/mailbox/$X"
jq -n --arg s "$X" --argjson pid "$xp" '{sessionId:$s,pid:$pid,machine:"m",cwd:"/x",mode:"auto",harness:"codex"}' > "$FR/registry/$X.json"
echo '{}' > "$FR/mailbox/$X/1-a.json"
mkdir -p "$CODEX_HOME/sessions/x"; TF="$CODEX_HOME/sessions/x/rollout-2026-12-21T00-00-00-$X.jsonl"
turn(){ printf '{"type":"event_msg","payload":{"type":"%s"}}\n' "$1" >> "$TF"; }
turn task_complete; turn task_started; echo '{"type":"response_item","payload":{"type":"message","text":"\"payload\":{\"type\":\"task_complete\""}}' >> "$TF"
eq  "relay codex: no wake mid-turn"       "$(xrelay)" ""
has "relay codex: mid-turn is deferred"   "$(cat "$XF/log")" "deferred '$X': codex is mid-turn"
mv "$FR/mailbox/$X/1-a.json" "$XF/held.json"; turn task_complete
eq  "relay codex: read during the turn -> no wake after it" "$(xrelay)" ""
mv "$XF/held.json" "$FR/mailbox/$X/1-a.json"
turn task_started; turn turn_aborted
eq  "relay codex: an interrupted turn is over" "$(bus_codex_mid_turn "$X" && echo busy || echo idle)" idle
turn task_started; touch -d '31 minutes ago' "$TF"
eq  "relay codex: a turn silent for 30 min doesn't hold mail" "$(bus_codex_mid_turn "$X" && echo busy || echo idle)" idle
turn task_complete; rm -rf "$FR/.deferred" "$XF/log"
q="$(xrelay)"
eq  "relay codex: queues for its thread"  "$(printf '%s' "$q" | head -2 | tr '\n' ' ')" "queue --thread=$X "
has "relay codex: fixed wake text"        "$q" "--message=clatter: new bus mail. Run (outside the sandbox): bash "
has "relay codex: wake runs bus.sh recv"  "$q" "/scripts/bus.sh recv"
has "relay codex: wake asks for replies"  "$q" "answer any query it shows"
eq  "relay codex: no tmux keys"           "$(cat "$XF/keys" 2>/dev/null)" ""
eq  "relay codex: marks a wake queued"    "$([ -e "$FR/mailbox/$X/.wake-queued" ] && echo y)" y
eq  "relay codex: no second wake while one is queued" "$(xrelay)" ""
has "relay codex: that skip is deferred, logged" "$(cat "$XF/log")" "deferred '$X': a codex wake is already queued"
rm -rf "$FR/.deferred"; touch -d '2 hours ago' "$FR/mailbox/$X/.wake-queued"
has "relay codex: an expired marker gets a new wake" "$(xrelay)" "--thread=$X"
has "relay codex: and a warning"          "$(cat "$XF/log")" "never ran bus.sh recv"
rm -f "$FR/mailbox/$X/.wake-queued"; touch "$XF/hang"
eq  "relay codex: hung codex queue times out" "$(xrelay; [ -e "$FR/mailbox/$X/.wake-queued" ] && echo y || echo n)" n
has "relay codex: timeout deferred"       "$(cat "$XF/log")" "codex queue failed or timed out"
rm -f "$XF/hang" "$XF/log"; rm -rf "$FR/.deferred"
rm -f "$FR/mailbox/$X/.wake-queued"; echo 1 > "$XF/rc"
eq  "relay codex: failed queue -> no marker" "$(xrelay >/dev/null; [ -e "$FR/mailbox/$X/.wake-queued" ] && echo y || echo n)" n
has "relay codex: failed queue deferred"  "$(cat "$XF/log")" "deferred '$X': codex queue failed"
CLATTER_ROOT="$FR" "$R/bus-recv.sh" "$X" >/dev/null; touch "$FR/mailbox/$X/.wake-queued"; CLATTER_ROOT="$FR" "$R/bus-recv.sh" "$X" >/dev/null
eq  "recv clears the queued-wake marker"  "$([ -e "$FR/mailbox/$X/.wake-queued" ] && echo y || echo n)" n
unset CODEX_HOME; rm -rf "$XD" "$XF" "$FR"

# cleanup prunes dead
kill "$pb" 2>/dev/null; wait "$pb" 2>/dev/null || true; "$R/bus-cleanup.sh" >/dev/null
eq  "cleanup: prunes dead"          "$([ -f "$CLATTER_ROOT/registry/$B.json" ] && echo y || echo n)" n
eq  "cleanup: keeps live"           "$([ -f "$CLATTER_ROOT/registry/$A.json" ] && echo y)" y

echo; echo "PASS=$PASS  FAIL=$FAIL"; [ "$FAIL" -eq 0 ]
