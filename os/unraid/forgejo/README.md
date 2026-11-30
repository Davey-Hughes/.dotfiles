# forgejo — the Forgejo stack on the Unraid NAS (192.168.1.69)

Configuration for the Forgejo instance at `forge.daveynet.xyz`: Forgejo, Postgres and the
Actions runner, run as a Docker Compose project by the Compose Manager plugin. Files were
copied from the NAS as they were on 2026-11-30.

## Files

| Path here | Path on the NAS |
|---|---|
| `compose.yaml` | `/boot/config/plugins/compose.manager/projects/forgejo/compose.yaml` |
| `compose.override.yaml` | `/boot/config/plugins/compose.manager/projects/forgejo/compose.override.yaml` (a no-op the plugin needs for a clean shutdown) |
| `build_tokyonight.py`, `patch_themes.py`, `theme-preview.html` | same project directory; the scripts generate and patch the theme CSS |
| `.env.example` | `.../projects/forgejo/.env`, variable names only; the real `.env` holds the secrets and is not tracked |
| `runner/config.yml` | `/mnt/user/appdata/forgejo/runner/config.yml` |
| `custom/` | `/mnt/user/appdata/forgejo/data/gitea/` (`GITEA_CUSTOM`, `/data/gitea` in the container) |

`custom/public/assets/css/` holds the 18 theme files that are on the server. Forgejo serves
`custom/public/assets/*` at `/assets/*`.

Never commit `.env`, `app.ini`, the runner's `.runner` file, or any `.bak`.

## Applying changes

- Compose files: copy them to the Compose Manager project directory on the NAS, then update
  the stack from the Compose Manager page (Docker tab). Compose Manager reads the files from
  there; nothing deploys them from this repo.
- Runner config: copy `runner/config.yml` to the appdata path above and restart the
  `forgejo-runner` container.
- `custom/`: run `deploy.sh` (`--dry-run` lists what would change). It rsyncs `custom/` to the
  NAS owned by `1000:1000`, without `--delete`, and restarts the `forgejo` container only when
  a template changed (Forgejo reads templates at startup; the static files under
  `public/assets/` are served from disk). It will not restart while a `FORGEJO-ACTIONS-TASK`
  container is running: it syncs nothing, lists the jobs, and you rerun it once they finish.
  After a restart it waits for `/api/healthz` to report `pass`. If the restart fails or is
  interrupted after the sync, it prints `ssh root@192.168.1.69 docker restart forgejo`
  and exits non-zero; a rerun would say "nothing to sync", so run that command yourself.
  It refuses to run (before syncing) when `custom/` has uncommitted changes or `HEAD` does
  not contain `origin/main`, so a stale checkout cannot overwrite a newer deployed file;
  `--force` overrides that.
  - It only sees `FORGEJO-ACTIONS-TASK` containers on the NAS runner. Jobs on another runner
    (for example `arch-endeavor`) are invisible to it, so check the Actions page before
    deploying a template change.
  - `merge-wrap-button.js` is loaded by a plain `<script>` tag and is not cache-busted
    (`wrap-commit.js` is, when the button imports it). After changing the button, hard-reload
    the page.

## Upgrading Forgejo

After a Forgejo upgrade, open a pull request's merge form and check that the "Wrap to 72"
button still appears. `custom/public/assets/js/merge-wrap-button.js` finds the form, the
commit-message textarea and the merge-style dropdown by selector, so a changed template can
silently remove the button. The forms and selectors it relies on are listed under
"Constraints" in the design spec, `docs/superpowers/specs/2026-11-30-commit-message-wrap-design.md`
in the redextape repo.
