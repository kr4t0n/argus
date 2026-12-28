# AGENTS.md

This file is the high-level map for AI agents (and humans) contributing to
**Argus**. Read it before making non-trivial changes; keep it in sync with the
actual code.

## Local development

The README covers deploying Argus; this is how to *work on* it. Run the
data plane in Docker and everything else natively, so server and web keep
their watch modes:

```bash
pnpm install

# Data plane only — Postgres + Redis
docker compose -f deploy/docker-compose.yml up postgres redis -d

# Server (NestJS, watch mode)
pnpm --filter @argus/server exec prisma migrate dev
pnpm --filter @argus/server dev

# Web (Vite)
pnpm --filter @argus/web dev

# Sidecar
cd packages/sidecar
go run ./cmd/sidecar init --bus redis://localhost:6379 --server http://localhost:4000
go run ./cmd/sidecar
```

| What you want                       | Command                                               |
| ----------------------------------- | ----------------------------------------------------- |
| Typecheck everything                | `pnpm typecheck`                                      |
| Build everything                    | `pnpm build`                                          |
| Sidecar tests                       | `cd packages/sidecar && go test ./...`                |
| Sidecar vulnerability scan          | `cd packages/sidecar && go tool govulncheck ./...`    |
| Apply a Prisma migration            | `pnpm --filter @argus/server exec prisma migrate dev` |
| Re-seed the admin user              | `pnpm --filter @argus/server seed`                    |
| List adapters compiled into sidecar | `argus-sidecar --list-adapters`                       |
| Re-init sidecar config              | `argus-sidecar init --force`                          |
| Open Prisma Studio                  | `pnpm --filter @argus/server exec prisma studio`      |

**Verify with `pnpm typecheck` and `pnpm build`** — those two, plus
`go vet ./...`, `go build ./...`, `go test ./...`, `go test -race ./...`
and `go tool govulncheck ./...` in the sidecar, are exactly what CI runs.
govulncheck checks the standard library of the Go that runs it, so a
local run on another patch release than CI's can disagree with CI in
either direction: rerun it with `GOTOOLCHAIN=go1.27.N` set to the version
the `Go (sidecar)` log shows before trusting a difference. There is no
TypeScript test suite; the only automated tests in the repo are the
sidecar's Go tests. So for anything on the web or server
side, typecheck plus a manual pass in the UI *is* the verification, and
saying so beats implying coverage that doesn't exist.

**What CI doesn't check on a PR, and which files must change together:** [`docs/verification.md`](docs/verification.md).

**Do not run `pnpm lint`.** The `lint` scripts in `apps/web` and
`apps/server` invoke `eslint`, which is declared in no `package.json` and
installed nowhere — the command dies with `spawn ENOENT`, which reads like
a broken environment rather than a missing tool. Nothing enforces
formatting either: Prettier is a root devDependency but no hook or CI step
runs it, so `prettier --write` across the repo produces a large unrelated
diff. Match the surrounding file's style by hand instead.

## Mental model

> **Status: the agent→runner refactor is complete** (docs/plan-agent-to-runners.md).
> The `Agent` entity is fully retired — there is no `Agent` table, no
> per-agent supervisor, and no `agentId` anywhere on the wire. Sessions
> route **by `projectId` → machine + `cliType` → runner stream**. The whole
> fleet runs runner sidecars (≥ 0.3); the pre-runner protocol has been
> deleted. Read the current model below, not any lingering "agent worker"
> phrasing you find deeper in this file.

Argus has **four** moving parts and one wire format:

1. **Web (`apps/web`)** — single-page React app. Knows nothing about the
   backend except via HTTP + WebSocket events.
2. **Server (`apps/server`)** — NestJS control plane. Owns Postgres, owns the
   WebSocket, brokers between the UI and the message bus.
3. **Sidecar (`packages/sidecar`)** — one Go binary per *machine*. The
   daemon registers itself as a `Machine`, discovers installed CLI
   adapters on `PATH`, and runs **one runner per installed CLI** (`claude`,
   `codex`, `cursor-agent`) — each a long-lived goroutine that dispatches
   turns for every session of that CLI type on this host. There are no
   per-session/per-agent processes. Identity + the project workdir
   allowlist are persisted to `~/.config/argus/sidecar.json` (see
   `internal/machine/cache.go`), not YAML.
4. **Transports** — two independent channels, split by workload:
   - **Redis Streams** (durable, at-least-once) for control-plane traffic:
     - `lifecycle`               — machines announce/heartbeat themselves
       (`machine-register` / `machine-heartbeat`) and reply with fs/git RPC
       responses. (`streamKeys.lifecycle`; the historical Redis key name
       predates the refactor.)
     - `agent:notify`            — fs-changed / git-changed watcher nudges.
       Split off from `lifecycle` so a build-burst of fs events can't
       MAXLEN-trim unread heartbeats (which flips healthy machines offline).
       Drained by the same MachineService XREADGROUP as `lifecycle`.
       `git-changed` has exactly ONE producer — the per-workdir
       `gitWatcher` — and that is a deliberate invariant, not an
       accident of history; see the `vcs_state_changed` gotcha before
       adding a second.
     - `machine:{mid}:control`   — server → sidecar daemon
       (`sync-projects` — the full workdir allowlist — plus fs/git/model
       RPC requests and sidecar-update commands).
     - `machine:{mid}:cli:{type}:cmd` / `:result` — server → runner /
       runner → server (chunks, externalId), one pair per machine ×
       installed CLI. This is the ONLY command/result routing; the old
       per-agent `agent:{id}:*` streams are gone.
   - **Sidecar link** (direct WebSocket, path `/sidecar-link`) for terminal
     PTY traffic (open / input / resize / close / output / closed). This
     bypasses Redis because every keystroke-echo round-trip used to cost
     50-150 ms on a regional Redis (Upstash) and felt visibly laggy. See
     "Terminal latency budget" under Gotchas.

The wire format lives in `packages/shared-types/src/protocol.ts` and is
hand-mirrored in `packages/sidecar/internal/protocol/protocol.go`. **If you
change one, change the other.**

## Domain model

```
User ── owns ──▶ many Sessions
Session ── pinned to ──▶ one Project (machine + workingDir) + a cliType
Session ── contains ──▶ many Commands (user turns)
Command ── emits ──▶ many ResultChunks (streamed)
```

- A **Machine** is a host running one `argus-sidecar` daemon. It reports
  its discovered CLI adapters and runs one runner per installed CLI.
- A **Project** is a `(machineId, workingDir)` pair — the unit sessions
  group and route under. Sessions pin to a `Project` row at creation
  (`Session.projectId`) plus a `cliType`; the server resolves
  `projectId → machine + cliType → runner stream` when dispatching. There
  is no "agent" between the session and the runner.
- A **Session** is a conversation thread pinned to one project + cliType.
  It maps 1-1 to the underlying CLI's native conversation id (Claude Code
  `--resume`, Codex app-server `threadId`, Cursor CLI `--resume`) via
  `Session.externalId`. The server stores the `externalId` after the
  sidecar reports it on the first turn.
  `Session.modelSelection` (nullable JSON) holds the session-default
  `ModelSelection` (`{model, effort, context, speed}`); NULL means "CLI
  default" — no model flags are passed, the pre-picker behavior.
- A **Command** is a single user turn within a session. At dispatch the
  session's `modelSelection` is merged under any per-turn `options`
  (per-turn wins key-by-key) and the merged result is snapshotted on
  `Command.options` so history can answer "which model ran this turn?".
- A **ResultChunk** is one streamed fragment: `delta`, `tool`, `stdout`,
  `stderr`, `progress`, `final`, or `error`.

`delta` chunks carry incremental text and are the source of the typewriter
effect. The viewer concatenates them per-command in `(commandId, seq)` order.

## Module responsibilities

### `apps/server/src/modules/`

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
- `terminal/` — PTY sessions, addressed by (machine, cwd). `POST|GET
  /projects/:id/terminals` is the only route. The `Terminal` row carries
  `machineId` (the sidecar link's routing key — the keystroke hot path
  reads it straight off the row) plus `projectId`. Capability is
  `Project.supportsTerminal`; the runner opens the PTY by cwd. A
  pre-runner (< 0.3) sidecar has no runner to open one on, so the open is
  rejected early with a clear 400 (`isRunnerSidecar` gate) — but the whole
  fleet is ≥ 0.3, so that path is defensive only.
- `machine/` — owns the `Machine` table and the machine control plane.
  Consumes `lifecycle` (`machine-register`, `machine-heartbeat`, plus the
  fs/git/model RPC responses) and `agent:notify` (`fs-changed` /
  `git-changed`) in one XREADGROUP — same group name registered on both
  streams, shared handler switch. Batches are processed as units
  (`processBatch`): no-DB handlers (RPC responses, nudges) run first,
  heartbeats are coalesced newest-per-machine into grouped `updateMany`
  writes, and the whole batch is acked with one variadic XACK — see the
  "Lifecycle consumer throughput" gotcha before adding per-entry awaits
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
- `result-ingestor/` — single XREADGROUP across **all** runner result
  streams (refreshed every 5s): `machine:{id}:cli:{type}:result`, one per
  entry in each machine's `availableAdapters`. Persists each chunk and
  **immediately** forwards to WS room `session:{sessionId}` (no batching —
  the typewriter UX needs it).
  Also flips command/session status on `final`/`error` (success →
  session `idle` + `unread`, error → `failed` + `unread`; interim
  chunks → `active` + clears `unread`).
- `terminal/` — interactive PTY plumbing. Owns the `Terminal` row, exposes
  REST (`POST/GET /projects/:id/terminals`, `DELETE /terminals/:id`), a WS
  subgateway for `terminal:input` / `terminal:resize` / `terminal:close`,
  and a `TerminalLinkBridge` that routes inbound `SidecarLinkService`
  frames (output, closed) back to the browser WS and the DB. When the
  sidecar link drops, the bridge force-closes all of that sidecar's
  open terminals so the UI doesn't show zombies. Bytes are base64 over
  the wire to survive JSON. A small in-memory cache keyed by terminalId
  short-circuits Postgres ownership checks on every keystroke.
- `session/` transcript windowing — three read shapes, all returning
  `{commands, chunks, hasMore, hasMoreNewer}`-ish payloads:
  `?tailCommands=N` (the default open-a-session path, newest N turns),
  `?aroundCommand=<id>&beforeCount=&afterCount=` (`getWindowAround` — the
  deep-link path, a window CENTRED on one turn), and
  `/history?before=<id>` / `?after=<id>` (`getOlderHistory` /
  `getNewerHistory`, one page in one direction; passing both or neither is
  a 400 because `hasMore` would be ambiguous). `getWindowAround` is the
  only path that can return `hasMoreNewer: true` — see the transcript
  window invariant under Gotchas before consuming it. All the command
  queries order by `[createdAt, id]`, not `createdAt` alone: two turns can
  share a millisecond, and cursor pagination against a non-unique sort
  skips or repeats rows at the page boundary.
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
- `push/` — push for native clients: one platform-agnostic TRIGGER
  service over two transports selected by each device row's
  `platform`. `DeviceController` (`POST /me/devices` upsert-by-token —
  re-homing a token that moved accounts — and idempotent `DELETE
  /me/devices/:token`) validates the token per platform: `ios` is APNs
  hex, `android` the FCM alphabet (base64url plus a colon, generously
  bounded), because the DTO-level hex regex it used to have would have
  bounced every Android registration. `PushService` owns which sessions,
  the answer preview, the `outstandingBanners` set and the read-sync
  clear; `ApnsTransport` (env-gated on `APNS_*`, provider JWT ES256 via
  jsonwebtoken cached ~45 min, raw `node:http2` because APNs requires
  HTTP/2 and Node's fetch can't speak it) and `FcmTransport` (env-gated
  on `FCM_*`, HTTP v1 over global fetch, an OAuth2 access token minted
  from the service account with an RS256 assertion and cached until a
  minute before expiry) each deliver to their platform. Both optional and
  independent: neither configured = silent no-op, one configured = the
  other platform's rows are skipped, not errored. Fired from
  `result-ingestor` at the exact point a session
  flips to `idle`/`failed` + unread (the same trigger as the web's
  desktop notifications); payload carries the session title, a
  `sessionId` for the client deep link, and — for completed turns — a
  ~300-char preview of the assistant's answer (deliberate trade-off:
  answer text on the lock screen in exchange for actionable banners;
  iOS "Show Previews: When Unlocked" / Android's sensitive-notification
  setting is the user-side scope control;
  failures keep a fixed "Turn failed"). The preview uses the final
  chunk's content (claude-code's `result` carries the whole answer);
  codex finals are content-less, so `PushService.answerPreview`
  re-derives the answer via the deltaSplit boundary rule — one of the
  FOUR ports of deltaSplit (web `lib/deltaSplit.ts`, iOS
  `DeltaSplit.swift`, Android `DeltaSplit.kt`, server `answerPreview`);
  change one, change all. APNs 410/`BadDeviceToken`/`Unregistered` and
  FCM `UNREGISTERED` (404) feedback prune the `DeviceToken` row; FCM's
  `INVALID_ARGUMENT` prunes only when Google's message names the
  registration token, since the same code covers a malformed payload
  and a server bug must not wipe every device.
  **Every FCM message is a DATA message**, never a "notification"
  message: the system tray renders those itself when the app is
  backgrounded and only hands them to app code in the foreground, which
  would lose on-screen suppression, tag-replacement of an older banner,
  and the read-sync clear. The Android app renders `{type: turn,
  sessionId, title, body, failed}` itself (HIGH priority — it produces a
  visible notification, which is what FCM's high-priority budget is
  for) and cancels on `{type: clear, sessionId}` (NORMAL priority).
  `GET /me/push/config` (`PushConfigController`) serves the PUBLIC
  Firebase client identifiers (`FCM_APP_ID` / `FCM_API_KEY` /
  `FCM_SENDER_ID` + project id) so the app initialises Firebase at
  runtime — one APK for any server, the service-account secret never
  leaves the server; 404 when unset, which the app shows as "this server
  has no Android push".
  The phone banner is a **projection of the session's `unread` flag**:
  wherever `unread` flips false — `markSeen` (session opened on any
  client) or the ingestor's fresh-turn/cancel transitions —
  `clearSessionNotification` withdraws the banner via a silent push
  (APNs `content-available: 1` at priority 5; FCM a normal-priority data
  message) that wakes the app to delete its own delivered notification
  (neither platform has a server-side revoke). Gated by the in-memory
  `outstandingBanners` set, so the per-chunk caller costs a Set lookup
  and nothing is sent unless an alert actually went out.
  **Live turns ride the same split.** `LiveActivityToken` rows carry a
  `platform` and are keyed `(token, sessionId)` (migration
  `18_live_activity_platform`, sorted right after `17_` which created
  the table): an iOS row is a per-activity APNs token, an Android row
  is the device's FCM token bound to one session, so one phone tracks
  several turns under one token. `pushLiveActivity` sends the APNs
  `liveactivity` payload to iOS rows and a `{type: live, sessionId,
  event, state, toolCount, lastTool, title}` HIGH-priority data message
  to Android rows (NORMAL would be deferred through Doze — the exact
  window the card exists to cover; the 15 s throttle bounds the rate),
  with the session title read once per turn because a killed app holds
  no session list when a push lands. `DELETE /me/live-activities/:token`
  takes an optional `?sessionId=` so an Android device ending one turn
  keeps its other registrations; without it every row under the token
  goes (the iOS shape). Push feedback prunes by token across sessions.
- `sidecar-link/` — raw WebSocket server on path `/sidecar-link`
  attached to the same `http.Server` as NestJS (via `HttpAdapterHost`,
  `noServer` pattern). Owns one connection per sidecar, validates a
  shared-secret `SIDECAR_LINK_TOKEN`, and exposes `send(sidecarId,
  frame)` / `onFrame(...)` / `onDisconnect(...)` hooks to the terminal
  module. Pings every 15 s, idle-timeout after 45 s.
- `gateway/` — Socket.IO namespace `/stream`. Rooms: `user:{id}`,
  `session:{id}`, `terminal:{id}`, and the per-project
  `project:{machineId}:{workingDir}` (fs/git nudges).
  Authenticates the handshake using the same JWT used for REST. The
  gateway is the **only** thing that emits live data to clients.
- `infra/redis/` — wrapper that owns *three* connections: one shared `cmd`
  client, plus a dedicated one per blocking consumer loop (lifecycle+notify,
  result ingestor). ioredis requires the split — a parked `XREADGROUP`
  blocks every other call on that socket.
- `infra/prisma/` — Prisma client.

### `packages/sidecar/internal/`

- `cmd/sidecar/` — entrypoint and CLI. `main.go` dispatches to subcommands
  (`init`, `update`, `version`, `start`/`stop`/`restart`/`status`, plus the
  bare/`run` foreground daemon). `daemonize.go` re-execs the binary with a
  `__daemon` sentinel arg under `setsid` and dups stdout/stderr onto
  `$XDG_STATE_HOME/argus/sidecar.log` for `start`. `pidfile.go` resolves the
  pidfile + log path under `$XDG_STATE_HOME/argus/` and takes an exclusive
  `flock(2)` that is the *single source of truth* for "is a daemon running?"
  — both the foreground and the spawned child grab it at boot, so two
  sidecars can never share one cache (and therefore one `machineId`).
  `control.go` implements `stop` (SIGTERM → wait `--timeout` → SIGKILL),
  `status` (LSB exit codes: 0 running, 1 stale pidfile, 3 stopped), and
  `restart`. None of the control verbs touch Redis or the server — they
  operate purely on the local pidfile + process table, which keeps them
  fast and useful even when the network is down.
- `protocol/` — wire structs (mirror of shared-types).
- `machine/` — daemon, on-disk cache, and adapter discovery.
  - `cache.go` persists `~/.config/argus/sidecar.json` (machine id,
    bus URL, server link credentials, the project workdir allowlist) with
    an atomic write so the fs jail + watchers come up on restart *before*
    the server's `sync-projects` reconcile lands.
  - `discovery.go` walks the registered adapter set, runs `exec.LookPath`
    on each `DefaultBinary`, and probes `--version`. The result is
    reported in `MachineRegisterEvent.adapters` so the dashboard can
    filter the new-session adapter picker to what's actually installed.
  - `daemon.go` is the long-lived process: registers the machine,
    heartbeats, subscribes to `machine:{mid}:control` (`sync-projects` +
    fs/git/model RPC + sidecar-update), starts **one runner per installed
    CLI**, and holds the single sidecar↔server WebSocket on behalf of the
    whole host. It holds a *constant* number of Redis connections (control
    reader + one command reader per CLI type + publishes) regardless of
    how many sessions or projects exist — the property the runner refactor
    was built for.
  - `runner.go` owns one CLI type on this machine: it `XREADGROUP`s its
    `machine:{mid}:cli:{type}:cmd` stream, dispatches each turn to the
    adapter as an independent goroutine (`go handleCommand`, no per-session
    lock — sessions of the same type run truly in parallel), forwards
    chunks back on `machine:{mid}:cli:{type}:result`, and owns the `XACK`
    per command after the handler completes. There is no per-session or
    per-agent process.
  - `attachments.go` — `materializeAttachments` runs inside
    `handleCommand` **before** `adapter.Execute`: for each
    `cmd.Attachments` ref it HTTP-GETs `{serverURL}/attachments/{id}?
    t={token}` (serverURL threaded in from `cache.Server.URL`), writes
    the bytes under `<workingDir>/.argus/uploads/<id>-<name>` bounded by
    the ref's declared size, records the absolute `LocalPath`, and
    appends a uniform "attached files" path-listing preamble to the
    prompt. Fail-soft per file (a bad pull is logged and skipped, not
    fatal). `safeAttachmentFilename` jails the on-disk name (strips
    path separators / control chars; id-prefixed for collision safety)
    and caps it at 128 bytes on a rune boundary, so a multi-byte name
    stays valid UTF-8.
    Workdir-less sessions fall back to a temp dir.
- `quota/` — per-CLI plan-quota prober. Runs on a 5-minute tick inside
  the daemon, reads each tool's OAuth file
  (`~/.claude/.credentials.json`, `~/.codex/auth.json`) and calls the
  same internal endpoints the CLIs' own `/status` commands hit
  (`api.anthropic.com/api/oauth/usage` for claude-code,
  `chatgpt.com/backend-api/wham/usage` for codex). Both endpoints are
  undocumented and reverse-engineered; failures degrade per-row so the
  panel can still render the rest of the fleet. Latest snapshot is
  cached in memory and piggy-backed onto the next `machine-heartbeat`
  event — no extra Redis stream. ChatGPT mode flips the response's
  `percent_left` semantics to a uniform "utilization-used" before
  publishing so the wire stays the same shape across vendors.
  - `fs.go` / `fswatch.go` / `git.go` — workingDir browsing for the
    dashboard's right-pane file tree. `ListDirs` BFS-walks up to
    `maxDepth` levels (reusing a single `listDirWith` core + one
    shared `ignoreIndex`) and returns a `path → entries` map
    so depth-N prefetch lands in one round trip. Both jail to the
    request's workingDir, always strip `.git` AND `.argus/`, and
    respect gitignore. `fsWatcher` registers one fsnotify watch per
    non-ignored dir and coalesces events into 250 ms-debounced
    fs-changed emits (published on `agent:notify`, not `lifecycle` —
    one event per dirty dir per window still bursts on big builds). `git.go` reads `.git/HEAD` (and resolves the
    worktree-pointer file form) without shelling out to `git` or
    pulling in a Go git lib — its output is attached to every
    fs-list response so the dashboard's branch badge refreshes for
    free on every tree refetch.
