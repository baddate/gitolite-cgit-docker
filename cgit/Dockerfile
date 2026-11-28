# syntax=docker/dockerfile:1.7
# -----------------------------------------------------------------------------
# Stage 1: Build cgit from source
# -----------------------------------------------------------------------------
# NOTE: deliberately NOT pinned to $BUILDPLATFORM. cgit is compiled with the
# plain native toolchain from build-base, so a builder running on the build
# platform would emit host-arch binaries and COPY them into a runtime stage
# that follows $TARGETPLATFORM — producing an image that dies with
# "exec format error". Letting this stage follow $TARGETPLATFORM means a
# cross-platform build runs under QEMU: slower, but correct. CI builds each
# arch on a native runner, so QEMU is never involved there.
FROM alpine:3.23 AS builder

ARG TARGETARCH

SHELL ["/bin/ash", "-euo", "pipefail", "-c"]

ARG CGIT_VER=cgit-1.3.1
ARG CGIT_URL=https://git.zx2c4.com/cgit/snapshot
ARG GIT_VER=2.54.0

# Source tarball checksums. Both archives are fetched over the network into a
# BuildKit cache mount, so a single poisoned download would otherwise be reused
# by every later build — the verification below is what makes the cache safe.
# Bump these together with the versions above; a mismatch fails the build.
#   GIT_SHA256  — matches kernel.org's signed sha256sums.asc
#   CGIT_SHA256 — cgit publishes no checksum file; cross-checked against the
#                 sha512 recorded in Alpine's aports APKBUILD for cgit 1.3.1
ARG CGIT_SHA256=c40fd71e120783d5e57d822208f3e17333cde2cd4baf3e7c8c75630b68afe12a
ARG GIT_SHA256=f689162364c10de79ef89aa8dbf48731eb057e34edbbd20aca510ce0154681a3
ARG CGIT_CONFIG=/run/cgitrc
ARG CACHE_ROOT=/run/cgit-cache

# openssl-dev: required by cgit (MD5 for ETag + Gravatar)
# pkgconf: required to detect lua5.4 via pkg-config
# patch: GNU patch — busybox's applet is fuzz-intolerant and fails obscurely
#        when a cgit version bump shifts the hunks in patch/*.patch
RUN apk add --no-cache \
    build-base \
    openssl-dev \
    zlib-dev \
    lua5.4-dev \
    pkgconf \
    patch \
    curl

WORKDIR /usr/src

# -----------------------------------------------------------------------------
# cgit source (cached per-arch)
# -----------------------------------------------------------------------------
RUN --mount=type=cache,id=cgit-cache-${TARGETARCH},target=/usr/src/cgit-archive,sharing=locked \
    set -euxo pipefail && \
    ENC_VER="$(printf '%s' "$CGIT_VER" | sed -e 's/%/%25/g' -e 's:/:%2F:g')" && \
    ENC_VER_DASH="$(printf '%s' "$CGIT_VER" | sed -e 's/%/%25/g' -e 's:/:-:g')" && \
    ARCHIVE="/usr/src/cgit-archive/${ENC_VER_DASH}.tar.xz" && \
    if [ -f "$ARCHIVE" ] && \
       ! echo "${CGIT_SHA256}  ${ARCHIVE}" | sha256sum -c - >/dev/null 2>&1; then \
        echo "cached cgit archive failed checksum verification, re-downloading" >&2; \
        rm -f "$ARCHIVE"; \
    fi && \
    if [ ! -f "$ARCHIVE" ]; then \
        curl -fSL --retry 3 "${CGIT_URL%/}/${ENC_VER}.tar.xz" -o "$ARCHIVE"; \
    fi && \
    echo "${CGIT_SHA256}  ${ARCHIVE}" | sha256sum -c - && \
    tar xf "$ARCHIVE" -C /usr/src && \
    mv "/usr/src/${CGIT_VER}" /usr/src/cgit

# -----------------------------------------------------------------------------
# git source (cached per-arch) — extracted only, not built standalone.
# cgit's Makefile builds the git subset it needs internally via cgit.mk.
# -----------------------------------------------------------------------------
RUN --mount=type=cache,id=git-cache-${TARGETARCH},target=/usr/src/git-archive,sharing=locked \
    set -eux && \
    GIT_TGZ="/usr/src/git-archive/git-${GIT_VER}.tar.xz" && \
    if [ -f "$GIT_TGZ" ] && \
       ! echo "${GIT_SHA256}  ${GIT_TGZ}" | sha256sum -c - >/dev/null 2>&1; then \
        echo "cached git archive failed checksum verification, re-downloading" >&2; \
        rm -f "$GIT_TGZ"; \
    fi && \
    if [ ! -f "$GIT_TGZ" ]; then \
        curl -fSL --retry 3 \
          "https://www.kernel.org/pub/software/scm/git/git-${GIT_VER}.tar.xz" \
          -o "$GIT_TGZ"; \
    fi && \
    echo "${GIT_SHA256}  ${GIT_TGZ}" | sha256sum -c - && \
    tar xf "$GIT_TGZ" -C /usr/src

