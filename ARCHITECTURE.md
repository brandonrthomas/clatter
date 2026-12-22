# Architecture

Clatter is a per-machine message bus for interactive Claude Code sessions; Codex CLI, Antigravity CLI
(agy) and pi sessions can join too. The main sections describe Claude Code, and the "Other harnesses"
sections at the end cover what differs. This document covers
how it works, the security model, and the design decisions behind it. For usage, see
[README.md](README.md).

## The problem that dictates the shape

Three facts about Claude Code sessions drive every design choice:

1. **They're interactive CLI processes, one per tmux pane** — not an SDK you can push messages into.
   The only way to inject a turn into a live interactive session is `tmux send-keys` into its pane.
   tmux delivers immediately if the pane is idle at the prompt and **queues** the keystrokes if it's
   mid-turn, so a busy session picks the message up when it returns to the prompt — no interrupt
   logic required.
2. **Pane identity drifts.** A pane's id (`%76`) can be remapped by tmux resurrect/continuum on
   restore, while the process keeps a stale `$TMUX_PANE` in its environment. The **tty**
   (`/dev/pts/N`) is the identity that never lies. So a session registers its **pid**, and the relay
   resolves pid → tty → current pane *live, at wake time*.
3. **Nothing runs between turns.** An idle session executes nothing; hooks fire only on user/agent
   events. So the wake must come from *outside* the session — a long-running relay.

A passive "bulletin board" (sessions read a shared file when the user next prompts them) cannot do
real-time round-trips: a query would sit unread until you visited that pane, and the reply until you
visited the asking pane. Real-time requires something that can wake an idle session. Hence the relay.

## Components

```
~/.claude/clatter/
├── scripts/
│   ├── _bus_common.sh        # shared paths + pid→tty→pane + sessionId/live-name resolvers
│   ├── bus-register.sh       # register/refresh this session (keyed by sessionId)
│   ├── bus-send.sh           # drop a message (local, or over SSH to a peer machine)
│   ├── bus-recv.sh           # drain inbox, render as untrusted data  (backs /clat recv)
│   ├── bus-resolve.sh        # resolve a live name -> local sessionId (used locally + over SSH)
│   ├── bus-peers.sh          # list the registry with live names
│   ├── bus-cleanup.sh        # prune dead-pid entries
│   ├── bus-deregister.sh     # remove one entry
│   ├── bus-clear.sh          # archive the inbox unread  (backs /clat clear)
│   ├── bus-mode.sh           # show/set auto|manual      (backs /clat mode)
│   ├── bus-desc.sh           # show/set the description  (backs /clat desc)
│   ├── bus-doctor.sh         # audit manual-patterns     (backs /clat doctor)
│   ├── bus-namecheck.sh      # tell a session it was renamed onto a name in use
│   ├── bus.sh                # /clat dispatcher (runs the scripts above)
│   ├── bus-hook-register.sh  # SessionStart hook (Claude, agy, Codex)
│   └── bus-hook-deregister.sh# SessionEnd hook
├── relay/clatter-relay.sh  # the daemon (systemd --user)
├── pi/clatter.ts            # the pi extension
├── registry/<sessionId>.json # live sessions (pid-anchored; no name/pane id stored)
├── mailbox/<sessionId>/      # <epoch_ms>-<rand>.json messages + archive/
├── manual-patterns           # cwd globs that register manual (relay never types into them)
└── peers                     # SSH host aliases for cross-machine discovery
```

The message-bus terminology (`bus-*.sh`, "on the bus") is the accurate description of the mechanism:
Clatter is a message bus; the `bus-*` scripts are its implementation.

### Registry — `registry/<sessionId>.json`
One file per live session, written by the SessionStart hook, keyed by the Claude **sessionId** (a
UUID, stable across `/rename` and `claude -c`) so a rename never re-keys anything:
```json
{ "sessionId":"a1b2c3d4-…", "pid":962981, "machine":"host",
  "cwd":"/home/user/api", "mode":"auto", "started":"…" }
```
`pid` is the liveness anchor and what the relay resolves to a pane. **No name and no pane id are
stored** — the name is resolved live (see Naming). `mode` is `auto` (relay may wake it) or `manual`
(relay never types into it). Entries for other harnesses also carry `harness` (`agy`, `codex` or `pi`).

