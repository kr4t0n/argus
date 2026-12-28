# Sidecar and terminals

`packages/sidecar`, and both ends of the terminal and sidecar link. Package
names are folders under `packages/sidecar/internal/`; `cmd/sidecar/` is under
`packages/sidecar/`. `adapter/` is in [adapters](adapters.md) and `bus/` in
[redis](redis.md).

## Daemon and command line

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

## File listing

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

## Self-update and releases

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

## Terminals and the link

### Server side, `apps/server/src/modules/`

- `sidecar-link/` — raw WebSocket server on path `/sidecar-link`
  attached to the same `http.Server` as NestJS (via `HttpAdapterHost`,
  `noServer` pattern). Owns one connection per sidecar, validates a
  shared-secret `SIDECAR_LINK_TOKEN`, and exposes `send(sidecarId,
  frame)` / `onFrame(...)` / `onDisconnect(...)` hooks to the terminal
  module. Pings every 15 s, idle-timeout after 45 s.
- `terminal/` — PTY sessions, addressed by (machine, cwd). `POST|GET
  /projects/:id/terminals` is the only route. The `Terminal` row carries
  `machineId` (the sidecar link's routing key — the keystroke hot path
  reads it straight off the row) plus `projectId`. Capability is
  `Project.supportsTerminal`; the runner opens the PTY by cwd. A
  pre-runner (< 0.3) sidecar has no runner to open one on, so the open is
  rejected early with a clear 400 (`isRunnerSidecar` gate) — but the whole
  fleet is ≥ 0.3, so that path is defensive only.
- `terminal/` — interactive PTY plumbing. Owns the `Terminal` row, exposes
  REST (`POST/GET /projects/:id/terminals`, `DELETE /terminals/:id`), a WS
  subgateway for `terminal:input` / `terminal:resize` / `terminal:close`,
  and a `TerminalLinkBridge` that routes inbound `SidecarLinkService`
  frames (output, closed) back to the browser WS and the DB. When the
  sidecar link drops, the bridge force-closes all of that sidecar's
  open terminals so the UI doesn't show zombies. Bytes are base64 over
  the wire to survive JSON. A small in-memory cache keyed by terminalId
  short-circuits Postgres ownership checks on every keystroke.

### Sidecar side, `packages/sidecar/internal/`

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

### Web side, `apps/web/src/`

- `components/TerminalPane.tsx` — xterm.js bound to one project (machine +
  cwd). Owns the WebSocket plumbing, a debounced ResizeObserver for fit,
  base64 encoding on input, and a duplicate-seq guard on output. Renders
  inside the **Terminal** tab of `ContextPane` so we don't pay the xterm
  cost until the user clicks the tab.

### What every side relies on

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
- **Terminal == remote shell access**: ticking "attach interactive
  terminal" when creating a project/session lets *any* dashboard user
  spawn shells on that host as the sidecar daemon's UID. Treat this as
  equivalent to handing out SSH; only
  enable on hosts where every dashboard user is trusted to that level.
  Hardening hooks: the sidecar enforces a `shells` allowlist and a
  `maxSessions` cap; the server REST/WS layer requires JWT, scopes
  terminals to the opening user (`requireOwned`), and the `Terminal`
  table is an audit trail (open/close timestamps, exit codes).
- **Terminal output binary safety**: PTYs emit raw bytes (escape
  sequences, control chars, partial UTF-8 across read boundaries). We
  base64-encode `data` in both directions so JSON serialization can't
  corrupt them. The xterm.js side decodes back to bytes via `atob` and
  hands them to `term.write` — do NOT try to be clever and decode as
  UTF-8 strings server-side, you'll mangle multibyte chars at chunk
  boundaries.
- **Terminal transcripts are not persisted**: the `Terminal` row stores
  metadata only — never the keystroke/output transcript. Adding one
  would balloon storage fast and risks capturing secrets typed into the
  shell. If you need replay, add a separate, opt-in `TerminalTranscript`
  table gated behind a per-project flag (mirror the existing
  `Project.supportsTerminal` plumbing).
