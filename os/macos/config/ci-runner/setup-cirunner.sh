#!/bin/bash
# Sets up the macOS Forgejo Actions runner that runs jobs as the `cirunner`
# account (README.md says why and how). Two modes:
#
#   sudo setup-cirunner.sh          install; idempotent, safe to re-run
#   setup-cirunner.sh --render DIR  only write the generated files into DIR,
#                                   with a placeholder runner uuid
#
# Each generated file comes from one render_* function that writes to stdout;
# install mode renders into a private temp dir and installs from there.
set -euo pipefail

RUNNER_USER=cirunner
CI_HOME=/Users/cirunner
JOB_PATH="$CI_HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
CACHE_PORT=40480
CACHE_PROXY_PORT=40481
LOGS="$CI_HOME/Library/Logs"
CI_CONFIG="$CI_HOME/.config/forgejo-runner/config.yml"
# Where runner 13 looks for the registration file the deprecated register
# command wrote. It refuses to start while one exists there and config.yml
# declares a connection, so setup moves an old one into the connection.
RUNNER_FILE="$CI_HOME/.local/share/forgejo-runner/.runner"
FORGE_URL=https://forge.daveynet.xyz/
RUNNER_NAME=macos-mbp-m2max
# The runner's token, which config.yml names through token_url.
TOKEN_FILE="$CI_HOME/.local/share/forgejo-runner/token"
UUID_PLACEHOLDER=00000000-0000-0000-0000-000000000000
FORGEJO_RUNNER=/opt/homebrew/bin/forgejo-runner
PLUTIL=/usr/bin/plutil
RUSTUP=/opt/homebrew/opt/rustup/bin/rustup
PF_LABEL=xyz.daveynet.ci-runner-pf
PF_LOADER=/usr/local/libexec/ci-runner-pf
PF_STATUS=/var/run/ci-runner-pf.status
# Root-owned, outside cirunner's home: the profile is the sandbox jobs run in,
# and the two helpers run outside it, so a job must not be able to change them.
SANDBOX_PROFILE=/etc/ci-runner.sb
CI_AWAKE=/usr/local/libexec/ci-awake
PRUNE_CI_CACHES=/usr/local/libexec/prune-ci-caches
AGENTS="xyz.daveynet.forgejo-runner xyz.daveynet.ci-awake xyz.daveynet.prune-ci-caches"
RUNNER_LABEL=xyz.daveynet.forgejo-runner
# Third-party agents here start in every user's session, cirunner's included.
SESSION_AGENTS=/Library/LaunchAgents
PF_ANCHOR=com.apple/900.ci-runner
# Draining the runner waits up to shutdown_timeout (30m) plus a minute.
DRAIN_MAX_SEC=1860
DRAIN_POLL_SEC=2
NOT_MEMBER="user is not a member of the group"
# Under $CI_HOME, parents before children. The sandbox lets jobs write inside
# Library/Caches and Library/Developer but not create them, so they are made here.
CI_DIRS=(.config .config/forgejo-runner .local .local/share .local/share/forgejo-runner
  .local/state .cache .cache/act .cache/forgejo-runner
  Library Library/Caches Library/Developer Library/LaunchAgents Library/Logs)

# render_config <uuid>: the connection takes the runner's uuid inline and its
# token from TOKEN_FILE; with no labels of its own it uses runner.labels.
render_config() {
  cat <<EOF
log:
  level: info

runner:
  file: $CI_HOME/.local/share/forgejo-runner/.runner
  capacity: 1
  env_file: ""
  envs:
    PATH: $JOB_PATH
    GIT_CONFIG_NOSYSTEM: "1"
  labels: ["macos:host"]
  shutdown_timeout: 30m

cache:
  enabled: true
  dir: $CI_HOME/.cache/forgejo-runner/actcache
  host: 127.0.0.1
  port: $CACHE_PORT
  proxy_port: $CACHE_PROXY_PORT

host:
  workdir_parent: $CI_HOME/.cache/act

server:
  connections:
    forge:
      url: $FORGE_URL
      uuid: $1
      token_url: file://$TOKEN_FILE
EOF
}

# plist_head <label> <aqua: yes|no>: opens the dict; the caller adds keys and
# closes it with plist_tail.
plist_head() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$1</string>
EOF
  if [ "$2" = yes ]; then
    cat <<EOF
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
EOF
  fi
}