# -----------------------------------------------------------------------------
# Build cgit (which builds the git subset it needs internally via cgit.mk)
#
# Flag rationale:
#   NO_GETTEXT    — cgit has no i18n
#   NO_TCLTK      — no Tcl/Tk in a CGI
#   NO_ICONV      — cgit never re-encodes text; git needs iconv only for that
#   NO_EXPAT      — git uses expat only for http-push/svn; cgit does neither
#   NO_REGEX      — cgit doesn't call regcomp; uses a tiny compat stub instead
#   NO_CURL       — cgit.mk already forces NO_CURL=1; explicit for clarity
#   LUA_PKGCONFIG — pin to lua5.4; prevents auto-detecting a wrong version
#
# Note on PCRE2: cgit's log search uses git's fixed-string/basic grep and never
# sets a PCRE pattern type, so USE_LIBPCRE2 only added a build and runtime
# dependency with no user-visible effect. Alpine's own cgit package builds
# without it too. Dropped here, together with pcre2-dev / pcre2.
#
# Removed vs. previous version:
#   NO_SVN_TESTS        — test-only flag, no effect on compiled output
#   NO_PERL/NO_PYTHON   — not recognised by cgit.mk
#   NO_LIBPCRE/USE_LIBPCRE2 — cgit log search uses fixed-string grep; PCRE
#                             adds a dependency with no user-visible benefit
#   NO_INSTALL_HARDLINKS/INSTALL_SYMLINKS — irrelevant; we don't install git
#
# FIX: cp -al (hard-link copy) not ln -s — cgit Makefile resolves `..`
# relative to the real path, not the symlink target.
# -----------------------------------------------------------------------------
WORKDIR /usr/src/cgit

ENV CFLAGS="-Os -fomit-frame-pointer -ffunction-sections -fdata-sections -flto=auto"
ENV LDFLAGS="-Wl,--gc-sections -Wl,--as-needed -flto=auto"

RUN set -eux && \
    rm -rf git && \
    cp -al "/usr/src/git-${GIT_VER}" git

