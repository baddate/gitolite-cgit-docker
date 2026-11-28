# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

A self-hosted Git stack on Alpine Linux, split into **two independent images** orchestrated by `docker-compose.yml`:

- **gitolite** (`./gitolite`) — SSH-based Git repository management and access control (port 22).
- **cgit** (`./cgit`) — fast web UI for browsing repositories via nginx + fcgiwrap (port 8080, running as an unprivileged user).

The two containers share a single named volume (`git-data` → `/var/lib/git`): gitolite mounts it read-write, cgit mounts it **read-only**. A shared group (`gitrepos`, GID 2000) lets cgit's `fcgiwrap` read repositories that gitolite writes.

## Commands

```sh
# Build each image locally (build context is the subdirectory, not the repo root)
docker build -t gitolite-cgit-docker-gitolite ./gitolite
docker build -t gitolite-cgit-docker-cgit     ./cgit

# Or build through compose (both services declare a build context; the default
# pull_policy still prefers the published GHCR image)
docker compose build

# Run the full stack (copy .env.example to .env and fill it in first)
cp .env.example .env
docker compose up -d
```

No unit test suite exists. Validation is done via:
- **CI lint/scan**: Hadolint + ShellCheck + Trivy (`.github/workflows/docker-lint-scan.yml`).
- Manual `docker build` + `docker compose up`.

## Architecture

### gitolite image (`gitolite/Dockerfile`)
- Single-stage Alpine with: `git`, `gitolite`, `openssh`, `perl`, `tini`, `su-exec`.
- Users/groups: `git` (UID 1000, GID 1000) runs gitolite + sshd sessions; `gitrepos` (GID 2000) is the shared read group. The apk-created `git` user is deleted and recreated with fixed IDs so they match the cgit container.
- Ships hardened `sshd_config` (key-only, `AllowUsers git`, modern ciphers/KEX), `gitolite.rc`, two triggers, and a `post-receive` hook — all copied into `/usr/local/share/gitolite-local/` and symlinked into repos by `gitolite setup`.
- Entrypoint: `tini` → `/entrypoint.sh`.

### cgit image (`cgit/Dockerfile`) — multi-stage
- **Stage 1 (builder)**: compiles cgit from source (`CGIT_VER`, `GIT_VER`, `CGIT_URL` build args). Uses BuildKit cache mounts for the source tarballs, LTO + section GC (`-flto`, `--gc-sections`) and `strip` for a small binary. Patches under `cgit/patch/*.patch` are applied before build. Both tarballs are sha256-verified against the `CGIT_SHA256` / `GIT_SHA256` build args. **The Dockerfile is the single source of truth for versions and checksums** — a version and its sha256 are only meaningful as a pair, so `cgit.yml` passes no version build-args on a normal push and the repository variables `CGIT_VER` / `GIT_VER` / `CGIT_URL` are deliberately *not* read (they are unused and can be deleted; leaving them wired is what broke the first build after the 1.3.1 bump). A `workflow_dispatch` run may override, but must then supply the matching sha256 or verification fails. This stage intentionally follows `$TARGETPLATFORM`, not `$BUILDPLATFORM`: there is no cross toolchain, so a cross-platform build must go through QEMU to stay correct.
- Pinned versions: cgit **1.3.1**, git **2.54.0**. `USE_LIBPCRE2` and the pcre2 packages were dropped — cgit's log search never sets a PCRE pattern type, so they were dead weight (Alpine's own cgit package builds without them too).
- **Stage 2 (runtime)**: Alpine with `nginx`, `fcgiwrap`, `spawn-fcgi`, `socat`, `python3` (pygments + markdown), and compression tools (xz/zstd/bzip2/lzip) for snapshots. Runs read-only rootfs at deploy time (see compose `read_only: true`) and drops root entirely: `USER fcgiwrap` (uid 100) covers nginx, spawn-fcgi/fcgiwrap, the socat listener and the entrypoint. Its supplementary groups — `gitrepos`(2000) for the repository volume, `nginx`(101) — supply all the access it needs. Consequences: nginx listens on 8080, `nginx.conf` has no `user` directive, the entrypoint neither chowns runtime dirs nor passes `-u/-g` to spawn-fcgi, and the compose tmpfs mounts carry `mode=1777` because Docker creates tmpfs as root:root 0755.
- Custom Catppuccin theme (`theme/catppuccin_*.py`), dark-mode `cgit.css`, syntax-highlighting and md2html filters.

