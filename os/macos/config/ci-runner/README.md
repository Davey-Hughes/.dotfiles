# ci-runner: the Forgejo Actions runner on this Mac

The forge's third runner and its only macOS one, `macos-mbp-m2max` (label
`macos:host`). It runs the macOS jobs of subcheck, tapback and daveyutils
(`runs-on: macos`), which used to run on GitHub, where a red result never
reached the forge pull request. Those jobs are required checks, so a pull
request on those repos cannot merge until this Mac has run them.

Jobs run as `cirunner`, a standard account with no sudo, inside its own
logged-in GUI session, because subcheck's `starts` check opens a window. The
runner, and so every job, runs inside a sandbox that keeps jobs off the Mac's
own network ports and away from anything that runs later.
forgejo-runner polls `https://forge.daveynet.xyz/` outbound; nothing listens
for the forge.

The design and the reasons for it are in
[the spec](../../../../docs/superpowers/specs/2026-12-12-macos-ci-runner-design.md).
The Linux runner on the desktop is set up the same way:
[endeavour's ci-runner](../../../endeavour/config/ci-runner/README.md).

## When jobs wait

A macOS job waits while the Mac is asleep or off, or while `cirunner` is not
logged in. Forgejo cancels a job that has waited 24 hours, and it then needs a
rerun. A running job dies if the Mac sleeps under it for 10 minutes, which
closing the lid does; rerun it.

## After a reboot

FileVault is on, so macOS cannot log `cirunner` in by itself. The account also
has no secure token, on purpose: it cannot unlock the disk and is not offered on
the FileVault unlock screen. After every reboot:

1. Unlock the disk and log in as davey as usual.
2. Open the fast user switching menu (your name in the menu bar), choose
   **CI runner**, and log in with its password from the password manager.
3. Switch back to davey the same way. Leave `cirunner` logged in.
4. Run `ci-watch`. The session section should say `cirunner is logged in`,
   and the runner section should show one forgejo-runner process.

Until step 2, `ci-watch` says `cirunner is not logged in` and
`sandbox: not loaded`, and the macOS jobs wait. The account stays visible on
the login window: hiding it would also drop it from the fast user switching
menu.

## Commands

```sh
ci-watch            # session, runner, running job and its repo, firewall, sandbox, caches, log tail
ci-watch -f         # follow the runner log
ci-watch top        # top, for cirunner's processes
ci-watch history    # recent tasks this runner handled

ci-runner start | stop | restart | status | logs [-f]
```

`ci-runner stop` disables the LaunchAgent as well as unloading it, so the
runner stays stopped across logins and reboots until `ci-runner start`. It
does not cancel a running job. It sends the runner SIGTERM through launchd,
which makes forgejo-runner finish that job, for up to 30 minutes
(`shutdown_timeout`), and then exit; `ci-runner stop` shows the wait as it
goes and unloads the agent once the process has gone. `ci-runner restart`
waits the same way, then starts the runner again. The agent restarts the
runner after a crash but not after that clean exit (`KeepAlive` with
`SuccessfulExit` false).

launchd itself never waits that long: it kills a process 60 seconds after its
SIGTERM, the most `ExitTimeOut` may say (on 2026-12-13 launchd logged that it
lowered the 1860 seconds once set here to 60). So logging `cirunner` out, or
restarting or shutting down the Mac, ends a running job after a minute. Stop
the runner first when a job matters.

Both commands reach `cirunner`'s files and launchd through one sudo rule, in
`/etc/sudoers.d/ci-runner`:

```
davey ALL=(cirunner) NOPASSWD: ALL
```

davey already has full sudo, so the rule grants nothing new; it removes the
password prompt.

## What a job can and cannot do

A job runs as `cirunner` inside the runner's sandbox
([below](#the-sandbox-and-pf)). It can:

- use the public internet over IPv4, but not IPv6, not the Mac's own
  addresses beyond the cache server, and not LAN, Tailscale or link-local IPv4
  peers (pf blocks outbound RFC1918, `100.64.0.0/10` and `169.254.0.0/16` for
  `cirunner`);
- listen on the Mac's own addresses: the profile denies connecting, not
  binding. A process a job leaves running can hold a port one of davey's apps
  expects, such as adb's 5037 before adb starts;
- burn CPU, disk and battery;
- leave files in `cirunner`'s home outside `~/Library`, which later jobs
  see, since nothing wipes the account between jobs;
- read the world-readable parts of the disk, such as `/Users/Shared`,
  `/Applications` and `/opt/homebrew`;
- read the runner's token file, with which it could impersonate the
  runner. It cannot edit `config.yml`, overwrite the token file or plant
  `~/.env` (`env_file` is also disabled in `config.yml`);
- reach the services in `cirunner`'s session. The profile shuts out the ones
  known to act outside the sandbox for a caller: mounts, home-folder package
  installs, the iOS simulator and CoreDeviceService ([below](#the-sandbox-and-pf)). launchd
  refuses to create a job for a sandboxed caller, or to show it the
  environment (the smoke workflow checks that setting a variable fails too),
  and `launchctl debug` needs root. Third-party agents in
  `/Library/LaunchAgents` would start in `cirunner`'s session as well; the
  setup script disables them there, so rerun it after installing an app that
  adds one (`ci-watch` warns).

It cannot read davey's home or Keychain, connect to davey's local ports,
install into Homebrew, which belongs to davey, or, as far as the profile
reaches, start anything that runs outside the sandbox. A formula a job needs
goes in the Brewfile. Nor can it run setuid programs: the sandbox refuses to
start them (`Operation not permitted`, exit 126), even under a profile that
allows everything. That rules out `ps`, `top`, `sudo`, `su`, `login`,
`crontab` and `at`; use `pgrep` and `pkill` instead of `ps`. A way out
that the profile misses lands at pf, which stops most loopback connections but
not all. The account and the sandbox limit what a bad job can damage; only a
VM would contain it.

## The sandbox and pf

The runner's LaunchAgent starts forgejo-runner under
`/usr/bin/sandbox-exec -f /etc/ci-runner.sb`, so the runner and every job it
starts run inside that profile. The profile allows everything else and denies:

- IPv4 connections to the Mac's own addresses, where davey's apps listen,
  except the cache server's ports 40480 and 40481. `localhost` in the profile
  covers 127.0.0.1 and the LAN address;
- every IPv6 connection. The profile's IPv6 `localhost` match misses
  `::ffff:0.0.0.0`, the IPv4-mapped form of 0.0.0.0, and a connect there
  reaches 127.0.0.1 and anything listening on every address, so IPv6 goes
  entirely. Jobs reach the forge and the internet over IPv4. The deny covers
  IPv4-mapped addresses (`::ffff:a.b.c.d`) too, so a dual-stack client that
  connects from an IPv6 socket, as the JDK does by default, reaches nothing,
  the forge included: give it IPv4 sockets
  (`-Djava.net.preferIPv4Stack=true`);
- writes under `/Users/cirunner/Library` except `Caches` and `Developer`,
  because LaunchAgents, login items and plug-ins there run later, outside the
  sandbox. `Logs` stays closed too: launchd and `prune-ci-caches` write there
  from outside the sandbox. Nor can a job rename, replace or create `Caches`
  or `Developer` themselves, or make a link directly in either, so it cannot
  swap one of those folders, or a service's own folder directly inside them,
  for a link. The setup script creates both. What remains: a job can still
  put links further down, inside a service's own folder (caches such as
  Homebrew's keep links there), and a session service outside the sandbox
  that writes there follows them, writing its own data, never the job's, to
  another of `cirunner`'s folders;
- writes to `~/.config/forgejo-runner`, `~/.local/share/forgejo-runner`,
  `~/.env`, and renames of their parent folders (`~/.config`, `~/.local`,
  `~/.local/share`), so a job cannot persist changes to `config.yml`, the token
  or a default env file;
- writes to the cron and at spools (`/private/var/at`), whose jobs also run
  outside it. `crontab` and `at` fail before they get there, being setuid
  ([above](#what-a-job-can-and-cannot-do)); the deny covers anything that
  writes to the spools directly;
- Apple Events and LaunchServices launches (`open`), which start processes
  outside it;
- mounts. DiskArbitration mounts outside the sandbox, and a disk image mounted
  over `~/Library/LaunchAgents` would put the job's agents where launchd loads
  them. Images still attach under `/Volumes`, so a job can build one;
- the services that install a package into the home folder
  (`com.apple.installd.user`, which writes the payload and runs the
  package's scripts), run the iOS simulator
  (`com.apple.CoreSimulator.CoreSimulatorService`, which starts the
  simulator's processes), and `com.apple.CoreDevice.CoreDeviceService` (which
  can start `CoreSimulatorService` outside the sandbox), all outside the
  sandbox. No ported job needs any of them; a job that does needs that name
  taken out.

launchd already refuses to create a job for a sandboxed caller. The profile is
owned by root, and so are `ci-awake` and `prune-ci-caches` in
`/usr/local/libexec`, which run outside the sandbox from their own
LaunchAgents, so a job cannot change those three files. The two scripts do work on paths a job can write: `ci-awake`'s pid file in
`~/.local/state`, the job directories, and the caches. (The prune's skip count
in `~/.local/share/forgejo-runner` is no longer writable by sandboxed jobs.)
Neither writes through a link a job leaves at one of those files: each writes
a new file beside the old one and renames it over, which replaces the link.
The prune reads job directory names NUL-separated, so a newline in a name
cannot aim its `rm -rf` elsewhere. `ci-awake` and `ci-watch` read a state
file only when it is a plain file, and at most 16 bytes of it, so a FIFO left
there does not hang them; one swapped in between the check and the read
still could, which costs the keep-awake or one snapshot. The setup script
checks the rendered sudoers rule, pf anchor and profile before it installs any
of them.

What is left fails closed. A job that swaps a parent folder
(`~/.local/state`, `~/.cache/act`) at the
right moment can steer one of those writes, or one of the prune's deletes, to
another folder of `cirunner`'s, `~/Library` included. What lands there is a
file holding a number, or a deletion done as `cirunner`, never content the
job chose; at worst the runner stops or the Mac is not kept awake. Between
`mktemp` and the write, a job can also swap the new file, so the one number
written can be the job's. A hard link to a file under `~/Library`, made
outside the sandbox, writes through the `~/Library` deny; a job cannot make
one itself, since the profile refuses the link, so that needs an earlier way
out.

The sandbox is the boundary because pf cannot be. pf finds a packet's user by
looking up the sending socket. Measured on this Mac on 2026-12-13, about 0.7% of
`cirunner`'s connection attempts got through a `user cirunner` block: the
lookup fails for some retransmitted SYNs, which then match `user unknown`.
When the exact lookup fails, pf falls back to another socket bound to the same
port, so a job that shares a port with a socket of davey's (`SO_REUSEPORT`)
is taken for davey: 200 of 200 UDP datagrams sent from port 5353 reached a
listener of davey's, and no pf rule can catch that. The sandbox refuses a
connection or a datagram in `connect()` or `sendto()` itself, with `EPERM`,
before any packet exists.
Measured on 2026-12-13 with the current profile, from inside it, against
listeners of davey's outside it:

- 33 TCP connects, to 127.0.0.1, 127.1, 127.0.0.2, 0.0.0.0, `::`, `::1`,
  `::ffff:127.0.0.1`, `::ffff:0.0.0.0`, `::ffff:0:0`, the LAN address (en0),
  the Tailscale IPv4 and IPv6 addresses, and every link-local address
  (lo0, awdl0, llw0, nan0 and eleven utun interfaces). 32 failed with `EPERM`.
  127.0.0.2, which macOS does not configure, timed out inside and outside the
  sandbox alike. Outside it, 17 of the 33 connected.
- Connects to all 65,531 other ports on 127.0.0.1, made by the smoke
  workflow's Loopback step run under the profile: every one failed with
  `EPERM`.
- 2,800 UDP datagrams, 100 at a time, to the same addresses but 127.1,
  127.0.0.2 and `::ffff:0:0`, 200 of them sent from port 5353 with
  `SO_REUSEPORT`: every `sendto()` failed with `EPERM`, and none arrived.
  Outside the sandbox, 1,100 arrived.
- The cache server's ports still answered, and so did the forge and GitHub
  over IPv4.

Jobs cannot start a sandbox of their own: inside this one, `sandbox-exec`
fails with `sandbox_apply: Operation not permitted`.

Apple deprecated `sandbox-exec` long ago but still ships it, and other tools,
Claude Code among them, rely on it. If it stops working, the runner either
cannot start (`ci-watch` shows no forgejo-runner process, and the setup
script stops at its profile check) or starts unprotected, and then the smoke
workflow's Loopback step fails with `the runner is not sandboxed`.
`ci-watch` says `sandbox: OFF`, with the reason, when the job launchd has
loaded for the runner does not start it under the profile (launchd's own view,
not the plist on disk, which a job could have changed), when the kernel says a
running forgejo-runner is not sandboxed, when a forgejo-runner runs that
launchd has no job for, when it cannot ask launchd, or when the profile is
missing or can be changed by anyone but root. With no runner job and no
forgejo-runner running, it says `sandbox: not loaded` instead: nothing runs
jobs then ([below](#if-ci-watch-says-sandbox-not-loaded)).

A ported job whose tests serve on a local port is blocked too. To let it
through, allow that port alone: in `render_sandbox_profile` in
`setup-cirunner.sh`, add the line
`(allow network-outbound (remote ip4 "localhost:PORT"))` after the
`localhost:*` deny, rerun the setup script, and run the smoke workflow. A
later matching rule overrides an earlier one, so the allow must stay after the
deny. Write `ip4`, not `ip`: in a profile with an `ip6` rule, an `ip` rule
stops matching IPv4. The test must use 127.0.0.1, since IPv6 stays closed.

### pf, the backstop and private-network block

pf is the backstop on `lo0` for `cirunner` processes outside the sandbox,
should one escape it, and the primary block on outbound IPv4 traffic to private
networks (Seatbelt cannot express CIDR ranges).
It blocks every new TCP connection and all UDP traffic that `cirunner` opens
on `lo0`, except TCP to the cache server's ports, and every SYN on `lo0`
whose owner lookup fails (`user unknown`), whoever sent it; that rule stopped
the retransmit leak in a test (0 of 4,500). Only connection attempts are
blocked, so `cirunner`'s own servers, such as the cache proxy, can still
answer. A fifth rule drops inbound TCP to the cache ports on every interface
except `lo0`, because runner 13 binds them on all interfaces and they must not
be reachable from the LAN. A sixth rule blocks outbound IPv4 traffic from
`cirunner` on `! lo0` to RFC1918, Tailscale (`100.64.0.0/10`) and link-local
(`169.254.0.0/16`) ranges, since the forge resolves to public Cloudflare IPs
and jobs do not need LAN or tailnet peers. Normal macOS tools resolve DNS
through `mDNSResponder` (which runs as `_mdnsresponder`), so blocking
`100.64.0.0/10` does not affect them; tools that bypass `mDNSResponder` and
query `/etc/resolv.conf` directly (such as `dig` or Node's `dns.resolve*`) fail
when the resolver sits on Tailscale (`100.100.100.100`). pf reduces the
exposure; it does not seal it. The six lines live in the anchor `com.apple/900.ci-runner`,
loaded from `/etc/pf.anchors/ci-runner`; pfctl, and so `ci-watch`, counts
twelve rules, since the port lists expand to one rule per port and the private
CIDR list expands to one rule per range.
`/etc/pf.conf` already evaluates `com.apple/*`, so it is never edited. The
setup script checks the anchor with `pfctl -n` before it installs it, so a
broken edit stops the script instead of leaving the old rules loaded.

The LaunchDaemon `xyz.daveynet.ci-runner-pf` runs
`/usr/local/libexec/ci-runner-pf` at boot and every 5 minutes. Each run
enables pf if it is off, reloads the anchor and writes
`/var/run/ci-runner-pf.status`. A macOS update, or a `pfctl -f /etc/pf.conf`,
that drops the rules is undone within 5 minutes. `ci-watch` reads the status
file and says `firewall: MISSING` when pf is off, the anchor holds fewer than
two rules, or the last check is more than 15 minutes old.

### If `ci-watch` says `sandbox: OFF`

Jobs that start now have only pf between them and davey's local ports.

1. Cancel any running job in the forge, then run `ci-runner stop`, which
   would otherwise wait for that job to finish.
2. Rerun `sudo ~/.config/ci-runner/setup-cirunner.sh`. It rewrites the
   LaunchAgent and the profile and checks that the profile loads. With
   `cirunner` logged in it also enables and starts the runner again. With
   `cirunner` logged out it loads nothing, and the runner, stopped in step 1,
   stays off even at `cirunner`'s next login: log `cirunner` in, then run
   `ci-runner start`.
3. `ci-watch` should say `sandbox: on`. Then run the smoke workflow.

### If `ci-watch` says `sandbox: not loaded`

launchd has no job for the runner and no forgejo-runner runs, so nothing runs
jobs. That is expected after a reboot until `cirunner` logs in, and after
`ci-runner stop`. Do not use the `sandbox: OFF` steps above for it: rerunning
the setup script with `cirunner` logged in starts a runner that was stopped on
purpose. To start the runner, log `cirunner` in ([After a
reboot](#after-a-reboot)) and, if it was stopped with `ci-runner stop`, run
`ci-runner start`.

### If `ci-watch` says `firewall: MISSING`

Until it is fixed, the cache ports are open to the LAN and nothing stands
behind the sandbox. If it cannot be fixed now, cancel any running job in the
forge, then run `ci-runner stop`, which would otherwise wait for that job to
finish.

1. Run the loader by hand and read what it reports:

   ```sh
   sudo /usr/local/libexec/ci-runner-pf; echo "exit $?"
   cat /var/run/ci-runner-pf.status
   sudo pfctl -a com.apple/900.ci-runner -s rules
   ```

   Exit 0 and twelve rules (the anchor's six lines expanded per port and CIDR)
   mean the rules are back, and `ci-watch` agrees.
2. `rules=0`: the anchor file is missing or does not load. The loader hides
   pfctl's errors; `sudo pfctl -a com.apple/900.ci-runner -f /etc/pf.anchors/ci-runner`
   shows them. Rerunning the setup script reinstalls the file.
3. The status file is missing, or its `checked` time is old: the LaunchDaemon
   is not running. `sudo launchctl print system/xyz.daveynet.ci-runner-pf`
   says whether it is loaded, and rerunning the setup script loads it again.

## Unix sockets

Neither the sandbox nor pf covers Unix sockets. macOS lets a process connect
to one only when it can write the socket file and reach its directory. Checked
on 2026-12-13: as `cirunner`, a davey-owned socket with mode 755 refused the
connection and one with mode 777 accepted it.

What `cirunner` could find in `/tmp`, `/private/var/run`, `/private/var/tmp`
and `/Users/Shared` on 2026-12-13:

| Socket | Owner, mode | Verdict |
|---|---|---|
| `/tmp/steam_chrome_overlay_uid501_*`, `/tmp/steam_chrome_shmem_uid501_*` | davey, 755 | refused: not writable by others |
| `/tmp/drivefs_ipc.501`, `/tmp/drivefs_ipc.501_shell`, `/tmp/yabai_davey.socket` | davey, 600 | refused |
| `/tmp/com.adobe.AdobeIPCBroker.ctrl-davey` | davey, 700 | refused |
| `/tmp/com.adobe.AdobeIPCBroker.ctrl-cirunner` | cirunner, 700 | its own: Adobe's agents start in every session |
| `/private/var/run/com.apple.launchd.*/org.xquartz:0` | davey's launchd directory | refused: the directory is closed to `cirunner` |
| `/private/var/run/vpncontrol.sock` | root, 600 | refused |
| `/private/var/run/` `mDNSResponder`, `syslog`, `cupsd`, `portmap.socket`, `systemkeychaincheck.socket`, `usbmuxd` | root, 666 | accepted: system services meant for every account. A job can print through cupsd and reach a connected iPhone or iPad through usbmuxd |

Homebrew's PostgreSQL 17 (installed, not running) trusted every local
connection, so its socket in `/tmp` would have let any account log in as the
superuser and run commands as davey. Its two `local` lines in
`/opt/homebrew/var/postgresql@17/pg_hba.conf` now say `peer`: davey connecting
as davey works as before, and `cirunner` could only be the role `cirunner`,
which does not exist. The `host` lines still say `trust`; the sandbox keeps
jobs off those ports, and pf keeps other `cirunner` processes off them.

After installing something that serves on a socket, look again:

```sh
cd / && sudo -n -u cirunner find /tmp/ /private/var/run /private/var/tmp /Users/Shared -type s -exec ls -ld {} + 2>/dev/null
```

A socket owned by davey and writable by others is the one to fix.

## File Sharing

File Sharing is on with guest access, and creating `cirunner` made macOS add
an SMB share for it, "CI runner’s Public Folder" (`/Users/cirunner/Public`,
guest read and write). The home is mode 700, so a guest cannot reach the
folder today. The setup script leaves the share alone; to remove it:

```sh
sudo sharing -r "CI runner’s Public Folder"
```

## A Local Network prompt

The runner reaches the forge at Cloudflare's public addresses and its cache
server on loopback, and macOS's Local Network privacy covers neither. If macOS
asks anyway, for instance after a Homebrew upgrade replaces the forgejo-runner
binary, the prompt appears in `cirunner`'s session, where nobody sees it:

1. Switch to `cirunner` with fast user switching.
2. Allow the prompt. If it has gone, turn forgejo-runner on in System Settings >
   Privacy & Security > Local Network.
3. Switch back to davey.

## Staying awake

`ci-awake`, a LaunchAgent in `cirunner`'s session, looks every 20 seconds for
a child process of forgejo-runner, which is a job step. While one exists it
holds `caffeinate -i` on that process, which stops idle sleep on battery as
well as on power. The assertion ends with the step, and nothing is held while
the runner is idle.

## Disk use

`prune-ci-caches` runs daily at 04:00 in `cirunner`'s session and waits up to
15 minutes for a gap between jobs. It then removes job directories under
`/Users/cirunner/.cache/act` that have not been touched for 2 days, resets the
actions/cache store once it passes 20 GB, clears cargo's registry and git
caches once they pass 5 GB, removes non-`stable-*` rustup toolchains once
`/Users/cirunner/.rustup/toolchains` passes 2 GB, clears stale Xcode
`DerivedData` dirs and build temp debris under `DARWIN_USER_TEMP_DIR` not
touched for 2 days, and clears `DARWIN_USER_CACHE_DIR/clang` once it passes
1 GB. The reset removes the cache blobs and `bolt.db` together,
for the reason the
[endeavour README](../../../endeavour/config/ci-runner/README.md#cache-bounding)
gives, with the runner stopped the way `ci-runner stop` stops it, so a job
that started after the prune's check finishes first, and then unloaded
(`launchctl bootout`), so launchd cannot start it again while the files go.
If the runner is still loaded after that, the prune deletes nothing. Then it
loads the runner again from its LaunchAgent plist, retrying for a few seconds
and leaving launchctl's error in the log if that fails. A runner left stopped
by `ci-runner stop` stays stopped.

When the runner stays busy for the whole wait, the prune counts a skip;
`ci-watch` warns after 3 in a row. Then start it by hand, in `cirunner`'s
session, while no job is running:

```sh
sudo launchctl kickstart "gui/$(id -u cirunner)/xyz.daveynet.prune-ci-caches"
```

It logs to `/Users/cirunner/Library/Logs/prune-ci-caches.log`.

The same daily run trims the three agents' logs in
`/Users/cirunner/Library/Logs`, whether or not a job is running. A log over
10 MB is copied to `<name>.log.1`, replacing the previous copy, and then
emptied in place; launchd keeps the file open, so renaming it would leave the
agent writing to the old name. macOS's newsyslog is not used: it runs as root,
and root must never rotate files in a directory `cirunner` can write, since a
`cirunner` process could swap a log for a link to a system file and have root
hand that file to `cirunner`.

## Files

| In this directory | Installed as |
|---|---|
| [`setup-cirunner.sh`](setup-cirunner.sh) | run in place, with sudo |
| [`ci-runner-pf`](ci-runner-pf) | `/usr/local/libexec/ci-runner-pf`, owned by root |
| [`ci-awake`](ci-awake) | `/usr/local/libexec/ci-awake`, owned by root |
| [`prune-ci-caches`](prune-ci-caches) | `/usr/local/libexec/prune-ci-caches`, owned by root |
| [`ci-watch`](../../home/.local/bin/ci-watch), [`ci-runner`](../../home/.local/bin/ci-runner) | stowed into `~/.local/bin` |

The setup script generates the rest:

| Path | |
|---|---|
| `/Users/cirunner/.config/forgejo-runner/config.yml` | capacity 1, label `macos:host`, `shutdown_timeout: 30m`, the job PATH, and the connection to the forge with the runner's uuid |
| `/Users/cirunner/.local/share/forgejo-runner/token` | the runner's token, which `config.yml` names in `token_url`; mode 600, keep it |
| `/Users/cirunner/Library/LaunchAgents/xyz.daveynet.*.plist` | the runner, ci-awake and prune-ci-caches, loaded only in `cirunner`'s GUI session |
| `/Users/cirunner/Library/Logs/*.log` | their logs, trimmed daily by `prune-ci-caches` |
| `/Library/LaunchDaemons/xyz.daveynet.ci-runner-pf.plist` | the firewall loader |
| `/etc/ci-runner.sb` | the sandbox profile the runner and its jobs run in |
| `/etc/pf.anchors/ci-runner` | the pf rules |
| `/etc/sudoers.d/ci-runner` | the sudo rule |

Job working directories are in `/Users/cirunner/.cache/act`, the actions/cache
store in `/Users/cirunner/.cache/forgejo-runner/actcache`, and the Rust
toolchains in `/Users/cirunner/.rustup`.

`setup-cirunner.sh --render DIR` writes the generated files into DIR and
installs nothing; the tests use it.

## Rebuild from scratch

1. Run `./install.sh` in `~/.dotfiles`. It stows this directory to
   `~/.config/ci-runner/` and installs the Brewfile, which has
   `forgejo-runner` and `rustup`.
2. In the forge, open Site administration > Actions > Runners
   (<https://forge.daveynet.xyz/admin/actions/runners>), choose Create new
   runner, and name it `macos-mbp-m2max`. Keep the page open: it shows the
   runner's UUID and token.
3. Run `sudo ~/.config/ci-runner/setup-cirunner.sh`. It asks for a password
   for the new `cirunner` account; keep it in the password manager. Then it
   asks for the UUID and token from step 2. The uuid goes into `config.yml`,
   the token into `/Users/cirunner/.local/share/forgejo-runner/token`.
4. Log `cirunner` in once, as in [After a reboot](#after-a-reboot). Its first
   login shows macOS's setup screens; skip them all, with no Apple Account.
   Then switch back.
5. Run the setup script again: with `cirunner` logged in, it loads the agents
   and turns off, in `cirunner`'s session, the third-party agents in
   `/Library/LaunchAgents`.
6. Run `ci-watch`.

Rerunning the setup script is safe. It keeps the account, its password and
the runner's connection, and reinstalls every file. An install made with the
deprecated `forgejo-runner register` kept the runner's uuid and token in
`/Users/cirunner/.local/share/forgejo-runner/.runner`. The script moves them
into `config.yml` and the token file, then deletes `.runner`: runner 13 will
not start while it exists beside a connection in `config.yml`. Earlier
versions installed `ci-awake` and `prune-ci-caches` in
`/Users/cirunner/.local/bin`; it deletes those copies. With `cirunner` logged
in, it also restarts the three agents, stopping the runner as `ci-runner stop`
does: a running job finishes first, for up to 30 minutes, so check `ci-watch`
first. That also enables the runner again, so one left stopped by
`ci-runner stop` starts. With `cirunner` logged out, the script loads nothing:
the agents load at its next login, except a runner left stopped by
`ci-runner stop`, which stays off until `ci-runner start` (with `cirunner`
logged in) or a setup run with `cirunner` logged in.
And it disables, for `cirunner`'s session, every agent in
`/Library/LaunchAgents`, unloading any that is loaded: rerun it after
installing an app that adds one there.

To rename the runner, edit it in the forge's site administration and leave
the option to regenerate its token off. The connection does not use the name,
so it stays, and nothing here needs a rerun. Then change the name in this
file, in `RUNNER_NAME` in `setup-cirunner.sh`, which a rebuild tells you to
type, and in the comment at the top of the smoke workflow.

To connect it again, delete the runner in the forge's site administration,
create a new one as in step 2, delete the token file with
`cd / && sudo -u cirunner rm /Users/cirunner/.local/share/forgejo-runner/token`,
and rerun the script. With no token file it asks for a UUID and token again.
