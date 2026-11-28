#!/bin/sh
# post-receive: notify cgit to invalidate its repository list cache.
#
# Sends REPO_INVALIDATE_SECRET to cgit's cache invalidation listener (TCP 9000).
# cgit deletes rc-* files and re-scans repositories on the next request,
# making newly created repositories visible immediately.

if [ -f /tmp/gitolite.env ]; then
    . /tmp/gitolite.env
else
    echo "post-receive: warning: /tmp/gitolite.env not found" >&2
fi

SOCAT_HOST="${SOCAT_HOST:-cgit}"
SOCAT_PORT="${SOCAT_PORT:-9000}"
SECRET="${REPO_INVALIDATE_SECRET:-}"

if [ -z "$SECRET" ]; then
    echo "post-receive: REPO_INVALIDATE_SECRET not set, skipping cache invalidation" >&2
    exit 0
fi

# The listener replies OK or FAIL. Everything below is reported on stderr so it
# reaches the pushing client through gitolite, and every outcome is non-fatal:
# the cgit cache expires on its own via cache-scanrc-ttl.
if response="$(printf '%s\n' "$SECRET" | nc -w2 "$SOCAT_HOST" "$SOCAT_PORT" 2>/dev/null)"; then
    case "$response" in
        OK*)
            echo "post-receive: cgit cache invalidated" >&2
            ;;
        FAIL*)
            echo "post-receive: warning: cgit rejected the token — REPO_INVALIDATE_SECRET differs between the gitolite and cgit containers" >&2
            ;;
        "")
            echo "post-receive: warning: cgit accepted the connection but sent no acknowledgement" >&2
            ;;
        *)
            echo "post-receive: warning: unexpected reply from cgit: $response" >&2
            ;;
    esac
else
    echo "post-receive: warning: could not reach cgit cache invalidation listener at $SOCAT_HOST:$SOCAT_PORT" >&2
fi

exit 0