- `bus/` — go-redis wrapper with `Publish`, `EnsureGroup`, `ReadMessage`, `Ack`.
- `adapter/` — `Adapter` interface and process-level **registry**. Each
  adapter file calls `Register(type, &Plugin{Factory, DefaultBinary})`
  from `init()` so discovery can find the binary by name on `PATH`.
  Built-in adapters that report `--version` implement the optional
  `Versioned` interface (see `util.ReadBinaryVersion`); the daemon
  prefers the auto-detected string over anything baked in.
  - **Model selection** rides `Command.Options` as flat keys
    (`model` / `effort` / `context` / `speed`, constants in
    `protocol`); each `Execute` passes only the settings its CLI knows:
    claude-code `--model x[1m] --effort l`, Codex app-server
    `turn/start.{model,effort,serviceTier}`, cursor-cli `--model <slug>`
    (the slug already encodes everything).
  - **Codex uses an app-server transport**, not one `codex exec` child per
    turn. `codex_app_server.go` owns the JSONL stdio connection for the
    turn, performs the initialize/initialized handshake, and correlates
    request ids. Each concurrent turn has an isolated app-server connection,
    so **the connection IS the turn** — notifications are delivered on the
    connection they arrive on and are never filtered by `turnId`. The
    notifications the adapter maps today do all carry one (`turn/completed`
    carries `turn.id` instead), so filtering was not losing events — but 54
    of app-server's 81 server notifications carry no `turnId` at all
    (`configWarning`, `guardianWarning`, `account/rateLimits/updated`,
    `thread/status/changed`, `process/*`), so anything surfaced later would
    vanish silently. Dropping that layer also removes the reason
    `deliverEvent` held a lock across a channel send: `request()` takes
    `s.mu` *before* it selects on its context, so a lock held across a
    blocking send made `Cancel` ignore its own deadline and, since the
    runner dispatches cancels inline on the run loop, stalled command
    delivery machine-wide. It closes cleanly BEFORE its terminal
    chunk is published because app-server otherwise retains a loaded thread's
    writer for a 30-minute unsubscribe grace period (blocking terminal
    `codex resume`). Fresh sessions call `thread/start`, persisted sessions
    call `thread/resume`, turns call `turn/start`, and cloning uses
    `thread/read` + `thread/fork` rather
    than copying rollout files. **Cancellation is graceful-then-forced**:
    `turn/interrupt` first, so app-server finalizes the interrupted turn on
    disk and a later resume sees a coherent thread — but the turn's event
    loop also selects on the command context, and `Cancel` closes the
    connection after a 3s grace period. Without that escalation an
    app-server that acks the interrupt and never emits `turn/completed`
    leaves the chunk stream open forever: the command is never acked and the
    session shows "running" indefinitely. The process is not bound to the
    command context, so nothing else would kill it. **app-server stderr is
    published as `stderr` chunks**, via an `argus/stderr` synthetic event on
    the same connection channel, so diagnostics printed while a turn
    otherwise proceeds (expiring auth, sandbox warnings) stay visible instead
    of surfacing only inside a crash message. Lines are ANSI-stripped
    (tracing output is colourised), the every-teardown
    `Failed to write to stdout: Broken pipe` line is filtered as noise, and
    output is capped at 100 lines per turn because each chunk is a Redis
    stream entry. The last 8 lines are still retained separately to decorate
    a process-failure error. **The sandbox is passed at startup too**
    (`-c sandbox_mode=…`), not only on `thread/start` and `turn/start`:
    app-server resolves its sandbox from config before any thread exists, so
    with the config default still in force a Linux host without `bwrap` on
    PATH logs a missing-bubblewrap ERROR (and a `configWarning`) during the
    handshake — which the stderr bridge above then republishes as a stderr
    chunk, on every turn, about a sandbox full-access turns never enter. The
    flag grants nothing extra; the per-thread and per-turn sandbox still
    decide each turn. The runner also invokes
    the optional `Closer` capability during shutdown. Because app-server's
    `tokenUsage.total` is cumulative for the whole thread, the adapter
    snapshots it before each turn and folds only the delta into the final
    chunk as `meta.usage`; `meta.lastUsage` retains the last API call for the
    context ring.
  - **Model catalogs** come from the optional `ModelLister` capability
    (`models_claude.go` static alias table, `models_codex.go` parses
    `codex debug models` JSON, `models_cursor.go` parses
    `cursor-agent models` lines and labels family/variant groups).
    Two paths: the daemon fires `PushModelCatalog` after every
    runner spawn (unsolicited push, empty `requestId`, 30 s exec
    budget, errors logged-not-published so a boot hiccup can't clobber
    the server's stored copy), and `HandleListModels` answers the
    on-demand `list-models` RPC with a 12 s deadline so a wedged CLI
    surfaces as a catalog error, not a server-side timeout. Both run
    under `cliSlots` (4) — a dedicated subprocess gate, deliberately
    NOT `fsSlots`, so tree walks and CLI probes can't queue behind
    each other.
- `sidecarlink/` — gorilla/websocket client that dials
  `ws://{server.url}/sidecar-link`, performs a `hello`/`hello-ack`
  handshake, and exposes `Publish(frame)` + `Inbound()`. Reconnects
  with exponential backoff (0.5 s → 30 s cap), pings every 15 s with a
  40 s pong timeout, serializes writes with a mutex. The inbound
  channel uses drop-oldest backpressure to keep the read loop from
  stalling pongs if a downstream consumer is slow. Dials through
  `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` via `Dialer.Proxy` — a bare
  `websocket.Dialer{}` connects directly (only gorilla's `DefaultDialer`
  sets it), which is how the link went unproxied. GOTCHA: gorilla's
  proxy dialer knows `http://` and `socks5://` proxy URLs only, so an
  `https://` or `socks5h://` proxy that net/http accepts for the
  updater/quota/attachment clients fails the link with `proxy: unknown
  scheme` — the dial error names the proxy (redacted) for exactly that
  reason, and masks the link `token` query param, which it used to log
  on every failed reconnect. Redis (go-redis) has no proxy support, so a
  proxied host still needs direct Redis. `service install` bakes only
  `PATH` into the unit, so a proxy must be added to it by hand.
- `terminal/` — PTY runner using `github.com/creack/pty`. Consumes
  control frames from the `Link` (a `sidecarlink.Client`) instead of a
  Redis stream, multiplexes per-terminal goroutines (read pump +
  wait-for-exit), and publishes output frames back over the same link
  with an **adaptive flush**: single keystrokes flush immediately
  (`idleGap` detection), active bursts get a 4 ms debounce, and 16 KB
  caps a single frame. Decoupled from any global config: takes a
  `Settings` struct (shells, max-sessions). `terminal:open` carries the
  explicit `cwd` (the project's workingDir); the runner opens the PTY
  there. `buildShellEnv` layers `TERM` / `COLORTERM` defaults over the
  daemon's own environment and injects nothing else.
- `updater/` — self-update: resolves the newest `argus-sidecar-v*`
  release, picks the matching `OS-arch` asset, verifies it against
  `SHASUMS256.txt`, and atomically `os.Rename`s over the running
  binary. **Two resolvers.** The default (`pickLatestReleaseFeed`)
  reads `github.com/<repo>/releases.atom` and builds asset URLs under
  `/releases/download/<tag>/`, neither of which counts against the
  REST API's 60-req/h-per-IP budget that a NAT'd fleet shares — that
  budget is exhaustible mid-rollout and fails with a 403 that reads
  like an auth error. `pickLatestReleaseAPI` (the original) is used
  when `GITHUB_TOKEN` is set — private repos, where the feed is not
  public and 5000 req/h makes the quota moot — and as the fallback
  when the feed can't answer. The feed carries no asset listing, so a
  feed-resolved `release` sets `assetBaseURL` and `findAsset`
  synthesizes URLs under it. The download→verify→chmod→atomic-install
  step is factored into `installFromRelease`, parameterized by asset
  base name + destination. After a successful swap, `Update` sweeps a
  leftover `argus-bg` binary next to the executable (a companion that
  sidecars up to 0.3.x shipped; best-effort, never fails the update).
  Drives `argus-sidecar update` (CLI) and remote `update-sidecar`
  commands from the dashboard (`machine/update.go`). On the remote
  path the daemon detects its
  restart mode (`self`, `supervisor`, `manual` — see the gotcha
  below) and either re-execs in place via `syscall.Exec`, exits 0
  for systemd/launchd, or stays put and asks the operator to
  restart manually.
- `cmd/sidecar/main.go` — subcommand dispatch (`init`, `service`,
  `update`, `version`, default = run daemon), flag
  parsing, signal handling, runner glue.
- `cmd/sidecar/service.go` — `service install|uninstall|status`:
  renders and enables a systemd unit (Linux) or launchd plist (macOS)
  so backgrounding the sidecar is one command instead of a doc
  copy-paste. Everything in the unit comes from live state — the
  symlink-resolved `os.Executable()`, the invoking account, and the
  ambient `PATH`. Rendering (`renderSystemdUnit` / `renderLaunchdPlist`)
  is pure and unit-tested on both shapes regardless of host GOOS;
  only the drivers (`enableService`, `disableService`) shell out.
  Scope defaults to per-user because the daemon spawns agent CLIs
  under the invoking user's credentials and `PATH`; `-system` is
  opt-in and requires root.
  Also home to `detectRestartPlan` / `performRestart`, which back the
  restart offer at the end of `argus-sidecar update` (the CLI
  counterpart to the remote path's `RestartMode` handling — the swap is
  an `os.Rename`, so a live process keeps the old inode until it is
  replaced). Detection order is load-bearing: a managed service wins
  over the pidfile, because under systemd the daemon holds the pidfile
  too, `SIGTERM` exits 0, `Restart=on-failure` does not respawn on a
  clean exit, and the follow-up `start` would spawn a detached process
  outside the unit — silently orphaning the service. The prompt only
  appears at a TTY (default yes); non-interactive callers get the
  command printed, and `--restart` / `--no-restart` skip the question.

### `apps/web/src/`

- `lib/api.ts` — typed REST client.
- `lib/ws.ts` — single Socket.IO connection with reconnect; broadcasts events
  to a small set of subscribed handlers.
- `lib/markdown.ts` — the shared remark/rehype plugin sets for every
  `ReactMarkdown` surface (StreamViewer answers, ActivityPill
  thought/thinking/compact-summary, FileViewer `.md` preview): GFM +
  `remark-math`/`rehype-katex` for LaTeX. Single-dollar inline math is
  deliberately ON (Claude emits `$\pi_\theta$`-style inline math), so
  prose like "$5 and $10" can false-positive as math — accepted trade.
  remark-math recognizes only `$…$`/`$$…$$`, so `normalizeMathDelimiters`
  (same module) folds **Codex's `\[…\]`/`\(…\)` into them pre-parse** —
  every call site passes its source through it. Codex is the only CLI
  that emits brackets (24 display + 13 inline spans across a 2232-answer
  survey), and left alone they don't just show as literal brackets:
  markdown pairs the `_` subscripts inside as emphasis and eats them. A
  span converts only if it's *paired* (so CommonMark's escaped `\[` is
  safe, and a half-streamed opener stays raw then snaps into math),
  non-blank, `$`-free, blank-line-free, and outside fences/code spans —
  the last one is load-bearing: a real transcript had
  `find . \( -name "*.h" \)` inside a ```bash fence. All five guards cost
  zero conversions on the survey corpus. Keep in step with ArgusKit's
  `Engine/MathDelimiters.swift`. rehype-katex replaces math nodes *before* the `components` map
  runs, so `MarkdownCodeBlock` (custom `<pre>`) never sees equations;
  invalid TeX renders as red source text instead of throwing. GOTCHA:
  the app's `katex` dep (source of that CSS) must stay on the same
  minor as the `katex` that `rehype-katex` itself resolves (v7 pins
  `^0.16`) — KaTeX's markup/CSS contract shifts between 0.x minors, and
  a mismatched pair (markup 0.16 + CSS 0.18) renders every
  sub/superscript vertically collapsed. KaTeX CSS
  rides `index.css` (`@import 'katex/dist/katex.min.css'`), and
  `.markdown .katex-display` gets sideways overflow-scroll like tables.
  While a turn streams, an unclosed `$$` shows raw until the closing
  delimiter arrives, then snaps into rendered math — self-correcting.
  iOS counterpart: ArgusKit `Engine/MathDelimiters.swift` runs the same
  bracket normalization at the top of `MathSegments.split`, then
  `Engine/MathSegments.swift` +
  `Views/MathRender.swift` render `$$` display math natively via
  SwiftMath, and `Engine/InlineMath.swift` + `Views/InlineMathRender.swift`
  render inline `$…$` in plain paragraphs AND flat list items as
  baseline-aligned SwiftMath images inside hand-assembled Text (final
  answer only; nested-list/heading/quote/table math stays raw;
  deviations from the web's delimiter semantics documented in
  MathSegments). SwiftMath
  1.7.3 parses a smaller subset than KaTeX — `Engine/MathCompat.swift`
  rewrites the gap the models actually hit (`\big[`, `\operatorname`,
  `\dots`, `\lVert`, and the under/over annotations `\underbrace`,
  `\overbrace`, `\underset`, `\overset` → `\atop` stacks). SwiftMath has
  no extensible horizontal brace, so `\atop` can only put a *rule* under
  the base — a stray-looking line. `MathCompat.displaySegments` therefore
  splits an equation at **top-level** braces and `MathBlock` re-assembles
  it with a brace drawn as a SwiftUI `Shape` (parametric, so the stroke
  keeps constant weight at any width) on a shared math-baseline guide.
  Only top-level braces split — one nested in `\frac` can't be sliced out
  without breaking both halves, so it keeps the rule; `\underset`/
  `\overset` keep `\atop` too, since a centered stack is already correct
  for them. A formula
  that still fails parse renders as raw source in a code block,
  deliberately visible rather than mangled. GOTCHA: the parse is
  all-or-nothing — ONE unsupported command dumps the whole equation
  into the fallback, even when everything else in it is renderable.
  That's why the shim pays off: both real-corpus failures
  (`\underbrace`, `\underset`) used nothing else outside the subset.
  When adding a rewrite, check the target against SwiftMath's actual
  tables (`MTMathAtomFactory` + `MTMathListBuilder` string literals)
  rather than assuming KaTeX parity — `\atop` is supported, `\array`
  and `\substack` are not.
- `lib/mermaid.ts` — lazy mermaid renderer for ```` ```mermaid ````
  fences, built in the same shape as `lib/shiki.ts`: a module singleton
  behind a dynamic `import()`, so the library stays out of the main
  bundle until a response actually contains a diagram. Verified: the
  entry chunk grows 1.92 kB raw / 0.65 kB gzip, and mermaid lands in its
  own lazily-imported chunks (`mermaid.core` ~147 kB gzip plus one per
  diagram type — a flowchart never pulls cytoscape). We render to an SVG
  string and inject it rather than routing through `HtmlPreview`: the
  iframe path would need mermaid off a CDN (breaking the air-gapped
  installs the Helm chart targets) or the whole library inlined into
  every `srcDoc`, re-parsed on each token while the answer streams.
  `securityLevel: 'strict'` is what makes injecting model-generated
  markup acceptable — mermaid DOMPurify-sanitizes its output and
  disables HTML labels and `click` bindings. **Never relax it to
  'loose'** for transcript content. GOTCHA: mermaid's config is a
  module-level global, not a per-render argument, so renders are
  serialized through one promise chain; two diagrams under different
  themes would otherwise race on it. GOTCHA: mermaid measures text to
  size nodes, so `fontFamily` has to match tailwind's `font-sans` or
  boxes come out visibly mis-fitted to their labels. iOS counterpart:
  `apps/ios/Argus/Sources/Views/MermaidRender.swift` + a vendored copy
  of the same mermaid release, version-pinned to this dependency by
  `MermaidLockstepTests` (see the `apps/ios/` section).
- `stores/` — Zustand slices: `authStore`, `machineStore`, `sessionStore`,
  `projectStore`, `uiStore` (no `agentStore` — it was deleted with the
  Agent entity). Sessions are stored by id with their full `chunks`
  buffer; the WS pushes new chunks via `appendChunk`, which guards
  duplicates by `id`.
- `components/StreamViewer.tsx` — the streaming display. Groups chunks by
  command, concatenates `delta`s, renders tool pills, stdout, errors, and a
  cursor while running. Final-answer markdown is rendered with the shared
  plugin sets from `lib/markdown.ts` (GFM + KaTeX math) and with
  `MarkdownCodeBlock` as the custom `<pre>` renderer. That component
  gives two fence languages a rendered view with a Source toggle,
  defaulting to rendered: ```` ```html ```` goes through the shared
  `HtmlPreview` component, and ```` ```mermaid ```` through
  `MermaidBlock` (see `lib/mermaid.ts`). Anything else is a plain
  `<pre>` with the copy button. NOTE: `sourceText` is extracted for
  *every* renderable language, not just HTML — the copy button falls
  back to it whenever the rendered view has unmounted the `<pre>`, so
  adding a third language means widening that memo too.
  `FileViewer`'s `.md` preview uses the same renderer with
  `htmlPreview={false}`, so mermaid diagrams in a previewed file render but
  ```` ```html ```` fences stay source (see the sandbox postures below).
  Both native file previews do the same through their `AnswerView` with
  `htmlPreview` off: iOS `FilePreviewSheet` (a Preview/Source toggle for
  `.md`, like `.html`) and Android `MarkdownFileView`.
  `MermaidBlock` is built around the fact that a fence streams in token
  by token: renders are debounced (~200 ms), a failed parse keeps the
  last good diagram rather than clearing it, and before anything parses
  it renders the ordinary `<pre>` instead. So a streaming block reads as
  source and snaps into a diagram when it completes, and a malformed one
  just stays source — there is deliberately no error state, matching how
  invalid TeX renders as visible source instead of throwing. GOTCHA:
  React's `useId()` emits ids like `:r3:` and mermaid feeds the id
  straight to `querySelector`, where the leading `:` parses as a
  pseudo-class and throws — `MermaidBlock` strips them.
  `HtmlPreview` has two sandbox postures keyed off its
  `autoHeight` prop. `FileViewer` (`.html` files) uses the strict
  `sandbox=""`: opaque origin, no scripts, sized by its container —
  remote-tree file content stays fully inert. That is also why an
  ```` ```html ```` fence inside a previewed `.md` file is NOT given the
  chat's scripted preview: a README from a cloned third-party repo is no
  more trusted than a `.html` file. The chat code-block path
  passes `autoHeight` and uses `sandbox="allow-scripts"`, so model-
  generated pages can run JS (Chart.js and other CDN-loaded libraries
  work). It deliberately does NOT add `allow-same-origin`: the frame is
  a unique opaque origin, so its scripts can't reach the dashboard's
  window, cookies, `localStorage`, or APIs. `allow-scripts` +
  `allow-same-origin` from our own origin is the one combination that
  escapes the sandbox into the user's session — we never grant it.
  Because an opaque origin blocks the parent from reading
  `contentDocument`, auto-height is no longer measured from outside:
  an injected bootstrap script postMessages its own `scrollHeight` and
  the parent (validating `event.source` identity — `event.origin` is
  `"null"`) grows the frame. Color-scheme injection follows the
  dashboard theme in both modes. Gotchas: (1) chat-path scripts can
  still reach the network — that's how CDN libs load, but it also means
  they could beacon out; accepted because the opaque frame holds no
  session or privileged data, and a no-network CSP is intentionally not
  injected since it would block those same libs. (2) While a final
  answer streams, `srcDoc` changes per token and the iframe reloads, so
  the bootstrap and any chart code re-run on each partial — noisy but
  isolated and harmless; it settles when the block completes.
  `components/MarkdownImage.tsx` is the custom `img` renderer for the
  same answer markdown — `![alt](path)` for a path inside the agent's
  workingDir fetches the real bytes over fs-read and renders them as a
  `data:` URL; anything else renders as inert alt text. See the
  "local images in answer markdown" gotcha for why.
- `components/TodoWindow.tsx` — per-turn task tracker rendered inside the
  sticky band right under `<ActivityPill>`. Sources its rows from the
  *latest* `TodoWrite`-style tool chunk in the command's chunks
  (`meta.tool ∈ {todowrite, todo, task, updatetodos}`, `meta.input.todos`);
  each call replaces the full list, no merging. Open by default,
  user-collapsible via the chevron — there is intentionally no auto-collapse
  when all todos complete (we want the finished plan to stay visible next
  to the assistant's answer). Returns null for codex sessions / any turn
  without a TodoWrite chunk. Shape parsing is deliberately defensive —
  cursor-agent ships todos with `TODO_STATUS_*` enum values and a
  `updateTodosToolCall` key; the sidecar mapper normalises both into
  Claude Code's lowercase form, and the component falls back to the same
  normalisation on the off chance an older sidecar is in front. Claude
  Code ≥ 2.1.x replaced `TodoWrite` with incremental `TaskCreate`/
  `TaskUpdate`/`TaskList` tools; the sidecar reconstructs the list and
  emits synthesized `TodoWrite` snapshot chunks, so this component needs
  no awareness of them (see the "Task tools" gotcha). See the AGENTS.md
  note on stream-json drift.
- `components/Sidebar.tsx` — flat project → session tree. Top level
  groups sessions by their pinned `(machineId, workingDir)` project —
  same path on different machines lives on different physical
  filesystems, so they get separate rows. Each project row shows a
  folder icon + label + small machine glyph; sessions with no
  `workingDir` fall into a per-machine `no project` bucket. **A project
  expands directly into its sessions** — there is no agent layer in the
  tree at all. Each `SessionRow` leads with the CLI type icon
  (`AgentTypeIcon` driven by `session.cliType`), so the user can tell a
  claude session from a codex one. The bottom `MachineList` section
  collapses behind an arrow **centred on** its `machines` header —
  deliberately NOT `ProjectRow`'s leading left chevron, since this
  section is bottom-pinned furniture rather than a tree node: the arrow
  points DOWN to push it away and UP to bring it back. It is one
  `ChevronDown` rotated 180°, not two icons, because a 180° flip of
  chevron-down is pixel-identical to chevron-up and keeps the direction
  change animated. True centring on the ROW (not on the space the label
  leaves) needs the toggle to be `absolute inset-0` under the label, which
  also makes the whole header one hit target — hence
  `pointer-events-none` on the label spans, so their clicks fall through,
  and `relative` on the kebab so it paints above and keeps its own.
  The arrow is hover-only like the kebab, so the resting header is just
  the label — but the fade sits on the ICON, never the button, so the
  row stays clickable before the arrow appears and the hit target never
  moves. It needs the bare `transition` utility rather than
  `transition-transform`, since the rotate and the fade both have to
  animate and the two dedicated utilities would fight over
  `transition-property`.
  State is `uiStore.machinesOpen` (a dedicated
  persisted flag, deliberately NOT a key in `uiStore.expanded` — that map
  is project-rows only) and it defaults open. The machine count is what
  stays visible while collapsed: the kebab is a
  SIBLING of the toggle button, since nesting it inside would be invalid
  markup and its click would have to stop propagation to avoid also
  collapsing the section. Collapsing clears `openFor` so a
  `CreateProjectPopover` whose anchor row just unmounted can't pop back up
  when the section is re-expanded. **Creation hierarchy** mirrors the
  tree: the bottom `MachineList`'s hover `+` opens `CreateProjectPopover`
  (name + workingDir + terminal default — no adapter), which writes a
  placeholder into `useProjectStore`; the project row's hover `+` opens
  `CreateAgentPopover` (historical name — it only creates sessions now),
  which collects adapter + session name and POSTs the project-first
  `CreateSessionRequest` (`machineId` + `workingDir` + `cliType`). The
  server pins the session to a `Project` row (`projectId` + `cliType`)
  and returns it; the workingDir can never change afterwards (claude-code
  and cursor keep resume state on disk keyed by the cwd). Projects are
  derived by `groupProjects()` over the session list + the hydrated
  `Project` rows (`useProjectStore`), keyed by the
  `(machineId, workingDir)` pair — placeholders let an empty project
  render before its first session. Placeholders are server-backed (POST
  /projects, archive/rename endpoints; `argus.projects` localStorage is a
  paint-instantly cache hydrated from GET /projects, with a one-shot boot
  migration — `migrateLocalProjects.ts`). Archiving a project from its
  hover action cascades client-side: every non-archived session under it
  is archived via REST (skipping items already archived individually),
  then the placeholder's `archivedAt` is set together with a snapshot of
  the session IDs the cascade flipped (`archivedSessionIds`;
  `archivedAgentIds` is retained in the wire snapshot as `[]`). Restore
  consults the snapshot and only un-archives those IDs — so a session the
  user archived individually BEFORE the project archive stays archived
  after restore. `Promise.allSettled` on the archive path so per-item
  failures don't poison the snapshot; restore uses per-item `.catch` so a
  since-destroyed row 404s without blocking the rest. Legacy placeholders
  archived before the snapshot existed fall back to a broad restore.
  The global `uiStore.showArchivedProjects` toggle reveals archived
  placeholders; per-project show-archived state is a separate map,
  `uiStore.showArchived` keyed by the project-group key. Expansion state
  lives in `uiStore.expanded` keyed by `proj:<machineId>::<workingDir>`
  (default open). The synthetic `no project` bucket hides the project-row
  `+` since it has no path to anchor a session against. Each project
  row's folder icon is itself a
  picker (`ProjectIcon`/`ProjectIconGlyph`) — clicking opens a
  6×5 letter grid plus a `reset to folder` action; the picked
  A-Z glyph persists to the server's `Project` row (PATCH
  /projects/icon via the `project/` module, workspace-shared like
  `Machine.iconKey`) and renders in place of the default Folder
  in both the main sidebar and the rail. The dashboard hydrates
  `useProjectStore.serverIcons` from `GET /projects` at boot
  (and on WS reconnect), keeps it warm via `project:upsert`
  events, and persists it with the store so glyphs render
  instantly on reload; the picker updates the map optimistically
  and rolls back on API failure. `LocalProject.iconKey` is the
  deprecated pre-sync location — `migrateLocalProjectIconsToServer`
  (one-shot, mirrors `migrateMachineIcons.ts`) pushes leftovers up
  on boot once machines + server icons have hydrated, then strips
  the local copies so a stale letter can't shadow a reset made
  from another browser. No auto-default from the project name —
  picking is what binds the letter to the project in the user's
  memory. Rename is the pencil action in the project row's hover
  stack and commits via `useProjectStore.add()` on the existing
  key (creates a placeholder for purely agent-derived rows).
- `lib/projects.ts` — shared `groupProjects()` derivation +
  `ProjectGroup` type consumed by both `Sidebar` and `SidebarRail`, plus
  `resolveProjectRef(session, projects)` which turns a session's
  `projectId` into the `(machineId, workingDir)` pair. Pure functions;
  callers pre-filter for whatever archived-visibility posture they want.
  `groupProjects()` takes the `machineStore.machines` map and sorts the
  rows via `sortProjectGroups()` — a verbatim port of the iOS client's
  `projectGroups(fleet:)` order: online machines first, then machine name
  (case-insensitive), then the per-machine `no project` bucket sinks,
  then project label (case-insensitive), then group key as tiebreaker.
  (The agent→runner refactor had flattened the tree to raw `projectStore`
  arrival order, dropping the machine/project grouping; iOS kept it, so it
  was ported back here.) `localOrder` now only selects *which* rows appear
  (and their archived-visibility filter); the machine→project sort owns
  display order. Sessions within a project stay newest-first — that sort
  lives in the callers, not here.
- `stores/sessionStore.ts` window model — `SessionEntry` carries both
  edges (`hasMore`/`loadingOlder`, `hasMoreNewer`/`loadingNewer`) plus
  `focusCommandId`, the deep-link target that drives the viewer's
  scroll-to + landing flash (`animate-turn-flash`: two soft pulses that
  end transparent, so nothing has to clear the highlight afterwards; the
  flash colour is `--flash-ring`, white in dark mode and mid-grey in
  light, since light-mode `--surface-0` is 97.3% and a white flash on
  near-white is invisible). `loadSessionAround(id, commandId)` always refetches:
  the caller is asking to be moved somewhere specific, so a cached tail
  window is never a valid answer. Read the transcript window invariant
  under Gotchas before touching `appendChunk`, `upsertCommand` or
  `backfill` — all three are gated on it.
- `components/CommandPalette.tsx` — ONE overlay with two modes, mounted
  once in `Dashboard` so both hotkeys work from any pane (it renders null
  until opened; only the listeners stay live):
  - **⌘P `session`** — switch by NAME. Ranked entirely client-side over
    the session list the app already hydrates at boot, so it is instant
    and needs no API at all. An EMPTY query is the important case, not a
    degenerate one: it lists recent live sessions, making a switch two
    keystrokes (⌘P, Enter). Archived never appear there — with ~93% of
    sessions archived they would bury the handful in play — but they are
    reachable by typing, ranked strictly below every live match.
  - **⌘K `content`** — search what was SAID. Server-side full text,
    archived included (a different default on purpose: ⌘K is for
    excavating history, ⌘P for navigating the present). Debounced 200 ms
    with an `AbortController`, without which a slow early request can
    resolve after a fast later one and overwrite good results.
  `Tab` switches mode and KEEPS the query — the whole point is re-running
  the same words against the other index. One component rather than two
  overlays because the alternative is two of them negotiating which is
  visible when you press the other's hotkey; here that press is a mode
  change. Portals to `document.body` with Escape + body-scroll-lock,
  cloning `ImageLightbox`'s pattern so it escapes the transcript's
  scroll/clip containers.
  ⌘P navigates WITHOUT `?turn=` (plain navigation → tail window: "switch
  to this session" means show me the present); ⌘K navigates WITH it.
- `lib/sessionMatch.ts` — pure ranking for ⌘P. Two-tier `fuzzyScore`
  (contiguous substring, bonused at a prefix/word boundary; else a
  subsequence walk rewarding runs) capped so a subsequence can never
  outrank a substring. Scored across title / project / machine / cliType
  with descending weights, because titles are auto-derived from the first
  60 chars of the opening prompt and are often truncated near-duplicates.
  Recency is ADDITIVE (~10-day half-life), not a tiebreak: a loose match
  on a session touched this morning genuinely is the better answer than a
  tight match from March.
- `lib/useGlobalHotkey.ts` — the one home for app-level shortcuts, so the
  guards are written once. Capture phase + `preventDefault` (the terminal
  would forward the key to the PTY; browsers claim Ctrl+K for Firefox's
  search bar, ⌘P for Print, ⌘D for add-bookmark). Shifted/alted variants
  pass through so ⌘⇧P stays bindable. **Readline exception:** Ctrl+K is
  kill-line, Ctrl+P is previous-command and Ctrl+D is EOF, so when focus is
  inside `.xterm` the CTRL
  form defers to the shell — ⌘ is never forwarded to a PTY, so the Cmd
  binding still works everywhere including in the terminal. Before this
  hook existed, ⌘K's raw listener swallowed Ctrl+K unconditionally and
  broke kill-line in the terminal pane for Ctrl-modifier users.
  **The binding registry is `lib/hotkeys.ts`**, and the hook takes a
  `HotkeyBinding` from it rather than a bare key string — a raw-string call
  site would be a binding the shortcuts overlay could never render, so the
  type makes that unrepresentable. The same table is what the overlay reads
  and what a dev-only module-load check scans for two bindings claiming one
  key (a silent failure otherwise: both handlers fire, in mount order).
  `LOCAL_KEYS` in the same file documents the context-local keys the hook
  does NOT own (composer Enter/Escape, palette arrows/Tab, and the terminal
  Ctrl keys that deliberately reach the shell) — deliberately separate,
  since putting them in `HOTKEYS` would imply something registers them.
  Current bindings:
  `⌘P` / `⌘K` open the palette's two modes (`CommandPalette.tsx`, mounted
  once in `Dashboard` so they fire from any pane); `⌘D` toggles archive on
  the open session and `⌘.` cancels its running turn (both
  `SessionPanel.tsx`). **`⌘.` is the only cancel binding.** The composer's
  `Escape` used to cancel as well, and now blurs instead: ⌘. fires with the
  textarea focused (the hook has no is-the-user-typing guard, by design),
  so keeping both meant the one moment you most want to step out of the
  input — a turn is running and you want to read it — was the moment
  Escape killed the turn. A reflex key whose meaning depends on whether
  something is running is how accidental cancels happen. The blur also
  restores `document.activeElement` to `<body>`, which is precisely what
  `useTypeToFocus` requires, so esc-out / type-back-in is a closed loop
  rather than two one-way doors. `⌘B` toggles
  the sidebar (`Dashboard.tsx`, since the sidebar outlives every pane).
  The readline deferral is load-bearing for more than readline: `Ctrl+B`
  is **tmux's default prefix**, so a user running tmux in the PTY would
  lose every tmux command to the sidebar toggle without it. `⌘/` opens
  `ShortcutsHelp.tsx`, which RENDERS the registry rather than restating it
  — so a binding cannot ship undocumented, which is the point of forcing
  the hook to take a `HotkeyBinding`. The keyboard glyph in `UserRow.tsx`
  is the only affordance in the app that does not require already knowing a
  binding, and it exists to break that circle — so keep it **always
  visible** and don't let another control crowd it (sign-out used to sit
  beside it and was moved to `/user` partly for that reason). It sits
  only in the expanded sidebar, not `SidebarRail`: the bootstrap problem is
  a new-user problem, and the sidebar defaults open. Note that the help
  overlay is a third
  consumer of `paletteStore.mode` (`'session' | 'content' | 'help'`): it
  has no open-state of its own, so ⌘/ while the palette is open is a
  switch, not two overlays stacking. `CommandPalette`'s `open` is therefore
  `mode === 'session' || mode === 'content'`, NOT `mode !== null` — if you
  add a fourth overlay to this field, that check is what you have to
  revisit. Scope follows the mount point —
  a binding registered in `SessionPanel` is inert on `/machines/:id` and
  `/user` because the panel isn't mounted there, which is cheaper than
  a route check inside the handler. A binding that must work everywhere
  belongs in `Dashboard`. Every *other* keydown listener in the web app is
  component-scoped (popover Escape, composer Enter, `ui/Select`); this hook
  is the only global one, so a new app-level shortcut is a one-liner.
  The iOS client mirrors this table in `apps/ios/Argus/Sources/Hotkeys.swift`
  (see the keyboard entries under `apps/ios/` for how the mechanisms
  differ) — add a chord to both tables or to neither.
- `lib/useTypeToFocus.ts` — bare-key "start typing anywhere and it lands in
  the composer" (`SessionPanel`). Deliberately a SEPARATE hook, not a
  `useGlobalHotkey` option: that hook is simple precisely because a
  Cmd/Ctrl combo can't fire mid-sentence, and a bare key gives that up.
  Opposite posture too — bubble phase, never `preventDefault`, because it
  must LOSE to anything that wants the key and the keystroke has to
  survive to reach the newly-focused textarea. **It never inserts the
  character**: it focuses on `keydown` and lets the same keystroke land by
  itself, since inserting `e.key` by hand breaks IME composition and dead
  keys (the composer already guards `isComposing` on Enter for that
  reason). Two guards carry the whole design and both were found by asking
  "how does this misfire?":
  1. **Space is excluded.** It's a printable single character, so the
     obvious `e.key.length === 1` test lets it through — and Space both
     pages the transcript while reading and activates whatever control has
     focus. Letting it through breaks scrolling AND silently swallows
     button activation. Nobody opens a message with a space.
  2. **Only fires when `document.activeElement` is body.** Stronger and
     less brittle than a blocklist of element types: if the user clicked or
     tabbed onto any control they're driving it, so stay out of the way.
     This is what keeps Space-to-activate and `ui/Select` typeahead working
     for keyboard-only users, and `.xterm` plus every input fall out of it
     for free since all of them take focus. It matters more here than in a
     pure chat app — a session view also holds a file tree, file tabs, a
     terminal and the diff/git panes, so focus sits on a control far more
     often than in a UI where the transcript is the only surface.
  Typing deliberately does NOT pull you out of a file tab (which unmounts
  the composer): a stray keystroke would cost the reader their scroll
  position in that file, a worse misfire than the feature is worth.
  `Escape` is the explicit way out, and because the composer only mounts on
  the render AFTER `activeFile` clears, that path sets a pending flag and
  focuses in a follow-up effect — focusing inline finds a null ref.
- `stores/paletteStore.ts` — `mode: 'session' | 'content' | null`, where
  null is closed; collapsing open-ness and mode into one field is what
  makes each hotkey a toggle and the other hotkey a mode switch.
  Deliberately NOT in `uiStore`: that store is `persist`ed with no
  `partialize`, and an open palette restored on reload is a bug, not a
  preference.
  Session metadata (title, project, machine, cliType) is resolved from
  the stores the app already holds — the full session list is hydrated
  at boot — so the search response carries only ids and snippets.
  Selecting a hit navigates to `/sessions/:id?turn=<commandId>`; the turn
  lives in the URL rather than transient state so a reload or a shared
  link lands in the same place. `SessionPanel` reads `?turn=` and routes
  the load to `loadSessionAround`, falling back to the tail window if the
  anchor 404s (a deleted turn is a positioning hint, not an error worth a
  full-panel failure state).
- `components/SidebarRail.tsx` — collapsed-mode rail (48px wide).
  Renders one tile per project using the same `groupProjects()`
  derivation as the main sidebar, with `ProjectIconGlyph` for the
  glyph. Click jumps to the project's most-recent non-archived
  session; hovering a tile for ~500ms opens a session flyout (portaled
  to `<body>` to escape the rail's `overflow-y-auto`, same trick as
  `CreateAgentPopover`) listing the project's non-archived sessions so
  any session is one click away without re-expanding the sidebar. A
  200ms close grace lets the pointer cross the tile→panel gap; the
  flyout header replaces the tile's old native `title` tooltip (they'd
  race each other on hover). Archived projects and the synthetic
  `no project` bucket are hidden — the rail is for active-state
  navigation, not history. Machine strip at the bottom, then an account
  avatar linking to `/user` — the rail had no account link at all, so when
  sign-out moved off the sidebar the footer became the way to the page
  that owns it rather than being deleted outright.
