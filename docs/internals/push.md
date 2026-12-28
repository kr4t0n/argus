# Push notifications

`push/` is a folder under `apps/server/src/modules/`. The Android side of
push and Live Updates is in [android](android.md#push-and-live-updates).

## The push module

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

## Cards and banners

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
