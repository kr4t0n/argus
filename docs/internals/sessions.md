# Sessions and turns

A turn's life across the server and the clients: chunks, finals, status, the
transcript window, forks and the context ring. `session/` and
`result-ingestor/` are folders under `apps/server/src/modules/`.

## Modules

- `session/` — CRUD for sessions; resolves `externalId` so each subsequent
  turn carries it back to the sidecar for `--resume`. `POST
  /sessions/:id/fork` replays the prefix of Command rows into a new
  session, then publishes `clone-session` and HOLDS the response until
  the sidecar's `session-external-id` / `session-clone-failed` event
  settles it (bounded by `FORK_CLONE_TIMEOUT_MS`), so a client can never
  prompt a fork before its CLI state exists; `dispatch` 409s in that
  window as a backstop. See the fork gotchas. Also owns the
  session-default model choice: `POST /sessions` accepts
  `modelSelection`, `PATCH /sessions/:id/model` replaces/clears it
  (null = back to CLI default), both deliberately without deep
  validation — selections pass through to the CLI opaquely.
  Transcript loads page by TURN (`tailCommands` / `history?before=`),
  not by byte — a turn's chunk payload (tool meta, diffs, thinking
  text) dwarfs its count, which is why the API gzips responses
  (`compression()` in `main.ts`; nothing else fronts :4000 to do it)
  and the web opens with a 4-turn tail, paging 20 per scroll-up.
- `result-ingestor/` — single XREADGROUP across **all** runner result
  streams (refreshed every 5s): `machine:{id}:cli:{type}:result`, one per
  entry in each machine's `availableAdapters`. Persists each chunk and
  **immediately** forwards to WS room `session:{sessionId}` (no batching —
  the typewriter UX needs it).
  Also flips command/session status on `final`/`error` (success →
  session `idle` + `unread`, error → `failed` + `unread`; interim
  chunks → `active` + clears `unread`).
- `session/` transcript windowing — three read shapes, all returning
  `{commands, chunks, hasMore, hasMoreNewer}`-ish payloads:
  `?tailCommands=N` (the default open-a-session path, newest N turns),
  `?aroundCommand=<id>&beforeCount=&afterCount=` (`getWindowAround` — the
  deep-link path, a window CENTRED on one turn), and
  `/history?before=<id>` / `?after=<id>` (`getOlderHistory` /
  `getNewerHistory`, one page in one direction; passing both or neither is
  a 400 because `hasMore` would be ambiguous). `getWindowAround` is the
  only path that can return `hasMoreNewer: true` — see the transcript
  window invariant below before consuming it. All the command
  queries order by `[createdAt, id]`, not `createdAt` alone: two turns can
  share a millisecond, and cursor pagination against a non-unique sort
  skips or repeats rows at the page boundary.

## Finishing a turn

