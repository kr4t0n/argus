# Server

`apps/server`. Module names are folders under `apps/server/src/modules/`;
`infra/` is under `apps/server/src/`. `session/` and `result-ingestor/` are
in [sessions](sessions.md), `push/` in [push](push.md), `infra/redis/` in
[redis](redis.md), and `terminal/` and `sidecar-link/` in
[sidecar](sidecar.md#terminals-and-the-link).

## Modules

- `auth/` — credentials and the request guard. Two credential types both
  resolve to a `{ id, email, role }` user on `req.user`:
  - **JWT** — human login. `POST /auth/login` (email/password, single admin
    bootstrapped from env) returns a `token`; lifetime is `JWT_EXPIRES_IN`
    (default `7d`; `"never"`/empty mints a token with no `exp`).
  - **API key** — machine/integration callers, sent as the `X-API-Key`
    header. Revocable (`revokedAt`) without rotating `JWT_SECRET`, optionally
    expiring, and `readonly` by default. Only a SHA-256 hash is stored in the
    `ApiKey` table (fast hash is fine — keys are high-entropy, not passwords);
    the plaintext is shown once at mint. Managed via `POST`/`GET`/`DELETE
    /auth/api-keys`, which are **JWT-only** (`requireHuman`) so a leaked key
    can't mint successors or list siblings.

  `JwtAuthGuard` (historical name — it now guards both) checks `X-API-Key`
  first and otherwise falls back to the JWT bearer path. For a `readonly` key
  it rejects any non-`GET`/`HEAD`/`OPTIONS` request with 403 — that *is*
  "read-only", since Argus has no route-level RBAC (the only authz beyond a
  valid credential is per-row ownership checks). The guard depends on
  `ApiKeyService`, so `AuthModule` is `@Global()` to keep it resolvable in
  every feature module that does `@UseGuards(JwtAuthGuard)`. The web user
  panel (`apps/web/src/pages/UserPanel.tsx`, "API keys" section) drives the
  management endpoints — create with a read-only toggle, one-time secret
  reveal + copy + live "test" call, and inline-confirm revoke.
- `machine/` — owns the `Machine` table and the machine control plane.
  Consumes `lifecycle` (`machine-register`, `machine-heartbeat`, plus the
  fs/git/model RPC responses) and `agent:notify` (`fs-changed` /
  `git-changed`) in one XREADGROUP — same group name registered on both
  streams, shared handler switch. Batches are processed as units
  (`processBatch`): no-DB handlers (RPC responses, nudges) run first,
  heartbeats are coalesced newest-per-machine into grouped `updateMany`
  writes, and the whole batch is acked with one variadic XACK — see
  "Lifecycle consumer throughput" in
  [redis](redis.md#the-lifecycle-consumer) before adding per-entry awaits
  back. Upserts `Machine` rows, replies to each (re)register with an
  idempotent `sync-projects` workdir-allowlist snapshot so the sidecar's
  fs/git jail + watcher registry converge with the server's set of known
  projects. Exposes REST (`GET /machines`, `DELETE /machines/:id`,
  `GET /machines/:id/models`) and emits `machine:upsert` /
  `machine:status` / `machine:removed` over WS. Command dispatch gates on
  machine status (`command.service.ts`) and on the soft-delete tombstone
  (`resolveRouting` returns null for it). The machine-heartbeat is the
  only presence signal — runner sidecars have no per-agent heartbeats.
- `project/` — server-side metadata for "projects" (the
  `(machineId, workingDir)` pair the sidebar groups sessions
  under). Since Phase 1 of the agent→runner refactor
  (docs/plan-agent-to-runners.md) the `Project` row is the anchor
  sessions pin to: `Session.projectId` + `Session.cliType` are set
  at creation (rows upserted lazily by session-create and by the
  icon path) and backfilled for pre-existing sessions. Sidebar
  *placeholders* are still client-only (`useProjectStore`) — that
  promotion is deferred, see the plan's Phase 1 note. `GET
  /projects` hydrates the dashboard's icon map; `PATCH
  /projects/icon` upserts by `(machineId, workingDir)` (404s for
  deleted machines, keeps the row with `iconKey` NULL on reset)
  and broadcasts the DTO via the global `project:upsert` WS event.
- **The Agent entity is fully retired (docs/plan-agent-to-runners.md).**
  There is no agent runtime concept, no `Agent` table, and no `agentId`
  anywhere — on the wire, in the DB, or in any client. Sessions route by
  `projectId` → machine + `cliType` → runner stream
  (`SessionService.resolveRouting` — projectId-only), created
  project-first. The sweep dropped, in order: the agent-addressed REST +
  registry (Phase 4); the `Session.agentId` / `Command.agentId` /
  `Terminal.agentId` FK columns + `agentId` from the DTOs and wire
  `Command` (Phase 5, after `SELECT count(*) FROM "Session" WHERE
  "projectId" IS NULL` = 0); the `Machine.agentCount` field and the
  `Agent` table itself (Phase 6, migrations `9_phase6_drop_agent_table`);
  and finally the legacy per-agent lifecycle protocol + every residual
  `agentId` attribution echo (fs/git/bg-task events, RPC response frames,
  `ResultChunk`) once the whole fleet was confirmed on runner sidecars.
- `command/` — persists commands, `XADD`s to the machine × CLI runner
  stream (`machine:{id}:cli:{type}:cmd`), handles cancel. `dispatch`
  merges `Session.modelSelection` under per-turn `options` and records the
  merged map on `Command.options`.
- `machine/models.{service,controller}.ts` — `GET
  /machines/:id/models?cliType=`. Catalogs are keyed (machineId, cliType) —
  a property of the installed binary, not any session. Reads are DB-first:
  the sidecar pushes each CLI's catalog at runner spawn (unsolicited
  `model-catalog-response`, empty `requestId`) and it's persisted on the
  `MachineCliCatalog` row, so the endpoint is a Postgres read — warm
  across server restarts and for every browser. Stored catalogs older than
  6h are served as-is while a background revalidate runs
  (stale-while-revalidate; reads never block on freshness). The live RPC
  (same pending-promise pattern as `fs.service`) runs only for
  `?refresh=1` (the picker's manual refresh — the one synchronous path),
  the cold no-stored-catalog case, and the background revalidate; all of
  them re-persist. In-flight live fetches are collapsed per (machine, CLI).
- `gateway/` — Socket.IO namespace `/stream`. Rooms: `user:{id}`,
  `session:{id}`, `terminal:{id}`, and the per-project
  `project:{machineId}:{workingDir}` (fs/git nudges).
  Authenticates the handshake using the same JWT used for REST. The
  gateway is the **only** thing that emits live data to clients.
- `infra/prisma/` — Prisma client.

## Machines and deletion

- **Tombstone guard: check `deletedAt`, never infer it from
  `status: 'offline'`.** Turn dispatch on a soft-deleted machine was
  blocked only *transitively*: `removeMachine` forces the tombstone
  `status` to `offline`, nothing can flip it back (the heartbeat
  `updateMany` and the `machine-register` early-`break` both filter on
  `deletedAt`), and `dispatch` rejects offline machines. Correct in
  practice, but `resolveRouting` selected `machine: { status: true }` and
  never saw `deletedAt`, so the safety property rested on two facts with
  nothing local stating the dependency — preserving last-known status on
  the tombstone, or adding any status write that skipped the `deletedAt`
  filter, would have silently reopened dispatch to deleted machines.
  `resolveRouting` now selects `deletedAt` and returns null. Prefer the
  same shape anywhere else that reasons about machine liveness: the
  tombstone is the invariant, `offline` is a consequence of it.
  Returning null (rather than a routing with a "deleted" flag) is what
  makes `fork` and `cancel` inherit the guard for free — both already
  treat null as "nothing to route".
- **Archive vs destroy vs delete**: sessions and machines support
  soft-archive via an `archivedAt DateTime?` column —
  `POST /sessions/:id/archive` hides a row from default lists without
  losing history. Pass `?includeArchived=true` to bring them back.
  *Projects* are server-backed rows (`Project` table); archiving a
  project from the sidebar cascades client-side — walk the project's
  sessions and `POST /archive` on each, then set `archivedAt` on the
  `Project` row (with a snapshot of the session IDs flipped, so restore
  only un-archives those). There is no project or session hard-destroy;
  archive and re-create instead. (There is no agent to archive or destroy
  — the entity is retired.)
  Machines are **soft-deleted**, not destroyed: `DELETE /machines/:id`
  sets the sticky `Machine.deletedAt` tombstone, flips status offline,
  suffixes the `@unique` `name` (so a fresh install can reuse the human
  name), and emits `machine:removed`. **No rows are deleted** — the
  machine's projects/sessions/commands/chunks/terminals survive untouched
  and stay viewable through the user-scoped session list; only the
  *active* surfaces (machine list, sidebar) hide them. Safe at any status,
  so there's no online guard. `deletedAt` differs from `archivedAt`
  precisely because the `machine-register` handler resets `archivedAt` to
  null on every re-register: the lifecycle consumer instead *ignores* any
  event (`machine-register` skips the upsert; `machine-heartbeat` is an
  `updateMany` filtered on `deletedAt: null`) from a tombstoned machine
  and never clears `deletedAt`, so a still-running or restarting sidecar
  can no longer resurrect it. The delete is terminal — there is no
  un-delete endpoint or UI. The periodic sweeper only flips stale machines
  to `offline` — it never reaps rows.
  Two consumers close the loop on a delete. Server-side,
  `SessionService.resolveRouting` returns null for a tombstoned machine,
  which shuts dispatch, fork and cancel in one place (see the
  "tombstone guard" gotcha for why this is checked directly instead of
  inferred from the forced-offline status). Client-side, `machine:removed`
  prunes `useProjectStore` via `removeForMachine` alongside the machine
  row — the sidebar builds project rows from that store alone, so dropping
  only the machine would leave orphans on screen until the next reload.
  Sessions are deliberately NOT pruned: `GET /sessions` doesn't filter on
  the machine tombstone, and ⌘K / search rendering them is what "history
  stays viewable" after a delete actually rests on.
  Those sessions are named by `GET /projects/removed` — the one endpoint
  that surfaces tombstoned machines, feeding `removedContextStore` and
  nothing else. It is a separate route rather than an `includeDeleted`
  flag on `GET /projects` on purpose: tombstoned rows must never reach
  `projectStore`, which drives the sidebar and every action, so the
  dangerous direction is opt-in rather than opt-out. The fetch is
  conditional (`ensureRemovedContext`) — it fires only when a listed
  session's `projectId` resolves to no known project, so a fleet that
  has never deleted a machine never issues it.
- **Machine icons live on the Machine row, not in localStorage**: the
  picker in `MachineIcon.tsx` writes to `Machine.iconKey` via PATCH
  `/machines/:id/icon`, and the server emits `machine:upsert` so every
  connected dashboard re-renders the glyph in lockstep. We migrated
  this off `useUIStore.machineIcons` (localStorage-backed) so a user's
  picks roam between devices and teammates see the same icons. A
  one-shot helper (`apps/web/src/lib/migrateMachineIcons.ts`) runs
  on the first authenticated boot after the upgrade, pushes any
  leftover localStorage entries to the server (only when the
  server-side `iconKey` is still null — local never clobbers
  remote), then strips the field out of `argus.ui` so the helper is
  effectively idempotent on subsequent loads.

## Search

- `search/` — content search across sessions (`GET /search/sessions?q=`,
  the ⌘K palette's backend). Reads `CommandSearchDoc`, a materialized
  one-row-per-turn table holding that turn's conversation text plus a
  GENERATED `tsvector`, GIN-indexed.
  **Why a derived table and not a query over `ResultChunk`:** an answer
  is persisted as a STREAM of `delta` fragments, so a keyword can
  straddle two rows and row-level matching misses it *silently*. The doc
  concatenates deltas in `seq` order with **no separator** — a space
  would manufacture a word boundary mid-token and reintroduce the bug.
  The doc definition lives in exactly one place, the
  `argus_command_doc(text)` SQL function created by the migration, which
  both the backfill and the runtime upsert call, so they cannot drift.
  **What's indexed:** `Command.prompt` + `delta` + `final` content.
  Deliberately NOT `stdout` / `tool` / `progress` / `stderr` — on the
  corpus this was sized against those are ~78 MB / 22 MB / 1 MB / 1 MB
  against ~36 MB of actual conversation, i.e. indexing them would triple
  the index and bury real hits under `npm WARN` lines. Adding tool output
  later is a filter chip, not a redesign.
  **Two passes:** a GIN `tsvector` match with the last term
  prefix-matched (so it filters as you type), and — only when that
  returns nothing — a raw `ILIKE` scan. The fallback exists because
  `tsvector` matches stemmed *words*, and this is a developer tool where
  `MAXLEN`, `rediss://` and mid-identifier substrings are exactly what
  people search for. Measured on a 7k-doc / 34 MB corpus: a selective
  full-text query is **~2 ms**, a term matching every document ~245 ms
  (the `count(*) OVER (PARTITION BY sessionId)` has to sort every match
  before the LIMIT), and the substring fallback **~270–350 ms**. That
  fallback would be indefensible on a large corpus; it is affordable
  here only because the corpus is small, so re-check it if the fleet
  grows an order of magnitude. (Those timings predate the recency join
  below and have not been re-measured.)
  Results are one-per-session (`DISTINCT ON`) so a chatty session can't
  crowd out the rest, with `matchCount` reporting how many of its turns
  matched.
  **Ordering weighs recency in both passes.** Each hit is dated by an
  *effective* time halfway (`SESSION_RECENCY_WEIGHT`) between when its
  turn was said and when its session was last worked in — the session's
  newest `Command.createdAt`, deliberately NOT `Session.updatedAt`, which
  every archive/rename/markSeen write moves (archiving a project would
  float its whole history to the top). Session activity can therefore
  only pull a hit forward, never push it back. The full-text pass scores
  `ts_rank / (1 + age_days / 30)` — multiplied, not added, because
  `ts_rank` has no fixed scale (a single term sits in ~0.06–0.1; an AND
  of terms spans 0.1 → 1e-16 with term distance), and hyperbolic so a
  strong match from last year still surfaces. The substring pass has no
  rank, so it orders by the effective time alone. The per-session pick
  and the final order use the same score, so the snippet and `?turn=`
  target are the turn that earned the session its place. Archived
  sessions get no extra demotion — age already does that. The two
  recency passes share one SQL fragment (`RECENCY_CTES`) so they can't
  drift. Neither constant has been tuned on the live corpus. GOTCHA: the
  substring pass's final `ORDER BY` is load-bearing — without it rows
  leave in `DISTINCT ON`'s session-id order, and cuids are time-prefixed,
  so `LIMIT` silently kept the OLDEST matching sessions (the bug this
  replaced).
  Snippets come from `ts_headline` and wrap matches in
  `[[hl]]`/`[[/hl]]` — NOT `<b>`, so clients split on the sentinels and
  transcript text never reaches an HTML sink.
  Maintained by `SearchService.indexCommandSafe()`, called from the
  result ingestor's finalize-once guard: exactly once per turn, after
  the status write (the doc is assembled from persisted `ResultChunk`
  rows, so indexing earlier would capture a half-streamed answer), and
  fire-and-forget so an index failure can never stall ingestion.
  The endpoint returns archived sessions too — scope is a client
  decision, and in practice ~93% of sessions are archived, so a
  server-side "visible only" default would hide most of the corpus.
- **`CommandSearchDoc.tsv` is invisible to Prisma, and that is
  load-bearing.** Prisma cannot represent `tsvector`, so the field is
  declared `Unsupported("tsvector")?` — which means the Prisma client
  can neither read nor write it. That is exactly what we want: the
  column is `GENERATED ALWAYS AS (to_tsvector('english', "doc")) STORED`,
  so Postgres keeps it in lockstep with `doc` and nothing can write the
  two into disagreement. Every query that touches it is raw SQL in
  `SearchService`. Consequences: (1) `prisma migrate dev` cannot see the
  GENERATED clause or the `argus_command_doc()` function and may emit a
  migration that drops them — **read any generated migration touching
  this table before applying it**, and hand-edit as the backfill
  migrations in this repo already do; (2) if you ever change what goes
  into a doc, change `argus_command_doc()` in a new migration and
  re-run the backfill — editing the TypeScript alone changes nothing,
  because the doc is assembled entirely server-side.
- **Search snippets use `[[hl]]` sentinels, never HTML.** `ts_headline`
  defaults to wrapping matches in `<b>`/`</b>`; we override
  `StartSel`/`StopSel` because the highlighted text is model- and
  user-authored transcript content and must never reach
  `dangerouslySetInnerHTML`. Clients split on the sentinels and build
  text nodes. The constants are exported from shared-types
  (`SEARCH_HL_START`/`SEARCH_HL_STOP`) and duplicated in the server's
  `SearchService` — if you change one, change both. The substring
  fallback emits the same markup by hand so clients need one render path.

## Usage and activity totals

- `user/` — the `/me` surface: activity grid, usage ledger, quota, rules,
  project notes, extensions. Two aggregation reads worth knowing about:
  - `GET /me/usage/by-project` (`usageByProject`) groups the denormalized
    `Command.usage` JSONB by `Project`. It returns `turnsMissingUsage`
    next to every total and that is **not** diagnostics — the sums are
    `(usage->>'field')::numeric` casts that skip NULL rows silently, and
    coverage is wildly uneven per project (measured on the live corpus:
    5% of turns missing on one project, 69% on another), so a poorly
    covered project simply looks cheap. Also: `inputTokens` is NOT
    comparable across CLIs even though `parseUsage` normalizes both to
    the disjoint convention — Anthropic caches far harder than OpenAI, so
    claude-code rows are ~0 input + enormous `cacheReadTokens` while codex
    rows split evenly. `outputTokens` is the field that compares cleanly;
    a "total tokens" figure is ~99% cache-read and mostly measures how
    long sessions ran. `costUsd` is claude-code-only AND notional.
  - `GET /me/pixels` (`pixels.{service,controller}.ts`) — a time-sliced
    wall: one cell per slot, attributed to the project with the most busy
    seconds in it. **It returns no colours and no palette size**, on
    purpose: a ranking is Argus data, a hue is a rendering decision, and
    the endpoint had drifted into serving both. Clients colour by array
    index (`projects` is ranked by `wonSeconds` desc) and collapse their
    own tail. Four load-bearing decisions:
    **Busy-duration, not turn count.** A turn is one row stamped at its
    START, and turns routinely run tens of minutes, so counting rows
    leaves the busiest stretches dark.
    **The per-turn clamp changes the picture, it is not hygiene.**
    Durations are heavily skewed (p50 2.4 min, p90 14 min, p99 44 min,
    max 19.2 *hours*) and the tail is idle time — a CLI left open
    overnight finalizes normally hours later. Unclamped, one 19-hour turn
    contributed ~8% of the grid's ink and promoted its project from a
    clear #2 to a near-tie for #1. The 60-minute default touched exactly
    17 of 3,160 turns (0.5%) on the corpus it was sized against.
    **Liveness comes from `Command.status`, never `Session.status`** —
    the session flag is a projection with a known drift mode (see the
    repair migration `20260827120000_repair_stuck_active_sessions`, whose
    own ground truth was this predicate), and the live set is clamp-
    bounded so an abandoned turn can't blink forever.
    **A live project is always listed, even with `wonSeconds: 0`.** `live`
    is indices into `projects`, and a project can be running while LOSING
    the current slot to another one — without the zero-entry it would be
    filtered out and the wall would sit still while something was
    demonstrably running.
    Slot indices are generated arithmetically over ints rather than as a
    timestamp series, so cost scales with commands × slots-each-spans and
    is independent of grid size — widening the window to a year costs the
    same query. Timestamps are `timestamp without time zone` holding UTC
    (Prisma's default mapping), hence the `AT TIME ZONE 'UTC' AT TIME
    ZONE tz` two-step; reversing it rotates the whole grid by the offset,
    silently and plausibly. Both endpoints hash `projectId` into the same
    opaque `key` so a caller can join them without either payload
    carrying an absolute `workingDir`.
- **`Command.usage` is denormalized at write time**: the result-ingestor
  calls `parseUsage` once when each turn finalizes and stores the
  normalized `TokenUsage` JSON on the Command row. `/me/usage` SUMs
  that column in Postgres instead of re-parsing every `final` chunk's
  raw `meta`, which is what made the panel slow for heavy users. It
  emits all three windows (7-day / 30-day / lifetime) from a single
  scan via conditional aggregation — the rolling buckets are
  `SUM(...) FILTER (WHERE c."createdAt" >= NOW() - INTERVAL 'N days')`,
  now-anchored not calendar-aligned, reusing the
  `@@index([sessionId, createdAt])` the activity grid already leans on.
  The optional `costUsd` / `durationApiMs` undefined-vs-zero contract
  is enforced *per window* (a `*_rows` COUNT scoped to the same
  filter), so a recent codex-only stretch never shows a spurious
  "$0.00" even when the lifetime total has a real cost.
  Pre-denormalization rows are populated by SQL migration
  `8_backfill_command_usage_skip_terminal_chunk`, which mirrors
  `parseUsage`'s adapter switch one-for-one — if you change
  `parseUsage`'s output shape, history won't be retroactively
  recomputed; ship a follow-up data migration. Rounds `6_` and `7_` are
  retained but updated **zero** rows: their `latest_final` CTE took the
  highest-seq terminal chunk, which is always `clistream`'s empty
  process-exit `final`, so `meta->'usage'` was NULL every time. Round 8
  filters to chunks whose meta actually carries a usage object first.
  NULL on a completed Command row does NOT mean "in flight" — the
  `/me/usage` query filters to `usage IS NOT NULL` so NULLs cost
  nothing — but see the next entry before reading it as "no usage".
- **`Command.usage IS NULL` conflates "never reported" with "reported as
  zero" — measured, and deliberately NOT fixed (Sep 2026).**
  `parseUsage` ends with `return hasUsage(parsed) ? parsed : null`, and
  `hasUsage` is a **display** predicate: it answers "would the badge read
  ↑0 ↓0?", which is not the same question as "did we receive usage?". So
  a turn reporting a complete, correctly-shaped, all-zero usage envelope
  is discarded and stored as NULL — indistinguishable from a turn that
  reported nothing at all.
  **Grounding** (42-day window on the live corpus, forks excluded): 172
  Commands had `usage IS NULL`, of which **79 carried a usage object in
  a terminal chunk**. Every one was `claude-code`, with key names
  matching the parser exactly (`input_tokens`, `output_tokens`,
  `cache_read_input_tokens`, `cache_creation_input_tokens`) — not a
  shape mismatch — all values zero and `iterations: []`. That empty
  per-API-call array is the tell: these turns never reached the API
  (failed to start, or returned without calling the model); 47 were
  `error` kind. The other ~93 carried no envelope at all — genuinely
  unrecorded, mostly turns cancelled mid-flight, which IS real
  unmeasured spend and is not fixable server-side.
  **Why it was left:** token TOTALS are unaffected — discarded rows sum
  to zero either way, so `/me/usage` and `/me/usage/by-project` are
  correct. Only COVERAGE is wrong: `ProjectUsageRow.turnsMissingUsage`
  counts zero-token turns as lost data, overstating the gap by ~2.7x.
  The debt doesn't compound (totals stay right, the fix stays the same
  size), so it was deferred. Until then, don't render that field as a
  loss/percentage.
  **The fix, if you come back to it:** do NOT change `parseUsage`'s
  contract. It is shared by the session badge, the context ring,
  `/me/usage` and the iOS client, and call sites treat non-null as
  "there is something to render" — returning zeroed objects would sprout
  ↑0 ↓0 badges across both clients. Instead fall back to `ZERO_USAGE`
  inside `computeCommandUsage` (result-ingestor) when `meta.usage` is an
  object but `parseUsage` returned null: ~6 lines, one file, no
  shared-contract change, sums unmoved. Then a backfill migration on the
  same predicate to zero the existing rows.
- **The aggregate read endpoints have no tests.** There is no server
  test harness at all, so CI proves only that `/me/pixels` and
  `/me/usage/by-project` typecheck. Both were validated once (Sep 2026)
  by reconciling their output against hand-written SQL on the live
  corpus — identical winner ranking, identical contested-slot count —
  which is a point-in-time check, not a regression guard. Two parts of
  the pixels query are silent-failure shaped and would not throw if
  broken: the `AT TIME ZONE 'UTC' AT TIME ZONE tz` two-step (reverse it
  and the whole grid rotates by the UTC offset, looking entirely
  plausible), and the fork-exclusion predicate (drop it and busy time
  silently double-counts again — see [sessions](sessions.md#forks)).
- **`Command(createdAt)` index has no re-check trigger.** Deliberately
  not added: at 37% window selectivity Postgres correctly prefers a seq
  scan, and the grid query measured 13.4 ms with zero disk reads. It
  becomes worth revisiting when the in-window share drops below ~10%
  (roughly 30k+ commands), which nothing currently watches for.

## Attachments

- `attachment/` — file/image attachments. `POST /attachments` (JWT-
  guarded, multer `FileInterceptor`) streams an upload into S3/MinIO
  (`@aws-sdk/client-s3`, `forcePathStyle` for MinIO) and records an
  `Attachment` row (unlinked: `commandId` NULL until the turn is sent).
  `GET /attachments/:id?t=<token>` is **deliberately unguarded** —
  the sidecar has no user JWT and `<img>` can't send an Authorization
  header, so both authenticate with a short-lived JWT (`scope:
  attachment-download`, `sub:` the attachment id) minted by the same
  `JwtService`/`JWT_SECRET` and verified per-request; the bytes stream
  from S3. `CommandService.dispatch` links uploaded ids to the new
  command, mints **15-min pull tokens** for the wire `Command.attachments`,
  and returns/loads **1-h display tokens** in `AttachmentDTO.url`
  (`SessionService.withAttachments` batches them onto the transcript).
  The feature is **optional and endpoint-gated**: `S3ClientProvider`
  returns `null` when `S3_ENDPOINT` is unset (no localhost fallback), and
  every store call goes through `sendToStore`, which logs the flattened
  cause chain (see the `AggregateError` gotcha) and maps failures to
  **404** when the object itself is gone (`NoSuchKey`/`NotFound` — the row
  outlived its bytes) or **503** otherwise, worded "not configured" vs
  "unreachable" vs "rejected the request". The 404 test is keyed on the
  error *name*, not the status: `NoSuchBucket` is also a 404 from S3 but
  means the deployment is misconfigured, so it stays a 503.
  **Filenames are UTF-8 end to end.** Every client sends the multipart
  `filename` as raw UTF-8, so the interceptor passes multer
  `defParamCharset: 'utf8'`. The option exists only from multer 2.1;
  older multer ignores it silently and names come back as latin1 mojibake
  (`名前.txt` → `å\x90\x8då\x89\x8d.txt`), so recheck it whenever multer
  moves. Rows uploaded before the fix keep their mojibake; nothing repairs
  them. The download sends RFC 6266 `filename="<ASCII fallback>";
  filename*=UTF-8''<percent-encoded>` for any non-ASCII name, because
  Node throws on a header character above U+00FF. `sanitizeFilename`'s
  200-unit cut drops a trailing high surrogate: a lone one makes
  `encodeURIComponent`, and with it the SDK's S3 key escaping, throw.
- **Attachments are two separate problems; S3 only solves one**. A file
  attached to a turn has to (a) be *persisted* so the transcript
  re-renders it, and (b) be *delivered* to the **sidecar host's disk** so
  the CLI can read it — the CLI runs on the sidecar's machine, not the
  server. S3/MinIO handles (a). For (b) the sidecar pulls each file over
  **HTTP from the server** (the server is the S3 gateway), NOT directly
  from MinIO — because Argus sidecars run on arbitrary remote hosts that
  typically can't reach a cluster-internal bucket, but already reach the
  server. The bytes **never ride Redis**: only `Command.attachments`
  refs (id/filename/mime/size/token) travel the runner cmd stream, so
  MAXLEN trimming ([redis](redis.md#stream-limits)) doesn't apply. If you ever want the sidecar to
  pull presigned-direct from S3 (server out of the byte path), gate it on
  the bucket being reachable from every sidecar host.
- **Attachment lifecycle is keep-for-session; S3 orphans are a TODO**.
  Files stay under `.argus/uploads/` and in S3 for the life of the
  session so `--resume` turns can re-reference them. Deleting a command
  removes the `Attachment` rows but the service only best-effort deletes
  the S3 object on the upload-failure
  path — a periodic orphan sweep (objects whose row is gone, and unlinked
  `commandId IS NULL` uploads abandoned before send) is a follow-up.
- **Attachments — known debt** (the file/image feature is complete and
  verified end-to-end for claude `-p`/stdin and codex `--image`; these are
  the deferred edges):
  - **S3 orphan sweep.** Deleting a Command cascades its `Attachment`
    rows, but the MinIO/S3 objects are only best-effort removed on the
    upload-failure path. Need a periodic sweep for (a) objects whose row
    is gone and (b) unlinked uploads (`commandId IS NULL`) abandoned in
    the composer before send.
  - **Sidecar `.argus/uploads/` pruning.** Pulled files are kept for the
    session (so `--resume` can re-reference them) but never deleted — in
    practice keep-forever on the sidecar host's disk. Add an
    age/size-bounded prune (they're hidden + gitignored, so it's only disk
    usage).
  - **`cursor-cli` image vision unverified.** claude (path-in-prompt) and
    codex (`--image`) are confirmed against the real CLIs; cursor's
    path-mention vision is documented-but-unproven (no cursor-agent on the
    test box). Smoke-test before claiming cursor image support.
  - **No server-side attachment tests.** The sidecar has unit tests
    (pull / sanitize / preamble); the `attachment/` module (upload,
    tokenized download, link-and-validate) has none.
  - **New-session inline prompt drops attachments.** `POST /sessions`
    with `body.prompt` calls `dispatch()` without `attachmentIds`
    (`session.controller.ts`). The web never hits this with files (first
    message goes through `/commands`), so it's latent — but forward the
    ids there for completeness.
  - **Server is in the byte path.** The sidecar pulls each file from the
    server (S3 gateway) and the browser displays from it; presigned
    direct-from-S3 is the scale path, gated on the bucket being reachable
    from every sidecar host (see the two-leg gotcha).

## Postgres and Prisma

- **Prisma + workspace import**: the server can only typecheck if `rootDir`
  is unset, because `@argus/shared-types` lives outside `apps/server/src`.
  `nest build` is fine because it only compiles `src/`.
- **Prisma migration NAMES are replay ORDER**: migrations replay in
  lexicographic directory-name order, and this repo's numeric prefixes
  (`0_init` … `16_api_keys`) make that order non-obvious (`10_` sorts
  before `2_`). A default timestamp-named migration sorts mid-history —
  `20260706054229_add_device_tokens` landed with a folded-in drift fix
  referencing a table created by `3_…` and broke every FRESH-database
  replay (existing DBs were fine; they applied in creation order). Fixed
  by making the stray statement `IF EXISTS` and re-homing the real fix
  as `5a_…` (sorts after its dependency; idempotent for DBs that already
  ran the original). When adding migrations: keep statements independent
  of later-sorting migrations, or name them to sort after their
  dependencies; verify with `prisma migrate diff --from-migrations
  --to-schema-datamodel` (must be "No difference detected").
- **A Postgres blip used to kill the whole server — timers must never
  fire a bare async method.** Both periodic DB jobs were scheduled as
  `setInterval(() => this.someAsyncMethod(), …)`: the result ingestor's
  5 s runner-stream refresh and the machine service's 15 s stale sweep.
  `setInterval` discards the returned promise, neither method caught,
  and the server registers no `unhandledRejection` handler — so under
  Node's default (`--unhandled-rejections=throw` since v15) the first
  Prisma rejection became a fatal uncaught exception. Seen in production
  (Sep 2026): `PrismaClientKnownRequestError … Can't reach database
  server … at ResultIngestorService.refreshStreams`, `code: 'P1001'`,
  then the `Node.js v20.x` footer Node prints as it exits. A crash here
  drops every browser socket and sidecar link, force-closes every open
  terminal (link-drop semantics), strands the ingestor's un-acked batch
  in a PEL that is never redelivered (the loop reads `>`), and — because
  the container runs `prisma migrate deploy` before Node — crash-loops
  until Postgres is back. Caught, the next tick retries and Prisma
  reconnects by itself. Both timers now go through a `*Safe` wrapper
  (`refreshStreamsSafe` / `sweepStaleSafe`) that logs a warning and
  skips a tick while the previous run is still in flight. The
  boot-time `refreshStreams()` in `onModuleInit` is deliberately still
  strict. The consume loops were never affected — their try/catch wraps
  the whole iteration. **Rule:** a timer or event callback that calls an
  async method must either `await` inside a try/catch or go through a
  wrapper like these; `() => this.asyncThing()` is a latent crash. The
  same log shape (a stack with no request context, then the Node
  version footer) is the tell for any future instance. There is still no
  process-level `unhandledRejection` backstop, on purpose: it would keep
  the process alive but hide the next one of these in the logs.

## Errors

- **A bare `ERROR [ExceptionsHandler] AggregateError` means "could not
  open a TCP connection", nothing else**. Node's happy-eyeballs connect
  (`autoSelectFamily`, default-on since Node 20) wraps the per-address
  errnos in an `AggregateError` whose own `message` is the **empty
  string**. Nest's `BaseExceptionFilter.handleUnknownError` treats a
  message-less error as a non-Error and logs the raw object — which
  stringifies to just the class name, with no stack and no causes. The
  reported instance was attachment upload: `S3ClientProvider` used to
  default `S3_ENDPOINT` to `http://localhost:9000`, so any deployment
  that didn't set it (the Helm chart omits every `S3_*` var when
  `objectStore.endpoint` is empty) pointed the S3 client at the server
  pod's own loopback and every `PutObject` died at connect. Two guards
  now exist: `AttachmentService.sendToStore` translates store failures
  into a 503 while logging endpoint + flattened causes, and
  `AllExceptionsFilter` (`src/common/`) flattens any message-less error
  for every other route — both share `common/describe-error.ts`. The
  filter is **HTTP-only by construction**: `@nestjs/websockets` builds its
  chain from an `ExceptionFiltersContext` whose `getGlobalMetadata()`
  returns `[]`, so a global `@Catch()` never reaches the gateways (it
  would misbehave there — `BaseExceptionFilter` assumes an HTTP response
  at `getArgByIndex(1)`). The original bare line still follows ours in
  the log; the base filter re-logs it and suppressing that would mean
  reimplementing its response handling. **Never give a network endpoint a
  localhost default** — an unset endpoint should disable the feature (the
  provider now yields a `null` client), not silently point at the server
  itself.
