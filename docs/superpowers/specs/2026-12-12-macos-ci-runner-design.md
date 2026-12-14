# A macOS CI runner on the Mac

The forge (forge.daveynet.xyz, Forgejo 17.0.2 on the NAS) has two Actions
runners, both Linux: `unraid-runner` on the NAS (labels `docker`, `unraid`)
and `arch-endeavor` on the desktop (labels `docker`, `arch`), both
forgejo-runner 12.13.2. Three repos also test on macOS: subcheck, tapback and
daveyutils. Their macOS jobs live in `.github/workflows/` and run on GitHub,
which gets every branch through the forge's push mirror. That has two problems:

- The GitHub result never reaches the forge pull request, so a red macOS run
  cannot stop a merge. Each repo's `.forgejo/workflows/ci.yml` says so and
  tells you to check `gh run list` by hand before merging.
- GitHub's macOS runners are often unavailable.

This design runs those jobs on the forge, on the Mac (Apple Silicon MacBook Pro,
12 cores, 64 GB, macOS 27.2, Xcode 27.2), and makes them required checks, so a
macOS failure blocks a merge the way a Linux one does.

## Decided

- **A dedicated account.** A standard macOS account, `cirunner`, runs
  forgejo-runner with a `host` label: steps run as processes on the Mac, since
  there are no containers for macOS jobs. This is the endeavor runner's idea
  (`os/endeavour/config/ci-runner/README.md`): what a job can damage is that
  account, not davey's.
- **Inside a logged-in session.** The runner runs in a logged-in GUI session of
  `cirunner`, kept in the background with fast user switching, so jobs can open
  windows. subcheck needs this: `gui/qt/macos/check-bundle.sh`'s `starts` check
  launches the app on Qt's cocoa plugin, as the Finder would, and its header
  says it "needs the Mac's own session, not an ssh one".
- **The cost of that, accepted.** After every reboot someone logs `cirunner` in
  once and switches back. FileVault is on, so automatic login is not available.
  Until then, macOS jobs wait.
- **One runner.** Not a background daemon for the headless jobs plus a session
  runner for the GUI job.
- **Required checks.** The macOS jobs go into branch protection on subcheck,
  tapback and daveyutils.
- **No local ports.** A sandbox around the runner stops jobs from connecting
  to anything listening on the Mac's own addresses, except the runner's cache
  server, and a pf rule behind it covers `cirunner` processes outside the
  sandbox (part 8). Amended 2026-12-13: the first design made the pf rule the
  boundary, and measured on the Mac it leaks.
- **Awake while a job runs.** The Mac does not idle-sleep while a job is
  running, on battery as well as on power (part 9).

## Rejected

- **A fresh macOS VM per job (Tart).** Real isolation and GitHub-like throwaway
  machines, but an image with Xcode takes tens of GB (the Mac has 104 GB free),
  macOS allows two VMs at a time, nothing connects Tart to forgejo-runner, and
  Tart's license needs checking.