plist_tail() {
  printf '</dict>\n</plist>\n'
}

# plist_logs <name>: stdout and stderr to its log, which prune-ci-caches trims.
plist_logs() {
  cat <<EOF
  <key>StandardOutPath</key>
  <string>$LOGS/$1.log</string>
  <key>StandardErrorPath</key>
  <string>$LOGS/$1.log</string>
EOF
}

# sandbox-exec applies the profile and then execs forgejo-runner, so the runner
# and every job it starts run inside the sandbox.
# Stopping the runner must not cancel its job (shutdown_timeout 30m), but launchd
# kills a process at most 60 s after its SIGTERM, whatever ExitTimeOut says. So
# every planned stop drains first: a SIGTERM through launchctl kill makes
# forgejo-runner finish the job and exit 0, and KeepAlive restarts it only after
# a failed exit, so it stays down. ExitTimeOut 60, launchd's maximum, is what a
# logout or reboot leaves a job.
render_runner_plist() {
  plist_head xyz.daveynet.forgejo-runner yes
  cat <<EOF
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/sandbox-exec</string>
    <string>-f</string>
    <string>$SANDBOX_PROFILE</string>
    <string>/opt/homebrew/bin/forgejo-runner</string>
    <string>daemon</string>
    <string>--config</string>
    <string>$CI_HOME/.config/forgejo-runner/config.yml</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$JOB_PATH</string>
  </dict>
  <key>WorkingDirectory</key>
  <string>$CI_HOME</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>Nice</key>
  <integer>10</integer>
  <key>ExitTimeOut</key>
  <integer>60</integer>
EOF
  plist_logs forgejo-runner
  plist_tail
}

render_awake_plist() {
  plist_head xyz.daveynet.ci-awake yes
  cat <<EOF
  <key>ProgramArguments</key>
  <array>
    <string>$CI_AWAKE</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
EOF
  plist_logs ci-awake
  plist_tail
}

render_prune_plist() {
  plist_head xyz.daveynet.prune-ci-caches yes
  cat <<EOF
  <key>ProgramArguments</key>
  <array>
    <string>$PRUNE_CI_CACHES</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key>
    <integer>4</integer>
    <key>Minute</key>
    <integer>0</integer>
  </dict>
EOF
  plist_logs prune-ci-caches
  plist_tail
}

render_pf_plist() {
  plist_head xyz.daveynet.ci-runner-pf no
  cat <<EOF
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/libexec/ci-runner-pf</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>300</integer>
EOF
  plist_tail
}