- **A chunk can arrive AFTER its own turn finalized — the live branch must
  be idempotent too.** The result ingestor's finalize branch has always
  been guarded (`updateMany ... status notIn TERMINAL_COMMAND_STATUSES`,
  so only the first terminal chunk wins). Its `else` branch — "a fresh
  turn is running" — was NOT, and marked the session `active` +
  `unread: false` for any non-terminal chunk. A late chunk therefore
  silently *un-finalized* the session, and nothing ever put it right:
  only a LATER turn's final rewrites the status. Sessions were found
  stuck "running" for over a month, with the sidebar dot spinning,
  completion notifications suppressed (`App.tsx` skips when
  `status === 'active'`), and `queueDrainer` refusing to drain them
  forever (it reads `active` as "mid-turn"). Fixed by
  `SessionService.setActiveForCommand`, which skips the write when the
  chunk's COMMAND is already terminal; `20260827120000_repair_stuck_active_sessions`
  repairs rows already written.
  Two real producers of late chunks, which is why the guard keys on the
  command's state and NOT on "have we seen a final yet":
  1. Claude Code's bridge re-announces `system/init` from a
     fire-and-forget async path that lands after the turn's `result` —
     measured after, in 30 of 30 sampled turns. See the **second
     `system/init`** entry in [adapters](adapters.md#claude-codes-stream)
     for why that second init exists at all.
  2. Background sub-agent flows legitimately keep streaming after an
     inner `result` (same reason `splitDeltas` only treats a `final` as a
     boundary when more text follows it).
  `TERMINAL_COMMAND_STATUSES` is exported from `session.service.ts` and
  used by both branches — they were written independently with duplicate
  inline literals, and that divergence was the bug.
- **…and the mirror image: a command can finalize while the turn is still
  running.** `splitDeltas` has always known a `final` may be an INNER
  boundary ("a command can contain several inner CLI turns"), but the
  ingestor's "first terminal chunk wins" guard did not. A CLI that
  restarts mid-turn emits a `result` for the abandoned run and keeps
  working: observed in production with a command finalized at 08:50:28
  while 42 more chunks streamed until 08:52:10. The client honours the
  server's "completed", so the turn renders **done-and-empty** until a
  hard refresh.
  `reopenIfStillWorking` handles it, and note it is in direct tension
  with the guard above — both are "a non-terminal chunk after finalize",
  wanting opposite actions. The discriminator is the chunk KIND:
  `WORK_CHUNK_KINDS` (`delta` / `tool` / `stdout`) is evidence the model
  is still working and re-opens the command; a trailing announce is only
  ever `progress` and stays ignored. **`stderr` is excluded on purpose** —
  a CLI can write a warning as it exits, and re-opening on that would
  strand the command `running` with nothing left to finalize it.
  `cancelled` is never re-opened: the user ended that turn.
  Client side, `StreamViewer` takes the **last** `final`, not the first —
  the abandoned inner result is typically empty, and for a turn whose
  text lives in `final.content` rather than post-boundary deltas, picking
  the first renders a permanently blank body.
  Known gap: `clistream.go` sets `sawTerminal` on the first terminal
  chunk, so the process-exit safety net will NOT fire again. If a
  restarted CLI ever exits without emitting its own second `result`,
  nothing finalizes the re-opened command. Re-arming that latch is the
  proper sidecar-side follow-up.
- **A turn may deliver MORE THAN ONE terminal chunk — finalize must be
  idempotent**: sidecars ≤ 0.2.7-rc.1 emitted two finals per healthy
  turn — the CLI's own `result` final (rich: usage, real
  success/failure) and, when the process exited, `clistream.go`'s
  unconditional synthetic final (a safety net meant for CLIs that die
  without a result event). The web absorbed the duplicate (it notifies
  on the active→terminal *transition* and `tag`-collapses browser
  notifications), so it stayed invisible until APNs push fired once per
  terminal chunk → two lock-screen alerts per turn. Fixed twice over:
  the sidecar now suppresses the synthetic final when the mapper
  already emitted a terminal chunk, and the ingestor finalizes
  first-final-wins (status-guarded `updateMany`; the rich final always
  precedes the synthetic one). Keep both: Redis delivery is
  at-least-once, so the server can see a duplicate final regardless of
  sidecar version. Related subtlety: the trailing final of a CANCELLED
  turn is what flips the session back to `idle` (CommandService.cancel
  only marks the Command row) — the ingestor's already-terminal branch
  handles that case explicitly, without a push or unread dot, and no
  longer overwrites `cancelled` with `completed`.

## The transcript window

- **The transcript window invariant.** A viewer holds a CONTIGUOUS window
  of a session's turns, and `SessionEntry.hasMoreNewer` says whether that
  window reaches the present:

      hasMoreNewer === false  ⟺  window contains the newest turn
                              ⟺  live appends are safe.

  Every tail load (`loadSession`, `tailCommands`) sets it false. Only a
  deep-link load (`loadSessionAround` → `?aroundCommand=`) can set it
  true, and while it is true three things MUST stay disarmed, because each
  of them silently assumes the window reaches the present:
  1. `upsertCommand` must not APPEND a turn the window doesn't hold — a
     new turn belongs hundreds of turns below the window, and appending it
     renders turn 210 directly beneath turn 34. Updating a turn already
     held is always fine.
  2. `appendChunk` must drop chunks whose command isn't in the window,
     or the entry accumulates chunks that will never render — invisible,
     unbounded growth while the user reads history during a live turn.
     The check is deliberately NOT applied to tail windows: WS ordering
     between `command:updated` and a turn's first chunk isn't guaranteed,
     so a live window has to accept chunks for a command it hasn't been
     told about yet.
  3. Stick-to-bottom / `scrollMemory.atBottom` must not arm, because the
     bottom of the scrollport is the bottom of a WINDOW, not the newest
     turn. `StreamViewer` gates both on `liveTail = !hasMoreNewer` and
     offers "jump to latest" instead.

  If you add a third load path, decide which side of this line it sits on
  before writing it. Plain navigation into a session deliberately RESETS a
  floating window back to the tail (`loadSession` treats a cached
  `hasMoreNewer` entry as stale) — the only way to be off the tail is to
  ask for it explicitly.