- `components/ContextPane.tsx` — right-pane companion to a session. Header
  shows the session's cliType + working dir + model + machine status. A
  collapsible `Details` block surfaces session + machine metadata
  (machine, status, working dir, session title, external id, updated,
  model). The bottom region is tabbed: **Commits** (`GitLogPanel`),
  **Files** (`FileTree`), **Terminal** (`<TerminalPane>`), and — only when
  the Notes extension is on (`uiStore.notesExtensionEnabled`) and the
  session has a `workingDir` — **Note** (`<NotePane>`), plus one more
  extension tab gated the same way: **Diff** (`<DiffPane>`,
  `diffExtensionEnabled`). ContextPane receives the session's `commands`
  (not just `chunks`) so the Diff tab can scope its file diffs to the last
  turn. Commits/Files render only when a `ProjectRef` resolves
  (lib/projects.ts — session.projectId → the (machineId, workingDir)
  pair): they fetch via the `/projects/:id/*` routes and join the project
  WS room; file tabs are scoped by projectId (`fileTabsStore.scope`), and
  the queue drainer's reachability check is machine-level, resolved
  through the same ProjectRef.
- **Open file tabs auto-refresh when a CLI edits the file** — see the
  "Live file tabs" gotcha for the mechanism and why the traffic is
  bounded. `lib/useFileTabAutoRefresh.ts` is mounted from `SessionPanel`
  (NOT `FileViewer`, which exists only for the focused tab).
- `components/MachinePanel.tsx` — `/machines/:id` route. Header with
  machine glyph + name + status dot + sidecar-update button. Below the
  header: Host KV + a `Supports` footer of installed adapters (from
  `availableAdapters`), then the machine's **projects** (grouped by
  workingDir — the same unit sessions pin to). Soft-delete lives in the
  header overflow.
- `pages/UserPanel.tsx` — `/user` route, settings-page layout. Sticky
  account band at the top (email + role, plus the red `SignOutAction` —
  the account's counterpart to the machine panel's delete, in the same
  header slot and the same `variant="danger"`, but deliberately with NO
  confirm since a re-login is the entire cost of a misclick); below it a
  left section nav
  (Stats / Preferences) and a scroll column with Activity (a `Grid` /
  `Curve` segmented toggle over one `/me/activity` payload — `Grid` is
  the GitHub-style `ActivityHeatmap`, `Curve` is `ActivityLineChart`, a
  by-day commands line; pure client-side view swap, defaults to Grid),
  Usage (token ledger with a rolling 7-day / 30-day / all-time
  segmented toggle — one `/me/usage` payload carries all three, the
  toggle is pure client-side slicing, defaults to 30 days), Quota
  (per-CLI plan windows pulled
  from each sidecar's heartbeat — see `packages/sidecar/internal/quota`
  and the `/me/quota` endpoint), Preferences (notifications, user
  rules editor), and Extensions (opt-in features: **Notes**, **Progress**,
  **Diff**). Each on/off flag is an account-level preference persisted
  server-side via `GET`/`PUT /me/extensions` (a JSON map on `User`, so
  new extensions need no migration — `coerceExtensions` defaults unknown
  keys to `false`); the matching `uiStore.*ExtensionEnabled` flag is a
  localStorage cache for synchronous, flash-free reads, reconciled
  against the server on bootstrap (`App.tsx`). Each toggle PUTs the full
  flag set (no server-side merge), so all toggles forward every flag.
  Capped at `max-w-6xl`.
- `components/TerminalPane.tsx` — xterm.js bound to one project (machine +
  cwd). Owns the WebSocket plumbing, a debounced ResizeObserver for fit,
  base64 encoding on input, and a duplicate-seq guard on output. Renders
  inside the **Terminal** tab of `ContextPane` so we don't pay the xterm
  cost until the user clicks the tab.
- `components/NotePane.tsx` — free-form per-project scratchpad in the
  **Note** tab of `ContextPane`. The note is keyed by the
  `(userId, machineId, workingDir)` triple in the
  `ProjectNote` table and reached via `GET`/`PUT /me/project-notes`
  (machineId + workingDir as query params). Two sessions in the same
  working dir edit the same note. Debounced autosave (~700 ms) rather
  than a Save button; byte-capped at `PROJECT_NOTES_MAX_BYTES`. Both the
  extension on/off flag and the note *content* are server-persisted per
  user (see `/me/extensions` and `/me/project-notes`), so they survive
  browser switches. Unlike `User.rules`, notes are personal scratch and
  are never fanned out to sidecars.
- `components/DiffPane.tsx` — the **Diff** tab. Pure client-side
  aggregation: it scans the loaded `chunks` for the session's most recent
  Execute command and collects every result chunk with `meta.isDiff`,
  grouping by `meta.filePath` with summed `+/-` counts and the file path
  shown relative to `workingDir`. No new capture — it reuses the unified
  diffs the sidecar already emits per edit (see **File-edit diffs**) and
  the shared `components/ui/DiffBlock.tsx` renderer. Re-derives reactively,
  so diffs stream in live while a turn is still editing. Each file's
  header row is a collapse toggle (chevron), and its diff body is wrapped
  in a `max-h-80` `overflow-y-auto` box so one huge patch can't push the
  other files off-screen — the wrapper owns the cap + visible scrollbar,
  the inner `DiffBlock`s stay uncapped (`maxHeightClass=""`). Collapse
  state is local component state keyed by the file's stable absolute path
  (`collapsed[rawPath]`), so it survives the live re-derivation; files
  default to expanded. State resets when the Diff tab unmounts.
- `components/Composer.tsx` + `components/PromptQueue.tsx` +
  `stores/queueStore.ts` + `lib/queueDrainer.ts` — the **prompt queue**.
  While a turn is running the Composer's submit no longer no-ops: it parks
  the prompt (text + already-uploaded attachment ids/name/mime, *not* the
  object-URL thumbnail — those don't survive a reload) into a per-session
  FIFO in `queueStore` (persisted under `argus.queue`), rendered as the
  small editable/removable list `PromptQueue` shows directly above the
  input. **Draining is app-wide**, not per-panel: `useQueueDrainer()` is
  mounted once in `App.tsx` and sends queued follow-ups for ANY session as
  it frees up, regardless of which session (if any) is open. A manual
  submit while a backlog is still draining also queues (joins the back)
  rather than jumping the FIFO.
  - **Pacing clock = `session.status`, not the machine heartbeat.** Machine
    online is heartbeat-reported every 5s (too laggy for turn-to-turn
    pacing); `session.status` ('active' while streaming → 'idle'/'failed'
    when done) is event-driven AND broadcast to the whole `user:{id}` room,
    so `sessionStore.sessions[id].status` stays fresh for every session,
    open or not. The drainer subscribes to the queue/session/machine stores
    (debounced ~120ms to coalesce chunk-append bursts) and re-evaluates.
  - **Serialization is per SESSION.** Each turn spawns its own short-lived
    CLI process (`claude --resume <session-external-id>`) and the runner
    dispatches them as independent goroutines with no per-CLI lock
    (`runner.go` `go handleCommand`, no `cliSlots` gate on `Execute`) — so
    sessions of the same type on one machine run truly in parallel. The
    drainer therefore gates a session only on its OWN state: skip while
    `session.status === 'active'`, or while an `inFlight` guard is set (it
    bridges the dispatch→first-chunk window where the new turn isn't
    `active` yet; clears once it goes active or after a 30s timeout). The
    one invariant it protects: never two turns for the SAME session at once
    (they'd both resume the same id off the pre-turn transcript and corrupt
    it). Reachability is machine-level: skip when the session's machine is
    `offline`.
  - On a loaded (open) session the drainer also optimistically
    `upsertCommand`s the returned row for instant feedback. A failed
    `sendCommand` restores the head (`enqueueFront`) and stalls it with a
    60s cooldown so a hard error can't hot-loop while transient ones still
    self-heal. Known gap: cross-tab isn't coordinated (each tab's persisted
    queue is independent), so the same session queued in two tabs could
    double-send.