- **Jobs as davey.** Every job could read davey's SSH keys and tokens.
- **A runner with no session, and `starts` on Qt's offscreen platform.** It
  weakens a check written on purpose. The bundle most likely carries only the
  cocoa platform plugin (macdeployqt's default), so offscreen would mean bundling
  an extra plugin for CI or loading Homebrew's.
- **The daemon/session split.** More setup for a small gain.

## What follows from those decisions

1. **Jobs wait while the Mac can't take them:** asleep, off, or with no
   `cirunner` session. Forgejo cancels a job that has waited 24 hours
   (`[actions] ABANDONED_JOB_TIMEOUT`, which the forge's app.ini leaves at its
   default), and the job then needs a rerun. Since the jobs are required, a pull
   request on those three repos cannot merge until the Mac has run them.
2. **The machine is not thrown away between jobs.** Whatever a job leaves in
   `cirunner`'s home is there for the next one. GitHub's macOS jobs assume a
   fresh machine, so each port has to check for that assumption.
3. **Homebrew is shared and read-only to jobs.** `/opt/homebrew` belongs to
   davey. `cirunner` can run what is in it but cannot install into it, so jobs
   do not `brew install`. davey installs what they need, and the formulae go
   in the Brewfile.
4. **`cirunner` has no sudo.** subcheck's job moves `/opt/homebrew` aside with
   sudo to prove the app runs without Homebrew. That step needs another way
   (part 7).
5. **One job at a time.** It is davey's laptop.
6. **A job dies if the Mac sleeps under it.** Forgejo fails a running job that
   has sent nothing for 10 minutes (`ZOMBIE_TASK_TIMEOUT`, left at its
   default). Today Amphetamine keeps the Mac awake; part 9 stops depending on
   that. Closing the lid still sleeps the Mac, and a job caught by that needs a
   rerun.
7. **Jobs share the Mac's loopback with davey's apps.** On 2026-12-12, davey's
   apps listened on `127.0.0.1`: adb's server (5037), opencode (49374),
   Discord, Steam, Adobe, Lunar, agy and Claude Code. Anything there without
   its own authentication would take orders from a job. Part 8 closes this.

## The parts

### 1. The account

- `cirunner`: a standard user (not admin) with a password, because a GUI login
  needs one. Not in `com.apple.access_ssh`. Home `/Users/cirunner`, mode 700.
  The password goes in davey's password manager, not the repo.
- **It must not read davey's home.** `/Users/davey` is `drwxr-x---` with group
  `staff`, and macOS gives new accounts `staff` (gid 20) as their primary
  group. Create `cirunner` with a primary group of its own, then check:
  `dsmemberutil checkmembership -U cirunner -G staff` must say it is not a
  member, and `ls /Users/davey` as `cirunner` must fail. If macOS still counts
  it in `staff`, run `chmod 700 /Users/davey` instead.
- Hide it from the login window only if fast user switching can still log it in.

### 2. The runner

- forgejo-runner from Homebrew (13.3.0 today; add it to the Brewfile). The
  Linux runners are 12.13.2. Check that 13 runs jobs against the forge before
  building on it. The forge runs 17.0.2 (`forgejo --version` in the container on
  2026-12-12); `os/unraid/forgejo/compose.yaml` still says 16.0.2 and is out of
  date. If 13 does not work, build v12.13.2 from source with Go, which is
  installed, and run that instead of Homebrew's. *(Call made in review.)*
- Registered at instance level like the other two, named `macos-davids-mbp`,
  with one label, `macos:host`. Workflows use `runs-on: macos`. The runner
  connects through a `server.connections` entry in `config.yml`: the uuid
  inline, the token in a file that `token_url` names. Forgejo's site
  administration (Actions > Runners > Create new runner) gives both. The
  first install registered with `forgejo-runner register` and a token from
  `forgejo actions generate-runner-token`, as for endeavor; runner 13.3.0
  deprecates `register`, and setup moved that registration over on
  2026-12-13.
- `config.yml` in `~cirunner/.config/forgejo-runner/`, the runner's token
  (`token`) in `~cirunner/.local/share/forgejo-runner/`, job working
  directories and the actions/cache store under `~cirunner/.cache/`.
- `capacity: 1`. `shutdown_timeout: 30m`, as on the other two: unset, it is
  0s, and stopping the runner cancels the running job (the endeavor README,
  item 4).
- **Stopping drains outside launchd.** launchd kills a LaunchAgent's process
  at most 60 seconds after its SIGTERM, whatever `ExitTimeOut` says (measured
  2026-12-13: it logged lowering 1860 to 60). So a planned stop (`ci-runner
  stop` and `restart`, a setup rerun, the cache reset) sends the runner
  SIGTERM through `launchctl kill`, waits until launchd shows no process for
  it, for up to `shutdown_timeout` plus a minute, and only then unloads or
  starts it. forgejo-runner finishes its job and exits 0, and the LaunchAgent
  restarts it only after a failed exit (`KeepAlive` `SuccessfulExit` false),
  so it stays down. A logout or reboot still ends a running job after 60
  seconds. *(Final review, 2026-12-13.)*
- PATH for jobs: `~/.cargo/bin`, `/opt/homebrew/bin`, `/opt/homebrew/sbin`,
  then the system's. Homebrew's `node` runs the JavaScript actions.
- The runner's cache server listens on `127.0.0.1` (`cache.host`). Jobs run on
  the same machine, and macOS's Local Network privacy does not cover loopback.
  The forge resolves to Cloudflare's public addresses, so reaching it does not
  trigger that prompt either. If macOS shows a Local Network prompt anyway, for
  instance after a Homebrew upgrade replaces the binary, it appears in
  `cirunner`'s session; the README says to switch to that session and allow it.
  *(Call made in review.)*
- Started by a LaunchAgent in `~cirunner/Library/LaunchAgents/`, limited to the
  Aqua session, restarted after a crash, and run at a lower priority (`Nice`)
  so builds don't
  starve davey's session. Not in `/Library/LaunchAgents/`, which would also start
  it in davey's session.

### 3. Toolchains

- Rust: rustup in `cirunner`'s home. Each repo's `rust-toolchain.toml` picks
  the version.
- Homebrew formulae the ported jobs need, all already installed: qtbase,
  qtdeclarative, mpv, extra-cmake-modules, pkgconf, corrosion, ninja, cmake
  (subcheck's GUI), bash (daveyutils' suite needs 4.3 or later), tmux
  (nudge-rs's tests). daveyutils' tests also want jq: macOS ships
  `/usr/bin/jq` (jq-1.7.1-apple).
- Xcode at `/Applications/Xcode.app`, shared.

### 4. Keeping the disk bounded

The actions/cache store, job working directories, cargo's registry and build
directories all live in `cirunner`'s home, on a disk with 104 GB free. Add a
daily job in `cirunner`'s session, modelled on endeavor's
`install-prune-arch.sh`: wait for a gap between jobs, reset the actions/cache
store when it passes 20 GB (all at once, for the reason the endeavor README
gives), and clear cargo's registry cache and old working directories.

### 5. `ci-watch` and `ci-runner` on the Mac

A macOS `ci-watch` at `os/macos/home/.local/bin/ci-watch`, with the same
commands as endeavor's: a snapshot (whether `cirunner` is logged in, the runner
process, the job running now with its repo, cache sizes, the last log lines),
`-f` to follow the log, `top` for the job's processes, and `history`. The
runner logs `task <id> repo is <owner>/<repo>` as on Linux.

Also a `ci-runner start|stop|status|logs` like endeavor's.

`cirunner`'s home is mode 700, so both read it through
`davey ALL=(cirunner) NOPASSWD: ALL` in `/etc/sudoers.d/ci-runner`. Like
endeavor's rule, this grants davey nothing new (davey has full sudo); it only
removes the prompt.

### 6. Setup script and README

`os/macos/config/ci-runner/` (stowed to `~/.config/ci-runner/`), modelled on
`os/endeavour/config/ci-runner/`: a README, an idempotent
`setup-cirunner.sh` run with sudo (account, group, sudoers rule, directories,
config, LaunchAgent, rustup, and the runner's connection to the forge: a uuid
and token it asks for, or moves over from an old `.runner`), and the prune
job's installer. The README says how to log `cirunner` in
after a reboot.

### 7. The workflow changes, one repo at a time

For each repo, in this order: tapback (one job, Rust only), daveyutils, subcheck.

- Port the macOS jobs from `.github/workflows/` into
  `.forgejo/workflows/ci.yml` with `runs-on: macos`, following each file's
  own conventions (for instance, they clone with git and `FORGEJO_TOKEN` rather
  than with actions/checkout).
- Replace each `brew install` with a step that checks the tools are present and
  names any missing formula.
- Add each new job's check name to the branch's required checks.
- Rewrite the "two-forge CI" comments, and any docs that tell you to check
  GitHub by hand.
- Once the forge's macOS jobs have passed on `main`, delete
  `.github/workflows/`. Every Linux job there repeats one the forge already
  runs. The files hold CI only: no releases, schedules, secrets or signing
  (checked on 2026-12-12), and GitHub's `macos-latest` is Apple Silicon like
  this Mac. The push mirror to GitHub stays.

subcheck's `gui-macos` job needs two more changes:

- **Without Homebrew, without moving it.** Instead of `sudo mv /opt/homebrew`,
  prove another way that the app opens nothing from Homebrew, leaving davey's
  Homebrew in place. The first plan, running `check-bundle.sh <app> starts cli`
  under its own `sandbox-exec` profile that denies `/opt/homebrew`, cannot
  work: every job already runs inside the runner's sandbox, and macOS does not
  let a sandboxed process start another sandbox (part 8). One candidate: start
  the app as `check-bundle.sh` does (`env -i … "$exe"`, not through `open`),
  list its loaded images (`lsof -p` or `vmmap`), and fail on anything under
  `/opt/homebrew`. subcheck's plan picks the check and brings it to davey.
- **The app as an artifact.** The GitHub job uploads `Subcheck-macos-arm64`
  for 14 days; the forge job does the same.
- **Not a fresh machine.** The job caches uniffi-bindgen-cpp in
  `~/.cargo/bin` and cargo's state through actions/cache. On a machine that
  keeps `~/.cargo`, check that a stale install or a restore over existing
  files cannot fail the job.

What every port has to allow for, since the jobs run inside the runner's
sandbox (part 8):

- **No setuid programs.** The sandbox refuses to exec them, even under a
  profile that allows everything: `ps`, `top`, `sudo`, `su`, `login`,
  `crontab`, `at` and the like fail with `Operation not permitted`. Use
  `pgrep` and `pkill` instead of `ps`.
- **IPv4 only.** All IPv6 is denied, IPv4-mapped addresses (`::ffff:a.b.c.d`)
  included, so a dual-stack client that connects from an IPv6 socket, as the
  JDK does by default, reaches nothing: give it IPv4 sockets
  (`-Djava.net.preferIPv4Stack=true`).
- **No connections to the Mac's own addresses** but the cache's. A job can
  listen on a local port, but a test that then connects to it needs that port
  allowed in the profile, one `allow` line (part 8).

### 8. Loopback: the runner's sandbox, with pf behind it

Amended 2026-12-13. The first design made a pf rule the boundary: block the
connections `cirunner`'s processes open on `lo0`, matched with pf's `user`
option. Measured on the Mac, that cannot hold. pf finds a packet's user by
looking up the sending socket. For some retransmitted SYNs the lookup fails
(about 0.7% of connection attempts got through; they match `user unknown`).
When the exact lookup fails, pf falls back to the oldest socket bound to the
same port, and a job can make that someone else's socket by sharing the port
with `SO_REUSEPORT`: 200 of 200 UDP datagrams sent from port 5353 reached a
listener of davey's. No pf rule can stop a packet that pf credits to another
user.

- **The boundary is a sandbox around the runner.** The runner's LaunchAgent
  starts forgejo-runner under `/usr/bin/sandbox-exec` with a profile, and every
  job inherits it. The profile allows everything else and denies:
  - every outbound IPv6 connection, and IPv4 connections to the Mac's own
    addresses (`localhost` in the profile covers 127.0.0.1 and the LAN
    address), except the cache server and proxy ports. IPv6 goes entirely
    because the profile's IPv6 `localhost` match misses the IPv4-mapped
    unspecified address `::ffff:0.0.0.0`, which reaches 127.0.0.1 (found in
    review, 2026-12-13); jobs reach the internet over IPv4;
  - writes under `cirunner`'s `~/Library` except `Caches` and `Developer`,
    because LaunchAgents, login items and plug-ins there run outside the
    sandbox later. `Logs` stays closed too: launchd and `prune-ci-caches`
    write there from outside the sandbox. `Caches` and `Developer`
    themselves cannot be renamed or replaced, and no link can be made
    directly in either, so neither they nor a service's own folder directly
    inside them can be swapped for a link. Links further down stay, since
    caches such as Homebrew's keep them, and a session service that writes
    there follows them, writing its own data elsewhere in `cirunner`'s home.
    The setup script creates both folders;
  - writes to the cron and at spools (`/private/var/at`);
  - Apple Events and LaunchServices launches, which start processes outside
    the sandbox;
  - mounts, which DiskArbitration makes outside the sandbox: a disk image
    mounted over `~/Library/LaunchAgents` would hand launchd the job's agents
    (found in the final review, 2026-12-13). Images still attach under
    `/Volumes`;
  - the session services that install packages into the home folder
    (`com.apple.installd.user`) and run the iOS simulator
    (`com.apple.CoreSimulator.CoreSimulatorService`), which act outside the
    sandbox for the caller. No ported job needs either.

  launchd already refuses to create a job for a sandboxed caller, or to show
  it the environment (the smoke workflow checks that setting a variable fails
  too), and `launchctl debug` needs root. Third-party agents in
  `/Library/LaunchAgents` start in every session, outside the sandbox; the
  setup script disables them in `cirunner`'s, and `ci-watch` warns when one is
  enabled. The network check happens in the system call, before any packet
  exists, so pf's lookups do not matter. Measured from inside the profile on
  2026-12-13: of 33 TCP connects to every address of the Mac (127.0.0.1,
  127.1, 0.0.0.0, `::`, `::1`, the IPv4-mapped forms, the LAN and Tailscale
  addresses and every link-local one), 32 failed with `EPERM` and the 33rd,
  127.0.0.2, which macOS does not configure, timed out as it does outside;
  connects to all 65,531 other ports on 127.0.0.1 failed with `EPERM`; and
  none of 2,800 UDP datagrams arrived, the shared-port trick included.
- **Out of the job's reach.** The profile is root-owned, outside `cirunner`'s
  home. `ci-awake` and `prune-ci-caches` run outside the sandbox, so they move
  to root-owned `/usr/local/libexec`, beside the pf loader, and never write
  through a path a job could have replaced with a link. The setup script
  checks that the profile compiles, and `ci-watch` reports whether the runner
  is sandboxed, from launchd's loaded job and the kernel, not from the plist
  on disk.
- **pf stays, as a backstop** for `cirunner` processes outside the sandbox,
  should one escape it. It also blocks SYNs whose owner is `unknown`, which
  stopped the retransmit leak in a test (0 of 4,500), and it keeps the cache
  ports off the LAN. It reduces, it does not seal. Its anchor, status file and
  `ci-watch` line stay as before.
- **Jobs cannot sandbox their own steps.** A sandboxed process cannot start
  another sandbox (`sandbox_apply: Operation not permitted`, measured). This
  changes subcheck's plan (part 7).
- **Deprecated, still shipped.** Apple deprecated `sandbox-exec` and the
  `sandbox_init` API in 10.8 but ships them on 27.2.1, and tools such as Claude
  Code use it. If it stops working, the smoke workflow fails and `ci-watch`
  says so.
- A test that starts its own local server is blocked too. If a ported job
  needs that, allow its port in the profile rather than opening loopback.
- Neither the profile nor pf covers Unix sockets. PostgreSQL 17 is installed with `trust` for
  every local connection; it is not running, but if started, its socket in
  `/tmp` would let any account log in as superuser and run commands as davey.
  Change its `local` lines in `pg_hba.conf` to `peer`, which changes nothing
  for davey connecting as davey. Leave its `host` lines: the sandbox covers
  those. Then
  list the other Unix sockets that `cirunner` could connect to (world-writable,
  in a directory it can enter), and fix or record each.

### 9. Staying awake while a job runs

While a job runs, hold a macOS power assertion that prevents idle sleep
(`caffeinate -i` or the same assertion another way), on battery too, and
release it within a minute of the job ending. Never hold it while the runner is
idle. Check with `pmset -g assertions` that an assertion taken in
`cirunner`'s switched-out session does keep the Mac awake.

## What a job can still do

A job runs as `cirunner` inside the runner's sandbox (part 8). It can use the
network and the LAN, but not the Mac's own addresses beyond the cache; listen
on local ports, where a process it leaves behind can hold a port one of
davey's apps expects; burn CPU, disk and battery; leave files in `cirunner`'s
home outside `~/Library`, which later jobs see; read the world-readable parts
of the disk (`/Users/Shared`, `/Applications`, `/opt/homebrew`); read the
runner's token file, whose token could impersonate the runner
(Forgejo's security docs call this out for host runners), and edit its
`config.yml`, which the next runner start reads; and reach the services of
`cirunner`'s session, of which the profile closes those known to act outside
the sandbox for a caller (part 8). It cannot read davey's home or
Keychain, connect to davey's local ports, use sudo, or, as far as the profile
reaches, start anything outside the sandbox. A way out that the profile misses
lands at pf, which stops most loopback connections but not all. The endeavor
README draws the same line: a large reduction, not a seal.

## Left to the builder

- Paths, the LaunchAgent's label and the scripts' structure, within the
  layout above.
- How runner 13 registers (`register` or `server.connections` in the config).
  Settled 2026-12-13: `server.connections`, with the token in a file; runner
  13.3.0 marks `register` deprecated.
- How the prune job measures and waits.
- Each job's port, following its repo's conventions.
- The exact required check names, which come from job and matrix names.
- Keeping jobs from saving credentials in `cirunner`'s login Keychain. Xcode's
  git has `credential.helper=osxkeychain` in its system config.
- How part 9 knows a job is running (the runner's log, its working
  directories, or its child processes).