# COPY fails the build if patch/ holds no *.patch, so the directory always
# exists here and always has at least one file — no existence test needed.
COPY patch/*.patch /usr/src/patch/
RUN set -eux; \
    for f in /usr/src/patch/*.patch; do \
        echo "Applying ${f}..."; \
        patch -p1 --no-backup-if-mismatch < "$f"; \
    done; \
    rm -rf /usr/src/patch/

RUN set -eux && \
    make all \
      NO_GETTEXT=YesPlease \
      NO_TCLTK=YesPlease \
      NO_ICONV=YesPlease \
      NO_EXPAT=YesPlease \
      NO_REGEX=NeedsStartEnd \
      NO_CURL=YesPlease \
      LUA_PKGCONFIG=lua5.4 \
      GIT_VER=${GIT_VER} \
      CGIT_CONFIG=${CGIT_CONFIG} \
      CACHE_ROOT=${CACHE_ROOT}

RUN set -eux && strip cgit

# -----------------------------------------------------------------------------
# Stage 2: Runtime
# -----------------------------------------------------------------------------
FROM alpine:3.23 AS runtime

SHELL ["/bin/ash", "-euo", "pipefail", "-c"]

ARG BUILD_DATE
ARG REVISION
ARG VERSION=latest

LABEL org.opencontainers.image.created=${BUILD_DATE}
LABEL org.opencontainers.image.revision=${REVISION}
LABEL org.opencontainers.image.version=${VERSION}
LABEL org.opencontainers.image.title="cgit"
LABEL org.opencontainers.image.description="Docker image with cgit in dark-mode on Alpine"
LABEL org.opencontainers.image.url="https://github.com/baddate/gitolite-cgit-docker"
LABEL org.opencontainers.image.source="https://github.com/baddate/gitolite-cgit-docker"
LABEL org.opencontainers.image.licenses="GPL-3.0"

# Compression tools called as child processes by cgit's snapshot code:
#   gzip  — busybox already provides it (handles tar.gz)
#   bzip2 — tar.bz2
#   xz    — tar.xz
#   zstd  — tar.zst
#   lzip  — tar.lz
# py3-markdown: required by md2html about-filter
# py3-pygments: required by syntax-highlighting.py source-filter
RUN apk add --no-cache \
        tini \
        lua5.4 \
        lua5.4-ossl \
        socat \
        nginx \
        fcgiwrap \
        spawn-fcgi \
        python3 \
        py3-markdown \
        py3-pygments \
        lzip \
        xz \
        zstd \
        bzip2 && \
    mkdir -p \
        /run/nginx \
        /var/www/htdocs/cgit \
        /usr/lib/cgit/filters \
        /usr/local/lib/cgit \
        /var/lib/nginx/logs && \
    rm -rf /var/cache/apk/* /tmp/* && \
    rm -f /etc/nginx/http.d/default.conf

# ── Groups only — no git user needed in this container ───────────────────────
# gitrepos(GID 2000): shared read-access group for git repositories.
#   Must match GID 2000 in the gitolite container (enforced by -g 2000).
# nginx group: fcgiwrap joins so nginx can access the fcgiwrap socket.
RUN addgroup -g 2000 gitrepos && \
    addgroup fcgiwrap gitrepos && \
    addgroup fcgiwrap nginx

# -----------------------------------------------------------------------------
# Builder assets — slowest layer, only changes on version bump
# -----------------------------------------------------------------------------
# Upstream cgit.css is deliberately NOT copied: the custom theme below replaces
# it wholesale, so copying it first only produced a layer that is immediately
# overwritten.
# --chown/--chmod here replace the recursive chown/chmod that used to run at the
# end of the stage and duplicated every one of these files into another layer.
COPY --from=builder --chown=fcgiwrap:nginx --chmod=0755 \
     /usr/src/cgit/cgit            /var/www/htdocs/cgit/cgit
COPY --from=builder --chown=fcgiwrap:nginx \
     /usr/src/cgit/cgit.png        /var/www/htdocs/cgit/cgit.png
COPY --from=builder --chown=fcgiwrap:nginx \
     /usr/src/cgit/cgit.js         /var/www/htdocs/cgit/cgit.js
COPY --from=builder --chown=fcgiwrap:nginx \
     /usr/src/cgit/favicon.ico     /var/www/htdocs/cgit/favicon.ico
COPY --from=builder --chown=fcgiwrap:nginx \
     /usr/src/cgit/robots.txt      /var/www/htdocs/cgit/robots.txt
COPY --from=builder --chown=fcgiwrap:nginx --chmod=0755 \
     /usr/src/cgit/filters/        /usr/lib/cgit/filters/

# -----------------------------------------------------------------------------
# Custom theme / filters — medium frequency
# -----------------------------------------------------------------------------
COPY --chown=fcgiwrap:nginx cgit.css /var/www/htdocs/cgit/cgit.css
COPY cgitrc.template         /usr/local/share/cgitrc.template
COPY --chown=fcgiwrap:nginx --chmod=0755 \
     filters/md2html                 /usr/lib/cgit/filters/html-converters/md2html
COPY --chown=fcgiwrap:nginx --chmod=0755 \
     filters/syntax-highlighting.py  /usr/lib/cgit/filters/syntax-highlighting.py
COPY theme/catppuccin_mocha.py     /usr/local/lib/cgit/catppuccin_mocha.py
COPY theme/catppuccin_macchiato.py /usr/local/lib/cgit/catppuccin_macchiato.py
COPY theme/catppuccin_latte.py     /usr/local/lib/cgit/catppuccin_latte.py
COPY nginx/cgit.conf         /etc/nginx/http.d/cgit.conf
COPY nginx/default.conf      /etc/nginx/nginx.conf

# -----------------------------------------------------------------------------
# Entrypoint — changes most frequently
# -----------------------------------------------------------------------------
COPY --chmod=0755 entrypoint.sh /entrypoint.sh

RUN ln -snf /var/www/htdocs/cgit/cgit /var/www/htdocs/cgit/cgit.cgi

# ── Drop root ────────────────────────────────────────────────────────────────
# Everything in this container runs as fcgiwrap (uid 100): nginx master and
# workers, spawn-fcgi/fcgiwrap, the socat cache listener, and the entrypoint
# itself. fcgiwrap's supplementary groups carry the access it needs —
# gitrepos(2000) to read the repository volume and nginx(101) for the fcgiwrap
# socket — so no step here requires uid 0.
#
# Consequences, all handled in the files involved:
#   - nginx listens on 8080 (ports < 1024 need CAP_NET_BIND_SERVICE)
#   - nginx.conf drops its `user` directive
#   - entrypoint.sh no longer chowns runtime dirs or passes -u/-g to spawn-fcgi
#   - the tmpfs mounts in docker-compose.yml need mode=1777, because Docker
#     creates tmpfs as root:root 0755 and uid 100 could not write into them
#
# Numeric, and deliberately WITHOUT a group: `USER 100` resolves fcgiwrap from
# /etc/passwd and keeps its supplementary groups, while spelling the group out
# as `USER 100:82` would set exactly that one group and silently drop
# gitrepos(2000) — the container would then get permission denied on every
# repository. (Numeric also keeps hadolint DL3066 quiet.)
USER 100

EXPOSE 8080

# Probe the web UI through nginx+fcgiwrap. busybox wget needs no writable FS
# (output to /dev/null), so this works under the read-only rootfs.
# Exec form (no shell): wget already exits non-zero on failure, so the
# `|| exit 1` this used to carry was redundant.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:8080/"]

ENTRYPOINT ["/sbin/tini", "--", "/entrypoint.sh"]