- **`GET /sessions/:id/chunks` returns EVERY command in the session**, not
  a window — it has no `tailCommands`. The reconnect backfill in
  `App.tsx` calls it, so `sessionStore.backfill` filters the merge rather
  than trusting the payload: in-window turns update, turns newer than the
  newest loaded are accepted (created while disconnected), and everything
  else is dropped. Before that filter existed, every WS reconnect injected
  the session's entire history into the window, rendering a few hundred
  CONTENTLESS turns above the tail — contentless because their chunks are
  filtered out by `afterSeq`, so only the command rows landed. If you
  touch this, note that `ResultChunk.seq` restarts at 1 PER COMMAND, so
  `lastSeq` is a max-across-commands, not a session-wide cursor, and
  `WHERE seq > lastSeq` cannot be used to mean "everything new".
  **Both native clients kept the unfiltered merge after the web fix
  (Aug 2026)**, and on a phone it presents differently: the socket is
  suspended in the background, so "foreground the app, open a session,
  scroll a little" lands the reconnect backfill a second or two into
  reading — hundreds of prompt-only turns are inserted ABOVE the 4-turn
  tail, and since a SwiftUI `ScrollView` keeps its numeric offset, the
  user is suddenly looking at the top of the session (confirmed on iOS,
  Sep 2026: the tell is empty answer bodies on every turn above). The
  same filter now lives in ArgusKit `TranscriptState.mergeBackfill` and
  the Android `:core` port, tested in both `TranscriptEngineTests`;
  `hasMoreHistory` is deliberately left alone there because the
  window's lower edge never moves. Android had the identical
  un-windowing (its `Connected` handler runs the same unfiltered merge),
  but the jump itself should not reproduce there: `SessionScreen`'s
  `LazyColumn` keys turns by id, and Compose anchors the scroll
  position to the first visible KEY when items are inserted above it,
  so the prompt-only turns landed silently above the viewport instead
  (reasoned from the code, not device-verified).
- **`getSessionChunks` re-fetch on reconnect**: the client passes
  `afterSeq=lastSeq`; the server's REST endpoint hits Postgres, not Redis,
  so it works even after Redis stream trimming.
- **Ephemeral progress chunks are persisted forever.** `thinking_tokens`
  fires roughly once per 150 thinking tokens and `api_retry` can fire
  repeatedly through an API incident; both are content-less by design
  (they render nothing in history) yet every one is written to
  `ResultChunk` and re-shipped on every transcript open. That payload is
  a confirmed contributor to session-open latency, since transcript
  paging is per-TURN and a turn's chunk payload — not its count — is what
  dominates its bytes. The preferred fix is a **read-path filter** in the
  session module's windowed reads rather than dropping them at ingest:
  ingestion is not the problem, and the WS emit has to keep flowing or
  the live "🧠 N" counter stops animating.
- **No delta-coalescing compaction at turn-finalize.** A finished turn's
  `delta` chunks are immutable and every client re-joins them in `seq`
  order, so collapsing them to one row per turn is rendering-invariant
  (`splitDeltas` boundaries are non-delta chunks and would survive). It
  is the larger of the two transcript-size wins and the more invasive;
  do the read-path filter first.

## Status and notifications

