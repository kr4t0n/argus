# Images, CI and dependencies

`deploy/`, `.github/workflows` and dependency bumps. How to check such a
change is in [verification](../verification.md).

## Container images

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

## Actions cache

- **GHA cache budget cap**: GitHub enforces ~10 GB of cache per repo.
  Buildx with `mode=max` writes every intermediate stage; tag pushes
  (`refs/heads/refs/tags/v*`) write under their own ref scope and are
  unreadable from `main`, but still count toward the cap. Old PR
  caches also linger forever unless explicitly deleted. When the
  effective hit-rate degrades, sweep with
  `gh api /repos/<o>/<r>/actions/caches?ref=refs/pull/<n>/merge` →
  `DELETE`.

## Dependencies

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
