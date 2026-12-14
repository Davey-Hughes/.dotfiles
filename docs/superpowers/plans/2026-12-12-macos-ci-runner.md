# macOS CI runner Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

> **Superseded in part (2026-12-13).** Where they differ from the text below, Task 9, the rulings in the lane's ledger (`.superpowers/sdd/2026-12-12-macos-ci-runner/progress.md` in `~/.dotfiles`) and davey's 2026-12-13 branch decision win. In short: the work lands on the `macos-ci-runner` branch and is squash-merged, not committed to `main` or pushed after Tasks 6 and 8; newsyslog is gone, and `prune-ci-caches` trims the logs; `ci-awake` and `prune-ci-caches` live in `/usr/local/libexec`, not `~/.local/bin`; the pf anchor has five lines, not two; the smoke workflow's steps are Task 9's, not Task 8's. From the final review: the runner LaunchAgent's `KeepAlive` is `{SuccessfulExit: false}` and its `ExitTimeOut` 60, launchd's maximum, and every planned stop drains the runner by SIGTERM first (spec part 2); the profile also denies mounts, the `installd.user` and `CoreSimulatorService` services, renaming `Library/Caches` or `Library/Developer`, and links directly in them (spec part 8); the setup script disables the agents in `/Library/LaunchAgents` for `cirunner`'s session; and the prune's cache reset drains the runner, boots its job out, and bootstraps it again from its plist.

**Goal:** A third Forgejo Actions runner, `macos-davids-mbp`, runs `runs-on: macos` jobs on the Mac as the `cirunner` account, inside its logged-in session, walled off from davey's home and local ports, and proves it with a smoke workflow.

**Architecture:** Everything that can be tested without root lives in `os/macos/config/ci-runner/` and `os/macos/home/.local/bin/` as bash scripts with a test file, `tests/test-ci-runner-macos.sh`, that runs them against stub commands. `setup-cirunner.sh --render DIR` writes every generated file (runner config, LaunchAgents, pf anchor, sudoers) so tests can check them; without `--render` it installs them. Installing needs davey (sudo, a password, a GUI login), so it is its own task, followed by a smoke workflow that checks the promises from inside a real job.

