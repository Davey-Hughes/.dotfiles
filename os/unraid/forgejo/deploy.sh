#!/usr/bin/env bash
# Sync custom/ to the Forgejo custom directory on the NAS, and restart Forgejo
# only when a template changed (Forgejo reads templates at startup; the static
# files under public/ are served from disk on every request).
#
# Usage: deploy.sh [--dry-run]
#
# No --delete: Forgejo writes its own files under the custom directory.
# Files are compared by checksum and mtimes are not copied: a checkout stamps
# every file with the checkout time, so mtimes would list unchanged files.
# A restart kills any Actions job container that is running, so when a template
# changed and one is, the script syncs nothing and asks for a rerun.
set -euo pipefail

NAS=root@192.168.1.69
DEST=/mnt/user/appdata/forgejo/data/gitea/
HEALTH_URL=https://forge.daveynet.xyz/api/healthz

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

dry_run=0
case "${1:-}" in
  "") ;;
  --dry-run) dry_run=1 ;;
  *) echo "usage: ${0##*/} [--dry-run]" >&2; exit 2 ;;
esac

sync() {
  rsync -rl --checksum --chown=1000:1000 --itemize-changes "$@" "$here/custom/" "$NAS:$DEST"
}

changes=$(sync -n)

if [ -z "$changes" ]; then
  echo "nothing to sync"
  exit 0
fi
echo "$changes"

# Lines starting with "." are attribute-only (directory times); a template
# change is a file or directory that was created or updated under templates/.
template_changed=0
if grep -Eq '^[^. ][^ ]* +templates/' <<<"$changes"; then
  template_changed=1
fi

if [ "$dry_run" = 1 ]; then
  if [ "$template_changed" = 1 ]; then
    echo "dry run: a template changed, so forgejo would be restarted"
  else
    echo "dry run: no template changed, so forgejo would not be restarted"
  fi
  exit 0
fi

# Checked before syncing, so that a refusal leaves the change pending and a
# rerun still sees the template as changed.
if [ "$template_changed" = 1 ]; then
  running=$(ssh "$NAS" "docker ps --filter name=FORGEJO-ACTIONS-TASK --format '{{.Names}}'")
  if [ -n "$running" ]; then
    echo "nothing synced: a template changed and Actions jobs are running:" >&2
    echo "$running" >&2
    echo "rerun ${0##*/} when they have finished" >&2
    exit 1
  fi
fi

sync >/dev/null

if [ "$template_changed" = 0 ]; then
  echo "no template changed; not restarting forgejo"
  exit 0
fi

echo "a template changed; restarting forgejo"
ssh "$NAS" docker restart forgejo >/dev/null

for _ in $(seq 1 30); do
  if curl -fsS "$HEALTH_URL" 2>/dev/null | grep -Eq '"status": *"pass"'; then
    echo "forgejo restarted and healthy"
    exit 0
  fi
  sleep 2
done
echo "forgejo did not report healthy within 60 s: $HEALTH_URL" >&2
exit 1
