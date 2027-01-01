# Agents Aloud — Project Context

macOS SwiftUI app that reads agent transcripts aloud. Surfaces a
unified sidebar of recent Claude Code (`~/.claude/projects/`) and
Codex (`~/.codex/sessions/`, indexed via the freshest `state_5.sqlite` under `~/.codex/`)
sessions, renders the selected session as a chat-style transcript
view, and speaks assistant messages through one of two TTS backends
(macOS system `say`, or ElevenLabs streaming). An optional rewriter
step pre-processes message text via a CLI before TTS so spoken output
strips code blocks, formats prose, and shortens preambles.

## Architecture at a glance

```
Sources/
├── App/                  @main + scene + command menu
├── Models/               Immutable domain types (enums, DTOs)
│   ├── SessionsState           .loading / .loaded / .failed carrying last-known payload
│   ├── TranscriptState         same pattern for one session's transcript
│   ├── PlaybackState           (inside SpeechController) idle/speaking/paused + queue
│   ├── TranscriptSource        .claude / .codex — source-of-truth for source-aware UI
│   ├── TranscriptDisplayLimits the 50-message rolling-window cap
│   ├── LoadedTranscript        visible messages + how far the loader has read, hidden ones included
│   └── ...
├── Services/             I/O and actors
│   ├── ClaudeSessionRegistry     reads ~/.claude/sessions/ (live CLI processes; sidebar source)
│   ├── ClaudeStorageService      actor; summarizes live sessions' JSONL, mtime-cached
│   ├── ClaudeTranscriptParser    nonisolated; Claude JSONL → TranscriptMessage[]
│   ├── CodexStorageService       actor; session list from the database, backward + incremental rollout loads
│   ├── CodexThreadDatabase       SQLite session index reader; freshest root/sqlite state_5.sqlite under ~/.codex/
│   ├── CodexTranscriptParser     nonisolated; Codex rollout JSONL → TranscriptMessage[]
│   ├── TranscriptFileWatcher     DispatchSource on the selected file + retry on ENOENT
│   ├── SpeechController          @Observable; queue + routing across drivers
│   ├── SpeechBackendDriver       protocol + SystemVoice / ElevenLabs impls
│   ├── SystemVoiceRenderer       text → PCM via `say -o`, read while the file grows
│   ├── StreamedSpeechPlayback    PCM stream → playback events; shared by both backends
│   ├── StreamingAudioPlayer      plays PCM streams (AVSampleBufferAudioRenderer)
│   ├── ElevenLabsClient          URLSession TTS client
│   ├── MessageRewriter           splits long messages, checks each rewritten part, falls back to SpokenText
│   ├── SpokenText                drops symbols, addresses and code names without a model
│   ├── ClaudeCLISpeechProcessor  optional rewriter via `claude --print`
│   ├── ClaudeSignInSettings      the only part of the user's Claude settings a rewrite gets
│   ├── CodexCLISpeechProcessor   active Codex rewriter via per-message `codex exec --json`
│   ├── CommandSearchPath         finds claude / codex, and their PATH, when opened from Finder
│   ├── RewriterCLI               what both rewriters share, such as the time limit
│   ├── CodexExecJSONStream       incremental JSONL parser; completed turn before process exit
│   ├── ChildProcessSupport       shared SIGPIPE / kill / pipe-draining rules for say, claude, codex; OrphanGuard
│   └── NowPlayingCoordinator     MPNowPlayingInfoCenter + media-key bridge
├── Stores/
│   ├── AppModel          @MainActor @Observable; top-level coordinator
│   └── TranscriptReadScheduler  when a changed transcript is read again
├── Views/                SwiftUI; one file per screen + SourceBrandIcon helper
└── Support/              KeychainStorage, PerfLog, TranscriptTailReader, BackwardLineReader, small extensions
```

## Load-bearing decisions (don't re-derive these)

- **Support the latest upstream apps, not old versions.** Agents Aloud
  tracks current Codex and Claude Code releases and their storage formats.
  Users are expected to keep both the source apps and Agents Aloud updated.
  Don't add schema detection, version branches, or compatibility layers just
  to support outdated app versions. Protecting source data remains mandatory:
  integrations read it without modifying or migrating the upstream stores.

- **Codex speech rewriting uses per-message `exec --json`, not App Server.**
  New preferences default to GPT-6 Luna / low reasoning / low verbosity /
  Standard; Fast is an explicit Settings opt-in. (For Claude: Sonnet / low.
  The comparison is in the same document.) Models Codex stops serving
  leave the picker and saved preferences for them migrate to the default, since
  an unservable model fails every rewrite. A failed rewrite speaks the source
  text and shows one notice per run of failures, so rewrites fail early: see
  `RewriterCLI.timeLimit` and the `error` events in `CodexExecJSONStream`. Don't
  flatten the limit; long messages need most of it. The shipping processor keeps the speech rubric in the prompt
  argument and returns the completed agent message only after successful
  `turn.completed`, while a bounded background reaper owns process teardown.
  Message text never goes to disk, where a crash would leave it.
  The 2026-08-25 fixture run measured roughly 0.5 seconds saved in that teardown
  tail. Replacement instructions and the persistent App Server prototype remain
  eval-only choices: much smaller input, but no demonstrated completion-latency
  win and a serious build-to-regenerate command mutation in the replacement
  variants. TTS still waits for the whole rewrite. The App Server prototype
  lives in `Tests/AppServerExperiment`, so it can be measured again but doesn't
  ship. Don't move it back without a win to show for it. Decisions,
  failure-path caveats, tracked evidence, and exact restart commands:
  [docs/rewriter-optimization.md](docs/rewriter-optimization.md).

- **`swift build`-based adhoc signing prompts the Keychain on every
  rebuild.** The fix: `build_and_run.sh` auto-signs with the user's
  Apple Development identity so the designated requirement is stable.
  Don't "simplify" back to adhoc.
  See: [script/build_and_run.sh](script/build_and_run.sh),
  [Sources/Support/KeychainStorage.swift](Sources/Support/KeychainStorage.swift)

- **`AppModelTests` passes a UUID-scoped Keychain service** so
  `swift test` doesn't prompt the user for the real app's stored API
  key. Don't let AppModel default to the production service name
  inside tests.

- **Cold-start session load is deliberately sequential**, not
  parallelized with `withThrowingTaskGroup`. An earlier parallel
  version regressed wall time 2–4× due to Foundation / allocator
  contention under concurrent JSON parsing. The per-session summarize
  is mostly CPU-bound and Apple's allocator serializes anyway.
  See: [ClaudeStorageService.swift](Sources/Services/ClaudeStorageService.swift)
  (`loadSessions`).

