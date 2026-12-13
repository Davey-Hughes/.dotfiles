#!/usr/bin/env bash
# Sync custom/ to the Forgejo custom directory on the NAS, and restart Forgejo
# only when a template changed (Forgejo reads templates at startup; the static
# files under public/ are served from disk on every request).
#
# Usage: deploy.sh [--dry-run] [--force]
#
# No --delete: Forgejo writes its own files under the custom directory.
# Files are compared by checksum and mtimes are not copied: a checkout stamps
# every file with the checkout time, so mtimes would list unchanged files.
# A restart kills any Actions job container that is running, so when a template
# changed and one is, the script syncs nothing and asks for a rerun.
# A checkout that is behind origin/main, or has uncommitted changes under
# custom/, would overwrite newer deployed files, so the script refuses to run
# from one unless given --force.
set -euo pipefail

NAS=root@192.168.1.69
DEST=/mnt/user/appdata/forgejo/data/gitea/
HEALTH_URL=https://forge.daveynet.xyz/api/healthz

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

dry_run=0
force=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=1 ;;
    --force) force=1 ;;
    *) echo "usage: ${0##*/} [--dry-run] [--force]" >&2; exit 2 ;;
  esac
done

refuse() {
  echo "refusing to deploy: $1" >&2
  echo "fix that, or pass --force to deploy this checkout anyway" >&2
  exit 1
}

if [ "$force" = 0 ]; then
  git -C "$here" fetch --quiet origin || refuse "git fetch origin failed, so I cannot tell whether this checkout is current"
  if [ -n "$(git -C "$here" status --porcelain -- custom/)" ]; then
    refuse "custom/ has uncommitted changes"
  fi
  if ! git -C "$here" merge-base --is-ancestor origin/main HEAD; then
    refuse "HEAD does not contain origin/main; pull first"
  fi
fi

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

# A rerun after a sync finds nothing to sync, so it would never restart.
restart_pending=0
on_exit() {
  if [ "$restart_pending" = 1 ]; then
    echo "forgejo was not restarted; the templates may be synced. Restart it with:" >&2
    echo "  ssh $NAS docker restart forgejo" >&2
  fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$template_changed" = 1 ]; then restart_pending=1; fi

sync >/dev/null

if [ "$template_changed" = 0 ]; then
  echo "no template changed; not restarting forgejo"
  exit 0
fi

echo "a template changed; restarting forgejo"
ssh "$NAS" docker restart forgejo >/dev/null
restart_pending=0

for _ in $(seq 1 30); do
  if grep -Eq '"status": *"pass"' < <(curl -fsS "$HEALTH_URL" 2>/dev/null); then
    echo "forgejo restarted and healthy"
    exit 0
  fi
  sleep 2
done
echo "forgejo did not report healthy within 60 s: $HEALTH_URL" >&2
exit 1