- **Task-completion notifications hook `session:status`, not
  `command:updated`**: the notifier in `App.tsx`'s `onSessionStatus`
  handler reads the prior session status BEFORE upserting and fires
  on the `active → done|failed` transition. The earlier-and-obvious
  choice of hooking `command:updated` is wrong: that event is
  emitted to room `session:{id}` (see `stream.gateway.ts:147`),
  which the browser only joins while `SessionPanel` is mounted —
  navigating away triggers `leaveSession` and the user stops
  receiving command updates entirely, so notifications would never
  fire in exactly the case they're meant for. `session:status` goes
  to `user:{userId}` (always joined). Status semantics:
  `status` is lifecycle-only (`active`/`idle`/`failed`) and a
  separate `unread` boolean drives the sidebar dot — the dot shows
  iff `unread`, colored by `status` (emerald=idle, red=failed; amber
  while `active`). `result-ingestor.service.ts` lands success at
  `idle` + `unread:true` and failure at `failed` + `unread:true`;
  `SessionPanel`'s effect clears `unread` (via `POST /sessions/:id/seen`,
  which now flips ONLY `unread`, leaving `status` intact) the moment
  the user opens the session. So the notification trigger is
  `prevStatus === 'active'` AND the incoming event is a terminal,
  unread result (`status !== 'active' && unread`) — `unread` also
  filters out the `markSeen` echo, so opening a session can't
  re-notify. Fork-created sessions land directly at `idle` with
  `unread:false` (no run yet, nothing to acknowledge). Reading
  prev-status before applying prevents re-fires on idempotent
  re-emits (the ingestor emits `active` on every interim chunk).
- **Session-status echoes are `updatedAt`-ordered to kill a
  dot-resurrection race**: the dot used to get stuck because the
  status lived only on the server and arrived over two unordered
  channels — the `session:status` WS event and REST `loadSession`
  responses. A background prefetch (then `App.tsx`'s per-agent status
  handler, fired the instant a turn completed) could issue a
  `loadSession` whose DB read captured the pre-`markSeen` state and then
  land AFTER the `markSeen` clear, resurrecting the dot until a hard
  refresh. That prefetch went away with the per-agent WS events in
  Phase 4, but the guard below is NOT redundant — REST and WS are still
  two unordered channels carrying the same state. Fix:
  the `session:status` payload carries `unread` + `updatedAt`, and
  `sessionStore`'s `applySessionStatus`/`loadSession`/`upsertSession`
  reject any write whose `updatedAt` is older than what's already
  stored (`isStaleUpdate`). Every server status write bumps
  `updatedAt` (Prisma `@updatedAt`), so `markSeen` always wins over a
  stale snapshot. `applySessionStatus` also patches the sidebar
  `sessions` map directly (the old handler dropped the update unless
  the session was in the `entries` cache), so dots clear for
  unopened sessions too. `Notification.requestPermission()`
  MUST run inside a user-gesture handler —
  `UserPanel.NotificationToggle` calls it directly from the click
  handler, so don't refactor through `useEffect` without preserving
  the synchronous call chain. Suppression rule is inline in the
  handler: `(tabVisible AND activeSessionId === p.id)` — any other
  combination earns a notify. The chime uses `AudioContext`
  oscillators (no bundled asset) which can be silently blocked by
  autoplay policy on browsers that haven't seen a user gesture yet,
  but on a logged-in dashboard that's effectively never.

## Model and context ring