- **Codex sessions are indexed via SQLite, snapshotted before every
  read.** The `threads` table is the authoritative session list;
  display names and archive state are read there (the rollout JSONL has no
  title field). **There is no filesystem fallback.** One existed: any database
  error made every poll read the last hour's rollouts whole, and they reach
  11 GB (a 600 MB one took 7 s and 1.9 GB of memory). A missing database means
  no sessions; any other error throws, and AppModel keeps its last known list.
  **Display names come from `threads.name`,
  not `threads.title`.** Verified 2026-08-30: `name` held "Debug speech
  rewriting" while `title` still held the full initial prompt. The query
  requires `name` (added by migration 41); no legacy-schema detection.
  Blank names fall back to `title`, then the first prompt, then the project
  basename. Each poll reloads names even when transcript/activity timestamps
  are unchanged; title and WAL-rename regressions live in
  `CodexThreadDatabaseTests`. **The DB path is version-
  dependent and has moved BOTH ways**: Codex.app v149 relocated it from
  `~/.codex/state_5.sqlite` to `~/.codex/sqlite/state_5.sqlite` (2026-06),
  then a later release moved it BACK to `~/.codex/state_5.sqlite`
  (2026-06-19). Each move leaves the old file behind to go stale, so
  LOCATION is an unreliable signal. `CodexThreadDatabase.preferredDatabaseURL`
  therefore picks whichever candidate was **written most recently**
  (max mtime of the `.sqlite` and its `-wal`), on every load because a
  move can happen while the app runs, NOT a fixed preferred path — an
  earlier "prefer the `sqlite/` subdir when present" heuristic silently froze
  the sidebar on a 5-day-stale DB after the move-back, since the stale
  subdir file still existed. If the Codex sidebar goes
  stale again after a Codex update, first confirm
  `preferredDatabaseURL` is resolving to the freshest file (the DB may
  have moved to a brand-new third location not in the candidate list).
  We can't read the live DB directly either — plain
  `SQLITE_OPEN_READONLY` fails with `SQLITE_CANTOPEN` because SQLite
  needs to write the -shm file for WAL lock coordination and Codex's
  writers hold those locks; `?mode=ro&immutable=1` succeeds but
  silently misses every write still in the -wal (observed: a 3.8 MB
  WAL containing hours of unflushed activity, causing renamed
  sessions to display the original first user prompt and stale
  updated_at to drop sessions out of the `since:` cutoff entirely).
  Each loadThreads call therefore copies main + -wal + -shm into a
  per-call temp dir under `FileManager.default.temporaryDirectory`
  and reads the copy with full WAL semantics. APFS clones the files
  via copy-on-write, so the cost is metadata-only. The snapshot is
  opened READ-WRITE, not read-only: SQLite refuses to open a
  WAL-mode database on a read-only connection unless a valid -shm
  already exists, and a cleanly-exited Codex checkpoints and deletes
  the sidecars — a read-only open of the bare snapshot then fails
  with SQLITE_CANTOPEN at the first statement (this bug shipped).
  See: [CodexThreadDatabase.swift](Sources/Services/CodexThreadDatabase.swift),
  [CodexStorageService.swift](Sources/Services/CodexStorageService.swift)

- **Automated runs are not conversations.** `codex exec` threads
  (`source = 'exec'`), Codex runs started by Claude Code's plugin
  (`originator = 'Claude Code'`; their source is `vscode`, like the Codex app's
  own) and headless `claude -p` runs stay out of the sidebar, because auto
  Live Speak would read them aloud. For Claude, `entrypoint` alone
  isn't enough: see the registry facts below.

- **No message is too long to rewrite.** There was an 8,000-character limit, and
  longer messages were read out Markdown and all. `MessageRewriter` splits them
  and runs the parts side by side, which is also 2-3x faster. A model can drop a
  part without a sign of it, so each one's length is checked against its source.

- **The rewriter's instructions are tested as a whole.** Moving one sentence
  made Haiku return nothing for a quarter of longer messages. The sentences about
  the `<reply>` tags keep details that Claude Code adds to every message, the
  user's email address among them, from being read aloud; they're added around
  whatever the user writes in Settings.
  See: [docs/rewriter-optimization.md](docs/rewriter-optimization.md)

- **Rewriters get no tools.** The text they rewrite can quote a web page or an
  issue, so an instruction hidden there must have nothing to act with. Claude
  takes `--tools ""`. Codex has no such switch, and its read-only sandbox isn't
  one: commands can still read every file, and it doesn't cover the accounts
  connected to the user's ChatGPT, which Codex offers by default. So each
  feature is turned off by name. Before adding or removing one, list what's left
  by pointing the CLI at a local fake provider.

- **Rewriter logs carry no message text and nothing a CLI printed**, because
  either can quote a conversation and the system log isn't private. Each rewrite
  logs one line with a category, exit status and sizes (`RewriterCLI.log`).
  The CLI's own words go in the on-screen notice only.

- **Start children that do slow work with `ChildProcess.launch`.** A quit
  handler can't run in a crash or a `kill`, so `OrphanGuard` is a small shell at
  the other end of a pipe that stops them when the pipe closes.

- **Test CLI changes with a Finder-like PATH**
  (`env -i HOME=$HOME PATH=/usr/bin:/bin …`). Launched from a terminal the app
  inherits a full PATH, which hid that an npm-installed `codex`, a Node script,
  failed for anyone opening the app normally. `CommandSearchPath` asks the login
  shell for its PATH once, in the background. What it sends the shell has to stay
  free of zsh or bash syntax: it may be fish.

- **Claude rewrites launch with `--safe-mode` and no settings.** Safe mode keeps
  the user's CLAUDE.md, hooks and plugins out of the prompt and is the leanest
  mode that still uses their subscription; `--bare` needs an API key. It still
  looks into their `additionalDirectories`, and macOS blames the app: someone
  with one in Documents was asked to let Agents Aloud in there. So their settings
  are left out too, except what decides how to sign in (`ClaudeSignInSettings`).
  To see whether a CLI touches a folder, run it under a `sandbox-exec` profile
  with `(deny file-read* (with send-signal SIGKILL) (subpath "…"))`.

- **A failed load is not an empty list.** Sidebar refreshes run one at a time
  and are never cancelled once started; a source that throws keeps its last
  known sessions. Treating failure as "no sessions" purges Live Speak and read
  state, and the next pass auto-enables Live Speak on everything as new. This
  shipped: overlapping registry events cancelled each other's refreshes.
  The reverse holds too: a missing session registry or Codex database means
  that agent isn't installed, which is no sessions and no error.

- **No sidebar floor, no padding — sparse is correct.** The old
  minimum-5 floor padded quiet periods with stale relics (seen in the
  wild as five ancient Codex sessions at the bottom of the sidebar);
  it's gone on purpose. Each source enforces its own window and the
  merge is a pure sort: Claude is live-only (registry; windowless by
  construction), Codex gets a tight 1-hour window — researched 2026-06: there is no
  Codex live-process signal (the app-server protocol only covers
  threads a client itself owns; every third-party viewer falls back
  to recency), so a short window is the honest approximation of
  "live".

- **Claude has no authoritative HISTORICAL session index** — the JSONL
  filesystem is the source of truth for past sessions. We've checked:
  Anthropic GitHub issues #9898, #29150, #14124 confirm there's no
  equivalent of Codex's `state_5.sqlite`. But there IS a live-process
  registry (next bullet), and the sidebar's Claude side is built on
  it.

