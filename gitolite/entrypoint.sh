#!/usr/bin/env sh

# ── SSH host config (root needed: writes to /etc/ssh) ──────
if [ ! -f /etc/ssh/sshd_config ]; then
    cp /etc/ssh/sshd_config.default /etc/ssh/sshd_config
fi

# Generate host key as root; owned by root, readable by sshd
if [ ! -f /etc/ssh/ssh_host_ed25519_key ]; then
    ssh-keygen -t ed25519 -f /etc/ssh/ssh_host_ed25519_key -N ""
fi

# ── Volume ownership fix ───────────────────────────────────
# Skipped after first run (stamp file) unless FORCE_CHOWN=1.
# Checks UID:GID — GID must be 2000 (gitrepos) so fcgiwrap in the
# cgit container can read repositories via gitrepos group membership.
# The stamp deliberately does NOT live in /var/lib/git/.gitolite: that is
# gitolite's own private directory, and creating it before gitolite has ever
# run makes `gitolite setup` treat the installation as already initialised. It
# then skips creating .gitolite/logs, and since its log file is the only
# channel it has for reporting errors, the first failure surfaced as the
# misleading pair
#     FATAL: errors found but logfile could not be created
#     FATAL: /var/lib/git/.gitolite/logs/gitolite-<date>.log: No such file...
# with the real error ("'-pk' or '-a' required") never shown, and setup
# aborting before any repository was created. A deployment on a fresh volume
# never got off the ground.
#
# Existing deployments carry the old stamp inside .gitolite, so they will run
# the ownership fix once more on the next start. It is idempotent.
_stamp=/var/lib/git/.permissions-fixed
_owner="$(stat -c '%u:%g' /var/lib/git 2>/dev/null || echo 0:0)"
if [ "${FORCE_CHOWN:-}" = "1" ] || [ ! -f "$_stamp" ] || [ "$_owner" != "1000:2000" ]; then
    chown -R 1000:2000 /var/lib/git
    chmod 750 /var/lib/git
    # setgid on repositories dir: new subdirs inherit gitrepos (GID 2000) as
    # their group, so core.sharedRepository=group propagates correctly without
    # needing --shared on every git init.
    [ -d /var/lib/git/repositories ] && chmod g+s /var/lib/git/repositories
    # One-time migration: make existing repo objects group-readable.
    # core.sharedRepository=group only affects newly written files; existing
    # objects need a manual fix on first run.
    chmod -R g+rX /var/lib/git/repositories 2>/dev/null || true
    find /var/lib/git/repositories -type d -exec chmod g+s {} + 2>/dev/null || true
    # As git, not root: everything under the gitolite home must stay owned by
    # the user gitolite runs as.
    su-exec git mkdir -p "$(dirname "$_stamp")"
    su-exec git touch "$_stamp"
fi

# ── gitolite init ─────────────────────────────────────────────────────────────
GIT_HOME=/var/lib/git

if [ ! -f "$GIT_HOME/.ssh/authorized_keys" ]; then
    echo "$SSH_KEY" > "/tmp/${SSH_KEY_NAME}.pub"
    chmod 644 "/tmp/${SSH_KEY_NAME}.pub"
    su-exec git gitolite setup -pk "/tmp/${SSH_KEY_NAME}.pub"
    rm -f "/tmp/${SSH_KEY_NAME}.pub"
fi

# ── gitolite config ───────────────────────────────────────────────────────────
# Only copy default rc on first run so user customisations are never
# overwritten on restart.
if [ "${FORCE_CHOWN:-}" = "1" ] || [ ! -f "$GIT_HOME/.gitolite.rc" ]; then
    su-exec git cp /usr/local/share/gitolite.rc.default "$GIT_HOME/.gitolite.rc"
    chown 1000:2000 "$GIT_HOME/.gitolite.rc"
    chmod 640 "$GIT_HOME/.gitolite.rc"
fi

# ── Propagate hooks and LOCAL_CODE ───────────────────────────────────────────
# gitolite setup compiles config + symlinks hooks from LOCAL_CODE into every
# existing repository. Runs on every start so hook changes take effect
# without needing a manual push.
rm -f /var/lib/git/.gitolite/hooks/common/post-receive
su-exec git env HOME="$GIT_HOME" gitolite setup

# ── SSH dir permissions (run as root, files owned by git) ──
if [ "${FORCE_CHOWN:-}" = "1" ] || [ -d /var/lib/git/.ssh ]; then
    chown -R 1000:1000 /var/lib/git/.ssh
    chmod 700 /var/lib/git/.ssh
    [ -f /var/lib/git/.ssh/authorized_keys ] && chmod 600 /var/lib/git/.ssh/authorized_keys
fi

# ── Cache invalidation env file ───────────────────────────────────────────────
# gitolite cleans the environment before running hooks, so the secret cannot
# be inherited from sshd. Write it to a file that post-receive can source.
if [ -n "${REPO_INVALIDATE_SECRET:-}" ]; then
    printf 'REPO_INVALIDATE_SECRET=%s\nSOCAT_HOST=%s\nSOCAT_PORT=%s\n' \
        "$REPO_INVALIDATE_SECRET" \
        "${SOCAT_HOST:-cgit}" \
        "${SOCAT_PORT:-9000}" \
        > /tmp/gitolite.env
    chown git:git /tmp/gitolite.env
    chmod 600 /tmp/gitolite.env
else
    echo "[WARN] REPO_INVALIDATE_SECRET not set, cache invalidation disabled" >&2
fi


# ── START sshd ─────────────────────────────────────────────
# sshd must start as root so it can:
#   1. bind port 22
#   2. manage its own privilege-separated child processes (ssh-privsep)
# It does NOT need to exec as git — it will drop privileges per-session
# via its internal privsep mechanism (AuthorizedKeysFile + ForceCommand).
#
# no-new-privileges:true is therefore intentionally NOT set on this
# container (see docker-compose.yml comment).  All git operations run
# as the git user via gitolite's ForceCommand, never as root.
exec /usr/sbin/sshd -D -e