- **Model detection is LATEST-match, in both clients**: the right-panel
  model line and the context ring's window lookup derive the model from
  chunk `meta` (`parseModel`). Web `useSessionModel` scans backward;
  iOS `TranscriptState.latestModel()` likewise. It used to be
  first-match on web (pre-model-picker assumption "set once at session
  init"), which pinned the label and ring denominator to the oldest
  loaded turn even after a mid-session model swap — and shifted it
  *backward* when scrolling paged older history in. Keep both clients
  on latest-match.
- **Context-window denominator has three sources, most authoritative
  first** (`resolveContextWindow`, mirrored as `ContextWindows.resolve`):
  1. `meta.modelContextWindow` off the newest `final` chunk — what the
     turn itself reported. The only source that knows the window actually
     in effect: it is per-thread, and it is the USABLE ceiling, not the
     nominal one. Codex reports 258400 where its own catalog says 272000,
     the difference being `effective_context_window_percent` (95). A
     name-keyed source cannot express that, nor the fact that one model id
     can run with different windows (`gpt-5.6-sol` lists context_window
     272000 but max_context_window 872000).
  2. The agent's model catalog (`ModelCatalogEntry.contextWindow`, parsed
     from `codex debug models`) — tracks new releases with no code change.
     Ids match exact-then-case-insensitively, NOT by substring like the
     table, so a slug can't borrow a sibling's window.
  3. The static family → window map in
     `packages/shared-types/src/contextWindow.ts`, for transcripts whose
     machine is offline or whose agent is gone.

  The table is a real hazard on its own: it read 400k for the whole gpt-5
  family against a true 272k, i.e. the ring looked ~32% emptier than
  reality — the unsafe direction, since the ring exists to warn before
  overflow. Treat a table edit as a stopgap and check whether source 1 or
  2 can answer instead. iOS reads source 1 in `TranscriptEngine`
  (`contextSnapshot`) and shares source 3; it does not yet wire source 2,
  because `SessionViewModel` holds no catalog.
  The "current context used" numerator is the LATEST `final` chunk's
  `inputTokens + cacheReadTokens + cacheWriteTokens` — not a sum across
  turns — because each CLI re-sends the full history on `--resume`,
  so the most recent prompt size IS the live context. **Gotcha:** for
  claude-code the `result` event's top-level `usage` is the *cumulative
  whole-turn aggregate* (summed over every API round-trip a tool-use turn
  makes), which overcounts the live context by ~the round-trip count and
  pins the ring near 100%. So the ring sources its numerator via
  `parseContextUsage`, which for claude-code reads the final single call
  from `usage.iterations[-1]`; `parseUsage` (used by `useSessionUsage` and
  the server-side `/me/usage` aggregation) intentionally keeps the
  cumulative aggregate, which is the correct per-turn cost/usage total.
  Two traps if you revisit this: `iterations` is undocumented and
  version-dependent (present since CC 2.1.167), so the guard must be
  non-empty-array → last element, else fall back; and do **not** "fix" it
  by summing the `assistant` events instead — Claude Code repeats each
  call's `message.usage` across 2–3 assistant events, so that overcounts
  in a different direction. The overcount this replaced was measured at
  **5.9x** on a 5-step tool-use turn (157,477 aggregate vs 26,607 true
  final call), i.e. ~79% of a 200k window shown against ~13% real.
  cursor-cli exposes only a turn-level total, so its ring can still overcount
  on multi-call turns. Codex app-server's
  `thread/tokenUsage/updated.tokenUsage.last` is preserved as
  `meta.lastUsage`, and `parseContextUsage` uses it for the Codex ring while
  accounting continues to use the total in `meta.usage`. **Gotcha (hit twice
  — Fable 5, then Opus 5):** a Claude family
  whose 1M window is the *default* rather than an opt-in facet carries no
  `[1m]` token in its id, so the generic 200k Claude baseline silently
  claims it and the ring reads 5x too full. Those families each need
  their own entry ABOVE the baseline, version-gated where siblings share
  the family word (`opus[-\s]?5` covers Opus 5 without claiming the Opus
  4.x ids). The CLI itself is the cheapest oracle for the real number:
  `result.modelUsage[<id>].contextWindow` in a one-line `claude -p
  --output-format stream-json` run. **Still mis-mapped at the time of
  writing** (deferred, not overlooked): `claude-opus-4-8`, `-4-7`,
  `-4-6`, `claude-sonnet-5` and `claude-sonnet-4-6` are all 1M models
  that still fall through to the generic 200k Claude baseline, so their
  rings read 5x too full unless that particular turn happens to carry
  `[1m]`. When a new model
  family ships (Anthropic / OpenAI / Cursor announcement), bump the
  table as `chore(shared): update model context windows` — verify
  against the upstream announcement, not release-note rumors. Unknown
  models return `null` so the ring just hides instead of rendering a
  misleading percentage; the bare ↑/↓ arrows stay visible.