**Tech Stack:** bash 3.2 (macOS's `/bin/bash`), launchd, pf, forgejo-runner 13 from Homebrew, Forgejo 17.0.2.

**Spec:** `docs/superpowers/specs/2026-12-12-macos-ci-runner-design.md`

**Scope:** parts 1–6, 8 and 9 of the spec. Part 7 (porting the macOS jobs of tapback, daveyutils and subcheck) gets one plan per repo once Task 8 passes, because each lives in its own repo and depends on what this plan learns (runner version, pf behaviour). Notes for those plans are at the end.

## Global Constraints

- Account `cirunner`, standard (not admin), no sudo, not in `com.apple.access_ssh`, home `/Users/cirunner` mode 700, a primary group of its own (also named `cirunner`), not a member of `staff`.
- Runner name `macos-davids-mbp`, one label `macos:host`; workflows use `runs-on: macos`. Registered at instance level.
- `capacity: 1`, `shutdown_timeout: 30m`.
- Config `/Users/cirunner/.config/forgejo-runner/config.yml`; registration `/Users/cirunner/.local/share/forgejo-runner/.runner`; job dirs `/Users/cirunner/.cache/act`; actions/cache store `/Users/cirunner/.cache/forgejo-runner/actcache`.
- Cache server on `127.0.0.1`, port 40480; cache proxy port 40481. These two ports are the only loopback ports `cirunner` may connect to.
- Job PATH: `/Users/cirunner/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin`. (Homebrew's rustup is keg-only; its proxies, `cargo` and `rustc`, are in `/opt/homebrew/opt/rustup/bin`, and the toolchains go in `/Users/cirunner/.rustup`.)
- Job environment also sets `GIT_CONFIG_NOSYSTEM=1`, so Xcode git's `credential.helper=osxkeychain` never applies.
- launchd labels start `xyz.daveynet.`: `xyz.daveynet.forgejo-runner`, `xyz.daveynet.ci-awake`, `xyz.daveynet.prune-ci-caches` (LaunchAgents in `/Users/cirunner/Library/LaunchAgents/`, `LimitLoadToSessionType` `Aqua`), and `xyz.daveynet.ci-runner-pf` (a LaunchDaemon in `/Library/LaunchDaemons/`).
- Runner LaunchAgent: `RunAtLoad` true, `KeepAlive` true, `Nice` 10, logs to `/Users/cirunner/Library/Logs/forgejo-runner.log`. *(Superseded by the final review's ruling: `KeepAlive` `{SuccessfulExit: false}` and `ExitTimeOut` 60, so a runner drained by SIGTERM stays down; see the note at the top.)*
- pf rules load into anchor `com.apple/900.ci-runner` from `/etc/pf.anchors/ci-runner`. `/etc/pf.conf` already evaluates `anchor "com.apple/*"`, so it is never edited. The loader writes `/var/run/ci-runner-pf.status`.
- sudoers file `/etc/sudoers.d/ci-runner` holds exactly `davey ALL=(cirunner) NOPASSWD: ALL`.
- actions/cache store reset above 20 GB (20480 MB), daily at 04:00, waiting up to 15 minutes for a gap between jobs. State file `/Users/cirunner/.local/share/forgejo-runner/.prune-state` holds the count of consecutive skips.
- Awake: an idle-sleep assertion (`caffeinate -i`) exists only while the runner has a child process; it is released within a minute of the job ending.
- Every new script starts `#!/bin/bash` and runs on bash 3.2: no associative arrays, no `mapfile`, no `${var,,}`, no `grep -P`.
- `.dotfiles` takes no pull requests: commit to `main`. Push after Task 6 and after Task 8. *(Superseded by davey's 2026-12-13 branch decision: the lane's commits live on the `macos-ci-runner` branch, squash-merged when ready.)*
- Runner sandbox (added 2026-12-13, spec part 8 amended): profile `/etc/ci-runner.sb` (root:wheel 644); the runner LaunchAgent runs forgejo-runner under `/usr/bin/sandbox-exec -f /etc/ci-runner.sb`. `ci-awake` and `prune-ci-caches` live in `/usr/local/libexec/` (root:wheel 755), beside `ci-runner-pf`.

## Review Focus

1. **After a reboot, before anyone logs `cirunner` in,** `ci-watch` says the runner is down because `cirunner` is not logged in, and says how to fix it, rather than showing an empty snapshot. Test in Task 5.
2. **A macOS update or a pf reload drops the rule.** `ci-watch` shows `firewall: MISSING` when the status file says disabled, has fewer than 2 rules, or is older than 15 minutes. Test in Task 5.
3. **Two runner processes** (a LaunchAgent loaded twice, as happened with yabai's agents): `ci-watch` warns when `cirunner` runs anything other than exactly one `forgejo-runner`. Test in Task 5.
4. **The cache keeps growing because the prune keeps skipping:** `ci-watch` warns when `.prune-state` holds 3 or more. Test in Task 5.
5. **`caffeinate` outlives the job** (the job's process exits, the runner goes idle, the assertion stays): `ci-awake` kills a recorded `caffeinate` when the runner has no children. Test in Task 3.

---

## Test harness (used by every task)

`tests/test-ci-runner-macos.sh` sources `tests/lib.sh` (`section`, `ok`, `fail`, `skip`, `note`, `need`, `summary`, `FAILURES`), makes `T=$(mktemp -d)` with `trap 'rm -rf "${T:?}"' EXIT`, and puts stub commands first on PATH:

```bash
mkstub() { # mkstub <name> <body>; every call is appended to $T/calls
  mkdir -p "$T/bin"
  printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n%s\n' "$1" "$T" "$2" > "$T/bin/$1"
  chmod +x "$T/bin/$1"
}
export PATH="$T/bin:$PATH"
```

The file ends with `summary "ci-runner-macos"`. Each task adds one `section`.

---

### Task 1: Generated files (`setup-cirunner.sh --render`)

**Files:**
- Create: `os/macos/config/ci-runner/setup-cirunner.sh` (render mode only in this task)
- Create: `tests/test-ci-runner-macos.sh`
- Modify: `tests/run-all.sh` (add `run_suite "ci-runner-macos" "$HERE/test-ci-runner-macos.sh"` after `steamdeck-fstab`)
- Modify: `.forgejo/workflows/ci.yml` (a step in the `checks` job after the steamdeck-fstab step: `- name: macOS CI runner` / `run: ./tests/test-ci-runner-macos.sh`)

**Interfaces:**
- Produces: `setup-cirunner.sh --render DIR` writes, and only writes, these files in DIR: `config.yml`, `xyz.daveynet.forgejo-runner.plist`, `xyz.daveynet.ci-awake.plist`, `xyz.daveynet.prune-ci-caches.plist`, `xyz.daveynet.ci-runner-pf.plist`, `ci-runner.pf`, `sudoers-ci-runner`, `newsyslog-ci-runner.conf`. Exit 0. It needs no root and touches nothing outside DIR.

- [ ] **Step 1: Write the failing tests** — section "rendered files", run `os/macos/config/ci-runner/setup-cirunner.sh --render "$T/r"` and assert:

```bash
[ "$(ls "$T/r" | sort | tr '\n' ' ')" = "ci-runner.pf config.yml newsyslog-ci-runner.conf sudoers-ci-runner xyz.daveynet.ci-awake.plist xyz.daveynet.ci-runner-pf.plist xyz.daveynet.forgejo-runner.plist xyz.daveynet.prune-ci-caches.plist " ]
grep -qx '  capacity: 1' "$T/r/config.yml"
grep -qx '  labels: \["macos:host"\]' "$T/r/config.yml"
grep -qx '  shutdown_timeout: 30m' "$T/r/config.yml"
grep -qx '  file: /Users/cirunner/.local/share/forgejo-runner/.runner' "$T/r/config.yml"
grep -qx '  workdir_parent: /Users/cirunner/.cache/act' "$T/r/config.yml"
grep -qx '  dir: /Users/cirunner/.cache/forgejo-runner/actcache' "$T/r/config.yml"
grep -qx '  host: 127.0.0.1' "$T/r/config.yml"
grep -qx '    GIT_CONFIG_NOSYSTEM: "1"' "$T/r/config.yml"
# the pf anchor lets through exactly the ports config.yml names, before it blocks
ports=$(sed -nE 's/^  (port|proxy_port): ([0-9]+)$/\2/p' "$T/r/config.yml" | sort -n | tr '\n' ' ')
[ "$ports" = "40480 40481 " ]
sed -n '1p' <(grep -v '^#' "$T/r/ci-runner.pf" | grep .) | grep -qx 'pass out quick on lo0 proto tcp from any to any port { 40480 40481 } user cirunner'
sed -n '2p' <(grep -v '^#' "$T/r/ci-runner.pf" | grep .) | grep -qx 'block return out quick on lo0 proto { tcp udp } from any to any user cirunner'
[ "$(cat "$T/r/sudoers-ci-runner")" = "davey ALL=(cirunner) NOPASSWD: ALL" ]
# runner agent: the values the spec pins, as plist XML
p="$T/r/xyz.daveynet.forgejo-runner.plist"
grep -q '<string>Aqua</string>' "$p"; grep -q '<key>Nice</key>' "$p"; grep -q '<integer>10</integer>' "$p"
grep -q '<string>/opt/homebrew/bin/forgejo-runner</string>' "$p"
grep -q '<string>/Users/cirunner/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin</string>' "$p"
grep -q '<string>/Users/cirunner/Library/Logs/forgejo-runner.log</string>' "$p"
# prune runs daily at 04:00
grep -A1 '<key>Hour</key>' "$T/r/xyz.daveynet.prune-ci-caches.plist" | grep -q '<integer>4</integer>'
# every plist is valid where plutil exists
if need plutil "plist syntax"; then for f in "$T"/r/*.plist; do plutil -lint -s "$f" || fail "$f"; done; fi
```

Each assertion becomes an `ok`/`fail` line in the file's style.

- [ ] **Step 2: Run it and watch it fail**

Run: `./tests/test-ci-runner-macos.sh`
Expected: FAIL, `setup-cirunner.sh` not found.

- [ ] **Step 3: Implement `setup-cirunner.sh --render DIR`**

Each file comes from its own function (`render_config`, `render_runner_plist`, …) that writes to stdout, so Task 6's install mode reuses them. `config.yml` holds the Global Constraints' values under `log`, `runner` (`file`, `capacity`, `envs`, `labels`, `shutdown_timeout`), `cache` (`enabled: true`, `dir`, `host`, `port: 40480`, `proxy_port: 40481`) and `host` (`workdir_parent`). Task 7 Step 2 checks these key names against `forgejo-runner generate-config`. `ci-runner.pf` is a comment header plus the two rules above. `newsyslog-ci-runner.conf` rotates the three logs in `/Users/cirunner/Library/Logs/` (`forgejo-runner.log`, `ci-awake.log`, `prune-ci-caches.log`) at 10240 KB, keeping 5, owner `cirunner:cirunner`, mode 640. The ci-awake agent runs `/Users/cirunner/.local/bin/ci-awake` with `KeepAlive` true. The pf daemon runs `/usr/local/libexec/ci-runner-pf` with `RunAtLoad` true and `StartInterval` 300.

- [ ] **Step 4: Run the tests and the suite**

Run: `./tests/test-ci-runner-macos.sh && ./tests/test-syntax.sh`
Expected: both pass.

- [ ] **Step 5: Commit**

```bash
git add os/macos/config/ci-runner/setup-cirunner.sh tests/test-ci-runner-macos.sh tests/run-all.sh .forgejo/workflows/ci.yml
git commit -m "feat(ci-runner): render the macOS runner's config, agents and pf anchor"
```

### Task 2: pf loader (`ci-runner-pf`)

**Files:**
- Create: `os/macos/config/ci-runner/ci-runner-pf` (installed to `/usr/local/libexec/ci-runner-pf` by Task 6)
- Modify: `tests/test-ci-runner-macos.sh`

**Interfaces:**
- Produces: `ci-runner-pf`, run as root. Environment overrides for tests: `PF_ANCHOR_FILE` (default `/etc/pf.anchors/ci-runner`), `PF_STATUS_FILE` (default `/var/run/ci-runner-pf.status`). It enables pf only if `pfctl -s info` does not say `Status: Enabled` (so the enable reference count doesn't grow every 5 minutes), loads the anchor with `pfctl -a com.apple/900.ci-runner -f "$PF_ANCHOR_FILE"`, then writes one line to the status file: `enabled=<0|1> rules=<n> checked=<epoch seconds>`, where `rules` counts the lines of `pfctl -a com.apple/900.ci-runner -s rules`. It exits 1 when `enabled=0` or `rules` is under 2.
- Consumed by Task 5 (`ci-watch` reads the status line).

- [ ] **Step 1: Write the failing tests** — section "pf loader", with a stub `pfctl` whose answers come from files in `$T`:

```bash
mkstub pfctl 'case "$*" in -E) echo "Status: Enabled" > "'"$T"'/info";; "-s info") cat "'"$T"'/info";; *"-s rules") cat "'"$T"'/rules";; esac'
echo "Status: Disabled" > "$T/info"; printf 'r1\nr2\n' > "$T/rules"
PF_STATUS_FILE="$T/status" PF_ANCHOR_FILE="$T/r/ci-runner.pf" os/macos/config/ci-runner/ci-runner-pf
grep -q '^pfctl -E' "$T/calls"                                   # disabled -> enabled
grep -q '^pfctl -a com.apple/900.ci-runner -f '"$T"'/r/ci-runner.pf' "$T/calls"
grep -Eq '^enabled=1 rules=2 checked=[0-9]+$' "$T/status"
: > "$T/calls"; echo "Status: Enabled" > "$T/info"
PF_STATUS_FILE="$T/status" PF_ANCHOR_FILE="$T/r/ci-runner.pf" os/macos/config/ci-runner/ci-runner-pf
! grep -q '^pfctl -E' "$T/calls"                                 # already on: no new reference
: > "$T/rules"
! PF_STATUS_FILE="$T/status" PF_ANCHOR_FILE="$T/r/ci-runner.pf" os/macos/config/ci-runner/ci-runner-pf   # no rules -> exit 1
grep -q ' rules=0 ' "$T/status"
```

- [ ] **Step 2: Run, expect FAIL** (`ci-runner-pf` missing). `./tests/test-ci-runner-macos.sh`
- [ ] **Step 3: Implement `ci-runner-pf`** as described in Interfaces.
- [ ] **Step 4: Run, expect PASS.** `./tests/test-ci-runner-macos.sh && ./tests/test-syntax.sh`
- [ ] **Step 5: Commit** — `feat(ci-runner): keep the macOS runner's pf anchor loaded and report it`

### Task 3: Awake while a job runs (`ci-awake`)

**Files:**
- Create: `os/macos/config/ci-runner/ci-awake` (installed to `/Users/cirunner/.local/bin/ci-awake`)
- Modify: `tests/test-ci-runner-macos.sh`

**Interfaces:**
- Produces: `ci-awake [--once]`. Without `--once` it loops: one decision, then `sleep 20`. A decision: `runner=$(pgrep -u "$(id -u)" -x forgejo-runner | head -1)`; `job=$(pgrep -P "$runner" | head -1)` (empty when there is no runner). The recorded `caffeinate` pid is in `$AWAKE_STATE` (default `$HOME/.local/state/ci-awake.pid`). It counts as alive when `kill -0` succeeds.
  - job present, no live recorded caffeinate: start `caffeinate -i -w "$job"` in the background, record its pid.
  - job present, recorded caffeinate alive: do nothing.
  - no job, recorded caffeinate alive: `kill` it, clear the record.
  - no job, nothing recorded: do nothing.
- A job is "the runner has a child process": the host executor runs each step as a child of `forgejo-runner`. `-w "$job"` releases the assertion when that step ends; the next decision, at most 20 s later, picks up the next step.

- [ ] **Step 1: Write the failing tests** — section "ci-awake". Stub `pgrep` to print `$T/runner_pid` for `-x forgejo-runner` and `$T/job_pid` for `-P`; stub `caffeinate` with a body of `exec sleep 300`, so the recorded pid is the process to kill. Use `AWAKE_STATE=$T/awake.pid`.

```bash
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"
AWAKE_STATE="$T/awake.pid" os/macos/config/ci-runner/ci-awake --once
grep -q '^caffeinate -i -w 222$' "$T/calls"                         # job -> assertion for that job
AWAKE_STATE="$T/awake.pid" os/macos/config/ci-runner/ci-awake --once
[ "$(grep -c '^caffeinate' "$T/calls")" -eq 1 ]                      # no second caffeinate
: > "$T/job_pid"; held=$(cat "$T/awake.pid")
AWAKE_STATE="$T/awake.pid" os/macos/config/ci-runner/ci-awake --once
! kill -0 "$held" 2>/dev/null                                         # Review Focus 5: idle -> released
[ ! -s "$T/awake.pid" ]
: > "$T/runner_pid"
AWAKE_STATE="$T/awake.pid" os/macos/config/ci-runner/ci-awake --once  # no runner at all: no error
[ "$(grep -c '^caffeinate' "$T/calls")" -eq 1 ]
```

- [ ] **Step 2: Run, expect FAIL.** `./tests/test-ci-runner-macos.sh`
- [ ] **Step 3: Implement `ci-awake`** as described in Interfaces.
- [ ] **Step 4: Run, expect PASS.** `./tests/test-ci-runner-macos.sh && ./tests/test-syntax.sh`
- [ ] **Step 5: Commit** — `feat(ci-runner): keep the Mac awake only while a CI job runs`

### Task 4: Bounding the disk (`prune-ci-caches`)

**Files:**
- Create: `os/macos/config/ci-runner/prune-ci-caches` (installed to `/Users/cirunner/.local/bin/prune-ci-caches`)
- Modify: `tests/test-ci-runner-macos.sh`

**Interfaces:**
- Produces: `prune-ci-caches`, run as `cirunner` by its LaunchAgent. Environment overrides, defaults from the Global Constraints: `ACTCACHE_DIR`, `STATE_FILE`, `ACTCACHE_LIMIT_MB` (20480), `WAIT_MAX_SEC` (900), `POLL_SEC` (30), `WORKDIR_PARENT` (`$HOME/.cache/act`), `DRY_RUN` (0). Busy means `pgrep -P <runner pid>` prints something, as in Task 3.
- Behaviour, in order:
  1. When not busy, delete entries directly under `$WORKDIR_PARENT` not modified for 2 days (`find "${WORKDIR_PARENT:?}" -mindepth 1 -maxdepth 1 -mtime +2`).
  2. Measure `$ACTCACHE_DIR` in MB (`du -sm`). At or under the limit: clear the skip count, done.
  3. Over the limit: wait for not-busy, up to `WAIT_MAX_SEC`. Still busy: add 1 to the count in `$STATE_FILE` and print it (and a "run it by hand" line at 3). Not busy: `launchctl bootout gui/$(id -u)/xyz.daveynet.forgejo-runner`, remove `$ACTCACHE_DIR/cache` and `$ACTCACHE_DIR/bolt.db` (both, never one — the endeavor README says why), `launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/xyz.daveynet.forgejo-runner.plist"`, clear the count.
  4. Clear cargo's download cache when `$HOME/.cargo/registry/cache` and `$HOME/.cargo/registry/src` together pass 5120 MB (not busy only).

- [ ] **Step 1: Write the failing tests** — section "prune". `HOME=$T/home`, a 2 MB file in `$ACTCACHE_DIR/cache/x` plus `bolt.db`, `ACTCACHE_LIMIT_MB=1`, `WAIT_MAX_SEC=0`, stub `launchctl` and `pgrep` as in Task 3.

```bash
# idle and over the limit: reset, with the runner stopped around it
: > "$T/job_pid"; run_prune
[ ! -e "$ACTCACHE_DIR/bolt.db" ] && [ ! -e "$ACTCACHE_DIR/cache" ]
[ "$(grep '^launchctl' "$T/calls" | cut -d' ' -f2 | tr '\n' ' ')" = "bootout bootstrap " ]
[ ! -s "$STATE_FILE" ]
# busy and over the limit: nothing deleted, skips counted
rebuild_cache; echo 222 > "$T/job_pid"; run_prune; run_prune; run_prune
[ -e "$ACTCACHE_DIR/bolt.db" ] && [ "$(cat "$STATE_FILE")" = 3 ]
# a stale working dir goes, a fresh one stays
mkdir -p "$WORKDIR_PARENT/old" "$WORKDIR_PARENT/new"; touch -t 202601010000 "$WORKDIR_PARENT/old"
: > "$T/job_pid"; run_prune
[ ! -e "$WORKDIR_PARENT/old" ] && [ -d "$WORKDIR_PARENT/new" ]
# DRY_RUN deletes nothing
rebuild_cache; DRY_RUN=1 run_prune; [ -e "$ACTCACHE_DIR/bolt.db" ]
```

(`run_prune` and `rebuild_cache` are small helpers in the test file.)

- [ ] **Step 2: Run, expect FAIL.** `./tests/test-ci-runner-macos.sh`
- [ ] **Step 3: Implement `prune-ci-caches`** as described in Interfaces. Every `rm -rf` takes `"${VAR:?}"`.
- [ ] **Step 4: Run, expect PASS.** `./tests/test-ci-runner-macos.sh && ./tests/test-syntax.sh`
- [ ] **Step 5: Commit** — `feat(ci-runner): bound the macOS runner's caches`

### Task 5: davey's commands (`ci-watch`, `ci-runner`)

**Files:**
- Create: `os/macos/home/.local/bin/ci-watch`
- Create: `os/macos/home/.local/bin/ci-runner`
- Modify: `tests/test-ci-runner-macos.sh`

**Interfaces:**
- Consumes: the status line from Task 2, `.prune-state` from Task 4, the runner log.
- Produces: both run as davey and reach `cirunner`'s files only through `sudo -n -u cirunner <cmd>` (the sudoers rule). Test overrides: `CIRUNNER_HOME` (default `/Users/cirunner`), `PF_STATUS_FILE` (default `/var/run/ci-runner-pf.status`), `NOW` (default `$(date +%s)`).
- `ci-watch` (snapshot), `ci-watch -f` (follow the runner log), `ci-watch top` (`top` for `cirunner`'s processes), `ci-watch history` (the last 25 `task <id> repo is <owner/repo>` lines). The snapshot prints these sections in this order: `=== session ===`, `=== runner ===`, `=== job ===`, `=== firewall ===`, `=== caches ===`, `=== last 8 log lines ===`. Find a task's repo with `sed -nE 's/.*task ([0-9]+) repo is ([^ ]+).*/\1 \2/p'`.
- `ci-runner start|stop|restart|status|logs`. `stop` runs `launchctl disable` then `bootout` for `gui/<cirunner uid>/xyz.daveynet.forgejo-runner`, so a stop lasts across logins, like endeavor's. `start` runs `enable` then `bootstrap`, and `status` runs `launchctl print`, all as `cirunner` via sudo.

- [ ] **Step 1: Write the failing tests** — section "ci-watch". Stub `sudo` so it drops `-n -u cirunner` and runs the rest. Stub `pgrep` to answer by its arguments: `-x loginwindow` from `$T/loginwindow_pid`, `-x forgejo-runner` from `$T/runner_pid`, `-P` from `$T/job_pid`. Fixtures: a log in `$CIRUNNER_HOME/Library/Logs/forgejo-runner.log` with two `msg="task 7 repo is davey/tapback …"` lines, and a status file.

```bash
# Review Focus 1: no cirunner session
: > "$T/loginwindow_pid"; out=$(ci_watch)
grep -q 'cirunner is not logged in' <<<"$out"; grep -q 'fast user switching' <<<"$out"
# Review Focus 3: two runner processes
echo 99 > "$T/loginwindow_pid"; printf '111\n112\n' > "$T/runner_pid"; out=$(ci_watch)
grep -q 'WARNING: 2 forgejo-runner processes' <<<"$out"
# the running job, with its repo from the log
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"; out=$(ci_watch)
grep -Eq 'task 7 +davey/tapback' <<<"$out"
# Review Focus 2: the firewall line
echo "enabled=1 rules=2 checked=$((NOW - 60))" > "$PF_STATUS_FILE";  grep -q 'firewall: loaded' <<<"$(ci_watch)"
echo "enabled=1 rules=2 checked=$((NOW - 1200))" > "$PF_STATUS_FILE"; grep -q 'firewall: MISSING' <<<"$(ci_watch)"
echo "enabled=0 rules=2 checked=$NOW" > "$PF_STATUS_FILE";            grep -q 'firewall: MISSING' <<<"$(ci_watch)"
rm -f "$PF_STATUS_FILE";                                               grep -q 'firewall: MISSING' <<<"$(ci_watch)"
# Review Focus 4: the prune keeps skipping
echo 3 > "$CIRUNNER_HOME/.local/share/forgejo-runner/.prune-state"
grep -q 'WARNING: cache prune skipped 3 times in a row' <<<"$(ci_watch)"
# history
[ "$(ci_watch history | grep -c 'davey/tapback')" -eq 2 ]
```

`ci_watch` runs the script with the overrides. `pgrep -u cirunner -x loginwindow` answers from `$T/loginwindow_pid`.

Section "ci-runner": stub `id` so `id -u cirunner` prints 502. Then `ci-runner stop` records `launchctl disable gui/502/xyz.daveynet.forgejo-runner` before `launchctl bootout gui/502/xyz.daveynet.forgejo-runner`, `ci-runner start` records `enable` before `bootstrap gui/502 /Users/cirunner/Library/LaunchAgents/xyz.daveynet.forgejo-runner.plist`, and an unknown argument exits 2 with a usage line.

- [ ] **Step 2: Run, expect FAIL.** `./tests/test-ci-runner-macos.sh`
- [ ] **Step 3: Implement `ci-watch` and `ci-runner`** as described in Interfaces. The not-logged-in message tells you to log `cirunner` in once with fast user switching and switch back.
- [ ] **Step 4: Run, expect PASS.** `./tests/test-ci-runner-macos.sh && ./tests/test-syntax.sh`
- [ ] **Step 5: Commit** — `feat(ci-runner): add ci-watch and ci-runner for the macOS runner`

### Task 6: Install mode, README and Brewfile

**Files:**
- Modify: `os/macos/config/ci-runner/setup-cirunner.sh` (install mode)
- Create: `os/macos/config/ci-runner/README.md`
- Modify: `os/macos/homebrew/Brewfile` (`brew "forgejo-runner"`, in sorted position)
- Modify: `tests/test-ci-runner-macos.sh`

**Interfaces:**
- Consumes: the render functions (Task 1) and the three scripts (Tasks 2–4).
- Produces: `sudo setup-cirunner.sh`, idempotent, refusing to run unless root, in these numbered steps, each printing `=== n. … ===` like the endeavor script:
  1. Group `cirunner` (`dscl`, the first free gid from 600), then user `cirunner` with `sysadminctl -addUser cirunner -fullName "CI runner" -password -` (asks for the password at the terminal; no `-adminUser`, so the account gets no secure token and cannot unlock FileVault). Set its `PrimaryGroupID` to the new group, `chown -R cirunner:cirunner /Users/cirunner`, `chmod 700 /Users/cirunner`. Make sure it is in neither `admin` nor `com.apple.access_ssh` (`dseditgroup -o edit -d`).
  2. The staff check: `dsmemberutil checkmembership -U cirunner -G staff` must print `user is not a member of the group`, and `sudo -u cirunner ls /Users/davey` must fail. If either does not hold, `chmod 700 /Users/davey` and check again; stop if it still fails.
  3. Directories under `/Users/cirunner` (`.config/forgejo-runner`, `.local/share/forgejo-runner`, `.local/state`, `.local/bin`, `.cache/act`, `.cache/forgejo-runner`, `Library/LaunchAgents`, `Library/Logs`), owned `cirunner:cirunner`, mode 700.
  4. Files: the rendered files to their places (`/etc/sudoers.d/ci-runner` mode 440 after `visudo -cf` passes; `/etc/newsyslog.d/ci-runner.conf`; `/etc/pf.anchors/ci-runner`; `/Library/LaunchDaemons/xyz.daveynet.ci-runner-pf.plist` root:wheel 644; the three agents into `/Users/cirunner/Library/LaunchAgents/`), and the scripts (`ci-runner-pf` to `/usr/local/libexec/` root:wheel 755; `ci-awake` and `prune-ci-caches` to `/Users/cirunner/.local/bin/`).
  5. pf: `launchctl bootstrap system /Library/LaunchDaemons/xyz.daveynet.ci-runner-pf.plist` (bootout first if loaded), then `/usr/local/libexec/ci-runner-pf` must exit 0.
  6. Registration, only if `.runner` is absent: read `/Users/davey/.config/forgejo-runner/.regtoken`, register as `cirunner` with the name and label from the Global Constraints (command per Task 7 Step 2), then `rm -f` the token file.
  7. Agents: if `cirunner` is logged in (`launchctl print gui/<uid>` succeeds), bootout and bootstrap each of the three agents. Otherwise print how to log it in.
- README: what the runner is for, what a job can and cannot do (from the spec's last section), the reboot routine, the commands (`ci-watch`, `ci-runner`), how to approve a Local Network prompt in `cirunner`'s session, and how to rebuild from scratch (token command on the NAS, `sudo ~/.config/ci-runner/setup-cirunner.sh`).

- [ ] **Step 1: Write the failing test** — section "install mode": running `setup-cirunner.sh` (no flags) as a non-root user exits 1 and prints `run with sudo`, and changes nothing in `$T`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement install mode; write the README; add the Brewfile line.**
- [ ] **Step 4: Run the whole suite.** `./tests/run-all.sh` — Expected: `ci-runner-macos`, `docs`, `syntax` and `tracked-files` pass. Earlier sessions found `rm-guard` and `save-bridge` fail on macOS (`/dev/shm`, GNU tools); recheck that, and report any other failure by name.
- [ ] **Step 5: Commit and push** — `feat(ci-runner): install the macOS runner`, then `git push origin main`. Check the forge's CI for the commit with `gt api /repos/davey/.dotfiles/commits/<sha>/status --host https://forge.daveynet.xyz` (`gt run` commands do not work against this Forgejo). Expected: `ci / checks` success.

### Task 7: Install it on the Mac

Steps marked **davey** need davey at the keyboard (sudo, a password, a GUI login). The agent prepares them and checks the result.

**Files:** none in the repo, except the socket inventory added to the README in Step 7.

- [ ] **Step 1: Install the runner and link the new files.** `brew install forgejo-runner`; check that `forgejo-runner --version` prints 13.x. Then link the repo's new macOS files: `stow -n -v -d ~/.dotfiles/os/macos -t ~/.config config` and `stow -n -v -d ~/.dotfiles/os/macos -t ~ home` (dry runs; they must report no conflicts), then the same without `-n`. Check that `~/.config/ci-runner/setup-cirunner.sh` and `~/.local/bin/ci-watch` resolve into `~/.dotfiles`.
- [ ] **Step 2: Pin the version and the registration command.** `forgejo-runner generate-config` shows the key names Task 1 used (`runner.file`, `cache.port`, `cache.proxy_port`, `cache.host`, `host.workdir_parent`, `runner.envs`); fix Task 1 and its tests if any differ. `forgejo-runner register --help` shows whether `register` still exists. If it does, step 6 of install mode runs `forgejo-runner register --no-interactive --instance https://forge.daveynet.xyz/ --token "$TOKEN" --name macos-davids-mbp --labels macos:host --config <config.yml>` as `cirunner`. If it does not, use offline registration (`forgejo forgejo-cli actions register --name macos-davids-mbp --secret <40 hex>` on the NAS, `server.connections` in config.yml), and update install mode to match. If runner 13 cannot run jobs against Forgejo 17.0.2 at all, stop: the spec's fallback is building 12.13.2 with Go, which changes `ProgramArguments` and the Brewfile line.
- [ ] **Step 3: Token.** `mkdir -p ~/.config/forgejo-runner; umask 077; ssh root@192.168.1.69 docker exec -u 1000 forgejo forgejo actions generate-runner-token > ~/.config/forgejo-runner/.regtoken`. Never print it.
- [ ] **Step 4 (davey): run the setup.** In a terminal: `sudo ~/.config/ci-runner/setup-cirunner.sh`, choosing `cirunner`'s password when asked and saving it in the password manager. Check: the script ends without error, the token file is gone, and the forge lists `macos-davids-mbp` with label `macos`. To check, run `ssh root@192.168.1.69 "docker exec -i forgejo-db sh -c 'psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -At'" <<< "select name, agent_labels, version, to_timestamp(last_online) from action_runner where deleted is null;"`.
- [ ] **Step 5 (davey): log `cirunner` in.** Fast user switching → `CI runner` → log in → switch back to davey. Accept any Local Network prompt in that session. Check: `ci-watch` shows the session, one runner, `firewall: loaded`, and the runner online in the forge.
- [ ] **Step 6: PostgreSQL socket logins.** In `/opt/homebrew/var/postgresql@17/pg_hba.conf`, change the method of the two `local` lines from `trust` to `peer`; leave the `host` lines. Check: `grep -E '^local' …` shows `peer` twice. (PostgreSQL is not running, so nothing restarts.)
- [ ] **Step 7: Unix sockets `cirunner` can reach.** As `cirunner`: `sudo -u cirunner find /tmp /private/tmp /private/var/run /private/var/tmp -type s -perm -0002 2>/dev/null` plus a check of each one's parent directory. Record each with its owner and verdict in the README under "Unix sockets", fixing any owned by davey that would take commands.
- [ ] **Step 8: Commit** — `docs(ci-runner): record the Unix sockets the runner can reach`

### Task 8: Smoke workflow

**Files:**
- Create: `.forgejo/workflows/macos-runner-smoke.yml`

**Interfaces:**
- Produces: a `workflow_dispatch` workflow, one job `smoke`, `runs-on: macos`, `timeout-minutes: 10`. It is the runner's health check from now on. Each step fails with a message that names the broken promise.

- [ ] **Step 1: Write the workflow.** Steps, in order:
  1. Identity and session: `[ "$(id -un)" = cirunner ]`, `[ "$(launchctl managername)" = Aqua ]`.
  2. Home: `! ls /Users/davey`.
  3. Loopback: list the `127.0.0.1` and `*` LISTEN ports from `netstat -anv -p tcp`, drop 40480 and 40481, and require `! nc -z -G 2 127.0.0.1 "$port"` for each. Fail when the list is empty, saying to start something listening as davey (`nc -lk 127.0.0.1 49999`) and rerun.
  4. Cache: save and restore a file keyed by `${{ github.run_id }}`, through actions/cache from `https://code.forgejo.org/actions/cache`, pinned by commit like the checkout action in `ci.yml`.
  5. Sandbox: `cat /opt/homebrew/bin/brew > /dev/null` succeeds, and `! sandbox-exec -p '(version 1)(allow default)(deny file-read* (subpath "/opt/homebrew"))' /bin/cat /opt/homebrew/bin/brew`.
  6. Awake: `sleep 45`, then `pmset -g assertions` names `caffeinate command-line tool` with `PreventUserIdleSystemSleep`, owned by `cirunner` (`ps -o user= -p <pid>`).
  7. Tools: `cmake`, `ninja`, `pkgconf`, `tmux`, `jq`, `node` and `rustup` answer `--version` (`-V` for tmux), `/opt/homebrew/bin/bash -c 'exit $((BASH_VERSINFO[0] < 4))'` succeeds, and `/opt/homebrew/opt/qtbase`, `/opt/homebrew/opt/qtdeclarative` and `/opt/homebrew/opt/mpv/lib/libmpv.dylib` exist.
  8. git: `[ -z "$(git config --get credential.helper)" ]`.
- [ ] **Step 2: Commit and push** — `ci: add a smoke test for the macOS runner`
- [ ] **Step 3: Run it.** Dispatch it from the forge (Actions → macos-runner-smoke → Run workflow, or `POST /api/v1/repos/davey/.dotfiles/actions/workflows/macos-runner-smoke.yml/dispatches` with `{"ref":"main"}` through `gt api`). Expected: the job runs on `macos-davids-mbp` and every step passes. A failing step is a bug in Tasks 1–7, not in the test: fix it there. Two failures are not bugs to fix but design questions to bring back to davey (spec part 8): step 3 failing because macOS's pf does not match connections by `user`, and step 6 failing because an assertion held in a switched-out session does not keep the Mac awake.
- [ ] **Step 4: Close out.** Tell davey the runner is live and that the repo ports are next. Update the memory note `macos-forgejo-runner-plan` with what Task 7 Step 2 decided.

---

### Task 9: Sandbox the runner (spec part 8, amended 2026-12-13)

pf's `user` match cannot be the loopback boundary (spec part 8). This task puts the runner, and so every job, inside a `sandbox-exec` profile, keeps pf as a backstop, and changes the smoke workflow to prove the sandbox.

**Files:**
- Modify: `os/macos/config/ci-runner/setup-cirunner.sh`, `os/macos/config/ci-runner/README.md`, `os/macos/home/.local/bin/ci-watch`, `tests/test-ci-runner-macos.sh`, `.forgejo/workflows/macos-runner-smoke.yml`, and anything else that names `~/.local/bin/ci-awake` or `~/.local/bin/prune-ci-caches` (`git grep`).

**Values:**
- Profile `/etc/ci-runner.sb`, root:wheel 644. `--render` writes it as `ci-runner.sb` (8 files in all), built from `CI_HOME`, `CACHE_PORT` and `CACHE_PROXY_PORT`. Its rules, with the real values, are exactly these, each preceded by a `;` comment saying why:
  ```
  (version 1)
  (allow default)
  (deny network-outbound (remote ip4 "localhost:*") (remote ip6 "*:*"))
  (allow network-outbound (remote ip4 "localhost:40480") (remote ip4 "localhost:40481"))
  (deny file-write* (subpath "/Users/cirunner/Library"))
  (allow file-write* (subpath "/Users/cirunner/Library/Caches") (subpath "/Users/cirunner/Library/Developer"))
  (deny file-write* (subpath "/private/var/at"))
  (deny appleevent-send)
  (deny lsopen)
  ```
  In this language a later matching rule overrides an earlier one, which is why each `allow` follows its `deny`. `localhost` covers 127.0.0.1 and the Mac's LAN address (measured 2026-12-13). All IPv6 is denied because the IPv6 `localhost` match misses `::ffff:0.0.0.0`, which reaches 127.0.0.1; use `ip4`/`ip6` throughout, since mixing `ip` with `ip6` stops `ip` matching IPv4. `Logs` is not writable: launchd and `prune-ci-caches` write there from outside the sandbox.
- `ci-awake` and `prune-ci-caches` run outside the sandbox and must never write through a path a job could have replaced with a link: write to a `mktemp` file in the same directory and `mv -f` it over the target, clear with `rm -f` rather than `: >`, and delete with `find … -exec` or `-print0`, never a newline-split read loop.
- Runner LaunchAgent `ProgramArguments`: `/usr/bin/sandbox-exec`, `-f`, `/etc/ci-runner.sb`, `/opt/homebrew/bin/forgejo-runner`, `daemon`, `--config`, `/Users/cirunner/.config/forgejo-runner/config.yml`. The rest of that plist is unchanged.
- `ci-awake` and `prune-ci-caches` run outside the sandbox, so a job must not be able to change them: install mode installs them root:wheel 755 as `/usr/local/libexec/ci-awake` and `/usr/local/libexec/prune-ci-caches`, their LaunchAgents name those paths, and install mode deletes the copies an earlier install left in `/Users/cirunner/.local/bin/`.
- pf anchor: after the `user cirunner` SYN rule, add `block return out quick on lo0 proto tcp from any to any flags S/SA user unknown`. Rewrite the anchor's header comment: pf is the backstop for `cirunner` processes outside the sandbox, and the `user unknown` rule blocks SYNs whose owner lookup fails.
- Install mode, before it reloads the agents: `sandbox-exec -f /etc/ci-runner.sb /usr/bin/true` must succeed, or it stops with a message naming the profile.
- `ci-watch` snapshot, in `=== firewall ===` after the firewall line: `sandbox: on` when the runner plist (read as `cirunner`) starts its ProgramArguments with `/usr/bin/sandbox-exec -f /etc/ci-runner.sb` and `/etc/ci-runner.sb` exists, is owned by root and is not group- or other-writable; otherwise `sandbox: OFF (<reason>)`.

- [ ] **Step 1: Render, install, pf and ci-watch** as above, with tests in `tests/test-ci-runner-macos.sh`:
  - rendered files: 8 files; the profile's rule lines exactly as above; the runner plist's ProgramArguments; the awake and prune plists name `/usr/local/libexec/…`; the anchor's `user unknown` line follows the `user cirunner` SYN line.
  - macOS only, skipped elsewhere like the plutil check: the rendered profile compiles (`sandbox-exec -f "$T/r/ci-runner.sb" /usr/bin/true`), and under it a TCP connect to a listener the test starts on 127.0.0.1 fails with EPERM (`/usr/bin/python3`; the test picks the port).
  - ci-watch: `sandbox: on`, and `sandbox: OFF` for each reason.
- [ ] **Step 2: Smoke workflow.**
  - Loopback: the job's own-listener control must fail with EPERM (errno 1, the sandbox's answer); a timeout or a refusal means something other than the sandbox stopped it, so fail with "the runner is not sandboxed". The scan requires every port to fail with EPERM and lists any port that does otherwise.
  - Replace the Sandbox step (Task 8's step 5: a sandboxed job can no longer start a sandbox) with one that checks a job cannot leave anything that runs outside the sandbox: (1) creating `~/Library/Caches/xyz.daveynet.smoke-probe` succeeds (positive control; delete it); (2) creating `~/Library/LaunchAgents/xyz.daveynet.smoke-probe.plist` fails; (3) `mkdir ~/Library/xyz.daveynet.smoke-probe` fails; (4) `launchctl submit -l xyz.daveynet.smoke-probe -- /usr/bin/true` leaves no service (`launchctl list xyz.daveynet.smoke-probe` fails); (5) `printf '# smoke\n' | crontab -` fails. If any of 2–5 succeeds, undo it (delete, `rmdir`, `launchctl remove`, `crontab -r`) and fail, naming it.
  - The test file's smoke workflow section follows the new steps.
- [ ] **Step 3: README.** Replace "The firewall rule" with a section on the sandbox and pf: what the profile denies and why; the measured facts (pf: ~0.7% of connection attempts got through on failed owner lookups, which match `user unknown`; 200 of 200 UDP datagrams got through by sharing port 5353 with `SO_REUSEPORT`, which no pf rule can catch; the sandbox, measured from inside it: 32 of 33 TCP connects to every address of the Mac failed with `EPERM`, the 33rd, to the unconfigured 127.0.0.2, timing out as it does outside; all 65,531 other ports on 127.0.0.1 failed with `EPERM`; none of 2,800 UDP datagrams arrived); that jobs cannot start their own sandbox; that `sandbox-exec` is deprecated but shipped, and what shows when it stops working (smoke fails, `sandbox: OFF`); how to let a ported job reach a local port (one `allow` line in the render function). Update "What a job can and cannot do" (spec "What a job can still do"), "Files", and anything else this task changes.
- [ ] **Step 4: Test and commit.** Stage new files first (`tests/test-syntax.sh` lints `git ls-files` only), run `tests/test-ci-runner-macos.sh` and `tests/test-syntax.sh`, commit (conventional style, e.g. `feat(ci-runner): run the runner inside a sandbox`).

Not in this task: pushing, installing (davey re-runs `sudo ~/.config/ci-runner/setup-cirunner.sh`), and dispatching the smoke workflow. The controller does those.

---

## Notes for the per-repo plans (spec part 7)

- Homebrew's `mpv` is installed with `link: false`, so `/opt/homebrew/lib` has no `libmpv`. subcheck's `-DCMAKE_PREFIX_PATH="…;$(brew --prefix)"` will not find it: add `$(brew --prefix mpv)` to that path, or link mpv.
- `brew install` steps become presence checks; `jq` is `/usr/bin/jq` (1.7.1-apple).
- Loopback is blocked for jobs by the runner's sandbox. A test that serves on `127.0.0.1` needs its port allowed in the profile (spec part 8). Jobs can listen on local ports; they cannot connect to them.
- Jobs cannot exec setuid programs (`ps`, `top`, `sudo`, `su`, `login`, `crontab`, `at`, …): the sandbox refuses them. Use `pgrep` and `pkill`.
- No IPv6, and the IPv6 deny also blocks IPv4-mapped connects (`::ffff:a.b.c.d`) from `AF_INET6` sockets: a dual-stack client, the JDK by default, needs IPv4 sockets (`-Djava.net.preferIPv4Stack=true`).
- Jobs cannot start their own sandbox, so subcheck's Homebrew check needs another approach (spec part 7).
- Required check names come from job and matrix names; add them to branch protection only after the job has passed on `main`.
