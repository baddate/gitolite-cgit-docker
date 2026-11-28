#!/usr/bin/env sh

# ── Failure handling ──────────────────────────────────────────────────────────
# Deliberately no blanket `set -e`: the GIT_* injection loop below pipes `env`
# through grep, which exits non-zero whenever no GIT_* variable is set — a
# perfectly normal start that must not abort. So the steps that matter check
# themselves and say what to do about it.
#
# This matters because without it one early failure cascades: a /run that is
# not writable used to produce a screenful of "[IGNORE] <key> not found in
# template", a listener that reported itself started while its script had
# never been created, and a final `spawn-fcgi: bind failed` twenty lines away
# from the actual cause.
die() {
    echo "FATAL: $*" >&2
    exit 1
}

# Nearly every startup failure in this container is one of two things: a path
# that should be a writable tmpfs isn't, or it is one but root-owned 0755 while
# we run unprivileged. Both produce EACCES/ENOENT on the paths below, so say so
# once and reuse it.
WHY_UNWRITABLE="the container runs as uid $(id -u) with a read-only rootfs; /run and /tmp must be tmpfs mounts with mode=1777 (see the tmpfs: block in docker-compose.yml)"

# ── Runtime directory setup ───────────────────────────────────────────────────
# The container runs unprivileged as fcgiwrap (Dockerfile USER), so there is no
# chown here: every directory is created by — and therefore owned by — the only
# user in play. nginx workers run as that same user, so 0700 is enough.
#   /run/fcgiwrap   — fcgiwrap Unix socket dir
#   /run/nginx      — nginx pid/lock files
#   /tmp/nginx      — nginx temp files (rootfs is read-only, so this is tmpfs)
#   /run/cgit-cache — cgit page cache, written by the CGI
#
# These live on tmpfs mounts that Docker creates as root:root; docker-compose.yml
# mounts them mode=1777 so an unprivileged uid can create these subdirectories.
setup_runtime_dirs() {
    for _dir in /run/fcgiwrap /run/nginx /tmp/nginx /run/cgit-cache; do
        mkdir -p "$_dir" || die "cannot create $_dir — $WHY_UNWRITABLE"
        chmod 0700 "$_dir" || die "cannot chmod $_dir — $WHY_UNWRITABLE"
    done
}
setup_runtime_dirs

# ── cgitrc ────────────────────────────────────────────────────────────────────
# Generated at runtime into /run (tmpfs) so the image stays read-only.
# Mode 0600: the CGI that reads it runs as the same unprivileged user that
# writes it, so nothing else needs access.
CONFIG=/run/cgitrc
mkdir -p "$(dirname "$CONFIG")" || die "cannot create $(dirname "$CONFIG") — $WHY_UNWRITABLE"
cp /usr/local/share/cgitrc.template "$CONFIG" || die "cannot write $CONFIG — $WHY_UNWRITABLE"
chmod 0600 "$CONFIG" || die "cannot chmod $CONFIG — $WHY_UNWRITABLE"

# ── Dynamic Runtime Config Injection (with Comment Support) ──────────────────

echo "Initializing cgitrc with environment variables..."