- **The Claude sidebar is live-only, sourced from
  `~/.claude/sessions/`** (one JSON file per running process — the
  same data `claude agents --json` prints, read directly). Product
  decision: the app is a companion for conversations the user is
  actively having; a recency window of closed sessions is noise.
  Hard-won registry facts, verified empirically (claude CLI 2.1.17x, 2026-06):
  - `entrypoint` is the discriminator, NOT `kind`: terminal sessions
    are "cli", the desktop app is "claude-desktop", and
    `claude --print` runs register as "sdk-cli" while still claiming
    `kind: "interactive"`. This app's own rewriter spawns
    `claude --print` per message — without the sdk-cli exclusion the
    sidebar flashes a phantom session on every rewrite.
  - `entrypoint` is inherited through the environment, so `claude -p` started
    inside a desktop session also claims "claude-desktop". Sessions the app
    really hosts carry `hostSessionId`; those children don't (CLI 2.1.358,
    2026-12).
  - Terminal `/name` and desktop-app titles both land in the entry's
    `name`. Unnamed sessions fall back to transcript-derived titles.
  - Since CLI 2.1.19x (2026-07) `name` is auto-populated for EVERY
    session with a derived slug ("malos-23") tagged
    `nameSource: "derived"`; explicit `/name` entries omit
    `nameSource`. The registry reader nils out derived names so the
    transcript title chain (custom-title → ai-title → first prompt)
    wins — only surface names that encode user intent. Absent or
    unrecognized nameSource values are trusted.
  - Entries can outlive crashed processes; validate with
    `kill(pid, 0)` before trusting.
  - Files are rewritten in place, so a read can find one empty. Each file
    that can't be read is read again after 5 ms, then stands on what it last
    held; skipping it would end that session's Live Speak.
  - cwd → `~/.claude/projects/` directory mapping replaces every
    non-alphanumeric with '-' (so `/.config` produces a double dash).
  - A registry-directory watcher makes launches/exits appear instantly;
    busy/idle flips rewrite files in place (no directory vnode event) and
    ride the 5s poll instead.
  See: [ClaudeSessionRegistry.swift](Sources/Services/ClaudeSessionRegistry.swift)

- **Live Speak "new message" = unknown ID AND newer than the
  session's timestamp frontier — set membership alone is unsound.**
  The known-assistant set holds only the previous rolling WINDOW
  (50-message cap), and the window can slide BACKWARD: a rewind
  rewrites the prefix (Fable safeguard-stop, double-escape edit),
  escape during the thinking phase appends an interruption marker
  whose parse rule drops the aborted prompt (shrinking the visible
  list by one), and the intermediates filter toggle widens the
  window. In each case old messages scroll into the window looking
  "new" by membership and got replayed aloud — confirmed live
  2026-08-12 by simulating the window diff against the real
  transcript: one escape-during-thinking replayed one hours-old
  message. `assistantTimestampFrontierBySession` (newest assistant
  timestamp ever observed; advances on every commit including silent
  seeds, never retreats) gates arrivals with strict `>`. Same-instant
  messages within one commit batch all pass (the frontier advances
  after filtering). Messages the narration filter hides advance it too
  (`LoadedTranscript.newestAssistantTimestamp`): counting only visible ones
  made turning the filter off mid-turn speak everything it had hidden. Changing
  the setting refreshes every Live Speak session and discards loads still
  running for the old value, so nothing is skipped either. A later-commit
  message with the exact frontier
  timestamp is dropped — accepted, real arrivals are seconds apart.
  See: [AppModel.swift](Sources/Stores/AppModel.swift)
  (`refreshTranscript`),
  `liveSpeakDoesNotReplayMessagesThatScrollBackIntoTheWindow`.

- **Auto Live Speak for new sessions (Settings → Live Speak, default
  off) + undo toast.** Newcomer = a session with no
  `lastSeenModifiedAtBySession` entry, captured BEFORE the seen-state
  baseline loop in `refreshSessions`; the first successful refresh
  after launch baselines instead of enabling. Auto-enable seeds the
  known-assistant set empty and the frontier at the start of the previous
  refresh, which didn't see the session: what it has said since is spoken,
  and history brought along by a resume or fork is older and stays quiet.
  Letting the first load seed it instead swallowed replies that were already
  written, which is normal for Codex because it is only polled. Because the
  JSONL usually doesn't exist yet at enable time (registry entry lands at
  process launch, transcript at first prompt), live-read watchers self-heal: terminal ENOENT drops the
  watcher from the pool and `reconcileLiveReadWatchers` — called on
  EVERY refreshSessions pass, not just the selected branch — re-arms
  it on the 5 s cadence. Without that re-arm the watcher died once
  and the auto-enabled session never spoke (caught in live
  verification, 2026-07-03). Any other watcher failure is handled the same way.
  See: [AppModel.swift](Sources/Stores/AppModel.swift)

- **Live Speak's setting outlives a session leaving the sidebar.** Codex
  conversations leave after an idle hour and Claude sessions when they quit,
  and both come back. The choice, known messages and frontier are kept until
  the app quits. Purging them turned Live Speak off over lunch without a word.
  A session the user turned off is never auto-enabled again; otherwise a
  Claude session that is started again counts as new, and a returning Codex
  conversation doesn't.
  See: [AppModel.swift](Sources/Stores/AppModel.swift)

- **The file watcher reports every file once when it starts watching it.**
  No event announces what a file already holds, and it may hold unread
  messages: a transcript can appear late, be replaced, or move to another
  project folder mid-session (Claude Code marks that with `relocated`
  records). Asking for the path already being watched does nothing, so the
  5 s poll doesn't trigger reloads.
  See: [TranscriptFileWatcher.swift](Sources/Services/TranscriptFileWatcher.swift)

- **A changed transcript is read at once, then rests.** Every read goes through
  `TranscriptReadScheduler`: one at a time per session, never cancelled, and
  changes during a read or the 100 ms after it share one more. The fixed 150 ms
  wait it replaced came before every reply, and each write started it over, so a
  file written to without a pause was never read at all. Reading mid-write is
  safe because both loaders stop at the last complete line: reads placed at
  every byte of a Claude and a Codex transcript lost, repeated or misread
  nothing (2027-01-01). From write to speech queue: 153 ms before, 2 ms after.
  See: [TranscriptReadScheduler.swift](Sources/Stores/TranscriptReadScheduler.swift)

- **The Live Speak toast is a non-activating NSPanel whose screen is
  chosen by MOUSE LOCATION, not `NSScreen.main`.** Hard requirements:
  render over other apps' full-screen spaces on the display the user
  is looking at, and never steal focus from the terminal.
  `.nonactivatingPanel` + `orderFrontRegardless()` (never makeKey),
  collectionBehavior `[.canJoinAllSpaces, .fullScreenAuxiliary,
  .ignoresCycle]`, level `.statusBar`. `NSScreen.main` is the screen
  of THIS app's key window, not the user's — verified live: the toast
  landed on the MacBook display while the user worked full-screen on
  the Studio Display. Mouse location is the permission-free attention
  proxy (reading another app's focused-window screen needs the
  Accessibility permission). User notifications were rejected: ~5 s
  banner unless the user changes a System Settings style, suppressed
  by Focus modes, not keyboard-actionable. Keyboard accept/dismiss is
  deliberately absent — Enter/Escape would require key-window status,
  i.e. focus theft mid-typing; the chord-hotkey alternative is in
  [TODO.md](TODO.md).
  See: [LiveSpeakToastPanel.swift](Sources/Views/LiveSpeakToastPanel.swift)