### `apps/ios/` (native client — WIP)

- `ArgusKit/` — SwiftPM package holding everything except UI: Codable
  DTO mirrors of shared-types, `ArgusClient` (REST), `StreamClient`
  (Socket.IO `/stream` → `AsyncStream`), and a pure transcript engine
  (`TranscriptState` + ports of `deltaSplit` / `parseUsage` /
  `contextWindow`). The SwiftUI app target arrives in Phase 1
  (XcodeGen-generated, never committed). See `apps/ios/README.md`.
- **No codegen, by decision.** An earlier OpenAPI-pipeline attempt
  (`feat/ios-native-client`, deprecated) fought swift-openapi-generator
  constantly. Instead the Swift models are hand-written and
  decode-tolerant (unknown fields ignored, open enums fall back to
  `.unknown`), and contract confidence comes from
  `scripts/capture-client-fixtures.sh`: it captures sanitized live-server
  responses into `packages/shared-types/fixtures/` — shared with the
  Android client's `:core` tests — which CI decodes on both platforms.
- **Runner-refactor posture** (docs/plan-agent-to-runners.md, complete):
  the Agent entity is retired, so there is no `agentId`, `AgentDTO`, or
  fleet-agents store on the client. Sessions carry their own
  `projectId`/`cliType`; `FleetStore.projectRef` resolves the
  `(machineId, workingDir)` pair; session creation is project-first;
  fs/git/note/progress/terminal panes are all project-addressed; the model
  picker is keyed (machineId, cliType); and queue reachability is
  machine-level. `ToleranceTests` still pins that a stray `agentId` from an
  older server decodes as an ignored extra field (never a decode failure) —
  keep that tolerance; never add strict decoding.
- **Swift is CI-compiled.** The dev box is Linux (no toolchain), so
  `.github/workflows/ios.yml` — `swift build`+`swift test` for ArgusKit
  and an `xcodebuild` Simulator build for the app — IS the compiler for
  Swift changes. It runs on push to main/dev/`feat/ios-*`, on PRs, and
  via `workflow_dispatch` for refactor branches.
  **If you change a shared-types DTO, update the Swift mirror and
  re-capture the fixtures in the same PR.**
- **iOS CI can break with no iOS commit.** Every SPM dependency in
  `apps/ios/Argus/project.yml` uses a floating `from:` range, and
  XcodeGen regenerates the `.xcodeproj` each run — so no `Package.resolved`
  survives and CI re-resolves to the newest in-range version *every
  time*. On 2026-08-27 SwiftTerm drifted 1.15.0 → 1.20.0, which attached
  a build-tool plugin (`SwiftTermBuildInfoPlugin`) to the library target;
  Xcode gates plugins behind an interactive trust prompt, so the
  headless build died at *plugin validation* — exit 65, before compiling
  anything. Hence `-skipPackagePluginValidation` on the xcodebuild step,
  which is the CI-correct posture regardless of version. Symptom to
  recognize: `Validate plug-in "…"` listed under "The following build
  commands failed" while the ArgusKit job stays green. If a *build*
  suddenly fails on an unrelated branch, diff the "Resolved source
  packages" block against the last green run before suspecting your
  code. Pinning the ranges is the real fix and is still open.
- Swift is authored on Linux but only compiles on macOS —
  `.github/workflows/ios.yml` (macOS runner, `swift build` + `swift
  test`) is the primary verifier, not the dev box.
- **```` ```mermaid ```` answer blocks** render through `MermaidBlock`
  (`Argus/Sources/Views/MermaidRender.swift`): a WKWebView that loads
  the bundled `Resources/mermaid.html` once via `loadFileURL` and then
  pushes source + theme in through `window.argusRender`, so a theme
  flip redraws without re-parsing the runtime. The runtime is a
  **vendored `Resources/mermaid.min.js`** (3.2 MB, checked in) — the app
  can't take the npm dependency the web does, and loading it off a CDN
  would break air-gapped servers and offline phones. Same posture as
  the web: `securityLevel: 'strict'`, never `'loose'`; a source that
  doesn't parse falls back to the plain code block with no error state,
  and a changed source clears that fallback — a previewed `.md` file
  re-reads while an agent edits it, so one bad intermediate write must
  not pin the block to source (Android's `MermaidBlock` does the same).
  Every navigation but the initial file load is cancelled (async
  `decidePolicyFor`, same trap as StaticHtmlView). Lockstep with the
  web is version-pinned by `MermaidLockstepTests`, which reads the
  `version:"x.y.z"` literal out of the vendored bundle and compares it
  to the `apps/web` importer's resolved version in `pnpm-lock.yaml`;
  after bumping mermaid on the web, run `scripts/sync-ios-mermaid.sh`
  and commit the refreshed file. `project.yml` lists `Resources` with
  `buildPhase: resources` — adding it needed an `xcodegen generate`, so
  a stale local project silently ships without the runtime; the block
  then degrades to source (missing-resource fallback in
  `MermaidWebView.makeUIView`) rather than sitting empty.
- Wire gotcha the fixtures encode: REST-served chunks drop
  `sessionId`/`isFinal` and serialize `ts` as an ISO string, while the WS
  `chunk` event relays the full wire shape with numeric millis; command
  rows carry a denormalized `usage` field shared-types omits.
  `ResultChunk`'s custom decoder + Codable's ignore-unknown default absorb
  all of this — don't add strict decoding.
- Same family: the finalize/cancel `command:updated` events carry a
  CommandDTO **without `attachments`** (bare `CommandService.toDto`).
  Any client that replaces its command row on that event wipes the
  turn's thumbnails — both stores merge instead (web
  `sessionStore.upsertCommand`, iOS `TranscriptState.upsert`), keeping
  existing attachments when an update arrives without them.
- **The composer's keyboard has exactly one exit: dragging the
  transcript.** The field is `axis: .vertical` for multi-line prompts, so
  its on-screen return key inserts a newline instead of submitting (the
  `.onKeyPress(.return)` send path sees *hardware* Enter only). SwiftUI
  dismisses on neither an outside tap nor a plain `ScrollView` drag by
  default, which left the keyboard with no exit at all on iPhone —
  `.scrollDismissesKeyboard(.interactively)` on the transcript is what
  provides one. Tap-to-dismiss was considered and rejected: a
  container-level tap gesture competes with the transcript's own targets,
  above all the `path:line` citation links `AnswerView` routes through
  `OpenURLAction`. If you ever add one, use `.simultaneousGesture`, never
  `.onTapGesture`, and device-test those citations with the keyboard up.
  Dismissing on send was also rejected for now — `send()` is shared by
  the queue-a-follow-up button and by two hardware-keyboard callers
  (⌘↩ and plain Enter), where dropping focus strands the next keystroke.
- **Hardware Shift+Return newlines are hand-fed.** A vertical-axis
  `TextField` only inserts newlines from the on-screen return key;
  returning `.ignored` from `onKeyPress` for a hardware Shift+Return
  does NOT fall through to a line break — SwiftUI just drops the event
  (found on a real iPad + Magic Keyboard). The composer's handler
  catches shift-only Return and calls `ComposerKeyboard.insertNewline()`,
  which reaches the UIKit first responder and replaces the selection
  with "\n" via `UITextInput.replace(_:withText:)` — caret placement
  and the binding update come free. Second trap on top: UIKit RESIGNS
  the field on a hardware Return/Shift+Return no matter what onKeyPress
  returns — `.handled` doesn't stop it (Apple Forums #760511 says
  as-designed; device-confirmed with both `insertText` and `replace`,
  so it's the keypress, not the edit API). The composer undoes exactly
  that one resign: the shift branch arms `refocusAfterNewline`, and an
  `onChange(of: composerFocused)` grabs focus back when the resign
  lands (async, after the key handler returns — a re-set inside the
  handler fires too early). The flag disarms on any focus change so it
  can never trap focus in the composer.
  Related: Caps Lock rides along in `press.modifiers` while latched, so
  the handler strips it before classifying — otherwise plain Return
  stops sending the moment Caps Lock is on.
- **Session view-model cache (stale-while-revalidate).** `AppModel`
  keeps `SessionViewModel`s alive across session switches (LRU, cap 8,
  never evicts the on-screen one, cleared on logout), so re-opening a
  recent session renders its transcript instantly instead of spinner +
  full tail refetch. A cached transcript is always suspect — off-screen
  sessions leave their WS room — so `SessionViewModel.start()` is
  idempotent: cold VMs full-load, loaded VMs *revalidate*: refetch the
  tail and MERGE it when the fresh window overlaps the cached commands
  (ids stay stable, scrolled-in older pages survive); a disjoint window
  (> 20 turns landed while away) falls back to wipe-and-replace, since
  merging it would leave a hole mid-transcript. App-foreground reuses
  the same path (`activeSession?.start()`), so foregrounding no longer
  blanks the transcript and resets scroll. Gotcha: `agentType` is
  frozen at VM init and keys the usage parsers, so the cache factory
  replaces a VM cached with the `"custom"` fallback once the real agent
  type is known (and conversely keeps a cached real type when the
  caller only knows `"custom"`).
- **Sidebar archive toggles — two look-alike keys, keep them distinct.**
  `SessionSidebar` mirrors the web's two independent archive controls,
  and their persistence keys are confusingly close: `argus.showArchived`
  is the wire-name misnomer (`showArchivedKey`) holding the SET of project
  keys whose archived *sessions* are revealed (the per-project eye,
  `uiStore.showArchived`); `argus.showArchivedProjectsGlobal`
  (`showArchivedProjectsKey`) is the single global boolean that hides
  archived *projects* (`uiStore.showArchivedProjects`). Archived-ness of a
  project rides on `ProjectGroup.archived` (from `ProjectDTO.archivedAt`);
  the orphan bucket is always `archived: false`. Because iOS groups are
  derived from sessions (no empty-project placeholders like the web), the
  hide toggle's count is over renderable archived *groups*, not project
  rows — an archived project with no sessions has no group and isn't
  counted, which is fine since it wouldn't render either way.
- **Keyboard shortcuts mirror the web's registry, and are ⌘-only.**
  `Argus/Sources/Hotkeys.swift` is the counterpart of
  `apps/web/src/lib/hotkeys.ts` — same chords, labels and scopes, kept in
  step by hand (nothing hash-pins this pair). Every binding goes through
  `View.hotkey(_:)`, which takes a `HotkeyBinding`, so a raw
  `keyboardShortcut` call site is something the ⌘/ sheet
  (`ShortcutsHelpSheet`, rendered FROM the table) can never list. The
  mechanism differs by scope and the split is load-bearing: **global**
  bindings (⌘P / ⌘K / ⌘/) are scene commands (`ArgusCommands`, a
  `CommandMenu` on the `WindowGroup`) because a `.keyboardShortcut` on a
  view is inert whenever that view is off screen and the split view swaps
  its detail column; **session** bindings (⌘D / ⌘. / ⌘⏎) sit on views
  inside `SessionView`, so they are inert on the machine and account
  panes by construction. ⌘B rides the one explicit sidebar-toggle button
  in `MainSplitView`'s regular-width toolbar, so it is iPad-only by
  construction. The Ctrl form is never claimed: the web binds it and
  defers it while the terminal has focus, whereas here Ctrl+B / Ctrl+K /
  Ctrl+D simply reach SwiftTerm untouched — the same posture with no
  guard to maintain. The three overlays share ONE sheet keyed on
  `AppModel.paletteMode` (the web's `paletteStore.mode`), so another
  overlay's hotkey swaps the content in place instead of stacking a
  second sheet; `togglePalette` no-ops before login, which is how the
  scene commands stay inert on the login screen without observing
  `phase` from a `Commands` body. The iPad hold-⌘ HUD lists the scene
  commands, but treat the ⌘/ sheet, not the HUD, as the authoritative
  list. Verified on an iPad with a hardware keyboard (Sep 2026): the
  scene commands, ⌘B, the zero-size ⌘D button below and the Escape
  paths all dispatch. Still unverified: whether UIKit's text-editing ⌘B
  (bold) steals the sidebar toggle while the composer is focused.
- **Three things the first iPad pass found, and the shape of each fix.**
  (1) A sheet's body keeps rendering through its dismiss animation, and
  `paletteMode` is already nil by then — so `PaletteSheet` renders the
  LAST non-nil mode (`shown`) and `CommandPaletteSheet` takes its mode
  as a parameter instead of reading the store. Without that, closing
  the help sheet flashed the search palette on the way out, and closing
  ⌘K would have snapped to ⌘P rows mid-animation. Any future sheet keyed
  on a nullable store field needs the same latch. (2) The palette is a
  bare `ScrollView` on a translucent sheet surface, so the detail
  column's colours bled through it (a dark green) while the help
  sheet's `List` painted opaque grouped grey; `presentationBackground
  (Color(.systemGroupedBackground))` on `PaletteSheet` gives all three
  modes one surface. (3) `List(selection:)` in the split view writes a
  selection of its own (nil, or a neighbouring row) when the SELECTED
  row is deleted from its data, so archiving the open session with the
  project's eye toggle off yanked the detail column onto another
  session — the opposite of the web, where routing is URL-driven and
  the panel stays while the row disappears into the archive. On iOS
  the route IS the list selection, so the write is refused at the
  binding instead: `SessionView.archive()` calls `AppModel.pinRoute()`
  right before the upsert that deletes the row, and the sidebar's List
  is bound to `SessionSidebar.listSelection`, a filtered `Binding`
  whose setter drops writes while the pin (a 500 ms window) is in
  force. Reads are untouched, so programmatic navigation still
  highlights and pushes. Confirmed on the iPad: the row hides at once
  and the detail column stays. A time window rather than a "cleared after
  the list updates" flag because the write lands in a UIKit callback
  with no SwiftUI hook to clear on. A first cut kept the archived row
  rendered (dimmed) while selected to avoid the deletion altogether;
  it worked, but diverged visibly from the web, which hides the row at
  once. Moves are fine — rows re-sort on every status event and never
  jumped — only deletion of the selected row triggers the write.
- **⌘D is a zero-size `opacity(0)` button, Escape has three homes, and
  type-to-focus is deliberately not ported.** ⌘D lives in `SessionView`'s
  background rather than on the menu's Archive item: a real view in the
  hierarchy is the one binding mechanism proven on this client (⌘. and
  ⌘⏎ work the same way), whereas a `Menu` item's shortcut is only
  dispatched reliably while the menu is open. It is a toggle that STAYS
  on the session while the sidebar row disappears into the archive
  (web parity — the toolbar's archivebox badge reports the state and
  restores on tap; see the `pinRoute` entry above for how the route
  survives the row's deletion), and the header menu's Archive now
  stays put too; only the sidebar's swipe action still bounces, because
  there the row vanishes from under the finger. Escape: `.onKeyPress
  (.escape)` on the composer blurs it (IME-guarded like Return, and it
  never cancels — ⌘. is the only cancel, for the reason recorded in the
  web's Composer), and `.keyboardShortcut(.cancelAction)` on the
  Done/Cancel buttons of the file-preview, palette and help sheets — a
  key command rather than `onKeyPress`, because on iOS `onKeyPress` fires
  only on a FOCUSED view and a sheet with nothing focused would swallow
  the key. Type-to-focus: the web's version never inserts the character
  — the same keystroke lands in the newly focused textarea by itself —
  and that is what keeps IME composition and dead keys intact. On iOS a
  bare key with nothing focused reaches no view at all, so the only way
  to port it is to insert `press.characters` by hand, which is precisely
  the IME-breaking path the web refuses (a CJK user's first Pinyin letter
  would land as a raw Latin character before the field opened). Left out
  on purpose; revisit only with a focus-without-insert design and a
  device test under an IME.
- **⌘K opens the session at its TAIL, not on the matched turn.** The
  server endpoint is shared and free to reuse — `getSession` would only
  need the `aroundCommand` / `beforeCount` / `afterCount` query and a
  `hasMoreNewer` field — but `TranscriptState` has no floating-window
  model, and every live path assumes the window reaches the present:
  `upsert(command:)` appends any unknown turn, `append(chunk:)` accepts
  chunks for turns outside the window, `SessionView` sticks to the
  bottom of whatever window it holds, `start()` merges the tail on every
  appearance (a disjoint window trips the wipe-and-replace fallback and
  yanks the user off the turn), and `handleReconnect`'s afterSeq
  backfill accepts any turn newer than the newest held (the web's
  TAIL-window rule; the floating-window "never widen" branch has no
  counterpart). Porting the deep link
  means porting the web's three `hasMoreNewer` guards plus a
  `history?after=` pager and a jump-to-latest control (see the
  transcript-window invariant under Gotchas), and calling the around
  endpoint without them fails silently, so the tail-only cut was chosen
  over a half-guarded middle. `SessionSearchHitDTO.commandId` is carried
  for that follow-up. `Engine/SessionMatch.swift` (⌘P ranking) and
  `Engine/SearchSnippet.swift` (`[[hl]]` sentinel runs) are lockstep
  ports listed in the README table. `search-sessions.json` is captured
  by the fixture script and its decoding test is `.enabled(if:)` the
  file exists, so CI stays green until someone runs the capture against
  a server with searchable sessions — do run it and commit the fixture.

### `apps/android/` (native client — Phase 6: terminal and Live Updates)

- Kotlin + Jetpack Compose, shaped like `apps/ios/`: `:core` is a **plain
  Kotlin/JVM module** (no Android plugin — the counterpart of ArgusKit,
  all testable without the SDK) and `:app` is the Compose application.
  Design, wire contract, lockstep table and
  phases: `docs/plan-android-native-client.md`; build/test/pins and the
  lockstep table: `apps/android/README.md`. `:core` is laid out as
  `model/` (DTO mirrors + `JsonSupport`), `api/` (`ArgusClient` on OkHttp,
  `ServerConfig`, `ApiError`), `realtime/` (`StreamClient` on
  socket.io-client-java → `Flow<ServerEvent>`, `ProjectRoomRegistry`) and
  `engine/` (the ArgusKit ports: `TranscriptEngine`, `DeltaSplit`,
  `UsageMath`, `ContextWindow`, the math trio, `FileReferences`,
  `ToolDisplay`, `DedicatedPanels`, `SessionMatch`, `SearchSnippet`, plus
  the Phase 2 additions `AnswerSegments`/`MarkwonMath`, `ProjectGroups`,
  `DiffLines`, `PromptQueue`, `RelativeTime` — pure and unit-tested so the
  app module carries only Compose).
- **`:app` mirrors the iOS app's shape**: `ArgusApplication` owns one
  process-scoped `AppModel` (phase, auth, socket + event pump on
  `Dispatchers.Main.immediate`, `FleetStore` / `SessionListStore` /
  `QueueStore` as `StateFlow`s, the LRU `SessionViewModel` cache with the
  idempotent stale-while-revalidate `start()`, and the app-wide queue
  drainer ported from the web). `ui/` is a phase switch → session list ↔
  one session, phone-only for now. Persistence is SharedPreferences (four
  small values), the JWT also sits in a `@Volatile` field for OkHttp's
  threads, and cleartext is allowed app-wide (the network security config
  can't carve out private ranges). Every decision is written up in
  `apps/android/README.md` "The app module".
- **Answer markdown renders through Markwon in an `AndroidView`**, not a
  Compose-native renderer: `AnswerSegments.split` (`:core`, over
  `MathSegments`) yields a column of Markdown / DisplayMath / Fence
  (closed ```` ```mermaid ````/```` ```html ```` only) / Image (standalone
  `![alt](path)` inside the workspace) segments, and `MarkwonMath.
  rewriteInline` folds `$x$` into Markwon's `$$x$$` inline form (outside
  fences, honouring `\$` and code spans). Streaming rule as on the web:
  an UNCLOSED renderable fence stays inside the markdown as a code block
  and snaps into a diagram when its closer arrives. GOTCHA: Markwon's
  LaTeX plugin treats `$$…$$` on one line as INLINE and `$$` on its own
  lines as a block, which is why display math is split out BEFORE
  Markwon ever sees it — feeding it a `$$\n…\n$$` block would work, but
  the inline rewrite would then have to know not to touch those lines.
- **The mermaid runtime is shared with iOS, not vendored twice.**
  `app/build.gradle.kts` adds `apps/ios/Argus/Resources` as an asset
  source dir, so `mermaid.min.js` is loaded by `assets/mermaid-android.
  html` straight out of the iOS folder; `scripts/sync-ios-mermaid.sh`
  therefore refreshes BOTH native clients, and `MermaidLockstepTest`
  (an `:app` JVM unit test) pins the bundle's `version:"x.y.z"` literal
  against the web importer's resolved version in `pnpm-lock.yaml`, same
  as the Swift test. Same posture as web/iOS: `securityLevel: 'strict'`,
  every navigation but the initial asset load cancelled, a source that
  fails to parse keeps the last good diagram (or the code block) with no
  error state.
- **Hotkeys are a third hand-mirrored table, Ctrl-only, dispatched from
  the Activity.** `Hotkeys.kt` carries the same ids/labels/scopes as
  `apps/web/src/lib/hotkeys.ts` and `apps/ios/Argus/Sources/Hotkeys.swift`
  (add a chord to all three or to none; nothing hash-pins them, though
  `android.yml` runs on edits to the TS file so a drift at least
  triggers a build). Chords are Ctrl, never Meta (the launcher key).
  The dispatch point is `MainActivity.onKeyDown`, which only sees keys
  the Compose hierarchy declined — that is what keeps a focused text
  field's editing chords intact without a per-field guard. The composer
  owns Enter/Shift+Enter/Escape via `onPreviewKeyEvent` and lets the
  VIRTUAL keyboard's Enter through as a newline (`nativeKeyEvent.
  deviceId == KeyCharacterMap.VIRTUAL_KEYBOARD`); without that check a
  soft-keyboard Enter would send. SESSION-scoped bindings reach the
  handler the open `SessionScreen` registers on `AppModel.
  sessionHotkeyHandler`, and are refused while the palette is up.
- **fs/git nudges are published as sequence-numbered batches**
  (`AppModel.fsChanges: StateFlow<FsChangeBatch>`, `gitChanges`), the
  StateFlow form of the iOS `fsChangeSeq` + `fsChanges` pair and for
  the same two reasons: the payloads carry no timestamp, so a
  `StateFlow<FSChangedPayload>` would conflate two writes to one
  directory (StateFlow drops equal values), and a burst must be ONE
  observable update. The 150 ms flush window is non-restarting. The
  file preview's own 400 ms refresh window is non-restarting too — see
  the "Live file tabs" gotchas for why a restarting debounce starves.
- **Push is FCM with Firebase initialised at RUNTIME, and every message
  is rendered by the app.** There is no `google-services.json` and no
  google-services Gradle plugin: `AppModel.setPushEnabled` fetches
  `GET /me/push/config`, `AndroidPushBridge.initialize` builds
  `FirebaseOptions` from it (deleting and re-creating the default
  `FirebaseApp` when the identifiers changed — `initializeApp` throws on
  a second init), mints the registration token and `POST /me/devices`
  it with `platform: "android"`. The config is cached in prefs so a
  process that an incoming message starts (no login path) can
  re-initialise Firebase in `ArgusApplication.onCreate`; the manifest
  disables `firebase_messaging_auto_init_enabled`, so no token exists
  before the user opts in. `ArgusMessagingService` receives data
  messages only (see the server's `push/` entry for why): `type: turn`
  becomes a `TurnNotifications` banner posted under the SESSION ID AS
  ITS TAG (a newer completion replaces the older banner — the web's
  `tag`, APNs' collapse id) unless `AppModel.isForeground` and the route
  is that session; `type: clear` cancels by tag. The same tag is what
  the socket's `session:status` handler cancels the moment `unread`
  flips false, and what `refreshAll` sweeps against the fresh unread set
  — the server's clear is best-effort (throttled in Doze, never
  delivered to a force-stopped app). The tap intent carries the session
  id as an extra with a per-session request code (extras are not part
  of `PendingIntent` identity, so one code would make every tap open
  the last session); `MainActivity` is `singleTop` and routes from
  `onCreate` (only on a fresh launch — never a recreate) and
  `onNewIntent`, via `AppModel.openSessionFromNotification`, which
  parks the id until the app is `Ready`. The toggle requests
  `POST_NOTIFICATIONS` (13+) from the gesture before registering;
  registration runs on the process scope so leaving the panel cannot
  cancel it between "token minted" and "token registered". The
  enabled flag survives logout (the token is unregistered), so the next
  login re-registers — iOS parity. Pinned at exact versions:
  `firebase-messaging` 25.1.3 and `core-ktx` 1.19.0 (NotificationCompat
  is used directly, so it is a direct pin rather than a transitive
  accident). `PushConfigDTO` is Android-only and has no Swift mirror
  by design.
- **The terminal is the web's xterm.js in a WebView, and the vendored
  copy is version-pinned.** `ui/terminal/TerminalPane.kt` hosts
  `assets/terminal.html`, which loads `assets/xterm/{xterm.js,
  addon-fit.js, xterm.css}` — copied from the web's resolved
  `@xterm/xterm` by `scripts/sync-android-xterm.sh`, which also stamps
  `xterm/VERSION`; `XtermLockstepTest` pins that stamp to the `apps/web`
  importer in `pnpm-lock.yaml` (the minified bundle has no version
  literal to read, unlike mermaid, so the stamp is the pin — re-run the
  script, never hand-edit it). Same wire as the web `TerminalPane`:
  project-addressed open, base64 bytes both ways (output handed to
  xterm as a `Uint8Array` so ITS UTF-8 decoder stitches glyphs across
  frames; input UTF-8-encoded before base64), a seq guard against the
  duplicate a reconnect replays, output buffered until the page posts
  `ready`. The pane registers as `AppModel.activeTerminal` while
  composed (the iOS `activeTerminal`), which is how output/closed
  events reach it and how it rejoins its room on `Connected`. Leaving
  the tab tears the view down without closing the PTY (web parity).
  GOTCHA: `WebView.destroy()` wants the view detached first, so the
  controller only forgets the view in `teardown()` and destroys it from
  `AndroidView`'s `onRelease`. Unverified on a device: whether a
  hardware Ctrl+B / Ctrl+K / Ctrl+D reaches the shell while the WebView
  has focus (the page's keydown handlers should consume them before
  `MainActivity.onKeyDown` sees anything) and how well the soft
  keyboard drives xterm's hidden textarea.
- **Live Updates mirror the iOS Live Activity, over the same server
  throttle.** `push/LiveUpdates.kt` (`LiveUpdateManager`) posts one
  ongoing notification per running turn under the session id as tag
  (id 2, so it coexists with the completion banner's id 1), promoted on
  Android 16+ via `setRequestPromotedOngoing` + `ProgressStyle` +
  `setShortCriticalText` (and `POST_PROMOTED_NOTIFICATIONS` in the
  manifest), plain ongoing below. Started from the drainer's successful
  send and from `session:status` ACTIVE for the on-screen session;
  `tool` chunks advance the counters with a 2 s leading-edge throttle
  and a trailing flush (the same shape as iOS and the server — see the
  Live Activity throttle gotcha); ended on the terminal status with a
  four-minute `setTimeoutAfter`. With push on, `start` registers the
  device token per session (`POST /me/live-activities`, `platform:
  android`) and the server's `type: live` FCM data messages drive the
  card while backgrounded; an `update` for an unknown session (the
  process was killed) starts the card from the pushed counters, which
  is why the server includes the session title. `refreshAll`
  reconciles: tracked cards whose session settled are ended, and
  ongoing cards left by a previous process are cancelled.
- **Creation is project-first and the model editor is one composable.**
  `AppModel.createSession(machineId, workingDir, adapterType, title,
  modelSelection)` is the single creation call (the server upserts the
  Project row from the triple); `ui/create/CreateSheets.kt` holds both
  sheets, and `ModelSelectionForm` (extracted from `ModelPicker.kt`) is
  what the session picker AND both sheets embed — do not fork a second
  catalog editor. Routes are `Route.Session` / `Route.Machine` /
  `Route.User`; the list's machine and account rows navigate, and on a
  tablet all three render in the detail column.
- **The split layout is width-driven, not device-driven.** `ArgusApp`
  switches from the stack to the list-column split at 840dp (material
  "expanded"), and `SessionScreen` places the inspector beside the
  transcript at 900dp of session-area width, as a bottom sheet below
  that. Both are `BoxWithConstraints` checks, so a resized window or a
  foldable crosses them live; the session-list column's visibility
  (`AppModel.sidebarVisible`, Ctrl+B) is process state and survives the
  crossing.
- **Fixtures are shared with iOS.** `scripts/capture-client-fixtures.sh`
  (renamed from `capture-ios-fixtures.sh`) writes sanitized live-server
  responses to `packages/shared-types/fixtures/`, and BOTH
  `FixtureDecodingTests` (Swift, resolved from `#filePath`; no SwiftPM
  resource bundle any more) and `FixtureDecodingTest` (Kotlin, via a
  Gradle system property with a walk-up fallback) decode every file
  there — so one capture re-proves both mirrors, and both `ios.yml` and
  `android.yml` trigger on that directory.