### Runtime config generation
Both entrypoints generate config at container start into tmpfs/volume, keeping images immutable:

- **gitolite `entrypoint.sh`**: generates `sshd_config` + ED25519 host key (first run only), fixes volume ownership to `1000:2000` (stamped, or `FORCE_CHOWN=1`), runs `gitolite setup` on every start to propagate hook/config changes, writes `/tmp/gitolite.env` for the cache-invalidation secret, then `exec sshd -D -e`.
- **cgit `entrypoint.sh`**: sets up tmpfs dirs, renders `/run/cgitrc` from `cgitrc.template` injecting `GIT_*` env vars (see caveat below), starts a `socat` cache-invalidation listener on TCP 9000, waits for the fcgiwrap socket, then `exec nginx`.

### Cache invalidation
New repos appear in cgit without a restart: gitolite's `post-receive` hook sends `REPO_INVALIDATE_SECRET` over TCP 9000 to cgit's `socat` listener, which validates the token and deletes `rc-*` cache files. Port 9000 is **not** exposed by compose — only reachable inside the `git-net` bridge network.

The listener answers `OK` or `FAIL` and `post-receive` reports that on stderr, so a push shows either `post-receive: cgit cache invalidated` or a warning naming the cause. Two things had to be fixed for that to work, and until they were the whole mechanism was dead without saying so:
- **socat was unidirectional** (`-u`), which discarded the reply; and the cleaner script's `exec > /proc/1/fd/2` sent its own acknowledgement to the container log instead of the socket. The script now saves the socket on fd 3 first and writes `OK`/`FAIL` there.
- **Docker mounts tmpfs `noexec` by default** (both `--tmpfs` and the compose `tmpfs:` shorthand), so `/run/cgit-cleaner.sh` could never be exec'd — every connection failed with `socat E execvp(...): Permission denied`. The listener now runs it as `EXEC:"/bin/sh /run/cgit-cleaner.sh"`, which only needs read permission, so no `exec` tmpfs option is demanded of the deployment. The script is `0600` (it embeds the secret), not the former `0755`.

### Services & Ports
| Container | Container port | Compose host port | Purpose |
|-----------|---------------|-------------------|---------|
| gitolite  | 22            | 2222              | SSH — gitolite-managed clone/push |
| cgit      | 8080          | 8080              | cgit web UI via nginx (dumb-HTTP clone if enabled) |
| cgit      | 9000          | (internal only)   | cache-invalidation listener |

### Volumes
- `git-data` → `/var/lib/git` — repos, gitolite home, `.gitolite.rc`, generated cgitrc. RW in gitolite, RO in cgit.
- `ssh-data` → `/etc/ssh` (gitolite only) — persists SSH host keys across restarts.

## Container Hardening

| | gitolite | cgit |
|---|---|---|
| User | root (sshd privsep + per-session setuid) | `USER 100` (fcgiwrap), never root |
| `cap_drop: ALL` | yes, with `cap_add`: SETUID, SETGID, SYS_CHROOT, CHOWN, FOWNER, DAC_OVERRIDE, AUDIT_WRITE | yes, no `cap_add` at all |
| `read_only` rootfs | no (writes `/etc/ssh`, gitolite home) | yes, with tmpfs `mode=1777` for `/tmp`, `/run`, nginx dirs |
| `no-new-privileges` | not set — see the comment in `docker-compose.yml`; the stated privsep rationale is questionable (privsep *drops* privileges and nothing here uses a setuid binary), so this is worth testing rather than assuming | yes |
| Repo volume | read-write | read-only |

## Environment Variables

Set in `.env` (see `.env.example`), loaded via `env_file`.