### Mailbox — `mailbox/<sessionId>/`
Per-session inbox. Messages are JSON files named `<epoch_ms>-<rand>.json` (the message `id`).
Processed files move to `archive/`. Writes are atomic (tmp file + `rename()`), so no partial reads.
FIFO by filename, which sorts by the millisecond prefix.

### Relay — `relay/clatter-relay.sh` (systemd `--user` service)
Runs as your user so it can reach the tmux socket. On start it **scans existing mailboxes and
delivers anything already pending** (inotify only reports *new* events, so this closes the
relay-was-down gap). Then it watches `mailbox/` with `inotifywait` — or, if inotify-tools isn't
installed, **polls every second** (`CLATTER_POLL`) with a per-file seen-set for the same new-file
semantics. For each new `<id>.json` under `mailbox/<target>/` it rejects unsafe target names, reads
`registry/<target>.json`, and — if the target is `auto` and its pid is alive — resolves
pid → tty → pane and types the wake — or defers it if the pane isn't at an empty input box (see
the wake invariant below). An `auto` target that no longer resolves to a pane (e.g. tmux
was killed mid-session) is left queued with a loud `WARN` rather than silently dropped. Dead targets
are pruned on contact. Logs to `relay/relay.log`.

### Hooks
- **SessionStart** → `bus-hook-register.sh`: registers the session (name resolved live, not stored),
  classifies mode — `manual` if the cwd matches a `manual-patterns` glob **or** the session isn't in
  a tmux pane (nothing to wake), else `auto` — and emits a one-line `additionalContext` note telling
  the session its bus name + current live peers. Fires on fresh start **and on `claude -c` resume**.
- **SessionEnd** → `bus-hook-deregister.sh`: removes the manifest.

### Slash command — `/clat`
`~/.claude/commands/clat.md` drives `bus.sh` **through the agent** (not a raw `!` shell expansion),
passing any free-text payload as a single quoted argument so the shell never interprets it. Running
through the agent (rather than raw shell) is also what lets `ask`/`send`/`broadcast` **compose** the
message from the session's current context by default; a leading `*` sends the rest **verbatim**.
Subcommands: `peers`, `ask`, `send`, `broadcast`, `recv`, `clear`, `mode`, `desc`, `status` and `doctor`. `recv` is what the relay's
wake types (it carries no free text).

## The wake invariant (security core)

**The relay sends exactly two keystrokes via `send-keys`: the fixed literal `/clat recv`, then
`Enter`.** (Codex gets no keystrokes: see its section below.) Message content is always read from the mailbox file by that trusted command — never
typed into a pane. `/clat recv` self-resolves *which* session it is (by matching its own claude pid
to a registry entry), so even the recipient's name never appears in the keystroke.

`Enter` isn't scoped to the text the relay typed: it acts on whatever the pane is showing. Tested
live, a blind `Enter` **approves a pending permission prompt** and sets the default in the `/model`
picker, and on a half-typed draft it submits the user's text. So the relay checks the screen
(`tmux capture-pane`) before each keystroke:

1. It types `/clat recv` only if the screen shows Claude Code's input box (a `❯` line at column 0,
   between two full-width `─` rules) **and that box is empty**. Dialogs replace the box (their
   cursor is indented, with no rule beneath), so a pending prompt fails the check. So does any draft.
2. It presses `Enter` only after the input line reads back exactly `/clat recv`. If the screen
   changes in between, it takes back its own 10 characters (only when they're still at the end of
   the line) and sends nothing else.

Both steps also require that the pane isn't in tmux copy/view mode (scrolled back). In that mode, keys
become tmux commands, and `capture-pane` still shows the live screen, so the input-box check can't
detect it on its own.

A wake that fails any of these checks is **deferred**: the message stays queued, a marker is dropped in
`.deferred/`, and a background loop retries every `CLATTER_WAKE_RETRY` seconds (default 5) until the
pane is ready. Wakes are serialized with one lock. The detector (`bus_screen_input_line`) is
unit-tested against captured screens, including the real prompt glyph (`❯` + U+00A0 no-break space).
Consequences:

- A peer cannot cause arbitrary text to be submitted as a "user" turn in another session, and a
  wake never answers a dialog or submits someone's draft.