# The sandbox profile: the boundary between jobs and the rest of the Mac
# (README.md, "The sandbox and pf"). To let a job reach another local port, add
# (allow network-outbound (remote ip4 "localhost:PORT")) after the localhost deny.
render_sandbox_profile() {
  # CI_HOME inside a regex: every regex metacharacter escaped.
  local home_re
  home_re=$(printf '%s' "$CI_HOME" | sed 's/[].[\\^$*+?(){}|]/\\&/g')
  cat <<EOF
; The CI runner's sandbox, written by setup-cirunner.sh. forgejo-runner and
; every job it starts run inside it. A later matching rule overrides an earlier
; one, so each allow follows the deny it narrows.
; Every profile starts by naming the language version; 1 is the only one.
(version 1)
; Everything not denied below stays allowed: jobs build, test and use the network.
(allow default)
; No IPv4 connections to the Mac's own addresses, where davey's apps listen
; (localhost covers 127.0.0.1 and the LAN address), and no IPv6 at all: the
; IPv6 localhost match misses ::ffff:0.0.0.0, which reaches 127.0.0.1. Mixing
; ip with ip6 stops ip matching IPv4, so every rule says ip4 or ip6.
(deny network-outbound (remote ip4 "localhost:*") (remote ip6 "*:*"))
; Except the runner's cache server and proxy, which actions/cache goes through.
(allow network-outbound (remote ip4 "localhost:$CACHE_PORT") (remote ip4 "localhost:$CACHE_PROXY_PORT"))
; No writes under ~/Library: LaunchAgents, login items and plug-ins there run
; later, outside the sandbox.
(deny file-write* (subpath "$CI_HOME/Library"))
; Except the folders builds and tools write to: caches and Xcode's. Not Logs:
; launchd and prune-ci-caches write there from outside the sandbox.
(allow file-write* (subpath "$CI_HOME/Library/Caches") (subpath "$CI_HOME/Library/Developer"))
; But not those two folders themselves: one renamed away, with a link left in
; its place, would steer the session's own writes outside the sandbox.
(deny file-write* (literal "$CI_HOME/Library/Caches") (literal "$CI_HOME/Library/Developer"))
; Nor a link directly in either: a service's own folder there, swapped for a
; link, would steer that service's writes elsewhere. Links further down stay,
; since caches such as Homebrew's keep them.
(deny file-write-create (require-all (vnode-type SYMLINK) (regex #"^$home_re/Library/(Caches|Developer)/[^/]+\$")))
; No writes to the runner's config, token or default env file, nor renames of
; their parent directories: a job must not persist config or env changes.
(deny file-write* (subpath "$CI_HOME/.config/forgejo-runner") (subpath "$CI_HOME/.local/share/forgejo-runner") (literal "$CI_HOME/.config") (literal "$CI_HOME/.local") (literal "$CI_HOME/.local/share") (literal "$CI_HOME/.env"))
; No cron or at jobs: cron and atrun would run them outside the sandbox.
(deny file-write* (subpath "/private/var/at"))
; No Apple Events: they can make another app start a process outside the sandbox.
(deny appleevent-send)
; No LaunchServices launches (open): the app launched runs outside the sandbox.
(deny lsopen)
; No mounts: a disk image mounted over ~/Library/LaunchAgents would put the
; job's agents where launchd loads them. Images still attach under /Volumes.
(deny file-mount)
; No home-folder package installs (installd.user writes the payload and runs
; the package's scripts outside the sandbox), no iOS simulator
; (CoreSimulatorService starts the simulator's processes outside it) and no
; CoreDeviceService (which can start CoreSimulatorService outside it).
(deny mach-lookup (global-name "com.apple.installd.user") (global-name "com.apple.CoreSimulator.CoreSimulatorService") (global-name "com.apple.CoreDevice.CoreDeviceService"))
EOF
}

render_pf_rules() {
  cat <<EOF
# Loaded into anchor com.apple/900.ci-runner by ci-runner-pf.
# The runner's sandbox ($SANDBOX_PROFILE) keeps jobs off loopback. These rules
# are the backstop for cirunner processes outside the sandbox: they may not
# OPEN a loopback connection except to the cache ports. Only connection
# attempts (SYN) and UDP are blocked: blocking every packet would also drop the
# replies of cirunner's own servers, such as the cache proxy. pf finds a
# packet's user by looking up its socket, and for some retransmitted SYNs that
# lookup fails; the user unknown rule blocks those SYNs, whoever sent them.
# The last two rules keep the cache ports, which runner 13 binds on every
# interface, off the network, and block cirunner from reaching LAN, Tailscale
# and link-local peers over IPv4 (the forge resolves to public Cloudflare IPs).
pass out quick on lo0 proto tcp from any to any port { $CACHE_PORT $CACHE_PROXY_PORT } user cirunner
block return out quick on lo0 proto tcp from any to any flags S/SA user cirunner
block return out quick on lo0 proto tcp from any to any flags S/SA user unknown
block return out quick on lo0 proto udp from any to any user cirunner
block return in quick on ! lo0 proto tcp from any to any port { $CACHE_PORT $CACHE_PROXY_PORT }
block return out quick on ! lo0 inet from any to { 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 } user cirunner
EOF
}

render_sudoers() {
  echo "davey ALL=(cirunner) NOPASSWD: ALL"
}

render_all() { # render_all <dir> [uuid]
  mkdir -p "$1"
  render_config "${2:-$UUID_PLACEHOLDER}" > "$1/config.yml"
  render_runner_plist    > "$1/xyz.daveynet.forgejo-runner.plist"
  render_awake_plist     > "$1/xyz.daveynet.ci-awake.plist"
  render_prune_plist     > "$1/xyz.daveynet.prune-ci-caches.plist"
  render_pf_plist        > "$1/xyz.daveynet.ci-runner-pf.plist"
  render_pf_rules        > "$1/ci-runner.pf"
  render_sandbox_profile > "$1/ci-runner.sb"
  render_sudoers         > "$1/sudoers-ci-runner"
}

# --- install ------------------------------------------------------------------

say() { printf '\n=== %s ===\n' "$*"; }
stop() { echo "  STOP: $*" >&2; exit 1; }

# as_cirunner <cmd...>: run as cirunner, from its home (it cannot enter davey's,
# where this script is usually started) and with a clean environment, so none of
# davey's RUSTUP_HOME or CARGO_HOME comes along.
as_cirunner() {
  (cd "$CI_HOME" && sudo -u "$RUNNER_USER" /usr/bin/env -i HOME="$CI_HOME" \
    USER="$RUNNER_USER" LOGNAME="$RUNNER_USER" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@")
}

# put <mode> <path> < content: write a file in cirunner's home AS cirunner. Jobs
# run as cirunner and can leave symlinks there; root writing through one could
# land anywhere, cirunner only where it could write anyway. As in the helpers,
# the content goes to a mktemp file beside the target, renamed over it: a link a
# job left at the target, or at any fixed temp name, is replaced, never written
# through. -h (BSD mv) or -T (GNU mv) renames over a link to a directory rather
# than moving the file into it.
put() {
  as_cirunner /bin/sh -c 'umask 077
    if mv --version > /dev/null 2>&1; then over=-T; else over=-h; fi
    t=$(mktemp "$2.XXXXXX") || exit 1
    if cat > "$t" && chmod "$1" "$t" && mv -f "$over" "$t" "$2"; then exit 0; fi
    rm -f "$t"
    exit 1' sh "$1" "$2"
}

# in_group <group>: true unless dsmemberutil clearly says cirunner is not a member.
in_group() {
  [ "$(dsmemberutil checkmembership -U "$RUNNER_USER" -G "$1")" != "$NOT_MEMBER" ]
}

reads_davey() { as_cirunner ls /Users/davey > /dev/null 2>&1; }

# service_pid <service>: the pid launchd shows for a running service, else nothing.
service_pid() {
  { launchctl print "$1" 2> /dev/null || true; } | awk '$1 == "pid" && $2 == "=" { print $3; exit }'
}

# drain <service>: stop the runner without cancelling its job. SIGTERM makes
# forgejo-runner finish a running job (up to shutdown_timeout) and exit 0,
# after which KeepAlive leaves it down. Waits, with progress, until launchd
# shows no pid for it. Returns 0 once it is gone; 2 when launchd started a new
# one meanwhile (a runner loaded from an older plist, KeepAlive true, or one
# that exited with an error); 1 when it is still running after DRAIN_MAX_SEC.
drain() {
  local pid now waited=0 next=30
  pid=$(service_pid "$1")
  [ -n "$pid" ] || return 0
  echo "  draining the runner (pid $pid): a running job finishes first, for up to $((DRAIN_MAX_SEC / 60)) minutes"
  launchctl kill TERM "$1" || true
  while :; do
    now=$(service_pid "$1")
    if [ -z "$now" ]; then
      echo "  the runner exited after ${waited}s"
      return 0
    fi
    if [ "$now" != "$pid" ]; then
      echo "  launchd started the runner again (pid $now)"
      return 2
    fi
    if [ "$waited" -ge "$DRAIN_MAX_SEC" ]; then
      echo "  the runner is still running after ${waited}s"
      return 1
    fi
    sleep "$DRAIN_POLL_SEC"
    waited=$((waited + DRAIN_POLL_SEC))
    if [ "$waited" -ge "$next" ]; then
      echo "  still waiting for the runner's job: ${waited}s"
      next=$((next + 30))
    fi
  done
}

# reload <domain> <label> <plist>: enable a launchd job (ci-runner stop disables
# the runner's), unload it if loaded, and load it from its plist. The runner is
# drained first, so a running job is not cut off.
reload() {
  local rc=0
  launchctl enable "$1/$2"
  if launchctl print "$1/$2" > /dev/null 2>&1; then
    if [ "$2" = "$RUNNER_LABEL" ]; then
      drain "$1/$2" || rc=$?
      [ "$rc" -ne 1 ] || echo "  unloading it anyway: launchd kills it, and its job, within 60 s"
    fi
    echo "  unloading $2"
    launchctl bootout --wait "$1/$2" || true
  fi
  # Even after bootout, launchd can take a moment to let the label go.
  for _ in 1 2 3 4 5; do
    launchctl bootstrap "$1" "$3" 2> /dev/null && { echo "  loaded $2"; return 0; }
    sleep 1
  done
  launchctl bootstrap "$1" "$3" || stop "cannot load $2 into $1"
  echo "  loaded $2"
}

# disable_session_agents <domain>: disable, in cirunner's session, every agent in
# SESSION_AGENTS, and unload any that is loaded. They run outside the runner's
# sandbox and a CI account needs none; XQuartz's startx, for one, runs
# ~/.xinitrc, which a job can write. A plist with no Label never loads.
disable_session_agents() {
  local f label off
  off=$(launchctl print-disabled "$1" 2> /dev/null || true)
  for f in "$SESSION_AGENTS"/*.plist; do
    [ -f "$f" ] || continue
    if ! label=$(plutil -extract Label raw -o - "$f" 2> /dev/null) || [ -z "$label" ]; then
      echo "  no Label, never loads: $f"
      continue
    fi
    if grep -qF -e "\"$label\" => disabled" -e "\"$label\" => true" <<< "$off"; then
      echo "  already disabled: $label"
    elif launchctl disable "$1/$label"; then
      echo "  disabled $label ($f)"
    else
      stop "cannot disable $label in $1; left on, it would run outside the sandbox"
    fi
    if launchctl print "$1/$label" > /dev/null 2>&1; then
      if launchctl bootout "$1/$label"; then
        echo "  unloaded $label"
      elif launchctl print "$1/$label" > /dev/null 2>&1; then
        stop "cannot unload $label from $1; still loaded, it runs outside the sandbox"
      else
        echo "  $label is no longer loaded"
      fi
    fi
  done
}

# install_files <rendered dir> <script dir>: the root-owned files. Each rendered
# one is checked before any is installed, so a broken render leaves the
# installed files, and the rules loaded from them, as they were.
install_files() {
  local out
  visudo -cf "$1/sudoers-ci-runner" > /dev/null || stop "the rendered sudoers rule fails visudo -c"
  out=$(pfctl -a "$PF_ANCHOR" -nf "$1/ci-runner.pf" 2>&1) \
    || { printf '%s\n' "$out" >&2; stop "the rendered pf anchor fails pfctl -n"; }
  # The runner's LaunchAgent starts it under this profile; one that does not
  # load would leave the runner unable to start.
  sandbox-exec -f "$1/ci-runner.sb" /usr/bin/true \
    || stop "sandbox-exec cannot load the rendered sandbox profile"
  install -o root -g wheel -m 440 "$1/sudoers-ci-runner" /etc/sudoers.d/ci-runner
  install -o root -g wheel -m 644 "$1/ci-runner.pf" /etc/pf.anchors/ci-runner
  install -o root -g wheel -m 644 "$1/ci-runner.sb" "$SANDBOX_PROFILE"
  install -o root -g wheel -m 644 "$1/$PF_LABEL.plist" "/Library/LaunchDaemons/$PF_LABEL.plist"
  install -d -o root -g wheel -m 755 /usr/local/libexec
  install -o root -g wheel -m 755 "$2/ci-runner-pf" "$PF_LOADER"
  install -o root -g wheel -m 755 "$2/ci-awake" "$CI_AWAKE"
  install -o root -g wheel -m 755 "$2/prune-ci-caches" "$PRUNE_CI_CACHES"
  echo "  /etc/sudoers.d/ci-runner, /etc/pf.anchors/ci-runner, $SANDBOX_PROFILE,"
  echo "  /Library/LaunchDaemons/$PF_LABEL.plist, $PF_LOADER, $CI_AWAKE, $PRUNE_CI_CACHES"
}

# valid_uuid <s>, valid_token <s>: what the runner accepts. Spelled-out
# character lists, not ranges, so the locale cannot widen them. A uuid that
# passes cannot change the YAML it is written into.
valid_uuid() {
  local h='[0123456789abcdefABCDEF]'
  [[ $1 =~ ^$h{8}-$h{4}-$h{4}-$h{4}-$h{12}$ ]]
}
valid_token() {
  [[ $1 =~ ^[0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ]+$ ]]
}

# read_ci <file>: print a file in cirunner's home, read as cirunner. Only a
# regular file, and at most 64 KiB of it: a job can leave a FIFO there, which a
# plain read would wait on forever, or a link to something endless.
read_ci() {
  as_cirunner /bin/sh -c '[ -f "$1" ] && exec head -c 65536 "$1"' sh "$1"
}

# connect: settle the runner's connection to the forge before config.yml is
# rendered. Sets RUNNER_UUID and leaves the token in TOKEN_FILE, taking both
# from an old .runner, else from config.yml and TOKEN_FILE, else from davey.
# Files in cirunner's home are read as cirunner: a job can leave a link there.
# Neither value is printed: the uuid is half of the runner's credentials. The
# token moves only through pipes and builtins, never a command line.
connect() {
  local uuid token cfg saved json
  if [ -e "$RUNNER_FILE" ] || [ -L "$RUNNER_FILE" ]; then
    json=$(read_ci "$RUNNER_FILE") || json=""
    uuid=$(printf '%s' "$json" | as_cirunner "$PLUTIL" -extract uuid raw -o - - 2> /dev/null) || uuid=""
    token=$(printf '%s' "$json" | as_cirunner "$PLUTIL" -extract token raw -o - - 2> /dev/null) || token=""
    if ! valid_uuid "$uuid" || ! valid_token "$token"; then
      stop "$RUNNER_FILE is no regular file holding a valid uuid and token; it is kept and nothing was written"
    fi
    echo "  moving the registration in $RUNNER_FILE into config.yml (uuid) and $TOKEN_FILE (token)"
  else
    token=$(read_ci "$TOKEN_FILE") || token=""
    cfg=$(read_ci "$CI_CONFIG") || cfg=""
    uuid=$(awk '$1 == "uuid:" { print $2; exit }' <<< "$cfg")
    if valid_uuid "$uuid" && valid_token "$token"; then
      RUNNER_UUID=$uuid
      echo "  connected: config.yml holds the runner's uuid and $TOKEN_FILE its token"
      return 0
    fi
    echo "  No connection yet: config.yml needs the runner's uuid and $TOKEN_FILE its token."
    echo "  In the forge, open ${FORGE_URL}admin/actions/runners, choose Create new runner,"
    echo "  name it $RUNNER_NAME, and paste the UUID and token it shows."
    # Neither answer is shown: a token pasted at the wrong prompt stays off screen.
    printf '  UUID (not shown): '
    read -rs uuid || { echo; stop "no UUID given; nothing was written"; }
    echo
    valid_uuid "$uuid" || stop "that is not a UUID (8-4-4-4-12 hex digits); nothing was written"
    printf '  Token (not shown): '
    read -rs token || { echo; stop "no token given; nothing was written"; }
    echo
    valid_token "$token" || stop "a runner token has only letters and digits; nothing was written"
  fi
  printf '%s\n' "$token" | put 600 "$TOKEN_FILE" || stop "cannot write $TOKEN_FILE"
  saved=$(read_ci "$TOKEN_FILE") || saved=""
  [ "$saved" = "$token" ] || stop "$TOKEN_FILE does not hold the token just written"
  RUNNER_UUID=$uuid
  echo "  token saved in $TOKEN_FILE, mode 600"
}

# retire_runner_file: once the installed config.yml holds the connection,
# delete the old .runner, beside which the runner will not start. A link a job
# left there is removed, not followed.
retire_runner_file() {
  local cfg
  [ -e "$RUNNER_FILE" ] || [ -L "$RUNNER_FILE" ] || return 0
  cfg=$(read_ci "$CI_CONFIG") || cfg=""
  grep -qxF "      uuid: $RUNNER_UUID" <<< "$cfg" \
    || stop "the installed config.yml lacks the runner's uuid; $RUNNER_FILE kept"
  as_cirunner rm -f "$RUNNER_FILE"
  echo "  deleted $RUNNER_FILE: config.yml and $TOKEN_FILE replace it"
}

do_install() {
  [ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
  # sudo keeps davey's PATH; as root, run only the system's own tools.
  export PATH=/usr/bin:/bin:/usr/sbin:/sbin
  local here s g gid used created=0 staff toolchains label ci_uid
  here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
  [ -x "$FORGEJO_RUNNER" ] || stop "no $FORGEJO_RUNNER: brew install forgejo-runner"
  [ -x "$RUSTUP" ] || stop "no $RUSTUP: brew install rustup"
  for s in ci-runner-pf ci-awake prune-ci-caches; do
    [ -f "$here/$s" ] || stop "no $here/$s"
  done
  cd /

  # ------------------------------------------------------------ 1. account ----
  say "1. account"
  gid=$(dscl . -read "/Groups/$RUNNER_USER" PrimaryGroupID 2> /dev/null | awk '{ print $2 }') || gid=""
  if [ -n "$gid" ]; then
    echo "  group $RUNNER_USER exists (gid $gid)"
  else
    used=$(dscl . -list /Groups PrimaryGroupID | awk '{ print $2 }')
    gid=600
    while grep -qx "$gid" <<< "$used"; do gid=$((gid + 1)); done
    dscl . -create "/Groups/$RUNNER_USER"
    dscl . -create "/Groups/$RUNNER_USER" PrimaryGroupID "$gid"
    dscl . -create "/Groups/$RUNNER_USER" RealName "CI runner"
    dscl . -create "/Groups/$RUNNER_USER" Password '*'
    echo "  created group $RUNNER_USER (gid $gid)"
  fi
  case "$gid" in "" | *[!0-9]*) stop "group $RUNNER_USER has no numeric gid: '$gid'" ;; esac

  if dscl . -read "/Users/$RUNNER_USER" UniqueID > /dev/null 2>&1; then
    echo "  user $RUNNER_USER exists"
  else
    # sysadminctl would adopt a home left by a deleted account, and the chown -R
    # below would then walk whatever that account's jobs left in it.
    if [ -e "$CI_HOME" ] || [ -L "$CI_HOME" ]; then
      stop "$CI_HOME exists but no $RUNNER_USER account does; move it aside (do not delete it), then re-run"
    fi
    echo "  creating user $RUNNER_USER; choose its password and keep it in the password manager"
    # No -adminUser: the account gets no secure token, so it cannot unlock FileVault.
    sysadminctl -addUser "$RUNNER_USER" -fullName "CI runner" -password -
    # sysadminctl can exit 0 having created nothing.
    dscl . -read "/Users/$RUNNER_USER" UniqueID > /dev/null 2>&1 || stop "sysadminctl did not create $RUNNER_USER"
    created=1
    echo "  created user $RUNNER_USER"
  fi
  [ "$(dscl . -read "/Users/$RUNNER_USER" NFSHomeDirectory | awk '{ print $2 }')" = "$CI_HOME" ] \
    || stop "$RUNNER_USER's home is not $CI_HOME"
  dscl . -create "/Users/$RUNNER_USER" PrimaryGroupID "$gid"
  dsmemberutil flushcache
  [ -d "$CI_HOME" ] || createhomedir -c -u "$RUNNER_USER" > /dev/null
  if [ ! -d "$CI_HOME" ] || [ -L "$CI_HOME" ]; then stop "no home directory at $CI_HOME"; fi
  # Recursive only for a new account with a new home. Once jobs have run, root
  # must not walk a tree they could have filled with hard links to system files.
  if [ "$created" -eq 1 ]; then
    chown -R "$RUNNER_USER:$RUNNER_USER" "$CI_HOME"
  else
    chown "$RUNNER_USER:$RUNNER_USER" "$CI_HOME"
  fi
  chmod 700 "$CI_HOME"
  echo "  primary group $RUNNER_USER, home $CI_HOME mode 700"

  for g in admin com.apple.access_ssh; do
    if ! dscl . -read "/Groups/$g" > /dev/null 2>&1; then
      echo "  no $g group"
      continue
    fi
    if in_group "$g"; then
      dseditgroup -o edit -d "$RUNNER_USER" -t user "$g" || true
      dsmemberutil flushcache
      ! in_group "$g" || stop "$RUNNER_USER is still in $g (through a nested group?)"
    fi
    echo "  not in $g"
  done
  sysadminctl -secureTokenStatus "$RUNNER_USER" 2>&1 | sed 's/^.*\] /  /' || true

  # ------------------------------------------------- 2. davey's home is shut ----
  say "2. $RUNNER_USER cannot read /Users/davey"
  # Positive control: if commands as cirunner fail outright, "cannot list" means nothing.
  as_cirunner ls "$CI_HOME" > /dev/null 2>&1 || stop "cannot run commands as $RUNNER_USER (ls $CI_HOME failed)"
  staff=$(dsmemberutil checkmembership -U "$RUNNER_USER" -G staff)
  echo "  staff: $staff"
  if [ "$staff" != "$NOT_MEMBER" ] || reads_davey; then
    chmod 700 /Users/davey
    echo "  chmod 700 /Users/davey"
    ! reads_davey || stop "$RUNNER_USER can still list /Users/davey"
  fi
  echo "  $RUNNER_USER cannot list /Users/davey"

  # -------------------------------------------------------- 3. directories ----
  say "3. directories"
  as_cirunner mkdir -p "${CI_DIRS[@]}"
  as_cirunner chmod 700 "${CI_DIRS[@]}"
  echo "  ${#CI_DIRS[@]} directories under $CI_HOME, mode 700"

  # --------------------------------------------------------------- 4. rust ----
  say "4. Rust (Homebrew's rustup, toolchains in $CI_HOME/.rustup)"
  # rustup default names stable even with nothing installed, so ask what is.
  toolchains=$(as_cirunner "$RUSTUP" toolchain list)
  case "$toolchains" in
    "" | "no installed toolchains"*)
      as_cirunner "$RUSTUP" set profile minimal
      as_cirunner "$RUSTUP" default stable
      ;;
    *) printf '%s\n' "$toolchains" | sed 's/^/  installed: /' ;;
  esac

  # --------------------------------------------------------- 5. connection ----
  say "5. connection to Forgejo"
  connect

  # -------------------------------------------------------------- 6. files ----
  say "6. files"
  WORK=$(mktemp -d)
  trap 'rm -rf "${WORK:?}"' EXIT
  render_all "$WORK" "$RUNNER_UUID"
  install_files "$WORK" "$here"
  put 600 "$CI_CONFIG" < "$WORK/config.yml"
  retire_runner_file
  for label in $AGENTS; do
    put 644 "$CI_HOME/Library/LaunchAgents/$label.plist" < "$WORK/$label.plist"
  done
  echo "  config.yml and three LaunchAgents under $CI_HOME"
  # Earlier installs put the helpers in cirunner's home, where a job could
  # change them.
  as_cirunner rm -f "$CI_HOME/.local/bin/ci-awake" "$CI_HOME/.local/bin/prune-ci-caches"

  # ----------------------------------------------------------- 7. firewall ----
  say "7. firewall"
  reload system "$PF_LABEL" "/Library/LaunchDaemons/$PF_LABEL.plist"
  "$PF_LOADER" || stop "$PF_LOADER failed: $(cat "$PF_STATUS" 2> /dev/null)"
  echo "  anchor com.apple/900.ci-runner: $(cat "$PF_STATUS")"

  # ------------------------------------------------------------- 8. agents ----
  say "8. LaunchAgents"
  ci_uid=$(id -u "$RUNNER_USER")
  if launchctl print "gui/$ci_uid" > /dev/null 2>&1; then
    for label in $AGENTS; do
      reload "gui/$ci_uid" "$label" "$CI_HOME/Library/LaunchAgents/$label.plist"
    done
  else
    echo "  $RUNNER_USER is not logged in; its agents load when it logs in."
    echo "  Log it in once with fast user switching (menu bar: your name > CI runner),"
    echo "  then switch back to davey."
  fi

  # --------------------------------------------------- 9. other LaunchAgents ----
  say "9. agents from $SESSION_AGENTS, off in $RUNNER_USER's session"
  if launchctl print "gui/$ci_uid" > /dev/null 2>&1; then
    disable_session_agents "gui/$ci_uid"
  else
    echo "  $RUNNER_USER is not logged in: once it is, re-run this script to turn them off."
  fi

  say "done"
  echo "  ci-watch shows the session, runner, firewall, sandbox and caches."
}

main() {
  case "${1:-}" in
    --render)
      [ -n "${2:-}" ] || { echo "usage: $0 --render DIR" >&2; exit 2; }
      render_all "$2"
      ;;
    "")
      do_install
      ;;
    *)
      echo "usage: sudo $0          install" >&2
      echo "       $0 --render DIR  write the generated files into DIR (placeholder uuid)" >&2
      exit 2
      ;;
  esac
}

# Sourced, as the tests do, it only defines the functions above.
[ "${BASH_SOURCE[0]}" != "$0" ] || main "$@"