- **`contextWindow.ts` has hand-written Swift and Kotlin mirrors, and
  the lockstep is hash-enforced**: the iOS context ring's table
  (`ArgusKit/Engine/ContextWindow.swift`) mirrors
  `packages/shared-types/src/contextWindow.ts`, and so does Android's
  (`:core`'s `engine/ContextWindow.kt`).
  `ContextWindowLockstepTests` (iOS) and `ContextWindowLockstepTest`
  (Android) pin the TS file's SHA-256, and `ios.yml` and `android.yml`
  trigger on that path, so editing the TS table without porting the
  change (and re-pinning) fails both native CIs in the same push.
  This exists because the Fable 1M entry (53c9549) landed TS-side only
  and the iOS ring read 5x too full until a user noticed. Comment-only
  TS edits also trip the pin on purpose — the comments encode
  load-bearing rules (entry ordering).

## Forks

- **A forked session replays its source's timestamps, so any aggregate
  over `Command` double-counts unless it filters them out.**
  `SessionService.fork` copies each prefix command's `createdAt` /
  `completedAt` **verbatim** and keeps the source's `projectId`, while
  deliberately NOT copying `usage` (a fork copied rows; it did not spend
  tokens, and attributing them again would inflate the ledger on every
  fork). Two consequences that bite different aggregates:
  - Anything measuring TIME sees the same span twice in the same project.
    This was live in `/me/pixels` — ~18% of in-window commands were forks,
    concentrated in two projects, inflating their busy seconds and their
    odds of winning those slots.
  - Anything measuring COVERAGE reads a forked turn's NULL `usage` as a
    data gap. It is not one; the totals are correct. On the live corpus
    forks were essentially the ENTIRE apparent gap — the two
    worst-looking projects were 238-of-238 and 167-of-167 forks — so
    `/me/usage/by-project` reports `turnsForked` separately from
    `turnsMissingUsage`.
  The detector is `Command.createdAt < Session.createdAt`: a real turn
  can never predate its own session, so it has no false positives and
  needs no schema change. What a fork DOES carry: `Session.
  modelSelection` (so the next turn continues on the same model rather
  than reverting to CLI default) and `Command.options` (so replayed
  history stays attributable). `usage` is the sole deliberate omission —
  if you find yourself "fixing" that asymmetry, re-read this entry.
- **A fork's history is copied by ONE SQL statement — keep it that way.**
  `SessionService.fork` replays the prefix with a data-modifying CTE
  (`INSERT … SELECT` for the Commands, then for their ResultChunks)
  inside an interactive transaction. It used to loop in Prisma: two
  round trips per turn, with every chunk read into Node and written
  back, under Prisma's default 5 s interactive-transaction timeout. A
  long enough session failed the whole fork with `P2028 Transaction
  already closed`. Measured against a local Postgres 16 with no network
  latency: 300 turns × 100 chunks took 3.6 s the old way (0.7 s now),
  and 1,000 × 100 hit P2028 at 5 s (2.4 s now). Over a real network the
  old loop fails far sooner, since its cost is per round trip. Two
  consequences of doing it in SQL:
  (1) forked Command ids are `<fork session id>-<8-digit position>`, not
  cuids. Prisma's `cuid()` default is generated client-side, so raw SQL
  has to mint ids, and these sort in the source's order. That matters
  because two turns sharing a `createdAt` millisecond are ordered by id
  on every read path, so a random id would reshuffle them. Nothing
  parses command ids.
  (2) Chunk ids come from `gen_random_uuid()`, the same shape the
  sidecar mints. If you add a column to `Command` or `ResultChunk` that
  a fork should carry, add it to that statement: the Prisma model no
  longer drives the copy, so a new field is silently NOT copied until
  you do.
- **Forking a Claude Code session: `turnIndex` counts server Commands,
  and the transcript has user-typed lines that are not prompts.** The
  `clone-session` command carries `turnIndex = prefix.length` (Command
  rows up to and including the anchor), and the sidecar's Claude cloner
  truncates the JSONL at the (N+1)th *prompt*. For months that cloner
  counted every `type: "user"` line whose content wasn't purely
  `tool_result` blocks — but Claude Code also writes, as `user` lines:
  the compaction summary (`isCompactSummary: true`, after every auto or
  manual compaction), and for a manual `/compact` the `isMeta` caveat,
  the `<command-name>` echo and the `<local-command-stdout>` echo.
  Verified against claude 2.1.274 by compacting a throwaway print-mode
  session: one `/compact` = one Command = FOUR user lines on disk; an
  auto-compaction = zero Commands = one. Every such line before the
  branch point shifted the cut one prompt earlier, so a fork of any
  compacted session was missing its last turn(s) — the anchor turn
  first — while the dashboard replay (server-side, from Command rows)
  looked right. Symptom: "the model doesn't remember the turn I
  branched from". The cloner now classifies lines the way Claude Code's
  own transcript readers do (`claudeClassifyLine`: `isMeta` /
  `isCompactSummary` / `<local-command-*>` are injected, tool feedback
  is not a prompt, the `<command-name>` echo IS the Command), and trims
  a compaction footprint that trails the anchor turn — those lines were
  written by the NEXT command's process, so they belong to the part
  being cut. A compaction that fired mid-turn (inside the tool loop) is
  kept. Fixture and cases live in `claude_code_clone_test.go`; extend
  the fixture from a real capture, not from memory, if the CLI's shape
  drifts again. Two smaller things fixed in the same pass:
  `claudeProjectSlug` replaced only `/`, but the CLI's rule is
  `replace(/[^a-zA-Z0-9]/g, "-")` (a workdir with a `.` or `_` in it
  was "not on disk" and every fork of it silently degraded to
  history-only), and slugs over 200 chars are hash-suffixed — so the
  cloner now falls back to a glob for `<id>.jsonl` under any project
  dir and writes the clone next to the source. Codex is unaffected:
  `thread/fork`'s `lastTurnId` is inclusive and `thread/read` folds
  compactions into turns (checked on an 18-prompt, 4-compaction thread
  on codex 0.154.0: 18 turns).
- **Fork lineage is inferred, not recorded.** The detector for a
  replayed turn is `Command.createdAt < Session.createdAt`, which cannot
  false-positive and was exact on the live corpus, but it stands in for
  a fact nothing stores. A `Command.forkedFromId` column would make it
  explicit and would also let the UI show lineage. Only becomes a
  problem if fork semantics change.
- **A fork's first prompt used to race the on-disk clone.** `fork()`
  published `clone-session` after emitting the new session and returned
  at once, while `dispatch` sends whatever `externalId` the row has —
  `undefined` until the sidecar's `session-external-id` event lands. A
  prompt in that window ran without `--resume`, started a fresh CLI
  conversation, reported ITS id, and `setExternalId` (first-writer-wins)
  then discarded the clone's id: a fork that showed its history while
  the model knew none of it, with no toast because nothing had failed.
  Small window for Claude (a file copy), several seconds for Codex
  (spawn app-server + hydrate the thread + `thread/fork`). Fixed by
  holding the fork request: `fork()` registers a waiter keyed by the new
  session id BEFORE publishing (the answer can beat `publish` itself),
  the ingestor settles it from `session-external-id` (`ready`, after the
  id is written) or `session-clone-failed` (`failed`, with the sidecar's
  reason), and only then is `session:created` emitted and the DTO
  returned — so no client can prompt a session it has not been told
  about, and the web's existing "Branching…" button state covers the
  wait. `FORK_CLONE_TIMEOUT_MS` (15 s) bounds it. Whoever announces the
  session announces its clone outcome: when a waiter took the event,
  `fork()` emits the clone-failed toast itself AFTER `session:created`
  (both clients look the title up at push time and would otherwise show
  an id prefix), and the ingestor toasts only a failure that arrives
  with no waiter, i.e. after the fork timed out. Belt and braces:
  `dispatch` throws 409 while `isClonePending` (a second tab or the REST
  list could learn the id early); the web queue drainer reads any
  rejection as "retry after a cooldown", so a queued prompt survives.
  The waiter set is in-memory on purpose — a restart mid-clone resolves
  every waiter as `timeout` in `onModuleDestroy` and the row is already
  durable, so a `cloneState` column would buy nothing but a migration.
  See "Fork lineage is inferred" above for the still-open ask.
