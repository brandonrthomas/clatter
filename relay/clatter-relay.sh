#!/usr/bin/env bash
# Clatter relay: watch all mailboxes; on a new message for session X, wake X's tmux
# pane so it drains its inbox. Runs as a per-machine systemd --user service (as the invoking
# user, so it can reach the tmux socket). The ONLY text ever typed into a pane is a fixed control
# line — never message content — and Enter is sent only after the pane is verified to be at an
# empty input box (never on a dialog, never on someone's half-typed draft); otherwise the wake is
# deferred and retried.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$DIR/../scripts/_bus_common.sh"
LOG="${CLATTER_RELAY_LOG:-$DIR/relay.log}"

mkdir -p "$BUS_MBX"
log() { echo "$(date -Is) $*" >> "$LOG"; }
log "relay starting; watching $BUS_MBX"

# Periodic name-collision check: notifies a session that /rename'd onto a name already in use. It
# drops a notice into that session's mailbox, which this relay then delivers via the normal wake.
# Set CLATTER_NAMECHECK_INTERVAL=0 to disable. Runs in the background; dies with the relay (cgroup).
NAMECHECK_INT="${CLATTER_NAMECHECK_INTERVAL:-10}"
if [ "$NAMECHECK_INT" -gt 0 ] 2>/dev/null; then
  ( while sleep "$NAMECHECK_INT"; do "$DIR/../scripts/bus-namecheck.sh" >>"$LOG" 2>&1 || true; done ) &
  log "namecheck heartbeat every ${NAMECHECK_INT}s (pid $!)"
fi

# Deferred wakes: a target whose pane wasn't safely at an empty prompt gets a marker file here, and
# the retry loop below re-attempts it — so its message is delivered as soon as the pane is ready.
DEFER_DIR="$BUS_ROOT/.deferred"; mkdir -p "$DEFER_DIR"
defer()      { [ -e "$DEFER_DIR/$1" ] || log "deferred '$1': $2 — message stays queued; retrying"; : > "$DEFER_DIR/$1"; }
undefer()    { rm -f "$DEFER_DIR/$1"; }
# $SCREEN is the target harness's input-box detector (set in wake_locked); $2 is passed to it.
pane_input() { tmux capture-pane -p -t "$1" 2>/dev/null | "$SCREEN" "${2:-}"; }
# Codex is woken without touching its pane: `codex queue` hands its daemon a fixed message, which it
# runs as the thread's next turn once idle (after a running turn, never into a draft or a menu;
# verified on 0.177.4). Constant per install: no name, sender or body in it.
CODEX_WAKE="$(cd "$DIR/../scripts" && pwd)"; CODEX_WAKE="clatter: new bus mail. Run (outside the sandbox): bash ${CODEX_WAKE/#$HOME/\~}/bus.sh recv — then answer any query it shows by running the reply command it gives."
# In copy/view mode (scrolled back) keys are tmux commands, not text — and capture-pane still shows
# the live screen, so the input-box check alone can't see it. Unknown state counts as in-mode.
pane_in_mode() { [ "$(tmux display -p -t "$1" '#{pane_in_mode}' 2>/dev/null)" != 0 ]; }

# One wake at a time (the event loop and the retry loop can race). Blocking, so a wake is never
# skipped — a skipped one could miss a message that landed just after the other attempt looked.
wake() { ( flock 9; wake_locked "$1" ) 9>"$DEFER_DIR/.wake.lock"; }

