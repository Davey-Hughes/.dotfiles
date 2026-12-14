# Register the macOS runner through server.connections Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `setup-cirunner.sh` stops calling the deprecated `forgejo-runner register` and instead renders a `server.connections` entry, with the token in a file, into the runner's `config.yml`.

**Architecture:** A new setup step, "5. connection to Forgejo", settles the runner's uuid and token before any file is rendered. It takes them from an existing `.runner` (migration), from the installed `config.yml` plus the token file (rerun), or from davey at a prompt (fresh install, after "Create new runner" in Forgejo's web UI). `render_config` takes the uuid as an argument; the token goes to `/Users/cirunner/.local/share/forgejo-runner/token` through `put`; `.runner` is deleted right after the new `config.yml` is installed, because runner 13.3.0 refuses to start while both exist.

**Tech Stack:** bash, the repo's shell test harness (`tests/lib.sh`), forgejo-runner 13.3.0, Forgejo 17.0.2.

**Spec:** `~/.local/state/agents/.dotfiles/ci-runner-server-connections/handoff.md` (the task) and `docs/superpowers/specs/2026-12-12-macos-ci-runner-design.md` (the runner's design; line 359 left this choice open).

## Findings that decide the design (checked 2026-12-13)

- runner 13.3.0 `internal/pkg/config/registration.go` `FromRegistration`: if `runner.file` exists and the config has any `server.connections`, loading fails with `server connection conflict between "<file>" and config`. If the file is missing, nothing is logged. Confirmed with the installed binary against a dead local URL: with both present it stops at config load; with `.runner` gone it reads `token_url` and calls Declare on the configured URL.
- `FromRegistration` turns `.runner` into the same `Connection{URL, UUID, Token}` a config entry produces, and `runner.labels` overrides `.runner`'s labels either way. Copying uuid and token into a connection is therefore the same registration: no re-registration.
- `token_url` accepts only `file:` URLs; the value is whitespace-trimmed and must match `^[a-z0-9]*$` (case-insensitive). The live token is 40 alphanumeric characters.
- Forgejo 17 docs (`docs/admin/actions/registration.md`, branch v17.0): the recommended way to get a uuid and token is the web UI, `/admin/actions/runners` > Create new runner, which shows both. The alternatives are the HTTP API and `forgejo forgejo-cli actions register --secret` on the server.

## Global Constraints

- Never print the runner token, and never print `.runner`'s contents (the uuid included), in setup output, tests or logs.
- The token never appears on a command line: it moves only through pipes and bash builtins (`read`, `printf`).
- Files in cirunner's home are read and written as cirunner (`as_cirunner`, `put`), never by root directly.
- Token file: `/Users/cirunner/.local/share/forgejo-runner/token`, owned by cirunner, mode 600.
- Connection: name `forge`, `url: https://forge.daveynet.xyz/`, no `labels` of its own (it uses `runner.labels`).
- Keep `runner.file: /Users/cirunner/.local/share/forgejo-runner/.runner` in the config, so the runner's legacy lookup lands on the one path setup controls rather than `.runner` in its working directory.
- Tests run on macOS and, as root, in CI's Linux container: no plutil, no python there.

## Review Focus

1. A token pasted into the UUID prompt: setup must stop without echoing what was typed.
2. A `config.yml` a job edited (jobs can write it) with a malformed uuid: setup must not carry that value into the new YAML; it asks again.
3. A `.runner` missing its token or uuid key: setup stops, writes no token file, and keeps `.runner`.
4. A setup run that stops between installing `config.yml` and deleting `.runner`: the rerun must still find `.runner` and migrate again (idempotent).
5. A link a job left at `.runner`: deleting it removes the link, not its target.

---

### Task 1: setup renders and settles the connection

**Files:**
- Modify: `os/macos/config/ci-runner/setup-cirunner.sh` (variables 19-24, `render_config` 49-73, `render_all` 277-287, `register_runner`/`do_register` 444-468, `do_install` 577-600, `main` usage)
- Test: `tests/test-ci-runner-macos.sh` (rendered-files checks 167-176; replace the do_register cases 1070-1084)

**Interfaces:**
- Produces:
  - `TOKEN_FILE="$CI_HOME/.local/share/forgejo-runner/token"` (replaces davey's `.regtoken` path); `PLUTIL=/usr/bin/plutil`; `UUID_PLACEHOLDER=00000000-0000-0000-0000-000000000000`.
  - `render_config <uuid>`: today's config plus a `server.connections.forge` block with `url`, `uuid` and `token_url: file://$TOKEN_FILE`.
  - `render_all <dir> [uuid]`: uuid defaults to `$UUID_PLACEHOLDER` (the `--render` mode).
  - `valid_uuid <s>`: 8-4-4-4-12 hex digits. `valid_token <s>`: one or more ASCII letters and digits.
  - `connect`: sets the global `RUNNER_UUID` and leaves a valid token in `$TOKEN_FILE`, or stops. Order: `.runner` exists → read `uuid` and `token` with `as_cirunner "$PLUTIL" -extract <key> raw -o - "$RUNNER_FILE"`; else a valid token in `$TOKEN_FILE` and a valid `uuid:` in `$CI_CONFIG` (both read with `as_cirunner cat`) → reuse; else prompt (`UUID:` with `read -r`, `Token (not shown):` with `read -rs`), naming `https://forge.daveynet.xyz/admin/actions/runners` and `$RUNNER_NAME`. Validates before writing; writes with `printf '%s\n' "$token" | put 600 "$TOKEN_FILE"`, then rereads the file and compares, in memory.
  - `retire_runner_file`: if `$RUNNER_FILE` exists (or is a link), checks that `$CI_CONFIG` holds `      uuid: $RUNNER_UUID`, then `as_cirunner rm -f "$RUNNER_FILE"`; stops and keeps it otherwise.
  - Steps become: 5. connection to Forgejo (`connect`), 6. files (`render_all "$WORK" "$RUNNER_UUID"`, install, put config, `retire_runner_file`), 7. firewall, 8. LaunchAgents, 9. other agents. `register_runner`, `do_register`, `RUNNER_LABELS` and the "refuses while a runner runs" guard go.

- [ ] **Step 1: Write the failing tests**

Rendered files (`c="$R/config.yml"`): keep the `runner.file` check; add `grep -qx` checks for `  connections:`, `    forge:`, `      url: https://forge.daveynet.xyz/`, `      uuid: 00000000-0000-0000-0000-000000000000`, `      token_url: file:///Users/cirunner/.local/share/forgejo-runner/token`, and that no line matches `^ *token:`. `sh_run 'render_config 0123abcd-0000-4000-8000-00000000abcd'` puts that uuid on the `      uuid:` line.

Setup functions, with `RH="$T/rhome"`, a one-line `.runner` JSON fixture (uuid `0123abcd-0000-4000-8000-00000000abcd`, token `Tok3nValue9`), a `plutil-json` stub that prints the named key's string value via sed, and `conn()` running `connect` under `sh_run` with `CI_HOME`, `RUNNER_FILE`, `TOKEN_FILE`, `CI_CONFIG` and `PLUTIL` pointed into `$RH` and the stub, writing `$RUNNER_UUID` to `$T/uuid`:
- "setup: moves .runner's uuid and token into a connection, printing neither": rc 0; `$T/uuid` is the fixture uuid; token file holds `Tok3nValue9`, mode `-rw-------`; `setup.out` contains neither `Tok3nValue9` nor `0123abcd`; `calls` has no `register`.
- "setup: a .runner without a token stops, keeping .runner and writing no token file".
- "setup: with a token file and a uuid in config.yml, connect asks nothing" (stdin `/dev/null`, rc 0, no `UUID:` in output).
- "setup: a malformed uuid in config.yml is not reused" (token present, `      uuid: x; rm`, stdin `/dev/null` → rc 1, `UUID:` prompt shown, `STOP`).
- "setup: with nothing, connect asks for the uuid and token and saves the token" (stdin `<uuid2>\nT0kenTwo\n`; rc 0; file holds `T0kenTwo`; output names `https://forge.daveynet.xyz/admin/actions/runners` and lacks `T0kenTwo`).
- "setup: a token pasted as the uuid stops without echoing it" (stdin `Tok3nValue9\n…` → rc 1, no token file, output lacks `Tok3nValue9`).
- "setup: a token with other characters stops without echoing it" (`bad token!`).
- `retire_runner_file`: "deletes .runner once config.yml holds its uuid"; "keeps .runner when config.yml lacks the uuid" (rc 1); "removes a link at .runner, not its target".

- [ ] **Step 2: Run them to see them fail**

Run: `bash tests/test-ci-runner-macos.sh 2>&1 | grep -E 'FAIL|passed|failed'`
Expected: the new checks FAIL (`connect: command not found` and missing config lines).

- [ ] **Step 3: Implement the interfaces above in `setup-cirunner.sh`**

Comments say why: the runner refuses to start while `.runner` and a connection both exist; uuid and token are read as cirunner because a job can leave a link at `.runner`; the uuid is not printed because it is half of the runner's credentials.

- [ ] **Step 4: Run the tests to see them pass**

Run: `bash tests/test-ci-runner-macos.sh 2>&1 | tail -3`
Expected: `ci-runner-macos passed`, shellcheck ok.

- [ ] **Step 5: Check the rendered config with the real runner**

Render with a test uuid, point `token_url`, `file` and `workdir_parent` at a scratch dir, set `cache.enabled: false` and the url to `http://127.0.0.1:9/`, and run `forgejo-runner daemon --config` under `perl -e 'alarm 8; exec @ARGV'`. Expected: `fail to invoke Declare ... 127.0.0.1:9: connect: connection refused` (config accepted); with a `.runner` beside it, `server connection conflict`.

- [ ] **Step 6: Commit**

`git commit -m "feat(ci-runner): connect through server.connections, not register"`

### Task 2: docs say how it connects now

**Files:**
- Modify: `os/macos/config/ci-runner/README.md` (98-100, 171, Files table 441, Rebuild from scratch 456-473, rerun paragraph 475-476, To register again 490-496)
- Modify: `docs/superpowers/specs/2026-12-12-macos-ci-runner-design.md` (110-117, 345, 359)

- [ ] **Step 1: README**
  - 98: jobs can read the runner's token file (`token`), not `.runner`.
  - 171: the prune's skip count is in `~/.local/share/forgejo-runner`.
  - Files table: `config.yml` row adds "the connection to the forge (uuid)"; the `.runner` row becomes `/Users/cirunner/.local/share/forgejo-runner/token`: the runner's token, written by setup; keep it.
  - Rebuild step 2: in the forge, Site administration > Actions > Runners (`https://forge.daveynet.xyz/admin/actions/runners`), Create new runner named `macos-davids-mbp`; keep the page with its UUID and token open. Step 3: setup asks for the account password, then the UUID and token.
  - Rerun paragraph: keeps the account, its password and the connection; an old `.runner` is moved into `config.yml` and the token file, then deleted.
  - "To connect it again": delete the runner in the forge, create a new one as in step 2, delete the token file (`cd / && sudo -u cirunner rm /Users/cirunner/.local/share/forgejo-runner/token`), rerun setup; the M5 paragraph about register's arguments goes.
- [ ] **Step 2: Spec**: 110-117 and 345 name the token file and the web UI; 359 records "`server.connections` with `token_url` (2026-12-13): `register` is deprecated in runner 13.3.0", moved out of "Left to the builder" into the registration bullet.
- [ ] **Step 3: Verify**: `rg -n -F -e regtoken -e 'forgejo-runner register' -e generate-runner-token os/macos docs/superpowers/specs tests` finds nothing but deliberate history; tests still pass.
- [ ] **Step 4: Commit**: `git commit -m "docs(ci-runner): explain the server.connections setup"`

### Task 3: live migration and PR (needs davey)

- [ ] **Step 1:** Full branch review (`git diff origin/main...HEAD`) by a fresh reviewer; report findings to davey before the PR.
- [ ] **Step 2:** Push the branch; CI's Linux container runs the tests (commit status API).
- [ ] **Step 3:** davey runs, outside tmux/herdr: `sudo /Users/davey/.local/state/agents/.dotfiles/ci-runner-server-connections/worktree/os/macos/config/ci-runner/setup-cirunner.sh`. Expected: step 5 says it moved `.runner`; step 6 deletes it.
- [ ] **Step 4:** Check: `ci-watch` shows the runner running and `sandbox: on`; `.runner` is gone and the token file is cirunner's, mode 600 (`ls -l` only); the forge lists exactly one `macos-davids-mbp`, online.
- [ ] **Step 5:** Dispatch `macos-runner-smoke.yml` on the branch; read the result from the forge DB.
- [ ] **Step 6:** Open the PR (title ≤ 65 chars, linking the smoke run), `forge-merge --dry-run <N>`, then `forge-merge --yes <N>` once davey agrees; fast-forward `~/.dotfiles`, remove the worktree, update the memory note.