| Variable | Container | Description |
|----------|-----------|-------------|
| `SSH_KEY` | gitolite | Public key of the initial gitolite admin (required) |
| `SSH_KEY_NAME` | gitolite | Admin username (required) |
| `FORCE_CHOWN` | gitolite | `1` re-fixes volume ownership + rewrites `.gitolite.rc` on every start |
| `REPO_INVALIDATE_SECRET` | both | Shared secret for cache invalidation; must match in both containers |
| `SOCAT_HOST` / `SOCAT_PORT` | gitolite | cgit listener target (default `cgit` : `9000`) |
| `CGIT_ROOT_TITLE`, `CGIT_ROOT_DESC`, `CGIT_CLONE_PREFIX`, `CGIT_SNAPSHOTS`, `CGIT_ENABLE_HTTP_CLONE`, … | cgit | Injected into cgitrc — see below |

> **`env_file` is load-bearing**: both compose services declare `env_file: .env`. Compose's auto-loaded `.env` only does `${VAR}` interpolation *inside* the compose file and injects nothing into containers, so without `env_file` every runtime variable is unset — which is what produced `[WARN] REPO_INVALIDATE_SECRET not set` in both containers. It was dropped in `5504098 chore: clean up` and restored; `README.md` had documented it all along.

> **cgit env-var prefix**: `cgit/entrypoint.sh` matches `env | grep -E '^(CGIT|GIT)_'` and strips either prefix to derive the cgitrc key (`CGIT_ROOT_TITLE` → `root-title`). Prefer `CGIT_*` — that is what `.env.example` and `README.md` document, and `GIT_*` collides with git's own environment (`GIT_DIR`, `GIT_AUTHOR_NAME`, …). `GIT_*` still works so existing deployments keep running. Previously only `^GIT_` matched, so every documented `CGIT_*` value was silently ignored. The key must already exist (commented or not) in `cgitrc.template` to be applied; `README.md`'s `CGIT_DESC` / `CGIT_SNAPSHOT` / `ENABLE_HTTP_CLONE` were wrong on exactly that point and are now `CGIT_ROOT_DESC` / `CGIT_SNAPSHOTS` / `CGIT_ENABLE_HTTP_CLONE`.

## CI Workflows

- `cgit.yml` / `gitolite.yml` — multi-arch (amd64 + arm64) build & push to GHCR by digest, then merge manifest. Trigger on `push` under the respective subdir, and callable via `workflow_call` (used by `release.yml`) with an `extra_tag` input that adds a tag to the merged manifest. Per-arch GHA cache. Each arch builds once into the local daemon, runs a **blocking** Trivy scan (`exit-code: 1`, CRITICAL/HIGH, unfixed ignored), and only then pushes — the push rebuild is a cache hit, not a second compile.
- `docker-lint-scan.yml` — Hadolint + ShellCheck + Trivy FS scan on both subdirs (push/PR + weekly cron).
- `release.yml` — validates the semver tag (`vX.Y.Z`), then calls `cgit.yml` and `gitolite.yml` with `extra_tag: <tag>` so the published manifests actually carry the version tag, and finally creates the GitHub release. The build workflows are *called*, not triggered by the tag push, because a `paths` filter cannot be made to work for tag pushes.
- `clean-cache.yml` — prunes GHA caches over an 8 GB threshold (daily cron).

Published images:
```
ghcr.io/baddate/gitolite-cgit-docker-gitolite:latest
ghcr.io/baddate/gitolite-cgit-docker-cgit:latest
```

## Commit Style

Conventional prefixes: `feat:`, `fix:`, `ci:`, `chore:`, `refactor:`, `docs:`. Concise lowercase messages.

## Key Files

- `cgit/Dockerfile` — multi-stage cgit build (from-source compile + runtime).
- `cgit/entrypoint.sh` — cgit runtime: cgitrc injection, socat listener, nginx.
- `cgit/nginx/` — `default.conf` (http) + `cgit.conf` (fcgiwrap server block).
- `cgit/cgitrc.template` — cgit config with all keys pre-seeded (commented).
- `cgit/theme/catppuccin_*.py`, `cgit/filters/` — Pygments styles + source/about filters.
- `gitolite/Dockerfile` — gitolite + sshd image.
- `gitolite/entrypoint.sh` — gitolite runtime: ownership fix, `gitolite setup`, sshd.
- `gitolite/sshd_config` — hardened SSH server config.
- `gitolite/hooks/post-receive.sh`, `gitolite/triggers/` — cache-invalidation + branch defaults.
- `.env.example` — template for all runtime env vars.
