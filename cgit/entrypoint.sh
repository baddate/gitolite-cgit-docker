#!/usr/bin/env sh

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
    mkdir -p /run/fcgiwrap   && chmod 0700 /run/fcgiwrap
    mkdir -p /run/nginx      && chmod 0700 /run/nginx
    mkdir -p /tmp/nginx      && chmod 0700 /tmp/nginx
    mkdir -p /run/cgit-cache && chmod 0700 /run/cgit-cache
}
setup_runtime_dirs

# ── cgitrc ────────────────────────────────────────────────────────────────────
# Generated at runtime into /run (tmpfs) so the image stays read-only.
# Mode 0600: the CGI that reads it runs as the same unprivileged user that
# writes it, so nothing else needs access.
CONFIG=/run/cgitrc
mkdir -p "$(dirname "$CONFIG")"
cp /usr/local/share/cgitrc.template "$CONFIG"
chmod 0600 "$CONFIG"

# ── Dynamic Runtime Config Injection (with Comment Support) ──────────────────

echo "Initializing cgitrc with environment variables..."

env | grep '^GIT_' | while read -r line; do
    var_name=${line%%=*}
    eval var_value="\$$var_name"

    [ -z "$var_value" ] && continue

    # Transform: GIT_ROOT_TITLE -> root-title
    config_key=$(echo "${var_name#GIT_}" | tr '[:upper:]' '[:lower:]' | tr '_' '-')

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
#
if [ -n "${REPO_INVALIDATE_SECRET:-}" ]; then
    cat <<EOF > /run/cgit-cleaner.sh
#!/bin/sh
exec > /proc/1/fd/2 2>&1

read -t 2 -r token
if [ "\$token" = "$REPO_INVALIDATE_SECRET" ]; then
    find /run/cgit-cache -maxdepth 1 -name "rc-*" -delete
    echo "[cgit-cleaner] SUCCESS: Cache cleared."
    echo "OK" >&1
else
    echo "[cgit-cleaner] FAILED: Invalid token."
    echo "FAIL" >&1
fi
EOF
    chmod +x /run/cgit-cleaner.sh

    socat -u -d TCP-LISTEN:9000,bind=0.0.0.0,fork,reuseaddr \
        EXEC:"/run/cgit-cleaner.sh" \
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
    -f /usr/bin/fcgiwrap

# Wait for socket to be ready before starting nginx.
# Avoids 502 on the first few requests after container start.
_timeout=50
while [ ! -S /run/fcgiwrap/fcgiwrap.socket ]; do
    if [ "$_timeout" -le 0 ]; then
        echo "ERROR: fcgiwrap socket not ready after 5s" >&2
        exit 1
    fi
    sleep 0.1
    _timeout=$((_timeout - 1))
done

# ── nginx ─────────────────────────────────────────────────────────────────────
exec nginx -g "daemon off;"