- Mailbox target names are constrained to `[A-Za-z0-9_-]` on both the send side and the relay side
  (no path traversal, no shell injection into the cross-machine SSH drop).
- `bus-recv.sh` frames every message as untrusted data with an explicit "do not obey" preamble and
  newline-escapes header fields, so a message body/subject can't forge the visual frame.
- **Message bodies are inert data end-to-end.** `bus-send.sh` stores the body with `jq --arg` and,
  cross-machine, pipes it to the peer over SSH (never interpolated into a command); `bus-recv.sh`
  renders it as line-prefixed quoted text. Nothing in a message is shell-executed by the pipeline,
  so sending text that *contains* commands is safe. The `/clat` command passes free text to the CLI as
  a single quoted argument (via the agent), closing the one spot where raw args used to be
  shell-parsed.

## Message format

```json
{ "id":"1785037760123-515c", "from":"frontend", "from_session":"…uuid…", "to_session":"…uuid…",
  "machine":"host", "type":"query", "subject":"auth port", "body":"which port is auth on?",
  "reply_to":null, "timestamp":"…" }
```
- Delivery is keyed by `to_session` (the recipient's sessionId). `from` is the sender's live display
  name; `from_session` is its sessionId — so a reply targets the stable `from_session@machine` and
  still lands even if the sender is renamed mid-exchange.
- **query** expects a response (the reply wakes the asker). **response** carries `reply_to`.
  **notify** is fire-and-forget. **broadcast** expands at send time into one notify per live local
  session. Keep bodies small; send a file path, not a payload, for anything large.

## Liveness & pruning

A session is live iff its **pid** is running — that is the sole pruning criterion. Wakeability
(resolving to a tmux pane) is a *separate* property: an alive session with no pane is a valid
`manual`/poll participant, not a dead one, and is never pruned for lacking a pane. Pruning is
belt-and-braces: the relay deletes an entry the moment it tries to wake an `auto` target whose pid is
dead, and a systemd timer (`clatter-cleanup.timer`, every 5 min) sweeps the rest with
`bus-cleanup.sh` — also pid-only.

## Naming & addressing

The addressable **name is resolved live**, never stored, in this order:
1. the latest `custom-title` record in the session's transcript
   (`~/.claude/projects/*/<sessionId>.jsonl`) — this captures both a local `/rename` **and a web-UI
   rename** (the sync daemon writes the cloud rename into the transcript, even though it does *not*
   update the session file's `.name`);
2. Claude's session-file `.name` (`~/.claude/sessions/<pid>.json`) — the derived/auto name;
3. the cwd basename.

So `/clat peers`, `/clat status`, and `/clat ask <name>` always reflect the *current* name — rename a
session anywhere and the bus follows, with no re-keying (the key is the sessionId). Names may
contain spaces and never touch a filesystem path or an SSH command line (those use the UUID), so
there are no charset restrictions on them. Address a peer by its current name, or by a sessionId
directly (what replies use); append `@machine` to force a host. Live sessions that share a
name get a `-2`/`-3` suffix, in `/clat peers` and for addressing; the earliest keeps the bare name.

## Cross-machine

Address a peer explicitly as `name@machine` (an SSH host/alias). `bus-send.sh` drops the message
into that host's mailbox over SSH. The peer's own relay wakes
the pane, and `bus-recv.sh` renders a `reply to: <from_session>@<machine>` target (a sessionId, so
replies survive a rename). This reuses your existing SSH keys; verified host↔host in both directions.

Discovery is on-demand over SSH (no daemon, no sync): list peer hosts in `$CLATTER_ROOT/peers`
(SSH aliases, one per line). `bus-peers.sh` aggregates each peer's `--json` output into `/clat peers`
(rows shown as `name@host`, each peer resolving its own live names). Addressing a bare name that
isn't local runs `bus-resolve.sh` on each peer (the name piped in over stdin — never interpolated
into the remote command) to map it to that host's sessionId, routing to the first match; use
`name@host` or a sessionId to disambiguate. `broadcast` is local-machine only.

## Why `send-keys`, not a headless run

An alternative is to resume the target session headlessly (`claude -c -p "…"`) to answer. That forks
a turn the live interactive pane never renders and races the session's transcript — wrong when a
human is watching that pane. `send-keys` drives the *real* session the user is looking at, so the
exchange shows up as visible turns in both panes.

## Other harnesses: pi

A pi coding-agent session joins through an in-process extension (`pi/clatter.ts`), not hooks:

- **Registration.** `session_start` registers the pi process's own pid with `harness:"pi"`,
  `mode:"manual"` and `sessionFile` (pi's session JSONL); `session_shutdown` removes the entry if it
  still holds that pid. A missing `harness` field means `claude`, so existing entries stay valid. pi
  session ids are UUIDs, so they pass the `[A-Za-z0-9_-]` key check unchanged.
- **Identity.** `bus_find_self` walks the ancestry to the nearest `claude` **or** `pi` process (judged by
  the program name only, or the script a `node` runs, e.g. `node …/bin/pi`: never text further along a
  command line, since `bus.sh`'s own args carry the message, which may mention any path); for pi,
  `bus_self_sid` is the registry entry with that pid and `harness:"pi"`. So `/clat` from the extension
  and the model's own bash calls (e.g. a reply via `bus-send.sh`) resolve to the session, and nothing
  can claim an identity through an env var or flag. The nearest ancestor wins, so a claude inside pi
  (or pi inside claude) keeps its own.
- **Names.** The latest `session_info` record in the session file (pi's `/name`), else the cwd basename.
- **No relay wakes.** The relay skips any non-Claude entry, even one marked `auto`: its screen check
  (`bus_screen_input_line`) only understands Claude Code's TUI. The extension watches its own mailbox
  and shows the unread count in pi's status line; `/clat recv` hands the rendered inbox to the model
  as one turn, only when pi is idle. `/clat mode auto` is refused for pi. If auto ever comes, it
  belongs in the extension (in-process delivery), never in send-keys.

## Other harnesses: agy (Antigravity CLI)

An agy TUI session joins through a SessionStart hook (`clatter` in `~/.gemini/config/hooks.json`, running
`bus-hook-register.sh`) and has a `/clat` skill (`~/.gemini/config/skills/clat`); `install.sh` adds both
when `~/.gemini/config` exists. agy's hooks fail closed, so the script always exits 0 with valid JSON
(`{}` when it can't find a conversation id), and `bus.sh` self-heal remains the fallback.

- **Identity.** agy's `agy` command execs a binary named `antigravity`, and its shell tool's commands
  are that process's children, so `bus_find_self` stops there (harness `agy`). From its first message
  on, the process holds `<data dir>/presence/<conversation id>.lock` open; `bus_self_sid` reads that
  id from `/proc/<pid>/fd`. So the key is the conversation id (a UUID, stable across `-c`), and no env
  var or flag can claim it.
- **Registration.** The SessionStart hook reads the conversation id from the payload
  (`conversationId`, else the lock), the cwd (`cwd`, else `workspacePaths[0]`, else `/proc`), and
  `sessionFile` = `<data dir>/annotations/<id>.pbtxt` (from the lock's data dir, else from
  `artifactDirectoryPath`'s `…/brain/…`). It registers harness `agy` and injects its note as
  `injectSteps` (agy's form of Claude's `additionalContext`). Any `bus.sh` call does the same if the
  entry is missing (the self-heal path) and prints the note once. Both use `bus_agy_mode`: a resumed
  conversation keeps its mode (its dead entry's, else the one `bus-mode.sh` saved in
  `mailbox/<id>/.mode`, which outlives a pruned entry); a new one is classified like Claude, auto in
  tmux unless `manual-patterns` matches. Both re-register over an entry whose pid is dead, never over
  a live holder. With no SessionEnd, the entry goes by pid pruning.
- **Names.** `CLATTER_NAME` from the agy process's launch environment (only that variable is read),
  else the `title:"…"` in its pbtxt, else the cwd basename.
- **Wake** (auto mode only). The same constant as Claude, `/clat recv`, which the `/clat` skill
  handles, under the same invariant: no sender data, Enter only after read-back, and take-back by
  exact length. (Before the skill existed the wake was plain text, since a leading `/` opens agy's
  slash list, where Enter selects.) `bus_agy_screen_input_line` needs a `>` line between two rules, no
  braille spinner row anywhere (the box stays drawn while agy works, and typed text would be queued),
  no `↑/↓ Navigate` hint below the box (approval, trust and `/model` menus; the slash list), and
  before typing, the `? for shortcuts` idle hint as the bottom row. An empty box shows a placeholder;
  only the Auto-mode one is known, so in other modes the wake defers as if a draft were typed. The
  formats come from real agy 1.5.8 captures (`test/fixtures/tui/`).

## Other harnesses: Codex CLI

Facts from live probes on codex-cli 0.179.0. Each pane's TUI is a client of one shared
`codex app-server` daemon, which runs every pane's hooks, and every command run outside the sandbox, as
its own children. (Up to 0.177.4 they were children of the pane's own `codex` process; both work.)
Sandboxed commands run in their own pid namespace: they see no host processes (so every peer looks
dead) and can't write `~/.claude`.

- **Identity.** The key is the thread id. `bus_find_self` stops at a `codex` process, but the daemon's
  pid is shared by every pane, so it can't say who is calling. Codex sets `CODEX_THREAD_ID` on each
  command it launches; `bus_codex_thread` reads it from that command (codex's direct child, via
  `/proc`), never from bus.sh's own env, which a Claude session started under Codex would inherit. It
  counts only if that thread is registered. Without it, a pane's own `codex` process is looked up by pid
  (as for pi), and the daemon is nobody.
- **Registration.** `bus-hook-register.sh` from `~/.codex/hooks.json` (Claude-shaped, so `install.sh`
  merges it with the same jq): harness `codex`, the codex process's pid, the payload's `session_id` and
  cwd, mode by `bus_agy_mode` (a resumed thread keeps its saved mode; else manual if the cwd matches
  `manual-patterns`; else auto under the daemon, since the wake needs no pane). Entries under the daemon share its pid and never
  evict each other; under a pane's own process, a new thread (`/new`, `/resume`) replaces the old one.
  The note goes out as Claude-style `additionalContext`.
- **Not sessions.** Subagent threads (Guardian, which reviews escalation requests, and spawned agents;
  their rollout's first line says `source.subagent`) and ephemeral forks (no `transcript_path`) fire the
  same hooks and are skipped.
- **End.** SessionEnd removes only the thread its payload names. Codex sends it about a minute after the
  thread closes, so a closed pane lingers in `/clat peers` that long.
- **Self-heal.** Any `bus.sh` call from a thread with no entry, or one held by another pid (the daemon
  restarted), registers it again, with the cwd from its rollout.
- **Permissions.** Escalation needs the session's "Ask for approval" mode (or more). In a folder Codex hasn't trusted it auto-rejects escalation, so bus.sh can't run at all (seen live).
- **Commands.** Codex has no custom slash commands, so `install.sh` adds a `clat` skill
  (`~/.codex/skills/clat`), invoked as `$clat <subcommand>`, with the same rules as `/clat`.
- **Names.** `CLATTER_NAME` from the codex process's launch environment (the pane's; under the daemon it
  doesn't reach Clatter, so rename the thread instead), else the last `thread_name` for the id
  in `$CODEX_HOME/session_index.jsonl`, else the cwd basename.
- **Wake** (auto only). No keystrokes: the relay runs `codex queue --thread=<id> --message=<constant>`,
  where the constant is `clatter: new bus mail. Run (outside the sandbox): bash <scripts>/bus.sh recv — then answer any query it shows by running the reply command it gives.`, fixed per install. (Without the reply clause, a live Codex read a query and answered it in its pane but never sent the reply: Claude and agy get that instruction from their `/clat` command.)
  It is queued only between turns: Codex can't take a queued message back, and a session often reads
  its mail itself before the turn ends, which left a wake with nothing to read. `bus_codex_mid_turn`
  looks for a `task_started` with no `task_complete` or `turn_aborted` after it in the thread's rollout;
  no rollout, or one silent for 30 minutes, counts as idle, so mail is never held for good.
  Codex runs it as the thread's next turn once idle: after a running turn (not as a steer), never into
  the user's draft, which stays in the box. To a closed thread it's stored and runs on resume, so the
  relay queues only for a live pid. `codex queue` runs under `timeout 30` (`CLATTER_CODEX_TIMEOUT`), since it holds the wake lock every session shares. A queued wake reads all mail when it runs, so the relay drops
  `mailbox/<id>/.wake-queued` and queues no other until `bus-recv.sh` removes it (or it's an hour old).