- **Live Speak groups playback by session, not global message arrival.**
  A chosen auto session keeps its run through its current audio and until
  it has no queued messages left. New arrivals extend that run, including
  items still pending or being rewritten. The next session has the oldest waiting
  message. Choosing that session commits the handoff even if its first
  rewrite is unfinished; a later arrival from the old session waits its turn.
  There is no wait for the upstream agent to finish, grace period, run limit,
  or alternate chronological mode. A continuously busy session can delay
  others indefinitely: continuity is the deliberate default, and no backlog
  is automatically discarded.

  - One arrival-ordered backing collection supplies a projected playback
    order. Preparing an item does NOT reserve its playback position. Do not
    restore the old committed-frontier insertion rule.
  - Pending rewrites follow the same session priority as playback, with
    manual requests first. When the chosen session has no pending rewrite,
    prepare other sessions opportunistically while its audio plays. Never
    cancel an in-flight rewrite merely because priorities changed. Instead, the
    message that should play next gets a second rewrite alongside it, so a
    click on Speak doesn't wait out someone else's. Never more than two.
  - Manual Speak requests are FIFO, ahead of queued auto work, without
    interrupting current audio. Speak from Here remains an ordered manual
    sequence; overlapping auto items become manual without losing their
    rewrite state, while active/already-manual items are not duplicated.
    After a manual detour, resume the chosen auto session if it
    still has work. Skip removes one message; Stop clears the entire queue.
  See: [SpeechController.swift](Sources/Services/SpeechController.swift),
  [docs/live-speak-queue.md](docs/live-speak-queue.md).