# Both prefixes are accepted. CGIT_* is what .env.example and README document
# and is the one to prefer, because GIT_* collides with git's own environment
# (GIT_DIR, GIT_AUTHOR_NAME, …). GIT_* keeps working so existing deployments
# are not broken by this reconciliation. Previously only GIT_* matched, so
# every documented CGIT_ROOT_TITLE / CGIT_ROOT_DESC was silently ignored.
env | grep -E '^(CGIT|GIT)_' | while read -r line; do
    var_name=${line%%=*}
    eval var_value="\$$var_name"

    [ -z "$var_value" ] && continue

    # Transform: CGIT_ROOT_TITLE / GIT_ROOT_TITLE -> root-title
    case "$var_name" in
        CGIT_*) _key_src=${var_name#CGIT_} ;;
        *)      _key_src=${var_name#GIT_}  ;;
    esac
    config_key=$(echo "$_key_src" | tr '[:upper:]' '[:lower:]' | tr '_' '-')

    # Support both 'key=' and '#key='
    # 1. Check if the key exists (commented or not)
    if grep -iq "^#\?${config_key}=" "$CONFIG"; then
        # 2. Replace the line: remove leading # if present, and update value
        # Using a different delimiter (pipe |) in sed to avoid issues with URLs in values
        sed -i "s|^#\?${config_key}=.*|${config_key}=${var_value}|" "$CONFIG"
        printf "  [APPLIED] %-25s -> %s\n" "$var_name" "$config_key"
    else
        echo "  [IGNORE] $config_key not found in $CONFIG template."
    fi
done

echo "Configuration injection complete."

# ── Cache invalidation listener ───────────────────────────────────────────────
# Listens on TCP 9000 (internal network only, not exposed in docker-compose).
# gitolite's post-receive hook connects and sends a shared secret token;
# if it matches REPO_INVALIDATE_SECRET, the scanrc cache is wiped so newly
# created repositories appear in cgit without a restart.
#
# Security notes:
#   - Port 9000 is NOT exposed in docker-compose (no ports: mapping), so it
#     is only reachable from containers on the same Docker network.
#   - The secret prevents any container on git-net from triggering a flush;
#     deleting cache files is low-risk but the check costs nothing.
#   - socat forks per connection (fork) and exits after one command (EXEC).
#   - The listener is bidirectional (no -u): the OK/FAIL acknowledgement
#     travels back to post-receive, which logs it on the pushing client. With
#     -u the reply was discarded, so a secret mismatch between the two
#     containers looked exactly like a success from the gitolite side.
#
if [ -n "${REPO_INVALIDATE_SECRET:-}" ]; then
    cat <<EOF > /run/cgit-cleaner.sh || die "cannot write /run/cgit-cleaner.sh — $WHY_UNWRITABLE"
#!/bin/sh
# fd 3 keeps the socket socat handed us on stdout; everything else is diverted
# to the container log. Without saving it first, the \`exec >\` below would send
# the acknowledgement to the log too and the caller would see nothing.
exec 3>&1
exec > /proc/1/fd/2 2>&1

read -t 2 -r token
if [ "\$token" = "$REPO_INVALIDATE_SECRET" ]; then
    find /run/cgit-cache -maxdepth 1 -name "rc-*" -delete
    echo "[cgit-cleaner] SUCCESS: cache cleared"
    echo "OK" >&3
else
    echo "[cgit-cleaner] FAILED: invalid token"
    echo "FAIL" >&3
fi
exec 3>&-
EOF
    # 0600, not 0755: the script has REPO_INVALIDATE_SECRET baked into it, so
    # nothing but the user that runs the listener has any business reading it.
    # It is never exec'd directly either — see the EXEC line below.
    chmod 0600 /run/cgit-cleaner.sh || die "cannot chmod /run/cgit-cleaner.sh — $WHY_UNWRITABLE"

    # /bin/sh runs the script instead of socat exec'ing it: Docker mounts tmpfs
    # noexec by default (both `--tmpfs` and the compose `tmpfs:` shorthand), so
    # anything under /run is unexecutable no matter what its mode bits say.
    # exec'ing it directly failed with
    #     socat E execvp("/run/cgit-cleaner.sh"): Permission denied
    # on every connection — and because the listener used to be unidirectional
    # the hook never saw that, so cache invalidation had been silently dead.
    # Reading the file only needs read permission, which is why this works and
    # why no `exec` tmpfs option is required of whoever deploys this.
    socat -d TCP-LISTEN:9000,bind=0.0.0.0,fork,reuseaddr \
        EXEC:"/bin/sh /run/cgit-cleaner.sh" \
        2>/proc/1/fd/2 &

    echo "[cgit-cleaner] cache invalidation listener started on :9000"
else
    echo "[cgit-cleaner] REPO_INVALIDATE_SECRET not set, disabled" >&2
fi

# ── fcgiwrap ──────────────────────────────────────────────────────────────────
# No -u/-g: those make spawn-fcgi call setuid/setgid, which only root may do.
# We are already fcgiwrap, and nginx runs as the same user, so 0600 on the
# socket is sufficient — there is no second identity to grant access to.
spawn-fcgi \
    -s /run/fcgiwrap/fcgiwrap.socket \
    -M 0600 \
    -f /usr/bin/fcgiwrap \
    || die "spawn-fcgi could not bind /run/fcgiwrap/fcgiwrap.socket — $WHY_UNWRITABLE"

# Wait for socket to be ready before starting nginx.
# Avoids 502 on the first few requests after container start.
_timeout=50
while [ ! -S /run/fcgiwrap/fcgiwrap.socket ]; do
    if [ "$_timeout" -le 0 ]; then
        die "fcgiwrap socket /run/fcgiwrap/fcgiwrap.socket did not appear within 5s; spawn-fcgi returned success, so fcgiwrap itself most likely exited — check the lines above"
    fi
    sleep 0.1
    _timeout=$((_timeout - 1))
done

# ── nginx ─────────────────────────────────────────────────────────────────────
exec nginx -g "daemon off;"
