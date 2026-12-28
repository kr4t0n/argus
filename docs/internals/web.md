# Web app

`apps/web`. Paths below are relative to `apps/web/src/`. How an answer
renders is in [rendering](rendering.md); the transcript window, session
status and the context ring are in [sessions](sessions.md); the terminal
pane is in [sidecar](sidecar.md#terminals-and-the-link).

## API and socket

- `lib/api.ts` — typed REST client.
- `lib/ws.ts` — single Socket.IO connection with reconnect; broadcasts events
  to a small set of subscribed handlers.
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
- **Auth on the WS handshake**: the JWT is read from `auth.token`. We don't
  ship per-event RBAC yet — anyone with a valid token sees everything.

## Stores and projects

- `stores/` — Zustand slices: `authStore`, `machineStore`, `sessionStore`,
  `projectStore`, `uiStore` (no `agentStore` — it was deleted with the
  Agent entity). Sessions are stored by id with their full `chunks`
  buffer; the WS pushes new chunks via `appendChunk`, which guards
  duplicates by `id`.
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
  in [sessions](sessions.md#the-transcript-window) before touching `appendChunk`, `upsertCommand` or
  `backfill` — all three are gated on it.

## Sidebar and panels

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
  diffs the sidecar already emits per edit (see **File-edit diffs** in
  [adapters](adapters.md#the-adapter-package)) and
  the shared `components/ui/DiffBlock.tsx` renderer. Re-derives reactively,
  so diffs stream in live while a turn is still editing. Each file's
  header row is a collapse toggle (chevron), and its diff body is wrapped
  in a `max-h-80` `overflow-y-auto` box so one huge patch can't push the
  other files off-screen — the wrapper owns the cap + visible scrollbar,
  the inner `DiffBlock`s stay uncapped (`maxHeightClass=""`). Collapse
  state is local component state keyed by the file's stable absolute path
  (`collapsed[rawPath]`), so it survives the live re-derivation; files
  default to expanded. State resets when the Diff tab unmounts.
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
  no awareness of them (see "Task tools" in
  [adapters](adapters.md#claude-codes-stream), and "stream-json drift"
  there).

## Composer and queue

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

## Palette and keyboard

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
  (see the keyboard entries in [ios](ios.md#keyboard) for how the
  mechanisms differ) — add a chord to both tables or to neither.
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

## File tabs and attachments

- **Open file tabs auto-refresh when a CLI edits the file** — see the
  "Live file tabs" gotcha for the mechanism and why the traffic is
  bounded. `lib/useFileTabAutoRefresh.ts` is mounted from `SessionPanel`
  (NOT `FileViewer`, which exists only for the focused tab).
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

## Rendering cost and forms

- **Token-level UI re-render**: `StreamViewer` concatenates all `delta`s
  into a single string per command and re-renders that block on every chunk.
  This is fast enough up to a few hundred KB; if you hit perf issues,
  switch to an append-only DOM strategy.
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