- **Hold is a gate on the auto queue, NOT a playback state.**
  `SpeechController.isHoldingAutoItems` blocks promotion of `.auto`
  (Live Speak) items only; manual Speak plays through it, engaging it
  never touches the current utterance, and pause / resume / stop /
  skip keep their exact meaning while it's on. Folding it into pause
  was designed and rejected: with manual-plays-through, the transport
  button would silently change meaning mid-message (pausing "that
  message," then reverting to "held" when it ended). Load-bearing
  details:
  - Playback considers the first eligible item in projected order;
    it never skips a pending rewrite to play a later ready item.
    Manual priority allows Speak through even when auto items are
    already prepared. Rewrite completion never makes an auto item
    outrank a manual request.
  - Rewrites continue under Hold, using the same preparation priority
    as normal playback, so releasing a prepared backlog need not wait
    for another CLI round trip. Release drains the backlog in FULL in
    session-grouped order. Collapsing to newest-per-session was
    considered and rejected — replay is sometimes the point, and
    skip / stop already shed a stale backlog cheaply.
  - Not persisted across launches: a hold means "right now," and
    restoring it would silently muzzle the app with no event to make
    the state discoverable.
  - The toolbar toggle sits OUTSIDE ContentView's
    `selectedSession != nil` check — Live Speak runs on sessions that
    aren't selected, so auto items pile up with no selection at all
    and a Hold that vanished with the selection would be a dead end.
    The transport group (pause / stop / next) lives outside the check
    for the same reason: audio can be playing with nothing selected
    (launch, or a live session dropping out of the sidebar), and its
    buttons already self-disable when idle. Only the per-session Live
    Speak toggle stays selection-gated.
  - Keeping a rate-0 `MPNowPlayingInfo` entry alive while held (so the
    media key could toggle it from the terminal) was designed and
    rejected: it squats on the system media-key chain indefinitely.
    Now Playing stays reserved for actual playback, and Hold is
    app-activated.
  See: [SpeechController.swift](Sources/Services/SpeechController.swift)

- **Playback failures that would repeat stop the queue; they don't burn
  it.** Network, key, quota or voice errors, two failures in a row, or a
  failure while paused put the message back and set
  `SpeechController.playbackSuspension`; a lone bad message is skipped.
  Drivers classify through `SpeechPlaybackFailure`.
  See: [docs/live-speak-queue.md](docs/live-speak-queue.md)

- **The suspended-speech chip is gated on a NON-EMPTY QUEUE, not just
  on being suspended.** It renders when speech is paused, held, or stopped by
  a failure and `queue.count >= 1`, covering every cause with one indicator — a forgotten plain pause already
  accumulated a silent backlog before Hold existed, because a paused
  `activePlayback` blocks promotion. Persistent, no auto-dismiss:
  the failure it exists to catch is pausing, getting absorbed, and
  finding a ten-minute backlog later. A forgotten pause with an empty
  queue is deliberately invisible — nothing is waiting to be missed.
  Two traps, both hit during implementation:
  - **`presenter?.update(suspendedSpeechState)` never evaluates its
    argument when the presenter is nil**, which it is at init (the App
    wires it a beat later). The first `withObservationTracking` pass
    therefore registered ZERO reads and the chip stayed dead for the
    entire session. Read the state into a local BEFORE the optional
    chain. Caught by
    `suspendedSpeechChipAppearsOnlyOnceSomethingIsWaiting`.
  - `suspendedSpeechState` reads all its inputs unconditionally
    before its `guard`, because those reads ARE the observation
    subscription — short-circuiting one silently stops the chip
    updating on that property.
  The chip updates its `NSHostingView.rootView` in place rather than
  rebuilding its panel (the toasts' approach): it's persistent and its
  count moves on every arrival, so an orderOut/orderFront cycle per
  message would visibly flicker.
  See: [LiveSpeakToastPanel.swift](Sources/Views/LiveSpeakToastPanel.swift),
  [AppModel.swift](Sources/Stores/AppModel.swift)

- **The sidebar sorts, flags unread, and labels relative time on
  `SessionSummary.activityTimestamp`, NOT the file's mtime.** Claude
  Code appends bookkeeping records that render nothing:
  `{"type":"system","subtype":"away_summary"}` recaps (added ~CLI
  2.1.2xx; fired while the user is AWAY, so typically many minutes
  after the last real turn — 35 transcripts on this machine currently
  end with one, the worst 5.9 days past its last visible message) and
  `turn_duration`. `ClaudeTranscriptParser` already drops them (no
  `message` envelope) and they never trigger speech, but they do
  advance the mtime — which used to jump an idle session to the top of
  the sidebar wearing an unread dot with nothing new to show.
  `lastActivityAt` is the timestamp of the newest line that parses into
  a `TranscriptMessage`, computed in `summarizeTranscript`;
  `activityTimestamp` is `lastActivityAt ?? modifiedAt` so the live
  path's placeholder summaries (registry entry exists, JSONL doesn't
  yet) don't sink to `.distantPast`. `modifiedAt` deliberately stays
  the file mtime — the summary cache key wants "when did these bytes
  change."
  - Derived from parsed messages rather than a subtype denylist ON
    PURPOSE: the next bookkeeping record type Anthropic ships is inert
    without us touching anything.
  - `summarizeTranscript` now calls `makeTranscriptMessage` on every
    line instead of short-circuiting at the first hit (it needs the
    newest, not "is there one"), and takes the MAX timestamp because
    the scanned text is head lines followed by a tail chunk, not one
    contiguous ordered run. A cheaper timestamp-only variant was
    rejected — it would duplicate the isMeta / interruption-marker /
    empty-text rules and let them drift. Cost is bounded: ~20 head
    lines plus a 32 KB tail, only on an mtime cache miss.
  - **The summarize tail WIDENS (doubling from 32 KB) until it holds
    at least one visible message** or covers the whole file. A single
    multi-MB record that renders nothing (base64 screenshots in tool
    results) can fill any fixed window, which pinned lastActivityAt
    at the head's era — observed live 2026-08-10: a session with
    constant computer-use traffic showed "6d" and sat at the bottom
    of the sidebar while actively working. Widened reads happen only
    on cache misses and log a `Storage.summarize widenedTailTo=` Perf
    mark; don't shrink this back to a fixed window.
  - An older comment on `hasUnseenActivity` claimed the sidebar "never
    parses unselected transcripts," which was already false —
    `summarize()` decodes every line of that head+tail window for every
    session to build the title. Don't let that claim come back.
  See: [ClaudeTranscriptParser.swift](Sources/Services/ClaudeTranscriptParser.swift),
  [SessionSummary.swift](Sources/Models/SessionSummary.swift)

- **Sidebar custom titles need a whole-file scan; the summarize
  window alone is not enough.** The scan runs only for sessions the registry has
  no name for: a registry name always wins, so the result would be thrown
  away. (Skipping it took a launch with 14 running sessions from 0.6 s and
  580 MB of memory to 0.15 s and 29 MB, 2027-01.) The head+tail summarize (20 lines +
  32 KB) leaned on Claude re-affirming `custom-title` roughly once
  per assistant turn, which keeps the newest record near EOF — true
  for in-session renames (surveyed 2026-08: every other renamed
  transcript on this machine had 15–594 records, the last within
  ~32 KB of EOF). The hole: renaming a DORMANT session from the
  desktop app's sidebar writes exactly ONE custom-title record, and
  the resumed process never re-affirms it — it keeps appending stale
  `ai-title` records instead (observed CLI 2.1.219: 8 stale
  ai-titles after the lone custom-title, which sat 397 KB before
  EOF, so the sidebar showed the auto title over the user's rename).
  `TranscriptCustomTitleScanner` closes it: a raw byte search for
  `"custom-title"` — content collisions are impossible because
  in-string quotes are JSON-escaped, and every hit is validated by
  decoding just its containing line — run incrementally per path:
  whole file once per session per launch (~30 ms for 4 MB, measured),
  then only appended bytes per refresh, with a 128-byte prefix
  signature (same idea as the transcript cache's tail signature) that
  resets the scan when rewind / fork rewrites the prefix.
  **CLI 2.1.222 made recency-based resolution unsound entirely**:
  `ai-title` records are gone, and the AUTO-generated title is now
  written as `custom-title` records re-affirmed every turn,
  byte-identical in shape to a real rename (verified 2026-08-10: a
  rename appears once mid-file with stale auto re-affirms before and
  after it, so "last record wins" showed the rename briefly and then
  regressed on the next turn). The scanner reads BOTH record types
  and resolves format-conditionally (rule shapes hardened by a Codex
  adversarial review, 2026-08-10):
  - File has ai-title records (old/mixed format): last custom-title
    whose string no ai-title record has carried. Pre-2.1.222
    processes re-affirm the CURRENT rename, so last-wins is sound
    there (including A→B→A rename cycles), and discounting known-auto
    strings survives the cross-version resume where a 2.1.222 process
    re-affirms the stale pre-rename auto title as custom-titles.
  - No ai-title records anywhere (pure 2.1.222+): the distinct title
    whose FIRST occurrence is latest — auto re-affirms start at
    session birth, so they never displace a later-introduced rename.
  Validated against ground truth: all 12 desktop-store sessions with
  `titleSource: user` resolve to exactly the desktop's title. Known
  accepted misses (need the discarded titleSource to resolve):
  new-format rename back to a previously-introduced string, and a
  rename exactly matching an old ai-title string. Title chain:
  deep-scanned custom-title → window-parsed custom-title (fallback
  only; the head+tail window is non-contiguous, no ordering rule is
  sound there) → ai-title (FIRST-wins in-window, deliberately) →
  first message the user typed, by the transcript's own rules → "Session in
  <project>". Text that only looks like a prompt (an agent's brief, a task
  notice, raw command tags) must not get in: titles are spoken as "From …".
  Don't trust ai-title OR custom-title
  recency. A failed scan pass throws, keeps its checkpoint, and
  skips the summary cache so the next refresh retries. If per-record
  intent is ever needed authoritatively, the desktop app's private
  store has it — `~/Library/Application
  Support/Claude/claude-code-sessions/*/*/local_*.json` carries
  `cliSessionId`, `title`, and `titleSource: user|auto` — but it's
  undocumented, desktop-only, and split across account-scoped
  directories, so the app deliberately doesn't read it yet.
  See: [TranscriptCustomTitleScanner.swift](Sources/Support/TranscriptCustomTitleScanner.swift),
  [ClaudeStorageService.swift](Sources/Services/ClaudeStorageService.swift)

- **Transcript tail-signature check before incremental parse.** Claude
  Code writes JSONL append-only but rewind / edit / session-fork can
  rewrite the prefix. Comparing the last ~128 cached bytes against
  what's now on disk guards the fast path; mismatch → full reparse.

- **"Messages meant for you" is not "messages that ended the turn".** The
  setting (`AppModel.showOnlyFinalAssistantMessages`, whose name predates the
  definition) hides narration: what each parser marks `isIntermediate`. Agreed
  2026-12-31 after measuring 398 Claude conversations and 85 Codex threads.
  - Claude: kept are text that ended the turn (any `stop_reason` but
    `tool_use`), questions, the text leading into a question, and mid-turn text
    of `fullAnswerLength` (450) characters or more. `stop_reason` only says
    whether a tool call followed, so on its own it hid full answers the agent
    gave before carrying on. Nothing in the transcript marks those, hence the
    length rule. Two blind model judges on a 120-message sample: 3–9% of
    messages above the cut-off were narration, and over half said something
    important that the turn's last message didn't fully repeat.
  - `AskUserQuestion` is a tool call, so questions were invisible in BOTH modes.
    They are now messages of their own, with their options. The text before one
    is a separate record with the same `message.id`, written immediately before
    it; a load landing between the two leaves the text for the next load
    (`settledByteCount`) rather than mistaking it for narration.
  - Claude Code saves some mid-turn messages only as a `thinking` block on a
    record labelled `thinkingDisplay: "updates"`: a sentence or two meant for
    the user. Non-empty ones are messages, and always narration, whatever their
    length and even before a question. All other thinking (no label,
    `summarized`, `omitted`) is the model's reasoning and stays hidden in both
    modes.
  - Every turn-ending message is kept, including short "still waiting on my
    agents" notes and the ones a Stop hook prompts. Skipping those was measured
    and declined. `end_turn` doesn't mean blocked on the user (about a third are
    followed by an automatic wake-up), but most of those are real reports. The
    exception is the literal "No response requested.", dropped in both modes.
  - Codex: `phase` is exact (369 of 369 `final_answer` messages were followed
    directly by `task_complete`). What Codex sends mid-turn through
    `send_message_to_user_async` / `request_user_input_async` exists only as an
    `item_completed` event with a `delivery`, and is read from there.
  - Every rule is decided from records already on disk, so none delays speech.

- **Split transcripts on `\n` and nothing else.** JSON allows U+2028, U+2029
  and U+0085 unescaped inside strings, and Swift's `isNewline`,
  `URL.lines` and `FileHandle.bytes.lines` all break there, which cuts the
  record in two and loses it.

- **A Claude `user` record is the user's only when `origin.kind` is `human`.**
  Background-task notices, messages from other sessions, a side session's
  opening brief and compaction summaries use the same record type, labelled
  otherwise or not at all; they were about a third of the "You" rows. Typed
  slash commands are usually unlabelled, so they're recognized by their
  `<command-name>` tag and shown as `/name args`. Test fixtures need the label.

- **Prompts typed while Claude is working are `queued_command` attachments**,
  not user records. Show only those with `origin.kind == "human"`: task
  notifications and messages from other agents use the same record type, with
  another label or none. They are never saved a second time as user records,
  but the same one can be recorded again later, so their ID is `source_uuid`.
  (398 conversations, 2026-12-31.)

- **Compaction can write earlier records out again**, with the same `uuid` and
  timestamp, just before the `compact_boundary` record (18 of 1,719
  transcripts, up to 2,857 records, 2026-12-31). The parser keeps the first
  copy only, and skips the rest before applying any other rule.

- **Transcripts hold a rolling window of 10 or 50 messages depending
  on the intermediate-message filter, never the full JSONL.** Claude cold
  loads tail-read in widening chunks (256 KB initial, doubles on
  miss) until they have enough post-filter messages. Codex can't: real
  rollouts reach 11 GB, with the last 50 messages spread over 1.7 GB, and
  widening took 47 s and 17 GB of RAM. It walks lines backward with bounded
  memory, skips decoding lines that can't be messages, and settles for fewer
  messages after 256 MB. Catching up is the same walk, stopped where the last
  load ended: parsing everything appended cost 2.2 s and 840 MB of memory for
  200 MB. The filter is
  controlled by `AppModel.showOnlyFinalAssistantMessages` (default
  FALSE — the full stream is the first-run experience; the filter is
  opt-in): when on, messages marked `isIntermediate` are dropped (previous
  bullet), and the cap is `messageCapFinalOnly = 10`. When off (the default), all
  assistant turns pass through and the cap is
  `messageCapIncludingIntermediates = 50`.
  Both storage caches key on `(path, filterToFinalOnly)` so toggling
  the mode triggers a fresh tail-load. There is intentionally no
  "load earlier" affordance — the app's job is reading current
  messages aloud, not historical scrollback. Don't lift either cap
  "because we have the bytes" without re-running the cold-load
  timing on a long session.
  See: [Sources/Models/TranscriptDisplayLimits.swift](Sources/Models/TranscriptDisplayLimits.swift),
  [Sources/Support/TranscriptTailReader.swift](Sources/Support/TranscriptTailReader.swift),
  [Sources/Models/TranscriptMessage.swift](Sources/Models/TranscriptMessage.swift)
  (the `isIntermediate` field).

- **The "Loading transcript…" overlay is gated on
  `transcriptMessages.isEmpty`, not just `isLoadingTranscript`.**
  `TranscriptState.loading` carries prior messages through
  deliberately so the screen doesn't flash empty during watcher
  ticks; the ForEach above the overlay is already re-rendering them.
  An unconditional spinner used to flash over already-visible content
  on every refresh — perceptible especially on Codex sessions where
  the parse cost is non-trivial (5-20 lines per visible message). The
  cold-load case still works because `transcriptMessages` is empty
  until the await completes.
  See: [Sources/Views/TranscriptDetailView.swift](Sources/Views/TranscriptDetailView.swift)

- **Custom multicolor `.symbolset` assets cannot be rendered through
  SwiftUI Picker bridges on macOS.** Both `.pickerStyle(.segmented)`
  and `.pickerStyle(.palette)` route through AppKit, which template-
  tints the image, flattens the multicolor palette to a single fill,
  and re-interprets path winding (the Codex hex outline renders
  filled, not hollow). The sidebar source filter is a hand-rolled
  HStack of plain Buttons specifically because of this. Don't
  re-spike to a Picker without a fresh OS-level test confirming
  the bridge has been fixed.
  See: [Sources/Views/SidebarView.swift](Sources/Views/SidebarView.swift)

- **SwiftPM doesn't run `actool`; `build_and_run.sh` does.** The
  `.process("Resources")` declaration in `Package.swift` ships the
  `.xcassets` source files into the SPM-emitted resource bundle but
  never compiles them. The staged-app build wrapper invokes
  `xcrun actool` against the resource bundle to produce `Assets.car`.
  Stripping that step ships an app that can't find its custom SF
  Symbols at runtime — the symbolset PNGs are there, but
  `Image("claude", bundle: …)` returns nil because there's no
  compiled catalog to look them up in.
  See: [script/build_and_run.sh](script/build_and_run.sh)

- **`URL.resourceValues` is cached on the URL instance.** After the
  `SessionSummary.transcriptURL: URL` refactor we had to add
  `removeAllCachedResourceValues()` before re-reading mtime/fileSize,
  or the incremental-tail path sees stale values and skips newly-
  appended content. The existing test
  `loadTranscriptIncorporatesAppendedJSONLLines` will catch regressions.

- **Scroll-to-bottom is a four-part pragmatic shim around SwiftUI's
  poor chat-UI scroll story.** The framework simply does not have a
  reliable "stick to bottom while content settles" primitive, and
  multiple iterations have all leaked at different seams. Current
  layered mechanisms in `TranscriptDetailView` (none of them
  optional — each catches a different real failure mode):

  1. **Eager VStack**, not LazyVStack. The 50-message cap
     (`TranscriptDisplayLimits`) keeps eager layout cheap. With
     LazyVStack, `.defaultScrollAnchor(.bottom)` and
     `proxy.scrollTo(id, anchor: .bottom)` reliably landed "one or
     two messages short of the true bottom" because cell-height
     estimates diverged from actuals (Apple Forums thread 741406,
     still open). Don't switch back unless raising the cap.
  2. **`.defaultScrollAnchor(.bottom)`** on the ScrollView lands at
     bottom on initial mount.
  3. **`.id(session.id)` on `TranscriptDetailView` in ContentView**
     rebuilds the whole view on session switch. Resets @State and
     gives mechanism 2 a fresh mount to fire on.
  4. **Generation-counter pin task** (`bottomPinGeneration` /
     `bottomPinTargetID`). `requestBottomPin()` is called from
     `.onAppear`, `transcriptMessages.last?.id` change, and
     `onScrollGeometryChange(contentSize)` change. Each call bumps
     the generation; `.task(id: bottomPinGeneration)` cancels the
     prior task and runs three no-animation `proxy.scrollTo`
     passes (after a `Task.yield()`, then 20 ms, then 120 ms) to
     catch row-height re-measurement that happens after the
     initial layout settles. Each pass re-checks both
     `userSetAtBottom` AND `transcriptMessages.last?.id ==
     targetID` so stale tasks can't fight a newer pin or yank a
     user who has scrolled away.

  The 20 ms / 120 ms intervals are empirical and ugly — they
  account for `Text(verbatim:)` rows finalizing height a frame or
  two after the parent layout claims to be done. A cleaner
  alternative — `.scrollPosition(id:anchor:)` against a bottom-
  sentinel view — is on the [TODO.md](TODO.md) Later Ideas list
  with the spike plan, success criteria, and revert path.

  `userSetAtBottom` is sampled ONLY when `ScrollPhase` transitions
  to `.idle` from a user-initiated phase
  (`.tracking` / `.decelerating` / `.interacting`). Updating it
  from `.animating` (programmatic scrolls) or content-growth-
  driven idle transitions would latch it false and break auto-pin
  silently — that trap was seen in the logs.

  The 250 px "at bottom" threshold is empirical: with
  `.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])` the scroll
  physics reserve ~165 px for the blur edge, so the user's visual
  bottom lands at `remaining ≈ 165`, not 0.

- **`TranscriptMarkdownView` renders markdown via the parse-time
  `Content` classification** (restored 2026-06-11 after the original
  perf concern — unbounded transcripts + LazyVStack re-parsing on
  scroll — was retired by the message cap and eager VStack).
  `.plainText` stays `Text(verbatim:)`; `.markdown` renders through Textual's
  `StructuredText`. Collapsed rows height-cap + clip the markdown
  instead of using `lineLimit` — StructuredText sets `.lineLimit(nil)`
  internally because an environment line limit applies PER text
  fragment (a three-paragraph doc would show 3× the lines).

- **Time to first word is the metric to protect**, with voice quality as the
  bar it has to clear (Malo, 2026-12-31). Measure it before and after any
  change to the speech path. `SystemVoiceRenderer` logs it for every message,
  though only up to the audio being ready. Most of the wait is the rewriter
  (2.5-4.5 s), not the voice. Two things keep the voice's share down, and both
  are needed to beat plain `say` (0.37 s against 0.47 s on the built-in
  speakers, 0.48 s against 0.60 s on AirPods, 2026-12-31):
  - A `say` is started as soon as a message is queued and waits for its text
    (`SpeechBackendDriver.prepare`). It exits once nobody has asked for it for
    two minutes, so `SpeechController` asks every minute while anything is
    queued: a long message, a pause or a Hold can outlast any fixed time.
  - Silence plays from the start of an utterance until its audio arrives, so
    the output device is already running (`OutputWarmUp`). One is shared by all
    players: giving each its own made their audio calls queue up behind each
    other and stalled the main thread in the test suite. It stops when speech
    starts or is paused, since a running device keeps the Mac awake.

- **`say` renders to a file; the app plays it.** `say` is the only way to use
  the user's Siri voice, but it can't pause: the old SIGSTOP of the process
  mid-sound was the app's most annoying bug. Load-bearing details:
  - The WAV is read while it grows. First audio comes after ~0.55 s from a cold
    start whatever the length (~0.35 s from a waiting `say`), and rendering runs
    5-8x faster than playback. Waiting for the whole file would take 12 s on a
    long message, so don't.
  - The file's name is deleted as soon as it is open. `say` keeps writing to the
    open file, and nothing is left behind even after a crash.
  - Rate goes to `say -r`, not to the player: no stretching artifacts.
  - Only WAV on macOS 27 was checked. If a future `say` stops writing
    progressively, long messages will start late and the log will show it.
  See: [SystemVoiceRenderer.swift](Sources/Services/SystemVoiceRenderer.swift)

- **Transcripts never load images.** Textual downloads them as soon as a
  message is on screen, and an address can carry whatever was in the
  conversation to the site it points at. They show as their description.
  See: [TranscriptMarkdownView.swift](Sources/Views/TranscriptMarkdownView.swift)

- **Only playing finishes a message.** News of the end can arrive after the
  user has paused or jumped back, and acting on it started the next message.
  `StreamingAudioPlayer.finishIfAtEnd` is the one way to finish naturally.
  The Settings voice preview has its own player for the same reason: it must
  not cost the message in progress its place.

- **A playback error shows for five seconds, even once the next message has
  started.** The next one usually starts at once, so clearing the error then
  would hide it before it could be read.

- **Back and forward move within a message; Next moves between messages.**
  The length is `AppModel.jumpSeconds` (5 by default) and counts listening
  time, so at double speed 5 seconds covers 10 seconds of audio. Past the end
  moves on to the next message, or while paused waits at the end for resume.
  Ahead of audio that isn't made yet, playback waits for it. Headphone skip
  still means Next. `StreamingAudioPlayer.movePlayback` stops the clock at the
  target, then enqueues, then starts it: enqueueing first makes AVFoundation
  ignore a move backward, and moving a running clock clips the landing.

- **ElevenLabs output format is `pcm_48000` — and the tier gating is
  weirder than it looks.** Verified empirically against the live API
  (2026-06, pay-as-you-go account): `pcm_44100` is rejected with
  "Pro tier and above" while `pcm_48000` succeeds. Don't "fix" the
  format to 44.1kHz for roundness — it's the one that's gated. If a
  403 `output_format_not_allowed` ever surfaces for a lower-tier
  user, the fallback is `pcm_24000` (available on every tier; the
  app shipped on it before the 48k discovery).

- **ElevenLabs speed: generation is pinned to 1.0; the WPM slider is
  applied as on-device playback time-stretch.**
  `voice_settings.speed` only accepts 0.7–1.2 (verified against the
  current API schema + help center, 2026-06; anything outside is a
  400), which capped audible speed at ~1.2× and made the backend
  useless at the top of the slider. The slider maps to
  `rate = wpm / 175` (175 wpm ≈ ElevenLabs voices' natural pace, so
  slider position ≈ audible wpm, matching `say -r` semantics),
  applied by StreamingAudioPlayer at playback. Generation streams
  faster than realtime, so accelerated playback doesn't starve
  mid-utterance. Don't reintroduce a generation-side speed mapping:
  squeezing prosody at generation sounds worse than stretching at
  playback, and the API range can't cover the slider anyway.

- **StreamingAudioPlayer is AVSampleBufferAudioRenderer +
  `AVAudioTimePitchAlgorithm.timeDomain`, not an AVAudioEngine
  graph.** Two prior iterations are knowingly retired:
  `AVAudioUnitTimePitch` is a phase-vocoder stretcher whose
  signature artifact at 2×+ made speech hollow / tinny / phone-line
  ("phasiness") even with its overlap parameter maxed at 32 — and
  effect AUs reject raw Int16 connection formats anyway (NSException
  at connect time). The renderer stack exposes Apple's
  voice-optimized time-domain (WSOLA-family) stretcher, which avoids
  phasiness on single-voice speech. Two load-bearing details: the
  synchronizer's timebase starts on the FIRST enqueued chunk, not in
  play() — the clock runs in real time, so starting it before the
  network's first byte would clip the start of every utterance by
  the TTFB — and completion is a boundary-time observer at the
  end-of-media time, which is media-time based and therefore
  inherently "played back, not consumed" as well as rate- and
  pause-aware. AVFoundation sometimes never fires that observer, which
  wedges the queue, so a slow poll of the same clock backs it up. Audio
  that arrives late moves the clock back to wait for it; it used to be clipped. If 2.3× speech still disappoints by ear, the
  escalation path is Signalsmith Stretch (MIT, C++ interop) inside
  the same player surface.
  See: [StreamingAudioPlayer.swift](Sources/Services/StreamingAudioPlayer.swift)

- **The renderer is rebuilt per utterance and recovers from macOS
  auto-flushes — don't go back to one reused renderer.** macOS
  silently flushes an idle/paused `AVSampleBufferAudioRenderer` on
  sleep/wake and output-device/route changes; crucially its `status`
  stays `.rendering` (NOT `.failed`), so the `.failed` KVO observer
  never fires — the synchronizer clock keeps advancing and playback
  "completes" while emitting pure silence. With a single renderer
  reused for the app's lifetime (the original design) one such flush
  wedged ALL subsequent playback until relaunch. Two defenses, both
  load-bearing: (1) `play()` rebuilds the renderer + synchronizer
  fresh each utterance, so a wedge can't outlive the current one;
  (2) each utterance's PCM chunks are retained, and on the
  `AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification`
  the player rebuilds, re-enqueues the retained audio, and restores
  the timebase to the pre-flush position so a paused utterance
  resumes from where it left off instead of going silent. Confirmed
  empirically via `log stream` capture (the flush fires on sleep AND
  wake; recovery replayed ~1531 chunks and re-seated the clock at the
  27.1s pause point) plus listening — this layer can't be unit-tested
  (needs real audio hardware; it's also why the audio-clock test
  suite can't run headless). The notification is referenced by raw
  name string because the Swift-imported symbol isn't stable across
  SDKs.
  See: [StreamingAudioPlayer.swift](Sources/Services/StreamingAudioPlayer.swift)

- **Apple Dev signing also enables stable Keychain ACLs** — re-entering
  the API key once after switching from adhoc to Apple Dev is
  expected; future rebuilds don't prompt.

## Tooling / workflow

- **Prerequisites:** Xcode 26+ (provides `swift`, `xcrun actool`, and
  the macOS 26 SDK targeted in `Package.swift`). `gh` for PR work.
  No other system tools are required by the build itself.
- **Build + run:** `./script/build_and_run.sh` wraps `swift build`,
  stages SPM resource bundles into the `.app`, runs `xcrun actool`
  on the asset catalog, and codesigns. Accepts `run` (default),
  `--debug`, `--logs`, `--telemetry`, `--verify`.
- **Release:** `./script/release.sh <version>` builds, signs with a Developer
  ID certificate, has Apple notarize the app and zips it; `--publish` also tags
  and creates the GitHub release, with this version's section of `CHANGELOG.md`
  as its notes. It needs the certificate and a notary login
  saved in the Keychain as `agents-aloud` (setup is at the top of the script).
  The certificate expires on 2028-01-31. If Xcode says only the Account Holder
  can make one, request it on developer.apple.com instead: Xcode 27 shows
  account holders as Admin and refuses them.
- **Tests:** `swift test`. `waitUntil` (in `Tests/TestHelpers.swift`)
  beats fixed `Task.sleep` for "wait for an async side effect"
  scenarios. Give tests `InMemoryUserDefaults`, never a named suite:
  cfprefsd recreates deleted suite plists, which littered
  `~/Library/Preferences`. Test targets are scoped per service / driver / store;
  add new tests next to the closest existing suite. Run one suite
  with `swift test --filter ClaudeStorageServiceTests` (or any
  suite name). Storage-layer tests follow the temp-directory-fixture
  pattern (write a small JSONL into `FileManager.temporaryDirectory`,
  load via the service, `defer { try? fileManager.removeItem(...) }`);
  see `ClaudeStorageServiceTests` for the canonical shape.
- **OSLog:** subsystem is `me.malob.agentsaloud`; one category per
  service (`Storage`, `CodexStorage`, `TranscriptParser`,
  `Speech`, `ElevenLabsDriver`,
  `StreamingAudioPlayer`, `AppModel`, `Perf`, …). Stream with
  `log stream --info --style compact --predicate 'subsystem == "me.malob.agentsaloud"'`,
  scope further with `&& category == "X"` as needed.
- **Timing instrumentation:** wrap measurable hot-path work with
  `PerfLog.time("Service.operation") { … }` (sync or async; the
  async overload inherits caller actor isolation via `#isolation`)
  and emit phase markers with `PerfLog.mark(...)`. Both stream as
  the `Perf` OSLog category.

## Style

- Swift 6 strict concurrency. Lean on `@MainActor @Observable` for
  app-level state; use `actor` for I/O services; mark helper
  formatters `nonisolated` when they touch no actor state.
- **Models/ stays SwiftUI-free.** Domain types are pure Foundation +
  Swift stdlib. SwiftUI-typed extensions (e.g. `Color`-returning
  helpers per source) live alongside the View that owns the
  rendering — see `Sources/Views/SourceBrandIcon.swift` for the
  pattern.
- Prefer `@Bindable var model` in SwiftUI views that need bindings
  over hand-rolled `Binding(get:set:)`.
- Comments: WHY, not WHAT. Default is no comment; only add one when
  the non-obvious constraint or past-incident context can't be read
  off the code itself.
- No emojis in code or docs unless explicitly requested.
- No inline `?:` chains more than one level deep — break into a
  computed property or `switch`.

## Deferred refactors

Two substantive refactors that have been considered and parked
because the benefit didn't justify the scope at the time. Documented
here so they don't get re-derived from scratch:

- **5 s polling sidebar refresh → FSEvents.** `AppModel.swift`
  currently re-enumerates `~/.claude/projects/` every 5 s (search for
  `Task.sleep(for: .seconds(5))`). FSEvents on the projects root
  would eliminate the idle poll, but the current behavior is quiet
  enough that the win is invisible.
- **`SessionSelection` enum fusion.** A handful of optionals
  (`selectedSessionID`, `liveReadSessionID`, etc.) could be unified
  into a single state enum that makes invalid combinations
  unrepresentable. Real refactor, nothing currently broken because
  of the loose representation.
