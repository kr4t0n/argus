# Redis

Streams, consumer loops and connections. `infra/redis/` is under
`apps/server/src/`, `bus/` under `packages/sidecar/internal/`. Which stream
carries what is in [AGENTS.md](../../AGENTS.md#mental-model).

## Modules

- `infra/redis/` — wrapper that owns *three* connections: one shared `cmd`
  client, plus a dedicated one per blocking consumer loop (lifecycle+notify,
  result ingestor). ioredis requires the split — a parked `XREADGROUP`
  blocks every other call on that socket.
- `bus/` — go-redis wrapper with `Publish`, `EnsureGroup`, `ReadMessage`, `Ack`.

## Connections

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

## Stream limits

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

## The lifecycle consumer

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

## Left over from the old protocol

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
