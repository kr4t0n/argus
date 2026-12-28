# CLI adapters

`packages/sidecar/internal/adapter`: how each CLI is run, what its stream
events become, and its model catalog.

## The adapter package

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
- **Adapter `init()`**: an adapter only registers itself if its file is
  *imported*. The blank `_ "..."` trick isn't needed today because they're
  all under the same package, but keep it in mind when adding adapters in a
  separate package.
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

## Model catalogs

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

## Claude Code's stream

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
  - **A chunk arriving after its own turn finalized** — see "A
    chunk can arrive AFTER its own turn finalized" in
    [sessions](sessions.md#finishing-a-turn), which this is producer #1 of.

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