- **Decode tolerance is explicit, per enum.** Every wire enum names a
  `TolerantEnumSerializer` (`model/JsonSupport.kt`) that maps an unknown
  or non-string value to its `UNKNOWN` member — chosen over relying on
  `coerceInputValues`, which only coerces when the PROPERTY declares a
  default, so one forgotten `= UNKNOWN` would silently reintroduce strict
  decoding. `ResultChunk.ts` goes through `EpochMillisSerializer` (numeric
  millis on WS relays, ISO string on REST rows, unparseable → 0).
  `explicitNulls = false` drops null properties on encode, so the one
  body that needs an explicit JSON null — `PATCH /sessions/:id/model`
  clearing the model — is built as a `JsonObject`
  (`UpdateSessionModelRequest.toJson()`); `RequestShapesTest` pins it.
- **Two OkHttp facts the client works around:** it refuses a body-less
  POST (archive/seen/cancel/sidecar-update send an empty body), and its
  default read timeout (10 s) is shorter than the server's 15 s fork
  hold — `forkSession` uses a dedicated client with a 30 s read timeout.
  Gzip is negotiated and inflated by OkHttp itself; never set
  `Accept-Encoding` by hand or that stops.
- **`org.json` is excluded from socket.io-client-java** in `:core`
  (`compileOnly` for the sources, `testRuntimeOnly` for the JVM tests):
  Android ships it in the platform, and leaving it on the app's runtime
  classpath fails lint's `DuplicatePlatformClasses` check.
- **Kotlin is CI-compiled only, by decision.** The dev box gets no JDK,
  Gradle or Android SDK; `.github/workflows/android.yml` (ubuntu runner,
  `:core:build` + `:app:assembleDebug :app:lintDebug :app:testDebugUnitTest`)
  IS the compiler, exactly as `ios.yml` is for Swift. It runs on
  `workflow_dispatch`, and on push to main/dev/`feat/android-*` and on PRs
  that touch `apps/android/**`, the workflow itself, or a file outside
  `apps/android/` that its tests read or the Kotlin side mirrors:
  `packages/shared-types/src/contextWindow.ts`, `apps/web/src/lib/hotkeys.ts`,
  `packages/shared-types/fixtures/**`, and for the `:app` lockstep tests the
  vendored `apps/ios/Argus/Resources/mermaid.min.js`, `pnpm-lock.yaml` and
  `pnpm-workspace.yaml` (how those tests find the repo root). `ios.yml`
  likewise runs on `pnpm-lock.yaml`, for its mermaid lockstep test. A test
  that starts reading another file outside its app's folder needs that path
  in both of its workflow's `paths` lists, or it won't run when that file
  changes.
  **On Android a path filter isn't enough.** `gradle.properties` sets
  `org.gradle.caching=true`, and a Test task's cache key covers only what it
  declares, not files a test opens through `File()`. So a change to only
  such a file would replay a cached pass (the log says `FROM-CACHE`) without
  running the test. That's why `app/build.gradle.kts` and
  `core/build.gradle.kts` declare every repo file their tests read as task
  `inputs`. A test that reads a new one needs it added there too.
  A Kotlin change is unverified until that workflow has run on it; say so.
- **Every dependency is an exact pin** (`gradle/libs.versions.toml`, plus
  `distributionSha256Sum` on the wrapper), the fix the iOS side still owes
  itself after the floating-range CI break. `setup-gradle` validates the
  committed wrapper jar against Gradle's published checksums on every run.
- **AGP 9 gotcha: never apply `org.jetbrains.kotlin.android`.** AGP 9 has
  built-in Kotlin and errors if that plugin is applied. The catalog's
  Kotlin still reaches `:app` because `kotlin.jvm` is declared in the
  top-level `plugins {}` (`apply false`), which puts that KGP on the build
  classpath ahead of AGP's older runtime dependency. `jvmTarget` in `:app`
  follows `compileOptions.targetCompatibility`.