wake_locked() {
  local target="$1" reg="$BUS_REG/$1.json" mode pid tty pane line i wake_text q
  [ -f "$reg" ] || { log "no registry for '$target'; skip"; undefer "$target"; return; }
  mode=$(jq -r '.mode' "$reg"); pid=$(jq -r '.pid' "$reg")
  # The wake types into the harness's own input box (Claude Code's, agy's) or, for Codex, queues a
  # message through its daemon. Other harnesses (pi) read their own mailbox.
  case "$(jq -r '.harness // "claude"' "$reg")" in
    claude) wake_text='/clat recv'; SCREEN=bus_screen_input_line ;;
    agy)    wake_text='/clat recv'; SCREEN=bus_agy_screen_input_line ;;
    codex)  wake_text="$CODEX_WAKE"; SCREEN="" ;;
    *) log "'$target' is not a Claude, agy or Codex session; relay never wakes it"; undefer "$target"; return ;;
  esac
  [ "$mode" = "auto" ] || { log "'$target' mode=$mode; not waking"; undefer "$target"; return; }
  bus_alive "$pid" || { log "'$target' pid $pid dead; pruning entry"; rm -f "$reg"; undefer "$target"; return; }
  if [ -z "$SCREEN" ]; then   # codex
    set -- "$BUS_MBX/$target"/*.json; [ -e "$1" ] || { undefer "$target"; return; }
    # A queued message can't be taken back, and a session often reads its mail itself before its turn
    # ends, which would leave a wake (a paid turn) with nothing to read. So queue only between turns.
    if bus_codex_mid_turn "$target"; then defer "$target" "codex is mid-turn; waking it after the turn if mail is still unread"; return; fi
    # A queued wake reads ALL mail when it runs, so don't queue another (each is a paid turn) until
    # bus-recv.sh clears the marker. shortcut: a marker over an hour old is presumed lost, so a turn
    # running past an hour can get one duplicate wake.
    q="$BUS_MBX/$target/.wake-queued"
    # Deferred, not dropped: the retry loop re-checks, so mail left after that wake (it arrived late,
    # or the session never ran recv) gets a new wake once the marker is cleared or expires.
    if [ -n "$(find "$q" -mmin -60 2>/dev/null)" ]; then
      defer "$target" "a codex wake is already queued (since $(date -r "$q" -Is)); waiting for it to run bus.sh recv"
      return
    fi
    [ -e "$q" ] && log "WARN '$target': codex wake queued $(date -r "$q" -Is) never ran bus.sh recv; queueing a new one"
    # Marker first, so a recv racing this call can't leave it behind. timeout: this runs inside the
    # shared wake lock, so a hung Codex daemon must not stall every other session's wake.
    touch "$q"
    local err="$LOG"; [ -e "$DEFER_DIR/$target" ] && err=/dev/null   # a retry: its error is already logged
    if timeout "${CLATTER_CODEX_TIMEOUT:-30}" codex queue --thread="$target" --message="$wake_text" >/dev/null 2>>"$err"; then
      undefer "$target"; log "woke '$target' (pid $pid) via codex queue"
    else
      rm -f "$q"; defer "$target" "codex queue failed or timed out"
    fi
    return
  fi
  # Reaching here means mode=auto, so the session was classified wakeable at registration. If we now
  # can't find a pane, that's an anomaly (tmux died mid-session) — the message stays queued and we say
  # so loudly, rather than silently dropping the wake.
  tty=$(bus_pid_to_tty "$pid" || true)
  [ -n "$tty" ] || { log "WARN '$target' is mode=auto but pid $pid has no tty — cannot wake; message queued"; undefer "$target"; return; }
  pane=$(bus_tty_to_pane "$tty")
  [ -n "$pane" ] || { log "WARN '$target' is mode=auto but tty $tty maps to no tmux pane — cannot wake; message queued (tmux gone?)"; undefer "$target"; return; }
  # Nothing left to deliver (e.g. the user already ran /clat recv) -> nothing to do.
  set -- "$BUS_MBX/$target"/*.json; [ -e "$1" ] || { undefer "$target"; return; }

  # HARD INVARIANT: the ONLY text ever typed into a pane is the harness's fixed wake constant
  # (`/clat recv`, or $CODEX_WAKE via codex queue) — never a name, path, or any sender-influenced data; the command it
  # runs self-resolves its session and reads the mailbox itself. And Enter is pressed only after the
  # screen proves where it will land, because an Enter on a permission prompt approves it and on
  # /model sets the default model (both verified live).
  # 1) Type only into an EMPTY input box: no dialog up and no half-typed draft (for agy, also its
  #    idle hint row). (Exactly the wake text already there is our own text from an attempt whose
  #    repaint was slow — just submit it.)
  pane_in_mode "$pane" && { defer "$target" "pane is in tmux copy/view mode (scrolled back)"; return; }
  line=$(pane_input "$pane" idle) || { defer "$target" "no idle input box on screen (busy, or a dialog or prompt is up)"; return; }
  if [ "$line" != "$wake_text" ]; then
    [ -z "$line" ] || { defer "$target" "input line is not empty (someone is typing)"; return; }
    tmux send-keys -t "$pane" -l "$wake_text"
  fi
  # 2) Press Enter only once the input line reads back exactly what we typed.
  for i in $(seq 1 20); do
    line=$(pane_input "$pane") && [ "$line" = "$wake_text" ] && break
    sleep 0.1
  done
  if pane_in_mode "$pane"; then
    # Entered copy mode mid-wake: send nothing more. Our text, if typed, is submitted on a retry.
    defer "$target" "pane entered tmux copy/view mode before Enter"
  elif [ "$line" = "$wake_text" ]; then
    tmux send-keys -t "$pane" Enter
    undefer "$target"
    log "woke '$target' (pid $pid, tty $tty, pane $pane) via $wake_text"
  else
    # The screen changed under us. If our text is still at the end of the input line, take back
    # exactly its characters; otherwise send nothing more (keys could land on a dialog).
    case "$line" in
      *"$wake_text") local bs=(); for i in $(seq 1 ${#wake_text}); do bs+=(BSpace); done
                     tmux send-keys -t "$pane" "${bs[@]}" ;;
      *) log "WARN '$target': screen changed between typing the wake and Enter; sent nothing more" ;;
    esac
    defer "$target" "input line didn't read back as the wake text"
  fi
}

# Retry deferred wakes every CLATTER_WAKE_RETRY seconds (0 disables). Background; dies with the relay.
WAKE_RETRY="${CLATTER_WAKE_RETRY:-5}"
if [ "$WAKE_RETRY" -gt 0 ] 2>/dev/null; then
  ( while sleep "$WAKE_RETRY"; do
      for m in "$DEFER_DIR"/*; do
        [ -e "$m" ] || continue
        t="$(basename "$m")"; case "$t" in ''|.*|*[!A-Za-z0-9_-]*) continue ;; esac
        wake "$t"
      done
    done ) &
  log "deferred-wake retry every ${WAKE_RETRY}s (pid $!)"
fi

# Deliver anything already sitting in mailboxes on startup. inotify only reports NEW events, so a
# message that arrived while the relay was down would otherwise wait until the next event.
scan_pending() {
  shopt -s nullglob
  local d st pending
  for d in "$BUS_MBX"/*/; do
    st="$(basename "$d")"
    case "$st" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    pending=("$d"*.json)
    [ ${#pending[@]} -gt 0 ] && { log "startup: ${#pending[@]} pending for '$st'"; wake "$st"; }
  done
}

if command -v inotifywait >/dev/null 2>&1; then
  scan_pending
  # create fires on the .tmp; moved_to fires on the final rename to <id>.json — act on .json only.
  inotifywait -m -r -e create -e moved_to --format '%w%f' "$BUS_MBX" 2>>"$LOG" | while read -r path; do
    case "$path" in
      */archive/*) continue ;;
      *.json) ;;
      *) continue ;;
    esac
    target=$(basename "$(dirname "$path")")
    case "$target" in
      ''|*[!A-Za-z0-9_-]*) log "reject unsafe target name '$target' (from $path)"; continue ;;
    esac
    log "event: $path (target '$target')"
    wake "$target"
  done
else
  # Zero-dependency fallback when inotify-tools isn't installed: poll every CLATTER_POLL seconds.
  # Message filenames are unique, so a per-file seen-set gives new-file semantics with no re-wakes;
  # the first tick delivers anything already pending.
  POLL="${CLATTER_POLL:-1}"; case "$POLL" in ''|*[!0-9.]*) POLL=1 ;; esac
  log "inotifywait not found — polling every ${POLL}s"
  declare -A seen
  while true; do
    shopt -s nullglob
    for f in "$BUS_MBX"/*/*.json; do
      case "$f" in */archive/*) continue ;; esac
      [ -n "${seen[$f]:-}" ] && continue
      seen[$f]=1
      target="$(basename "$(dirname "$f")")"
      case "$target" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
      log "poll: $f (target '$target')"
      wake "$target"
    done
    sleep "$POLL"
  done
fi
