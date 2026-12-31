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
| Test both copies of mermaid         | `pnpm --filter @argus/web test`                       |
| Sidecar tests                       | `cd packages/sidecar && go test ./...`                |
| Sidecar vulnerability scan          | `cd packages/sidecar && go tool govulncheck ./...`    |
| Apply a Prisma migration            | `pnpm --filter @argus/server exec prisma migrate dev` |
| Re-seed the admin user              | `pnpm --filter @argus/server seed`                    |
| List adapters compiled into sidecar | `argus-sidecar --list-adapters`                       |
| Re-init sidecar config              | `argus-sidecar init --force`                          |
| Open Prisma Studio                  | `pnpm --filter @argus/server exec prisma studio`      |

**Verify with `pnpm typecheck` and `pnpm build`** — those two, plus
`pnpm --filter @argus/web test`, and `go vet ./...`, `go build ./...`,
`go test ./...`, `go test -race ./...` and `go tool govulncheck ./...` in
the sidecar, are exactly what `ci.yml` runs.
govulncheck checks the standard library of the Go that runs it, so a
local run on another patch release than CI's can disagree with CI in
either direction: rerun it with `GOTOOLCHAIN=go1.27.N` set to the version
the `Go (sidecar)` log shows before trusting a difference. There is no
TypeScript test suite: the web's one test runs mermaid, not argus's code,
and the other automated tests are the sidecar's in Go and the native
clients'. So for anything on the web or server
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
> phrasing you find in `docs/internals/`.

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
       accident of history; see `vcs_state_changed` in
       [adapters](docs/internals/adapters.md#claude-codes-stream) before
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
     "Terminal latency budget" in
     [sidecar](docs/internals/sidecar.md#terminals-and-the-link).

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

## Read the page before you change its area

Each page holds how its area works and what has already gone wrong there.
First read every page your change touches, whole. The pages aren't loaded
for you.

| Before you change                                                                                            | Read                                     |
| ------------------------------------------------------------------------------------------------------------ | ---------------------------------------- |
| `apps/web`                                                                                                   | [web](docs/internals/web.md)             |
| How an answer renders on any client: markdown, math, mermaid, HTML previews, images, file links              | [rendering](docs/internals/rendering.md) |
| `apps/server`, the Prisma schema or a migration, search, usage totals, attachments, archive and delete       | [server](docs/internals/server.md)       |
| A turn's life on any side: chunks, finals, session status, the transcript window, forks, the context ring    | [sessions](docs/internals/sessions.md)   |
| `packages/sidecar`, `scripts/install.sh`, terminals on any side, the sidecar link, file listing, self-update | [sidecar](docs/internals/sidecar.md)     |
| `packages/sidecar/internal/adapter`, a CLI's stream events, model catalogs, file-edit diffs                  | [adapters](docs/internals/adapters.md)   |
| `infra/redis`, `internal/bus`, a stream, a consumer loop, a `MAXLEN`                                         | [redis](docs/internals/redis.md)         |
| `modules/push`, notifications, Live Activities, Live Updates                                                 | [push](docs/internals/push.md)           |
| `apps/ios`                                                                                                   | [ios](docs/internals/ios.md)             |
| `apps/android`                                                                                               | [android](docs/internals/android.md)     |
| `deploy/`, `helm/`, `.github/workflows`, a dependency                                                        | [delivery](docs/internals/delivery.md)   |

Then check your diff against the files that must change together, in
[docs/verification.md](docs/verification.md#files-that-change-together). When
you change how an area works, update its page in the same pull request.
Change this file only for what holds in every area, and keep it under
32,768 bytes: Codex cuts off anything past that.

## Rules that apply everywhere

- **Wire format:** `packages/shared-types/src/protocol.ts` and
  `packages/sidecar/internal/protocol/protocol.go` change together. The
  native clients never decode strictly: an unknown field or enum value must
  not fail ([ios](docs/internals/ios.md),
  [android](docs/internals/android.md)).
- **Migrations replay in the order of their folder names**, and Prisma can't
  see `CommandSearchDoc.tsv` or its SQL function: read any generated
  migration before applying it ([server](docs/internals/server.md)).
- **A timer never calls a bare async method:** one rejection ends the server
  ([server](docs/internals/server.md)).
- **A network endpoint never defaults to localhost:** unset means the
  feature is off ([server](docs/internals/server.md)).
- **A deleted machine is one with `deletedAt` set.** Never infer it from
  `offline` ([server](docs/internals/server.md)).
- **A total over `Command` leaves out a fork's copied turns**, and a column
  a fork should carry goes in the fork's SQL statement
  ([sessions](docs/internals/sessions.md)).
- **While `hasMoreNewer` is true, the transcript window takes no live
  appends** ([sessions](docs/internals/sessions.md)).
- **A Redis stream's `MAXLEN` drops messages nobody has read yet**, and each
  blocking reader has its own connection ([redis](docs/internals/redis.md)).
- **Model output is untrusted:** mermaid stays `strict`, and a preview frame
  never gets `allow-scripts` with `allow-same-origin`
  ([rendering](docs/internals/rendering.md)).
- **The sidecar's file jail stays at the project's folder**, and a terminal
  is remote shell access to the host ([sidecar](docs/internals/sidecar.md)).
- **Model catalogs describe, they never block a choice**
  ([adapters](docs/internals/adapters.md)).
- **multer and mermaid are held back on purpose, and mermaid is patched**
  ([delivery](docs/internals/delivery.md)).
- **Swift and Kotlin compile only in CI:** a native change is unverified
  until its workflow has run ([ios](docs/internals/ios.md),
  [android](docs/internals/android.md)).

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

## Tech debt / planned

- Per-socket backpressure for `delta` chunks (drop-on-lag).
- Real RBAC and multi-tenant isolation.
- OpenTelemetry traces from web → server → sidecar (we already log structured).
- Pool routing ("run this on any machine that has CLI type X") — would
  need a type-scoped consumer group across machines; not exposed yet.
- Pre-commit hooks (ruff/eslint).