- `ArgusJson` (`core/…/ArgusJson.kt`) is the one `Json` instance every
  wire model will decode through: `ignoreUnknownKeys`, `coerceInputValues`
  (unknown enum values → the property's `UNKNOWN` default),
  `explicitNulls = false`. `ArgusJsonTest` pins that posture. Same rule as
  iOS: never add strictness that rejects an unknown field.

## Conventions

- **Path alias**: `@argus/shared-types` resolves to the package's source
  (Vite + tsconfig paths). Don't import from compiled `dist/` directly.
- **Status vocab**: machines use `online | offline`; sessions use
  `active | idle | failed`; commands use the lifecycle in the Prisma
  schema (`pending|sent|running|completed|failed|cancelled`).
- **IDs**: sessions and commands use `cuid()`. Machine ids are minted
  once by `argus-sidecar init` and persisted to the cache (regenerated
  only with `init --force`), stable across restarts. Projects are keyed
  by the `(machineId, workingDir)` pair.
- **At-least-once delivery**: chunks may be redelivered after a server
  restart. The store de-dups by chunk `id`; the DB write swallows unique-key
  collisions.
- **WS rooms**: clients join `session:{id}` to receive that session's chunks
  and `command:*`/`session:*` updates, and `project:{machineId}:{workingDir}`
  for fs/git nudges. `machine:*` is emitted to everyone;
  per-user events go to `user:{id}` only.
- **Streaming over batching**: never coalesce `delta` chunks server-side.
  Drop only when a *specific* socket is lagging (TODO — see follow-ups).

## Gotchas

- **`ProjectRef` addresses, `SessionOrigin` describes — don't cross the
  streams.** Both answer "where does this session live", and conflating
  them is how a deleted machine's session grows controls that cannot
  work. `useProjectRef` resolves a LIVE project and is what fs, git,
  terminal, the model chip and dispatch route through; it returns null
  for a soft-deleted machine and every pane gated on it correctly stays
  shut. `useSessionOrigin` is display-only and additionally resolves
  from `removedContextStore`, so a tombstoned machine can still be
  *named* in a search row or a pane header. Never feed an origin to a
  routing path. The symptom this fixed: `machineOffline` was
  `machine?.status === 'offline'`, which is `false` when the machine row
  is missing entirely, so the composer rendered enabled on a deleted
  machine and invited a turn the server then refused.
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
     `system/init`** gotcha below for why that second init exists at all.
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

- **Model detection is LATEST-match, in both clients**: the right-panel
  model line and the context ring's window lookup derive the model from
  chunk `meta` (`parseModel`). Web `useSessionModel` scans backward;
  iOS `TranscriptState.latestModel()` likewise. It used to be
  first-match on web (pre-model-picker assumption "set once at session
  init"), which pinned the label and ring denominator to the oldest
  loaded turn even after a mid-session model swap — and shifted it
  *backward* when scrolling paged older history in. Keep both clients
  on latest-match.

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
- **Live Activity throttles must trailing-edge flush**: both lock-screen
  card update paths throttle tool-count updates — `LiveActivityManager`
  at 2s locally, `PushService` at 15s via APNs. The 15s floor is
  deliberate: priority-10 `liveactivity` pushes draw from an
  undocumented per-app hourly budget, and sustained sub-15s cadence
  gets *silently* throttled on-device (APNs still returns 200) unless
  the app opts into `NSSupportsLiveActivitiesFrequentUpdates`. The
  original leading-edge-only throttles (`if now - last < window
  return`) discarded every update inside the window, so the card sat
  stale on the leading state through a burst and snapped 1→4→10 tools
  when the next chunk happened to land outside a window. Both sides now
  arm one timer per window that pushes the then-current counters at
  expiry — same push rate (≤ 1/window, no extra APNs budget), bounded
  staleness. `end`/`endLiveActivity` must disarm that timer, or the
  trailing "running" update fires after the ✓/✗ and revives a settled
  card. Tool counts still legitimately step by >1: one assistant
  message can carry several parallel `tool_use` blocks and the sidecar
  emits their chunks together.
- **Delivered APNs banners can only be withdrawn by the app itself**:
  there is no server-side revoke, so "read on web → banner gone on
  phone" works via a silent background push (`content-available: 1`,
  and `apns-priority: 5` — Apple rejects background pushes at 10) that
  wakes the iOS app to `removeDeliveredNotifications`, matched on the
  payload's `sessionId`. Background pushes are best-effort: Apple
  throttles them to an undocumented budget, defers them in Low Power
  Mode, and NEVER delivers them to a force-quit app — so the client
  also sweeps stale banners in `refreshAll` (cold launch, foreground,
  reconnect) against fresh `unread` flags. The server-side
  `outstandingBanners` gate is per-process memory: a restart forgets
  it, which the same sweep covers. Requires `UIBackgroundModes:
  remote-notification` in `project.yml` (regenerate with `xcodegen
  generate` — the Info.plist is generated).
- **`/compact` is real on claude-code only**: claude's `-p` mode parses
  it client-side — the stream is `system/status` (compacting →
  compact_result), `system/compact_boundary` (pre/post token counts in
  `compact_metadata`), an injected summary user-message, and an empty
  zero-usage result. The adapter maps these to progress chunks
  (`contentType: compact_boundary / compact_summary / status`), the
  clients render a divider + collapsed summary, and the context ring
  snaps to `postTokens` (the compact turn's own usage is empty).
  codex `exec` and cursor-agent `-p` instead hand slash text to the
  MODEL, which role-plays a convincing fake "Compacted." reply while
  the context keeps growing (verified against both binaries,
  2026-07-18) — never surface a compact affordance for those adapters.
  Gotcha: the summary's wire shape differs by trigger (claude 2.1.210,
  confirmed by bundle disassembly). Manual `/compact` goes through the
  local-command handler and emits the summary as plain-STRING user
  content; AUTO compaction routes it through the engine normalizer,
  which rewraps it as a `[{type:"text",...}]` ARRAY. The adapter must
  accept both after a boundary (`textBlocksOnly` in claude_code.go) —
  matching only the string shape silently drops every auto summary.
- **`contextWindow.ts` has a hand-written Swift mirror, and the lockstep
  is hash-enforced**: the iOS context ring's table
  (`ArgusKit/Engine/ContextWindow.swift`) mirrors
  `packages/shared-types/src/contextWindow.ts`.
  `ContextWindowLockstepTests` pins the TS file's SHA-256 and
  `ios.yml` triggers on that path, so editing the TS table without
  porting the change (and re-pinning) fails iOS CI in the same push.
  This exists because the Fable 1M entry (53c9549) landed TS-side only
  and the iOS ring read 5x too full until a user noticed. Comment-only
  TS edits also trip the pin on purpose — the comments encode
  load-bearing rules (entry ordering).
- **`path:line` citations in markdown links**: CLI agents emit links like
  `[src/foo.go:123](src/foo.go:123)`. TWO layers conspire against these,
  and both must be handled (`StreamViewer.tsx`):
  1. react-markdown sanitizes hrefs *before* any custom `a` renderer
     runs — `defaultUrlTransform` keeps only http(s)/mailto/relative
     URLs, and `xxx.txt:1` parses as unknown scheme `xxx.txt:`, so the
     renderer receives `href=""` (and an empty-href anchor is a live
     link that reloads the current page — symptom: "clicking the link
     opened a new session"). `fileLinkUrlTransform` (passed via the
     `urlTransform` prop) rescues exactly the hrefs `splitLineSuffix`
     (`FileChips.tsx`) recognizes as `path:line`.
  2. The `a` renderer's own URL-scheme test would *also* misroute
     `xxx.txt:1` as an external anchor, so it strips the line suffix
     before testing and re-tests the bare path (keeps
     `http://localhost:3000` a real URL).
  Known miss: a dot-less, slash-less name like `Makefile:12` is
  indistinguishable from a URI scheme and renders as inert text. The
  line number rides on the file-tab entry (`fileTabsStore.ts`, not part
  of the tab key) and the viewer scrolls/highlights via shiki's
  per-line `.line` spans + the `.line-target` rule in `index.css`.
- **Local images in answer markdown**: agents emit
  `![Preview](/tmp/shot.png)` or `![x](docs/preview.png)` after writing a
  file. A markdown image's src is a *URL*, so the browser resolves it
  against the DASHBOARD's origin — never the agent's machine. Before
  `MarkdownImage.tsx` this produced a silent broken image: nginx answers
  `/tmp/shot.png` with the SPA fallback `index.html`
  (`deploy/web.nginx.conf`), which the browser can't decode as an image.
  The custom `img` renderer now splits three ways: a real URL is left to
  the browser (plus `referrerPolicy="no-referrer"`, since the model
  chose that third party); a path `toAgentRelative` resolves inside
  workingDir is fetched over fs-read and rendered as a `data:` URL; and
  everything else renders as inert alt text.
  The out-of-workspace case is NOT an oversight — the sidecar's fs jail
  (`resolvePath`, `internal/machine/fs.go`) refuses absolute paths and
  `..` escapes, so `/tmp/...` is unreadable by design. Widening that jail
  is a real security decision, not a bug fix: `/tmp` is world-writable,
  making the jail's EvalSymlinks check race-able by any local account,
  and fs-read runs OUTSIDE whatever sandbox the CLI runs under
  (`codex.go` `threadSandbox`), so a wider jail would hand a sandboxed
  agent a confused-deputy read primitive driven by its own output.
  The path to render such an image is to have the agent write it under
  workingDir. iOS counterpart: `Argus/Sources/Views/MarkdownImage.swift`
  — the same three-way split, classified by ArgusKit
  `FileReferences.imageSource` (tested), installed on `AnswerView` as
  BOTH MarkdownUI providers, because MarkdownUI has two image paths: a
  paragraph that is only an image goes through `ImageProvider` (a full
  view), an image inside a text run through `InlineImageProvider`
  (must return a bare `Image`). MarkdownUI GOTCHAS: (1) `makeImage`
  receives only the URL — alt text never reaches the provider, so the
  inert fallback shows the path where the web shows alt; (2) an inline
  provider that THROWS drops every inline image in that paragraph
  (MarkdownUI awaits the whole task group under one `try?`), so ours
  never throws — it returns a `photo` glyph; (3) `URL(string:)` fails on
  a source with spaces → the provider gets nil → inert. Tap (not
  double-tap) opens the file preview, matching FileChipsRow's touch
  idiom. Same settled-outcome cache (failures included, keyed on the
  turn's completedAt), lock-guarded rather than actor-isolated so the
  synchronous read in `body` compiles under either `View.body`
  isolation the toolchain assumes. GOTCHA: `MarkdownImage` caches by
  `(projectId, path, turn completedAt)`. The epoch matters — an agent
  that regenerates `preview.png` next turn emits the same path, and a
  path-only key would show the previous turn's bytes. FAILURES are
  cached too, not just successes: a path that isn't a readable image
  fails identically every time, and caching only successes made a
  missing file flicker loading→not-found on every remount. The
  trade-off is that a transient failure (machine offline) also sticks
  for that turn; a live turn re-reads when it settles into its own
  epoch.
- **`useProjectRef` must return a STABLE object** (`lib/projects.ts`).
  `resolveProjectRef` builds a fresh `{projectId, machineId,
  workingDir}` per call, and `SessionPanel` re-renders on every
  composer keystroke (it subscribes to `drafts[sessionId]` in
  `uiStore`). Unmemoized, that fresh identity propagated as a prop and
  (a) defeated `CommandBlock`'s `memo()`, re-rendering every turn in
  the transcript per keystroke, and (b) invalidated StreamViewer's
  `markdownComponents` useMemo — and because React keys reconciliation
  on component-function IDENTITY, a rebuilt `components` object
  UNMOUNTS and remounts the entire markdown subtree, tearing down every
  `MermaidBlock`, `HtmlPreview` and `MarkdownImage`. Surfaced as a
  markdown image for a missing file flickering between its loading and
  not-found states while typing. The hook now memoizes on the three
  primitive fields; keep it that way, and prefer passing the ref itself
  (not a spread of it) so the stability survives.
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
- **Adapter `init()`**: an adapter only registers itself if its file is
  *imported*. The blank `_ "..."` trick isn't needed today because they're
  all under the same package, but keep it in mind when adding adapters in a
  separate package.
- **One connection per blocking loop** (four total today): do **not** call
  `XREADGROUP` on the shared `cmd` ioredis client — it parks the socket and
  starves every other call. Two loops sharing one socket serialize behind
  each other's `BLOCK` window too, so every consumer loop gets its own.
- **Command consumption is per-CLI-runner, bounded per machine**: each
  runner `XREADGROUP`s its own `machine:{mid}:cli:{type}:cmd` stream, so a
  machine holds a *constant* number of blocking Redis connections (one per
  installed CLI + the control reader), not one per session or project —
  the whole point of the runner refactor, which killed the old per-agent
  reader that blew up connection count under N machines × N projects × N
  CLIs on a small Redis. The runner dispatches each decoded turn as an
  independent goroutine and owns the `XACK` after the handler completes;
  a `NOGROUP` after a Redis flush self-heals (re-ensure group + retry).
- **The sidecar's shared go-redis pool must stay explicitly capped**
  (`bus.Dial`): go-redis v9 defaults assume a dedicated Redis —
  PoolSize = 10×GOMAXPROCS, and idle conns are **never closed
  client-side**: v9 has no background reaper (v8's `IdleCheckFrequency`
  was removed), `ConnMaxIdleTime` is only enforced lazily when a conn is
  popped at checkout, the default LIFO pool keeps re-using the hot
  top-of-stack so post-burst conns at the bottom are never popped, and
  `Put()` re-pools unconditionally when `MaxIdleConns=0`. Sidecar
  publishes are fire-and-forget XADDs from many concurrent goroutines
  (runner result chunks, fs/git responders, watchers, heartbeat) at
  ~150ms RTT, so one busy streaming turn can open 15+ sockets in a burst
  that then linger until the server/NAT side kills them (~10 min) —
  observed 2026-07-16 pinning the 30-client Redis Cloud cap and refusing
  new clients (which also crash-loops a restarting server, see the
  Redis-unreachable boot gotcha). `bus.Dial` therefore pins
  `PoolSize`/`MaxActiveConns` = 8, `MaxIdleConns` = 3,
  `ConnMaxIdleTime` = 5m, `PoolFIFO` = true. Fleet budget on the 30-cap
  plan: server holds 4 (ioredis), each machine ≤8 at burst / ~5 steady →
  roughly 5 machines. Data-safe emergency relief when saturated:
  `CLIENT KILL` go-redis conns with `idle>300` and `cmd≠xreadgroup`
  (parked stream readers always show `idle≤5`; go-redis re-dials
  transparently, and Postgres is the source of truth).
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
- **Server boot BLOCKS on Redis — a probe `connection refused` on :4000
  means Redis, not Postgres**: `RedisService.onModuleInit` awaits
  `_cmd.ping()` with `maxRetriesPerRequest: null`, so an unreachable
  Redis never rejects — `NestFactory.create()` never resolves,
  `app.listen()` is never reached, and port 4000 never opens. Liveness
  and readiness then fail with `dial tcp …:4000: connect: connection
  refused` and the pod crash-loops. **Postgres being healthy is a red
  herring**: `prisma migrate deploy` runs before node in the Dockerfile
  CMD, so the route-mapping logs that prove the DB is reachable appear
  either way — Redis is the differentiator. Diagnose by grepping logs
  for `redis cmd error` (the `.on('error')` handler emits
  `ECONNREFUSED` / `ETIMEDOUT` / `ENOTFOUND`) and confirming no
  `listening on :4000` line is ever printed. `connection refused` means
  the port is closed (RST); a NetworkPolicy drop reads `connection timed
  out` instead. The usual cause on a fresh deploy is a bare
  cross-namespace DNS name in `REDIS_URL` — `redis://redis:6379` needs
  the FQDN `redis.<ns>.svc.cluster.local:6379`. Two weaknesses sit
  behind this and neither is fixed: the Helm chart ships no
  `startupProbe`, so liveness kills any boot slower than ~90s, and
  blocking on `ping()` at boot turns a *transient* Redis blip into a
  crash loop — a connection-saturated Redis (see the pool-cap gotcha
  above) is exactly such a blip, which is how one incident becomes two.
- **`rediss://` SNI must be set explicitly on the server side** — ioredis
  only flips `tls: true` (a *boolean*) when it sees the scheme, and its
  connector's `Object.assign(connectionOptions, options.tls)` copies nothing
  from a boolean, so the socket opens as `tls.connect({ host, port })`. Node
  sends the SNI extension **only** when `servername` is set explicitly; there
  is no fallback to `host` (see the `if (options.servername)` guard in
  `lib/_tls_wrap.js` — the docs claim a host-name default, the implementation
  disagrees). `RedisService` therefore derives `tls.servername` from the URL
  host itself. The Go side needs nothing: `redis.ParseURL` already sets
  `TLSConfig.ServerName` for `rediss://`. Before the fix the two disagreed,
  and the signature was distinctive — **sidecars connect fine while the
  server cannot**, on the same `REDIS_URL` — because managed Redis (Upstash,
  Redis Cloud) fronts many tenants with one TLS terminator that needs SNI to
  pick a certificate. Note this was never an auth downgrade:
  `rejectUnauthorized` stays on and `checkServerIdentity` validates against
  `host`, so it breaks cert *selection*, not verification. IP literals are
  excluded deliberately (RFC 6066 forbids them in SNI; Node warns DEP0123) —
  and `URL.hostname` keeps the brackets on IPv6, which `isIP` rejects, so
  they must be stripped before that check.
- **Stream MAXLEN is silent message loss, not just memory pressure**:
  every `XADD` on both sides (`apps/server/src/infra/redis/redis.service.ts`
  and `packages/sidecar/internal/bus/bus.go`) trims with `MAXLEN ~ N`,
  where N is per-stream and looked up from `streamMaxLen` in
  `packages/shared-types/src/protocol.ts` (mirrored as `StreamMaxLen`
  in `packages/sidecar/internal/protocol/protocol.go` — keep both in
  sync). If trimming runs before a consumer `XACK`s an entry, that
  entry is **gone** — the pending-entries list still references its
  ID but `XREADGROUP` can never replay it. Symptoms: missing result
  chunks mid-command, a sidecar that "didn't get" a control message,
  unrecoverable PEL growth. Current caps are sized for a ~30 MB Redis
  with a handful of machines: `lifecycle`=500, `agent:notify`=2000,
  `machine:{id}:cli:{type}:cmd`=200,
  `machine:{id}:cli:{type}:result`=500, `machine:{id}:control`=200. If
  you scale past that — more machines, chunkier terminal output, longer
  expected consumer outages — bump the relevant entry in *both* helpers
  and re-budget against your Redis `maxmemory`. Related trap when deciding
  which stream an event belongs on: `MAXLEN ~` only trims on `XADD`,
  so a *quiet* stream retains whatever it holds indefinitely. That's
  why the few-but-fat fs-list / fs-read / git-log responses stay on
  busy `lifecycle` (heartbeat churn evicts them within seconds) while
  only the tiny-but-bursty fs-changed / git-changed nudges moved to
  `agent:notify` — parking fat payloads on a quiet stream would hold
  those bytes hostage until enough later entries evict them. The `~` operator means
  Redis trims lazily on listpack boundaries, so actual stored length
  can briefly exceed N; that's the budget headroom, not slack to
  rely on.
- **Lifecycle consumer throughput must out-pace heartbeat inflow —
  per-entry awaits are the enemy**: every awaited round trip inside the
  consume loop divides throughput. Observed live (Jul 2026, ~144 ms RTT
  to a remote Redis, before the runner refactor cut heartbeat volume):
  one awaited `XACK` + one Prisma `update` per entry capped the consumer
  at ~2 entries/s against ~2.4/s inflow — the backlog grew until MAXLEN
  trimmed *undelivered* entries (group lag > stream length), so the
  fs/git/model RPC responses riding `lifecycle` vanished and the
  dashboard showed "the machine may be offline" for perfectly healthy
  sidecars, while `sweepStale` flapped live machines offline.
  `MachineService.processBatch` therefore (1) acks each batch with one
  variadic XACK, (2) handles no-DB events (`FAST_KINDS`: RPC responses,
  watcher nudges) before DB-bound ones so a response never waits behind
  heartbeats, and (3) coalesces machine-heartbeats newest-per-machine
  into grouped `updateMany` writes (keeping the newest *quota-carrying*
  heartbeat separately, since quotas ride only some heartbeats). The
  structural fix landed with the runner refactor: only machine-heartbeats
  hit this stream now (one per machine per 5s — no per-agent multiplier),
  so inflow is bounded by machine count. Don't add per-entry awaits back.
- **A multi-stream XREADGROUP fails as a unit on NOGROUP**: the
  lifecycle loop reads `agent:lifecycle` + `agent:notify` in one call;
  if the group is missing on *either* stream, Redis rejects the whole
  command and nothing is read from the healthy stream either. `DEL` of
  a stream (e.g. the emergency Redis-full runbook) deletes its groups,
  and a later XADD recreates the stream *without* them — so the
  NOGROUP self-heal in `consumeLoop` must re-ensure the group on BOTH
  streams (it healed only `lifecycle` until Jul 2026, which would have
  wedged all lifecycle consumption forever after a notify DEL). The
  result-ingestor's NOGROUP branch handles the same trap for destroyed
  agents' result streams.
- **A half-open socket parks a blocking XREADGROUP forever — silently**:
  managed Redis behind a shared proxy (Redis Cloud, Upstash) can drop a
  connection without sending a FIN. The socket stays open from Node's
  side, and with `maxRetriesPerRequest: null` the in-flight blocking
  XREADGROUP never settles and never emits `'error'` — so the consume
  loop awaits a promise that will never resolve. There is nothing in the
  logs: no error line, no reconnect, just a consumer that stops issuing
  reads. Diagnose from Redis, not from the server: `XINFO CONSUMERS
  <stream> <group>` shows `idle` climbing without bound (observed Aug
  2026: `agent:lifecycle` and every `:result` consumer at 52 minutes
  idle while a *sibling connection* in the same process — the
  since-retired background-task reader — sat at 2s). The tell is
  per-connection, not per-process: the
  server is alive and `_cmd` still works, so health checks pass while
  every machine shows offline and the sidecars poll happily. Left alone
  it never self-heals, and MAXLEN keeps trimming heartbeats the stuck
  consumer will never reach (lag 503 against a 502-entry stream).
  `RedisService` now defends in three layers — `keepAlive` (kernel-level
  probes), `socketTimeout` (destroys a data-starved socket so ioredis
  reconnects; MUST exceed the longest BLOCK window of 5s plus RTT, or it
  kills healthy blocking reads), and `blockingTimeout` +
  `blockingTimeoutGrace` (client-side deadline that resolves the promise
  with `null`, the shape every loop already reads as "nothing this
  cycle"). Keep the grace well above ioredis's stock 100ms: the deadline
  is BLOCK + grace, and a *spurious* fire abandons a batch Redis already
  moved into the PEL, stranding it permanently. Do not read
  `blocked_clients` from `INFO` on Redis Cloud when investigating this —
  see the "`blocked_clients` is a phantom" gotcha.
- **`blocked_clients` from `INFO` is a phantom on Redis Cloud — don't
  size anything off it**: the Enterprise proxy reports a value that does
  not track real blocked clients. Verified empirically (Aug 2026):
  adding six genuinely blocked clients moved `connected_clients` by
  exactly +6 while `blocked_clients` stayed pinned at 16 across ~40
  minutes of sampling, through every connection add and release. It is
  dangerously easy to add it to `connected_clients`, land on exactly
  `maxclients`, and conclude the fleet is out of connections — a false
  positive that sends you tuning pool caps during an unrelated outage.
  `connected_clients` is accurate and is the only number to trust
  against `maxclients`; `rejected_connections` is the ground truth for
  whether the cap is actually being hit. Same caution applies to
  `CLIENT LIST`, which returns only the issuing proxy thread's clients
  (14 rows while the counters described the whole database).
  **`INFO used_memory` is unreliable on the same instance**, for the same
  proxying reason — it has been observed frozen at a stale figure while
  the database was actually filling toward eviction. Size memory against
  the Cloud dashboard or the sum of per-key `MEMORY USAGE`, never
  `INFO`. Worth knowing before you debug a fill-up: the one number that
  looks authoritative is the one that will mislead you.
- **MAXLEN caps entry COUNT, not bytes — one fat chunk can blow the
  whole budget**: the `streamMaxLen` caps above bound the *number* of
  entries, so the memory model silently assumes each entry is small
  (deltas, short tool output). It isn't always: a chunk that echoes a
  large tool result — e.g. an MCP tool like Penpot's `generateMarkup`
  returning ~1 MB of SVG per call, relayed whole as a
  `progress`/`content=mcp_tool_call` chunk — can sit at ~1 MB/entry. At
  500 entries that's a *half-gigabyte* budget on one
  `machine:{id}:cli:{type}:result` stream, well within the count cap.
  This is exactly what OOM'd the
  30 MB prod Redis once (one Penpot session → a 10 MB result stream →
  eviction → all sidecars dropped). Redis has **no byte-based MAXLEN**,
  so the only real fix is at the producer: cap oversized `content`/`meta`
  before `XADD`. **Deferred by decision** — a producer-side byte-cap
  (truncate a chunk's payload past ~128 KB with a marker) is lossy for
  the *display copy* of huge tool blobs (the answer `delta`s are never
  touched, and the CLI keeps the full result in its own model context,
  so it's a transcript-fidelity tradeoff, not a correctness one). Revisit
  if MCP/tool-heavy sessions keep pressuring Redis. Emergency reclaim
  while it's unfixed: `XTRIM <big>:result MAXLEN <small>` (safe — the read
  path is Postgres, not Redis).
- **Runner streams are per machine × CLI, not per session — no
  per-entity churn**: `machine:{id}:cli:{type}:{cmd,result}` streams are
  keyed by the machine and the installed CLI, both long-lived, so nothing
  creates or destroys a stream per session/project (the old per-agent
  `agent:{id}:*` streams that had to be `DEL`-reclaimed on destroy are
  gone with the Agent entity). The result-ingestor still self-heals a
  transient `NOGROUP` (e.g. after an emergency `DEL` in the Redis-full
  runbook) via its `NOGROUP` branch → immediate `refreshStreams`.
- **Lifecycle PEL is reclaimed on boot, not leaked across restarts**:
  the `server-lifecycle` consumer reads with `'>'` under a fixed name
  (`server-1`), so entries delivered-but-unacked when the server
  crashes/OOMs are never redelivered and pile up in the PEL forever (seen
  live: 3,200+ phantom pending after an OOM, unreclaimable once MAXLEN
  trimmed the underlying entries). `MachineService.reclaimStalePending`
  runs before the consume loop starts, draining this consumer's own
  pending list (`XREADGROUP … 0` → `XACK`) — it drops them rather than
  replaying (replaying stale heartbeats would flap dead machines online;
  the sidecar re-sends every 5s anyway). The steady-state loop already
  acks every entry, so the leak was purely the restart path. The group
  spans both `agent:lifecycle` and `agent:notify`, so the reclaim
  drains both streams' PELs.
- **`agent:notify` rollout order is server-first**: the server keeps
  accepting `fs-changed` / `git-changed` on `lifecycle` (shared handler
  switch), so old sidecars work against a new server indefinitely. The
  reverse skew degrades: a new sidecar publishing nudges to
  `agent:notify` against an old server finds no consumer group there,
  so nudges are silently dropped (file tree / commit panel fall back to
  manual refresh) and the orphan stream idles at its 2000-entry cap
  (~300 KB) until the server upgrade creates the group. Nothing
  breaks, but deploy the server before triggering sidecar updates.
- **stream-json drift**: each CLI's NDJSON event shape changes between
  versions. The line mappers (`mapClaudeLine` in `claude_code.go`,
  `mapCursorLine` in `cursor_cli_mapper.go`) are
  defensive — unknown events fall through as `progress` chunks rather than
  crashing. Codex has NO line mapper: it speaks the app-server JSONL
  protocol, so drift there surfaces as unhandled *notifications*
  instead — see the codex app-server note under `adapter/`. For `system` events, the unknown-subtype fallback is
  **deliberately visible** (Content `"system"` → italic row in the
  activity timeline): that junk row is the observability breadcrumb that
  tells us a new subtype appeared and needs explicit handling. Don't
  "fix" it by making the fallback content-less — special-case known-noisy
  subtypes individually instead (as done for `thinking_tokens`,
  `task_notification`, `api_retry`, `vcs_state_changed`,
  `code_change_published` and `dev_intent`).
  `TestMapClaudeUnknownSystemSubtype`
  (`claude_code_test.go`) pins the visible fallback — if you ever find
  yourself making it content-less, that test is what should stop you.
  *Worked example of the breadcrumb doing its job:* a burst of "system"
  rows in a release session on `claude` 2.1.217 turned out to be two
  subtypes added since 2.1.210 (`vcs_state_changed`,
  `code_change_published`), both below. Method, if it happens again: the
  session transcript (`~/.claude/projects/<slug>/<id>.jsonl`) does **not**
  record `system` events — they're synthesized at the output layer — so
  diff `strings` of the two `~/.local/share/claude/versions/<v>` binaries
  for `type:"system",subtype:"…"` instead. In `-p` mode the CLI drains its
  event queue to stdout **unfiltered** (the interactive REPL bridge
  applies an allowlist), so the sidecar sees strictly more subtypes than
  the interactive UI does.
  *Faster first step, learned on `dev_intent` (2.1.278):* the binary
  tells you what a subtype MEANS, but the live runner result stream
  tells you which one actually fired and with what payload — the whole
  event rides in the fallback chunk's `meta`. `XRANGE machine:{mid}:cli:
  claude-code:result - +` and filter `kind == "progress" && content ==
  "system"`; the machine id and bus credentials are in
  `~/.config/argus/sidecar.json`. Postgres has it too and keeps it
  forever, but the stream needs no server credentials — at MAXLEN 500 it
  holds roughly the last hour on a busy machine, so do this while the
  report is fresh. Then take the subtype to the bundle: `grep -abo
  'type:"system",subtype:"<name>"'` for a byte offset and `dd bs=1
  skip=<offset-N> count=<M>` a window around it (repeated greps over
  ~234 MB time out). Reading the emitter is what distinguishes a
  once-per-session event from a once-per-turn one — see `dev_intent`
  below, where that distinction is the entire finding.
- **`api_retry` (Claude Code)**: `{"type":"system","subtype":"api_retry",
  "error_status":502,"attempt":N,"max_retries":10,"retry_delay_ms":…}`
  fires when an API call fails retryably and the CLI is backing off; it
  can fire several times per turn during API incidents. Mapped to a
  **content-less** `progress` chunk (full event in `meta`) so it doesn't
  render as a junk "system" row. No UI affordance yet — a future
  improvement could read `meta` to show "retrying N/10" while the turn
  stalls in backoff.
- **`vcs_state_changed` (Claude Code ≥ 2.1.217)**:
  `{"type":"system","subtype":"vcs_state_changed","kind":"commit"|"push"|
  "merge"|"rebase","cwd":"…"}` — the CLI classifies git/gh operations it
  observes in **its own Bash tool output** and emits one event per kind,
  so a single compound command fires several (`git checkout dev && git
  merge --ff-only main && git push origin dev` → `merge` + `push`).
  Payload-free by design: it says the repo changed, not what it changed
  to. Mapped to a content-less `progress` chunk with
  `meta.contentType="vcs_state_changed"` + `kind`/`cwd`, and **nothing
  else** — it is silenced, not consumed.
  **Design decision, considered and rejected (2026-07-24):** wiring this
  to a `git-changed` nudge so the dashboard reacts to `git push` (which
  `gitWatcher` structurally cannot see — a push moves
  `refs/remotes/<remote>/…`, and the watcher only watches `.git/HEAD` +
  `.git/refs/heads/`). Rejected on three counts, and the reasoning is
  worth keeping because the idea is tempting:
  1. **Refs on disk are the source of truth; this event is a claim.**
     It's the CLI's classification of its own shell output, not an
     observation of the repository. `gitWatcher` stays the single
     producer of `git-changed`.
  2. **It's attributed to the wrong directory.** `cwd` is the *session's*
     dir, not the mutated repo's — a turn running `git -C ../other push`
     emits `kind:"push"` with the session's cwd, nudging a repo that
     didn't change. A false positive the watcher cannot have.
  3. **The overlap is total where it matters, and the gap is empty.**
     Every kind the dashboard renders (commit / merge / rebase) already
     moves a ref `gitWatcher` sees. The one kind it uniquely catches —
     `push` — changes nothing the git panel displays: `git.go` puts
     ahead/behind explicitly out of scope, and `GitLogPanel` renders
     branch + short SHA + commit list, none of which a push alters.
  If ahead/behind ever lands in `GitStatus` (cheap now — `ReadGitLog`
  already shells out, so it's one `git rev-list --left-right --count
  @{u}...HEAD`), revisit (1) and (2) *first*: the honest fix is probably
  for `gitWatcher` to also watch `refs/remotes/`, not to trust the CLI's
  self-report. Remaining wire gotchas either way: `kind` is an **open
  set** (treat unknown values as "something changed"), and detection is
  best-effort — dry runs excluded, and a backgrounded command whose
  confirming output hadn't printed emits nothing.
- **`code_change_published` (Claude Code ≥ 2.1.217)**:
  `{"type":"system","subtype":"code_change_published","provider":"github",
  "url":"…/pull/36","repo":"owner/name","identifier":"36"}` — fires when
  the harness binds the session to a pull/merge request, on creation
  **and** on every later contribution (`gh pr edit/close/ready`, `gh pr
  checkout`, or a plain push to a branch with an open PR). It repeats for
  the same URL many times per session (11× in the session that surfaced
  it), so it is idempotent rebinding, not a create — dedupe downstream.
  Mapped to a content-less `progress` chunk carrying the four fields in
  `meta`. No UI affordance yet; the obvious one is a PR link in the
  session header. *Gotcha:* the fields are **scraped from captured
  command output** (last PR-shaped URL printed), which can include hook
  output or a file the same command catted — a display hint, not a
  verified identity. Never send credentials to `url` on its strength;
  `provider` is an open set too.
- **`dev_intent` (Claude Code ≥ 2.1.278) fires on EVERY turn, ahead of
  that turn's `init`.** `{"type":"system","subtype":"dev_intent",
  "kind":"ios_app","trigger":"xcode_project"}` — the CLI's classification
  of what kind of development the conversation is doing, and nothing
  else: no state to reconcile, no path to route, no id to bind. Mapped
  content-less with `meta.contentType="dev_intent"` + `kind`/`trigger`,
  i.e. silenced, not consumed.
  **Why it repeats, which is what makes it worth mapping.** Two emitters
  exist. The one we see folds over assistant `tool_use` / user
  `tool_result` blocks and fires when an evidence PAIR completes — for
  `ios_app`, a `.swift` file **written or edited** (Reads don't count)
  plus one of `uikit_import` (`import UIKit` / `.iOS(` in a write's
  content), `xcode_project` (`SDKROOT = iphone*`, `IPHONEOS_DEPLOYMENT_
  TARGET`, `TARGETED_DEVICE_FAMILY` in a tool result) or `ios_command`
  (`simctl`, `-sdk iphonesimulator`, `platform=iOS Simulator` in a Bash
  command); `android_app` is the mirror image. **The conjunction is
  verified, not just read off the bundle** — reproduced against claude
  2.1.278 in a scratch dir with `claude -p --output-format stream-json`:
  Read-an-Xcode-project alone emits nothing, Write-a-`.swift` alone emits
  nothing, the two together emit it. *Trap when reading such a capture:*
  in a FRESH session the `dev_intent` line can be flushed to stdout
  AHEAD of the assistant `tool_use` line that completed the pair, so the
  transcript reads as though the evidence alone sufficed. It did not —
  that is stdout ordering, not causation, and the controls above are what
  settle it. It is guarded once per
  kind per PROCESS — but every Argus turn is a fresh `claude --resume`,
  so the detector re-folds the RESUMED TRANSCRIPT at startup. Once a
  session's history holds the pair, every later turn re-emits it before
  the turn's own `init`, forever. Measured on the live fleet (Sep 2026,
  claude 2.1.278): the first emission landed mid-turn, the moment the
  first `.swift` Write completed the pair; every subsequent turn of that
  session put it at **seq 1**, so unmapped it is the permanent first row
  of the activity timeline. A sibling session in the same working
  directory never emitted it — the trigger is the session's transcript,
  not the project on disk, which is also how the second emitter is
  distinguished (it scans the workspace and reports
  `trigger:"project_scan"`; never observed in `-p` mode).
  Both fields are **open sets**: `kind` is `ios_app`/`android_app` today,
  and `trigger`'s declared enum is already wider than the detectors can
  produce (`swift_edit` / `kotlin_edit` / `java_edit` are declared but
  unreached). `uuid` is fresh per emit, so it is not a dedupe key.
- **Claude Code emits `system/init` TWICE, and the second one is a
  state-change stub** (verified against the `claude` 2.1.241 bundle).
  Both come from the same event helper, but carry very different
  payloads:
  1. **Startup init** — full context: real `cwd`, `tools`, `mcp_servers`
     with live statuses, `plugins`, `skills`, `agents`, `capabilities`,
     `memory_paths`, `betas`.
  2. **Bridge state re-announce** — a *stub*: `cwd: ""`, `tools: []`,
     `mcp_servers: []`, no `memory_paths`/`betas`. Carries only `model`,
     `permissionMode`, `fastModeState`, `fastModeDisabledReason` and
     `effort` (plus commands/agents/skills), under a fresh `uuid`.

  The re-announcer fingerprints
  `[model, permissionMode, fastModeState, fastModeDisabledReason, effort]`
  and fires **only when that tuple changes** — which is why a short
  throwaway session never reproduces any of the symptoms below: nothing
  changes, so it stays quiet. One mechanism, three consequences:
  - **The `[1m]` model-line flip.** `[1m]` is a CLI flag alias, not an
    API model id. Startup init can report `claude-opus-5[1m]` while the
    re-announce reports plain `claude-opus-5` at the same `.model` path
    `parseModel` probes; both clients are latest-match, so the later
    (suffix-less) value wins. Judged **cosmetic and accepted** — don't
    open a fix for it unsolicited. It stopped mattering for the context
    ring once `contextWindow.ts` grew a dedicated Opus 5 entry, since
    both id shapes now resolve to 1M.
  - **Duplicate "session initialised" rows** within one turn's activity
    timeline: `claude_code.go`'s `system`/`init` branch emits that fixed
    string per init with no once-guard, so both render. Unfixed. Note
    nothing in Argus duplicates it — the timeline is 1:1 over chunks, the
    store dedupes by chunk id, `ResultChunk.id` is a unique PK, and
    command redelivery is impossible (both readers use `">"`, never the
    PEL).
  - **A chunk arriving after its own turn finalized** — see the
    idempotent-live-branch gotcha above, which this is producer #1 of.

  **Not a data-integrity problem.** `publishExternalIDOnce` in the
  sidecar runner and write-once `setExternalId` on the server both stop a
  second init repointing the resume anchor. That the once-guard exists at
  all is the tell: someone anticipated a repeat init and covered the
  functional chunk but not the display one.
  **If you fix the duplicate row, make it content-aware, not a blunt
  once-guard.** The stub is a real signal (effort / fast-mode /
  permission changed), it just isn't a session initialisation — detect it
  via `cwd === ""` / empty `tools` and either drop it or map it to a
  distinct state-change chunk, keeping the model update flowing so the
  picker stays accurate. Any once-flag must be **per-`Execute`**, never a
  field on the shared adapter struct, or it suppresses the init on every
  later turn.
  *Technique worth reusing:* the CLI is a single ~340 MB bundle under
  `~/.local/share/claude/versions/<v>`, and grepping it repeatedly times
  out. Get a byte offset once (`grep -a -b -o 'subtype:"init"'`) and `dd`
  a window around it — that is how both emitters and the fingerprint
  logic were found.
- **Extended thinking (Claude Code)**: newer `claude` emits two distinct
  thinking signals, handled in `mapClaudeLine`:
  1. `{"type":"system","subtype":"thinking_tokens","estimated_tokens":N,
     "estimated_tokens_delta":D}` — fires repeatedly (~every 150 tokens)
     while the model reasons. Mapped to a **content-less** `progress`
     chunk with `meta.contentType="thinking_tokens"` +
     `meta.estimatedTokens`/`estimatedTokensDelta`. Content-less so it
     never renders as a junk row; the web (`ActivityPill`) reads the
     running max from `meta` to show a live "🧠 N" counter in the capsule
     while the turn is running. *Gotcha:* before this was handled, the
     event fell through and surfaced as a literal "system" progress row.
  2. `thinking` / `redacted_thinking` content blocks on `assistant`
     messages (text in the `thinking` field, **not** `text`). Mapped to a
     `progress` chunk with `meta.contentType="thinking"` (+ `redacted:true`
     for the encrypted variant). Deliberately **not** a `delta` chunk:
     post-tool deltas get concatenated into the visible final answer by
     `splitDeltas`, so emitting reasoning as a delta would leak private
     thinking into the reply. The web renders these as labelled "Thinking"
     rows in the activity timeline. Cursor CLI (`mapCursorLine`) does not
     yet mirror this. *Big gotcha (verified empirically against `claude`
     2.1.167):* on **Opus 4.7/4.8** the API defaults to
     `thinking.display: "omitted"`, so the `thinking` field arrives
     **empty** with only a `signature` (the multi-turn/tool-use
     verification token, not reasoning text). On **Opus 4.6 / Sonnet 4.6**
     the default is `"summarized"` and the field is populated. Claude Code
     inherits the model's default, exposes no CLI flag to override it, and
     the sidecar only wraps the CLI — so it cannot force summarized
     thinking. Net: the `thinking_tokens` counter works on every model,
     but "Thinking" text rows only populate on models that return
     summarized thinking (run the agent on 4.6/sonnet-4.6 to get them).
     The empty block is expected, not a bug; the `if s != ""` guard
     suppresses it so no blank rows render.
- **Task tools (Claude Code ≥ 2.1.x)**: newer `claude` plans with
  `TaskCreate`/`TaskUpdate`/`TaskList` instead of `TodoWrite`. Unlike
  `TodoWrite` — where every call carried the FULL todos array in its
  input — these are **incremental**: `TaskCreate` input is one task's
  `{subject, description, activeForm?}` and the assigned id appears
  *only in the result text* (`"Task #7 created successfully: …"`);
  `TaskUpdate` is `{taskId, status?, subject?, …}` with statuses
  `pending|in_progress|completed|deleted` (deleted = permanent removal);
  `TaskList` results are plain text lines `#1 [in_progress] Subject`
  with optional `(owner)` / `[blocked by #N]` suffixes, or
  `"No tasks found"`. `taskListState`
  (`packages/sidecar/internal/adapter/claude_tasks.go`) replays this
  traffic — stash the tool_use, apply at the matching *successful*
  tool_result — and the mapper follows each task result with a
  **synthesized full-list TodoWrite chunk**
  (`meta.tool="TodoWrite"`, `meta.synthesized=true`,
  `meta.id=<tool_use_id>+":todos"`) so `TodoWindow` renders both
  generations of the tool through one code path. Subjects learned from
  tool *inputs* are authoritative; subjects parsed from `TaskList`
  output are best-effort (the owner suffix is not strippable without
  ambiguity) and never overwrite them. A `TaskList` resync also heals
  the post-`--resume` case where tasks predate the sidecar run; until
  then an update to an unknown id renders a `Task #<id>` placeholder.
  The raw `TaskCreate`/`TaskUpdate`/`TaskList`/`TaskGet` pills are
  hidden from the activity timeline (`isDedicatedPanelTool` in
  `ActivityPill.tsx`) since the synthesized snapshot already drives the
  panel. All shapes verified empirically against `claude` 2.1.170.
- **File-edit diffs**: every adapter (Codex, Claude Code, Cursor CLI)
  shares the snapshot-then-diff machinery in
  `packages/sidecar/internal/adapter/filediff.go`. The flow is uniform:
  on the tool *start* event the adapter calls
  `state.RememberBefore(toolID, absPath)` to snapshot the file, and on
  the matching tool *result* event it calls `state.BuildDiff(toolID,
  kind)` which re-reads the file and returns a unified diff. The diff
  is emitted as the result chunk's content with `meta.isDiff: true`,
  which the web UI renders with per-line colors via the shared
  `components/ui/DiffBlock.tsx` (used both inline in `ToolPill.tsx` and,
  aggregated per file for the last turn, in `DiffPane.tsx`). Snapshots are scoped to a single Execute() and use
  256 KiB / NUL-byte / 400-line caps to keep payloads sane. If a
  snapshot fails (binary, too big) we silently fall back to the
  adapter's plain-text result. When adding a new adapter, identify
  its file-modifying tools (see `isFileEditTool` in `claude_code.go`
  for the canonical list) and call the same two `fileEditState`
  methods — do **not** re-implement diffing per adapter.
- **Attachments are two separate problems; S3 only solves one**. A file
  attached to a turn has to (a) be *persisted* so the transcript
  re-renders it, and (b) be *delivered* to the **sidecar host's disk** so
  the CLI can read it — the CLI runs on the sidecar's machine, not the
  server. S3/MinIO handles (a). For (b) the sidecar pulls each file over
  **HTTP from the server** (the server is the S3 gateway), NOT directly
  from MinIO — because Argus sidecars run on arbitrary remote hosts that
  typically can't reach a cluster-internal bucket, but already reach the
  server. The bytes **never ride Redis**: only `Command.attachments`
  refs (id/filename/mime/size/token) travel the runner cmd stream, so the
  MAXLEN-trimming gotcha doesn't apply. If you ever want the sidecar to
  pull presigned-direct from S3 (server out of the byte path), gate it on
  the bucket being reachable from every sidecar host.
- **Image vision is uniform-prompt-path + one per-adapter native input**. The
  cross-adapter floor is the prompt preamble: every agentic CLI opens a
  file whose path it's told, and — verified empirically against the real
  CLIs — `claude -p` over stdin **and** `cursor-agent -p` attach a
  path-mentioned image as *vision* (not just a text read). Codex is the
  one exception: Codex needs a native image input for vision (a bare path
  mention can be read as text), so `codex.go` adds a `localImage` item to
  `turn/start.input` for every `image/*` attachment with a `LocalPath`. When
  adding an adapter, you get file access + (claude-style) image vision
  for free via the preamble; only wire a native image flag if that CLI
  has one. (Claude's *Read tool* is unreliable for images — several
  upstream issues — but we never depend on it; the path-in-prompt route
  is the documented, working one.)
- **`ShowAll` is a DISPLAY switch, never a traversal switch** (`fs.go`).
  The "show gitignored" eye toggle used to disable the matcher outright,
  which left every entry flagged `Gitignored: false` — and the BFS's
  descent guard keys on exactly that flag. So flipping the toggle sent a
  depth-3 prefetch straight into `node_modules`; one pnpm `.pnpm`
  directory (~1.2k entries to read + stat) overran the server's
  `FS_LIST_TIMEOUT_MS = 5000`, and the panel reported **"agent did not
  respond — the machine may be offline"** even though the sidecar was
  alive and still walking. The index is now built unconditionally and
  `ShowAll` only decides whether an ignored entry is filtered OUT of the
  listing. An ignored subtree stays reachable by requesting it *by
  path* — the guard gates enqueueing children, not the requested root —
  so a depth-N request inside one self-limits to a single level. Note
  the toggle still costs a refetch: ignored entries are dropped
  server-side, so the client has nothing cached to reveal.
- **gitignore is per-directory, and the matcher must be too**
  (`internal/machine/gitignore.go`). The sidecar honors a `.gitignore`
  in EVERY directory, not just the workingDir root. It used to read only
  `<root>/.gitignore`, which silently ignored this repo's own
  `apps/ios/.gitignore` and `site/.gitignore` — so `DerivedData/`,
  `.build/`, `xcuserdata/` and `.astro/` were listed as ordinary files
  *and* handed one fsnotify watch per directory inside them. On a
  machine with an active Xcode build that is thousands of watch
  descriptors against `max_user_watches` (the EMFILE path in
  `fswatch.go`), plus an `FSChangedEvent` for every build write. It hid
  for so long because the root file covers the universal junk and an
  unslashed pattern matches at any depth, so `node_modules/` did reach
  `apps/web/node_modules/` — only *subdir-specific* rules fell through.
  `ignoreIndex` scopes patterns by the directory their file was found in
  (go-git's "domain"), memoizes each directory's accumulated slice, and
  reads a `.gitignore` only when something asks about that subtree.
  **Do not switch it to go-git's own `ReadPatterns`**: that recurses the
  entire tree — `node_modules` included — hunting for ignore files, and
  the lister builds an index per request, so it would put a full-tree
  walk in front of every click.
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
- **Attachment lifecycle is keep-for-session; S3 orphans are a TODO**.
  Files stay under `.argus/uploads/` and in S3 for the life of the
  session so `--resume` turns can re-reference them. Deleting a command
  removes the `Attachment` rows but the service only best-effort deletes
  the S3 object on the upload-failure
  path — a periodic orphan sweep (objects whose row is gone, and unlinked
  `commandId IS NULL` uploads abandoned before send) is a follow-up.
- **Live file tabs (frontend)**: an open file tab re-reads itself when a
  CLI writes the file. Entirely client-side — the signal already ran end
  to end, `FileViewer` just cached forever (`if (cached) return`).
  `fsWatcher` fires on content edits, not only create/delete: verified
  against the real watcher that an in-place rewrite, an atomic
  write-temp-then-rename, AND a 5-write burst each produce exactly one
  debounced dir nudge.
  Flow: `fs:changed` → `useFileTabAutoRefresh` (mounted in `SessionPanel`)
  → `fileTabsStore.invalidateDir` bumps `revisions[key]` for every open
  tab in that dir → the bump is in `useFetchFileContent`'s dep array,
  which is what re-reads the file.
  **The traffic budget is the whole design.** `fs-read` responses ride
  the byte-capped `lifecycle` stream (MAXLEN 500 *entries*, ≤1 MB each,
  shared with heartbeats on a ~30 MB Redis) — the same budget the
  "Redis fills up" incident blew. Four things bound it, and none are
  decoration:
  1. Only the FOCUSED tab's `FileViewer` is mounted (`SessionPanel`'s
     `activeFile ? <FileViewer/> : <StreamViewer/>`), so at most one file
     per dashboard is ever in flight. Background tabs just carry a bumped
     revision and re-read when you click them.
  2. `contents[key]` records the `revision` it was read at, so
     re-focusing a tab does NOT re-read. Drop that and tab switching
     itself becomes fs-read traffic.
  3. A 400 ms trailing debounce on top of the sidecar's own 250 ms.
  4. Nothing invalidates while `document.hidden`; dirs stay pending and
     flush on the way back to visible.
  Known-and-accepted: `fs:changed` is DIRECTORY-granular (the sidecar
  drops the filename), so a sibling write refreshes your file too. Making
  it exact means putting the basename on the wire across sidecar +
  shared-types + server + web + iOS — considered and deferred, since (1)
  already bounds the cost and the fallback path such a change would need
  is exactly today's behaviour.
  UX rules the implementation must keep: refresh is
  stale-while-revalidate (never flip a readable file to a spinner —
  `TextViewer` deliberately does not `setHtml(null)` on re-highlight);
  `scrollTop` is captured before the swap and restored in a *layout*
  effect; a cited `line` re-applies its marker on every re-highlight but
  only re-scrolls when the citation itself changed; and a FAILED refresh
  keeps the last good render rather than showing an error, because an
  atomic rename leaves a window where the path briefly doesn't resolve.
- **Live file tabs, iOS side**: same feature, different shape, because
  `FilePreviewSheet` is a MODAL SHEET with no cache — `@State result`
  dies on dismiss and only one file is open at a time. So none of the
  web's `revisions` / stamped-content bookkeeping is needed; the "only
  the focused file refetches" bound is structural. Three iOS-specific
  problems it does have, none of which are transcription:
  1. **`FSChangedPayload` has no timestamp** (`{path, machineId,
     workingDir}`) and is Equatable, so two consecutive writes to one
     directory are an identical value and `.onChange(of:)` — which fires
     only on inequality — swallows every repeat. Observers watch
     **`AppModel.fsChangeSeq`** and read the **`fsChanges`** batch. This
     also silently affected the inspector's file tree before the counter
     existed. *Second-order gotcha, found on device:* the counter must
     advance once per FLUSH, not per event. Bumping it per event let a
     burst advance it several times inside one SwiftUI frame, which
     trips the runtime fault `onChange(of: Int) action tried to update
     multiple times per frame`. `AppModel.scheduleFSFlush` accumulates
     into `pendingFSChanges` and publishes once per **time window**, so a
     burst is one observable update carrying every changed directory —
     which is why consumers iterate a batch instead of reading a single
     latest payload. A bare `Task { @MainActor in … }` hop is NOT a
     window and does not fix this: the event pump is
     `for await event in stream.events`, so every iteration is already a
     suspension point and a hop-scheduled flush just interleaves with the
     buffered events — one publish per event, fault unchanged. Cost a
     full device round trip to learn.
  2. **The project room is often not joined when the sheet opens.** Only
     `InspectorPane` joined it, and the inspector is
     `.inspector(isPresented:)` — routinely closed on iPhone. But the
     sheet also opens from chat citations / FileChips in `SessionView`,
     where nothing else holds the room. The sheet now joins it itself,
     which is only safe because `StreamClient` refcounts (below).
  3. **`TextFileView` highlighted only on appear** (bare `.task`), so a
     refreshed file would render new text under the OLD file's colors —
     content and highlight are two separate arrays here, unlike the
     web's single shiki HTML blob. Now `.task(id: HighlightKey)`, which
     also folds in the former separate colorScheme observer.
  Scroll is held via `.scrollPosition(id:)` + `.scrollTargetLayout()`
  (iOS 17) rather than the web's `scrollTop` capture/restore.
  **Debounce windows on both clients are NON-RESTARTING, and that is
  load-bearing.** `schedule()` (web) and `scheduleRefresh()` (iOS) both
  early-return when a window is already open, rather than cancelling and
  re-arming. A restarting trailing debounce STARVES under exactly the
  conditions this feature exists for: the sidecar emits about every
  250 ms while an agent edits, the window is 400 ms, so every nudge
  would cancel the pending read and the refresh would only land once
  editing stopped — presenting as "auto-refresh doesn't work at all".
  The iOS port originally cancelled-and-re-armed and had precisely that
  symptom; if you touch either debounce, keep the early return.
- **Project WS rooms are refcounted on BOTH clients** — `lib/ws.ts` on
  web, `StreamClient` on iOS (`projectRooms: [ProjectRoomKey: Int]`,
  replayed by `rejoinProjectRooms()` from `AppModel`'s `.connected`
  handler). iOS deliberately does NOT replay from the socket's own
  connect callback: SocketIO is a `@preconcurrency` import so those
  closures run outside the actor and must only touch `continuation` —
  which is why every other handler in that file does exactly that.
  `ProjectRoomKey` is a file-scope Hashable struct, not nested in the
  `@MainActor` class (nested types inherit that isolation, which fights
  `Sendable`) and not a joined string (`("a","b/c")` and `("a/b","c")`
  would collide). Details of the web side:
- **Project WS rooms are refcounted (`lib/ws.ts`)**: `joinProject` /
  `leaveProject` count holders and only emit `subscribe:` /
  `unsubscribe:project` at the 0↔1 edges. Socket.io's `leave` is not
  refcounted, so the first unmounting holder used to kick the socket out
  of the room and silently starve the others of `fs:changed` /
  `git:changed`. This was latent — `ContextPane` renders FileTree /
  GitLogPanel as mutually exclusive tabs, so only one ever held a room
  — and went live the moment `useFileTabAutoRefresh` added a
  holder that has to outlive the Files tab. The same map is replayed on
  `connect`: rooms are per-CONNECTION, and nothing re-joined them after a
  reconnect, so a network blip used to stop live updates until the
  subscriber happened to remount. `resetSocket` clears the map — every
  holder is an effect that re-joins on its next mount, and a surviving
  count would suppress that.
- **Attachment viewing is unified with the file tree (frontend)**: a sent
  attachment opens as a `FileViewer` **tab** on double-click — same
  gesture and destination as the Files panel, not a floating modal.
  `fileTabsStore.OpenFile` is a `file | attachment` union; `openAttachment`
  keys tabs `att:<id>`. `FileViewer` renders both sources through the
  shared `FileContentView` (text / markdown / HTML / image / binary);
  attachments add a PDF-in-iframe path and fetch text-like files over HTTP
  from the tokenized url (image / PDF render straight from the url).
  Opening a tab swaps `StreamViewer` out, which used to snap the chat to
  the bottom on close — `StreamViewer` now records `{top, atBottom}` per
  session in a module-level `scrollMemory` **inside onScroll** (NOT at
  unmount: a tearing-down node reports `scrollTop`/`clientHeight` as ~0,
  which reads as "at bottom" and corrupts the saved position) and restores
  it on remount. The composer's pre-send image chips keep a quick
  `ImageLightbox` (floating zoom) — an unsent file has no session tab to
  open into.
- **Token-level UI re-render**: `StreamViewer` concatenates all `delta`s
  into a single string per command and re-renders that block on every chunk.
  This is fast enough up to a few hundred KB; if you hit perf issues,
  switch to an append-only DOM strategy.
- **Auth on the WS handshake**: the JWT is read from `auth.token`. We don't
  ship per-event RBAC yet — anyone with a valid token sees everything.
- **`getSessionChunks` re-fetch on reconnect**: the client passes
  `afterSeq=lastSeq`; the server's REST endpoint hits Postgres, not Redis,
  so it works even after Redis stream trimming.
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
- **Terminal == remote shell access**: ticking "attach interactive
  terminal" when creating a project/session lets *any* dashboard user
  spawn shells on that host as the sidecar daemon's UID. Treat this as
  equivalent to handing out SSH; only
  enable on hosts where every dashboard user is trusted to that level.
  Hardening hooks: the sidecar enforces a `shells` allowlist and a
  `maxSessions` cap; the server REST/WS layer requires JWT, scopes
  terminals to the opening user (`requireOwned`), and the `Terminal`
  table is an audit trail (open/close timestamps, exit codes).
- **Terminal latency budget**: terminal traffic flows
  browser → server-WS → **sidecar link (WS)** → sidecar → PTY →
  sidecar → **sidecar link (WS)** → server → browser-WS. Keystroke
  echo on a local host measures ~2 ms p50, ~6 ms p99 — usable for
  full-screen TUIs (`vim`, `htop`, `less +F`). The previous
  Redis-Streams transport measured 50-150 ms p50 on Upstash (regional),
  which is why the direct link exists. Commands and session results
  still ride Redis Streams — those don't sit on the hot path and
  benefit from Streams' durability/replay semantics. If you ever need
  to re-introduce a Redis fallback for terminals, wire it behind a
  config flag in `TerminalService.open/input/resize/close` and keep
  the frame kinds identical.
- **Sidecar link authentication**: the `/sidecar-link` WS uses a
  shared-secret token (`SIDECAR_LINK_TOKEN` on the server, recorded by
  `argus-sidecar init --token` on the sidecar side). If the server env var is empty the
  endpoint accepts any caller — fine for local dev, loudly logged on
  boot, **do not** ship that way. The token is compared with plain
  string equality; it only protects against external attackers
  reaching `/sidecar-link`, not against a compromised sidecar host
  (which trivially has shell access anyway).
- **Sidecar link drop semantics**: when a sidecar's WS drops, the
  server force-closes every `opening|open` terminal for that machine
  with reason `"link disconnected: ..."`. We do NOT try to resume
  PTYs across reconnects — the bytes buffered on the sidecar side
  during the outage would desync from the browser's xterm state and
  the rehydration logic is not worth the complexity. Users just
  re-open a terminal when the sidecar comes back.
- **Terminal transcripts are not persisted**: the `Terminal` row stores
  metadata only — never the keystroke/output transcript. Adding one
  would balloon storage fast and risks capturing secrets typed into the
  shell. If you need replay, add a separate, opt-in `TerminalTranscript`
  table gated behind a per-project flag (mirror the existing
  `Project.supportsTerminal` plumbing).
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
- **Remote sidecar update — restart mode is auto-detected, not chosen**:
  the dashboard's `Update sidecar` action publishes
  `update-sidecar` on the host's Redis control stream. The sidecar
  re-uses `internal/updater` to fetch + verify + atomically rename
  the new binary (sweeping any retired `argus-bg` companion it finds
  next to itself — sidecars from before that removal log one harmless
  `argus-bg refresh skipped` line when they update, because their
  best-effort companion fetch finds no such asset any more), then
  picks one of three handoff strategies *itself* based on environment
  hints — the server has no say:
    - **`self`**: nothing supervises us. The daemon `syscall.Exec`s
      the freshly installed binary in-place. PID stays the same and
      the `flock(2)` hold on the pidfile is preserved across `exec`
      (BSD flock semantics: the lock is per-fd, fd survives exec
      because we don't set `FD_CLOEXEC`). This is the **only**
      strategy where there's literally zero gap during which a stale
      `argus-sidecar start` could squeeze in.
    - **`supervisor`**: detected via `INVOCATION_ID` /
      `NOTIFY_SOCKET` (systemd) or `XPC_SERVICE_NAME` (launchd). The
      daemon releases the pidfile lock and `os.Exit(0)`s; the
      supervisor respawns the unit which picks up the new bytes.
    - **`manual`**: stdin/stderr is a TTY (a developer running
      `argus-sidecar` in the foreground). The daemon does NOT
      restart — it logs a notice and the dashboard's toast surfaces
      "restart needed" so the operator can ^C and re-run.
  Bulk-update (`POST /machines/sidecar/update-all`) walks the fleet
  sequentially and stops on the first failure so a bad release
  doesn't cascade across every host. Per-machine single-flight is
  enforced server-side (`SidecarUpdateService.machineLocks`); a
  click + bulk run targeting the same machine simply 400s the
  loser. The "update available" badge polls
  `GET /machines/:id/sidecar/version`, which is backed by a
  30-minute in-process cache of the latest GitHub release tag —
  set `GITHUB_TOKEN` on the **server** to dodge the
  unauthenticated rate limit when the badge fans out across many
  dashboards.
- **A Go bump can raise the macOS floor of the release binaries.**
  Go's linker stamps the darwin binary's `LC_BUILD_VERSION` `minos`
  with the oldest macOS that Go version supports: 12.0.0 on Go 1.25 and
  1.26, 13.0.0 from Go 1.27 (Go dropped Monterey). Nothing on the update
  path checks the host's version (not the updater, not the dashboard's
  update, not `scripts/install.sh`), so a release built on a newer Go
  is handed to every Mac. When `go-version` moves in
  `argus-sidecar-release.yml`, read that Go's release notes for a
  Ports → Darwin change and update the host list in `INSTALLATION.md`
  ("Prerequisites") in the same PR.
- **Terminal output binary safety**: PTYs emit raw bytes (escape
  sequences, control chars, partial UTF-8 across read boundaries). We
  base64-encode `data` in both directions so JSON serialization can't
  corrupt them. The xterm.js side decodes back to bytes via `atob` and
  hands them to `term.write` — do NOT try to be clever and decode as
  UTF-8 strings server-side, you'll mangle multibyte chars at chunk
  boundaries.
- **`docker-publish.yml` cache scoping**: builds are split per-image
  per-platform across native runners (`ubuntu-latest` for amd64,
  `ubuntu-24.04-arm` for arm64) — no QEMU. Each leg writes to a
  cache scope keyed by `<image>-<platform>` so the four parallel
  jobs never overwrite each other's BuildKit manifest in the GHA
  cache backend. A separate `merge` job per image then assembles the
  multi-arch manifest list with `buildx imagetools create` from the
  per-arch digests. If you ever rejoin the matrix, drop the cache
  scope back to `<image>` only or you'll silently halve cache
  hit-rate (the per-platform scopes won't be read by a combined
  build).
- **`argus-web` deletes nginx's stock `10-listen-on-ipv6-by-default.sh`
  hook; nginx binds IPv4 only.** `nginx:alpine` runs every script in
  `/docker-entrypoint.d/` before exec'ing nginx. The stock `10-` script
  adds `listen [::]:80` to `/etc/nginx/conf.d/default.conf` — but only
  after proving the file is byte-identical to the packaged one via
  `apk manifest nginx` + `sha1sum`. `deploy/web.Dockerfile` overwrites
  that file with `deploy/web.nginx.conf`, so the checksum never
  matches and the script has always been a no-op for us. It was still
  executing on every start, and a production rollout was observed
  stuck at that step, so the runtime stage now `rm`s it. Consequences:
  (1) the container listens on `0.0.0.0:80` only — on an IPv6-only or
  IPv6-primary dual-stack cluster, kubelet probes and Service traffic
  hit the pod's IPv6 address and nginx refuses them; the fix is an
  explicit `listen [::]:80;` in `web.nginx.conf`, NOT restoring the
  script (which would still no-op). (2) Our own hook keeps the `40-`
  prefix so it still runs after the surviving `15-local-resolvers`,
  `20-envsubst` and `30-tune-worker-processes` scripts. (3) Forks of the Dockerfile
  built `FROM nginxinc/nginx-unprivileged` inherit the same `10-`
  script and should keep the `rm`, but only as root: that base is
  `USER 101` and `/docker-entrypoint.d` is root-owned, so the `rm`
  (like the `chmod` beside it and `apk upgrade`) fails the build
  unless the stage switches to `USER root` and back. Such a fork also
  needs a `config.js` UID 101 can write and `listen 8080;`. The full
  list is in `helm/argus/README.md`, "Swapping the web image". The
  project builds no such variant.
- **`detectRestartMode` must use `term.IsTerminal`, not `os.ModeCharDevice`**:
  the daemon child of `argus-sidecar start` has its stdin dup2'd to
  `/dev/null`, which *is* a character device — so the original
  `(st.Mode() & os.ModeCharDevice) != 0` check classified backgrounded
  sidecars as foreground TTYs and silently demoted them to `manual`
  restart mode. Net effect: remote updates downloaded the new binary
  but the running process never reloaded. Fixed in
  `argus-sidecar-v0.1.6` by switching to the proper TTY ioctl via
  `golang.org/x/term`. Pinned by
  `internal/machine/update_test.go:TestDetectRestartMode_DaemonChildIsSelf`
  — if you ever rewrite this with a homegrown FD check, run that test
  first.
- **Sidecar version strings have a tag prefix; strip on BOTH sides
  before comparing**: the running sidecar reports its `main.Version`
  ldflag verbatim, which the release workflow injects as the full
  tag name (`argus-sidecar-v0.1.11`), so that's what lands in
  `Machine.sidecarVersion` from `machine-register`. The GitHub
  latest-tag fetch in `SidecarUpdateService.fetchLatestTag` strips
  the prefix to a bare semver. A naive
  `compareSemver(machine.sidecarVersion, latest)` compares
  `"argus-sidecar-v0.1.11"` against `"0.1.11"` — the first base
  parses as `parseInt("argus") || 0` and the comparator decides
  the sidecar is forever behind, so the badge sticks on
  "update from argus-sidecar-v0.1.11 to 0.1.11" indefinitely. Use
  `stripSidecarPrefix` (exported from `sidecar-update.service.ts`)
  on every value sourced from `Machine.sidecarVersion` or a
  lifecycle event before passing it to `compareSemver` or surfacing
  it in a UI string. The write path in `MachineService` also
  normalizes on register so newly-stored rows are bare; the strip on
  read is defense-in-depth for rows written before that landed.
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
- **Interactive controls must not render inside `<label>`** (`ui/Select`,
  adapter chips): a `<label>` implicitly associates with its FIRST
  labelable descendant, then (1) re-dispatches clicks on non-labelable
  areas to it — selecting a dropdown option re-toggled the panel open;
  clicking empty space next to the adapter chips selected the first
  chip — and (2) propagates `:hover` styling to it, so hovering blank
  field space lit up the first chip as if selected. The click half is
  engine-dependent, which made it look like a Safari bug: Blink skips
  forwarding when propagation is stopped (the panel's
  `stopPropagation` "fixed" Chrome), WebKit runs label activation as
  the click's default action and forwards regardless. Structural fix:
  the dialog's `Field` takes `as="div"` for any children that embed
  their own interactive controls (model picker, adapter chips). Keep
  it that way.
- **Model catalogs describe; they never gate**: selections pass
  through `Command.options` → adapter argv with NO validation against
  the catalog — on the server, the sidecar, or anywhere else. This is
  deliberate: it keeps stale catalogs harmless, makes the free-text
  "custom…" model id a first-class path, and matches the entitlement
  reality (Claude Code's `sonnet[1m]` is plan/credit-gated with no way
  to pre-check; a bad choice must surface as a turn error). Resist
  adding validation here when something "looks wrong" — degraded
  pass-through is the designed behavior.
- **Cursor slug parsing: at most ONE effort token, labeling only**:
  `models_cursor.go` groups cursor's ~110 flat slugs into families by
  stripping variant segments right-to-left (`fast`, `thinking`, and a
  single effort token, with `extra-high` counting as one token across
  two segments). The one-effort rule is load-bearing — `max` is an
  effort suffix in `claude-fable-5-max` but part of the *model name*
  in `gpt-5.1-codex-max-low`, and segment order flips between
  generations (`claude-opus-4-8-thinking-high` vs
  `claude-4.6-opus-high-thinking`). Crucially the parser only ever
  produces LABELS (`family`/`variantLabel`); the dispatched value is
  always the exact slug from the CLI's own list, so a parsing miss is
  a cosmetic grouping bug, never a dispatch failure. Don't "improve"
  it into slug recomposition.
- **Claude Code's model catalog is a compiled-in table**: the CLI has
  no list-models surface (no subcommand; the stream-json control
  protocol rejects `supported_models` and friends — probed on 2.1.170),
  so `models_claude.go` hardcodes the documented aliases + effort/1m
  facets. Safe because aliases track the latest models and `--effort`
  falls back gracefully, but the facet matrix should be re-checked
  against https://code.claude.com/docs/en/model-config when models
  launch. Codex's catalog command lives under `codex debug models` —
  machine-readable JSON but nominally a debug surface; the parser is
  defensive and any failure degrades to the free-text input.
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
- **GHA cache budget cap**: GitHub enforces ~10 GB of cache per repo.
  Buildx with `mode=max` writes every intermediate stage; tag pushes
  (`refs/heads/refs/tags/v*`) write under their own ref scope and are
  unreadable from `main`, but still count toward the cap. Old PR
  caches also linger forever unless explicitly deleted. When the
  effective hit-rate degrades, sweep with
  `gh api /repos/<o>/<r>/actions/caches?ref=refs/pull/<n>/merge` →
  `DELETE`.
- **A service-managed sidecar discovers zero adapters unless the unit
  sets `PATH`.** Discovery is `exec.LookPath` at boot
  (`machine/discovery.go`), and systemd hands a unit a bare
  `/usr/bin:/bin` — none of `~/.local/bin`, nvm shims, `~/.bun/bin` or
  Homebrew, which is where `claude`/`codex`/`cursor-agent` actually
  live. The symptom is not a crash: the daemon boots, registers the
  machine, and reports an empty adapter list, so the dashboard shows a
  healthy green machine you cannot create agents on. `argus-sidecar
  service install` bakes the invoking shell's `PATH` into the unit for
  exactly this reason. Watch out under `sudo`, which sanitizes `PATH`
  to `secure_path` — for a `-system` install, pass `-path` explicitly.
- **`releases.atom` lists bare tags, not just published releases, and
  carries no prerelease flag.** Both shape the updater's feed resolver.
  A tag is public the moment it's pushed but its assets only exist once
  the release workflow finishes, so the newest tag is uninstallable for
  a few minutes after every cut — the resolver probes `SHASUMS256.txt`
  per candidate and falls through to the next (`maxFeedCandidates`, 3).
  Prerelease-ness is derived from the SemVer suffix on the tag, which
  is sound because `argus-sidecar-release.yml` sets GitHub's flag from
  a regex on that same tag; the derivation is slightly broader
  (`rc|alpha|beta|pre` there, any `-suffix` here) and errs toward
  excluding. The feed also returns only the ten most recent entries
  **repo-wide**, so a burst of `v*` server releases can hide every
  sidecar tag — that is the case the REST fallback still covers.
- **`scripts/install.sh` now installs the newest STABLE release.** It
  used to take the first `argus-sidecar-v*` tag the API listed, which
  included prereleases — so a fresh `curl | sh` during an rc cycle
  silently installed the rc. Stable-only is now the default (matching
  `argus-sidecar update`); `ARGUS_PRERELEASE=1` opts back in.
- **Nest 10 pins its dependencies exactly, so security fixes under it go
  through `pnpm.overrides`** in the root `package.json`.
  `@nestjs/platform-express` 10.4.22, `@nestjs/config` 3.3.0 and
  `@nestjs/cli` 10.4.9 are the last releases of their majors and pin
  `express`, `body-parser`, `multer`, `lodash`, `glob` and `webpack` to one
  version each. `@nestjs/cli` 10.4.9 also pins `@angular-devkit/core`
  17.3.11, which pins `ajv` and `picomatch` (17.3.17, the newest 17.x,
  pins the same two), and `external-editor` holds `tmp` at `^0.0.33`. So
  no in-range update can take a fix there. Each override is scoped to
  that parent (`parent>child`) and sits on the newest patch of the first
  minor that fixes the advisories; everything else takes its fix inside
  the declared ranges. Two packages are held back on purpose:
  - **multer stays at 2.3.x while the server is on Nest 10.** Nest 10's
    `transformException` (`@nestjs/platform-express`,
    `multer/multer/multer.utils.js`) maps multer errors to HTTP exceptions
    by their MESSAGE. multer 2.4.0 renamed `LIMIT_UNEXPECTED_FILE`'s
    message from "Unexpected field" to "Unexpected file field", so on 2.4+
    an upload with a stray file field falls through as a raw `MulterError`
    and answers 500 instead of 400. Later Nest releases map by
    `error.code` (11.2.8 does, 11.0.0 doesn't). The two
    multer advisories fixed only in 2.4/2.5 need `diskStorage` or an async
    `fileFilter`, and `POST /attachments` uses neither (memory storage, no
    filter).
  - **mermaid stays below 11.17 until the lockstep probes change.** 11.17's
    `mermaid.min.js` carries an unrelated `version:"0.0.0"` literal ahead
    of mermaid's own, and `MermaidLockstepTests` (Swift),
    `MermaidLockstepTest` (Kotlin) and `scripts/sync-ios-mermaid.sh` all
    read the FIRST `version:"…"` literal. The web's range is `^11.16.1`
    with the lockfile on 11.16.1, so a plain `pnpm up mermaid` lands 11.17
    and the iOS test fails with "the bundle's shape changed". Fix the
    probes first. Any mermaid bump changes `pnpm-lock.yaml`, and both
    `ios.yml` and `android.yml` trigger on it, so both native lockstep
    tests run on the bump's PR.

  How to bump one package without churn: any `pnpm update` in `apps/web`,
  even of a single direct dependency, re-resolves the whole `@lobehub/ui`
  tree (about 120 packages, of which the bundle ships three `Flex` files).
  For a direct dependency, raise the floor in its `package.json` and run
  `pnpm install`. For a transitive one still inside its parent's range,
  add a temporary bare override (`"js-cookie": "3.0.8"`), install, delete
  it and install again: the lockfile keeps the version, since it still
  satisfies every range.

## Tech debt / planned

- **Native Android client** — Phases 0 (CI bootstrap), 1 (the `:core`
  module: DTO mirrors, REST + realtime clients, engine ports, shared
  fixtures), 2 (the app shell: login, project-grouped session list,
  streaming transcript with Markwon/mermaid/HTML/image rendering,
  composer + queue, VM cache; device-verified) and 3 (inspector, file
  and attachment previews, model picker, usage badge, attachments, fork,
  Ctrl+P/Ctrl+K palette, hotkey registry + Ctrl+/ sheet, tablet split
  layout), 4 (machine panel, account panel, creation sheets, the
  palette's on-screen entry point) and 5 (FCM push with the server's
  transport split, runtime Firebase init, the notifications toggle,
  deep link, on-screen suppression, read-sync clear and the foreground
  sweep) and 6 (the xterm.js terminal in a WebView, Live Update cards
  local + server-pushed) landed on `feat/android-native-client`. Phases
  0–4 were exercised on a device or emulator; 5 and 6 are CI-green and
  await device passes (push needs a server with `FCM_*` set; the
  terminal's hardware-key and soft-keyboard behaviour in the WebView is
  unverified). The design,
  wire contract, lockstep table, CI shape and phases are in
  `docs/plan-android-native-client.md`; the module map is under
  `apps/android/` above. Same posture as iOS (thin client, hand-written
  decode-tolerant DTOs, ported engine, shared fixtures) with one
  deliberate constraint: **Kotlin is CI-compiled only** — the dev box
  gets no JDK/Gradle/Android SDK.
- Per-socket backpressure for `delta` chunks (drop-on-lag).
- Real RBAC and multi-tenant isolation.
- OpenTelemetry traces from web → server → sidecar (we already log structured).
- Pool routing ("run this on any machine that has CLI type X") — would
  need a type-scoped consumer group across machines; not exposed yet.
- Pre-commit hooks (ruff/eslint).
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
- **Pre-runner Redis streams may still be orphaned.** The per-agent
  `agent:{id}:cmd` / `:result` streams left the codebase with the Agent
  entity, but nothing swept the keys from any Redis that ran the old
  protocol. They are unreferenced and effectively immortal — `MAXLEN ~`
  only trims on `XADD`, and nothing writes to them any more, so they
  hold whatever they last held forever. Deleting them is data-safe
  (Postgres is the read path) but it is a production mutation, so it was
  deferred rather than scripted. `SCAN MATCH 'agent:*:result'` before
  assuming a given Redis is clean. The same applies to `agent:background`
  and its `server-background` consumer group, orphaned when the argus-bg
  progress extension was removed: sidecars older than that release still
  `XADD` to it (self-trimmed at 5000 entries), and once the fleet is
  current the one-time cleanup is `XGROUP DESTROY agent:background
  server-background` followed by `DEL agent:background`.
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
  silently double-counts again — see the fork gotcha).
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
- **`Command(createdAt)` index has no re-check trigger.** Deliberately
  not added: at 37% window selectivity Postgres correctly prefers a seq
  scan, and the grid query measured 13.4 ms with zero disk reads. It
  becomes worth revisiting when the in-window share drops below ~10%
  (roughly 30k+ commands), which nothing currently watches for.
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

## When you change something

- **Wire format** → update `packages/shared-types/src/protocol.ts` **and**
  `packages/sidecar/internal/protocol/protocol.go`.
- **Streaming UX** → update `StreamViewer.tsx` and (if you add a new chunk
  kind) every adapter mapper that should emit it.
- **DB schema** → add a Prisma migration, regenerate the client, and update
  the relevant DTO mappers (`SessionService.toDto`, `CommandService.toDto`,
  `MachineService.toDto`).
- **Architecture** → update this file.
