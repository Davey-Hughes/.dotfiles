#!/bin/bash
# The macOS CI runner kit (os/macos/config/ci-runner/), exercised in scratch
# directories. Nothing here touches the real /Users/cirunner, /etc or launchd.
#
# The smoke-workflow section needs PyYAML, which no python3 on macOS ships, and
# its sandbox checks need macOS, so the smoke steps run under the rendered
# profile only when both are there. On the Mac:
#   /usr/bin/python3 -m venv "$TMPDIR/yaml" && "$TMPDIR/yaml/bin/pip" install pyyaml
#   PATH="$TMPDIR/yaml/bin:$PATH" tests/test-ci-runner-macos.sh
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
cd_repo_root

CR="$PWD/os/macos/config/ci-runner"
SETUP="$CR/setup-cirunner.sh"

T=$(mktemp -d)
export T  # the stubs below read their answers from files in $T
AWAKE_PID="$T/state/awake.pid"
trap 'kill "$(cat "$AWAKE_PID" 2> /dev/null)" 2> /dev/null; rm -rf "${T:?}"' EXIT

mkstub() { # mkstub <name> <body>; every call is appended to $T/calls
  mkdir -p "$T/bin"
  printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n%s\n' "$1" "$T" "$2" > "$T/bin/$1"
  chmod +x "$T/bin/$1"
}
export PATH="$T/bin:$PATH"

# wstub <name> < body: mkstub with the body read from stdin, free of quoting.
wstub() {
  mkdir -p "$T/bin"
  { printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$1" "$T"; cat; } > "$T/bin/$1"
  /bin/chmod +x "$T/bin/$1"
}

# lcstub: a launchctl stub that answers from files in $T/lc. print <target>
# fails unless $T/lc/loaded exists and is empty or lists the target; it shows
# "pid = <n>" from the next line of $T/lc/pids (the last line repeats, an empty
# one means not running). print-disabled shows $T/lc/disabled. disable fails
# while $T/lc/disable_fail exists. bootout unloads its target when
# $T/lc/bootout_unloads exists, and fails when $T/lc/bootout_fail does (after
# unloading it when that file says "gone"). kickstart fails while
# $T/lc/kick_fail, and bootstrap while $T/lc/boot_fail, counts down from a
# number above 0 (a failed kickstart unloads its target when $T/lc/kick_unloads
# exists); bootstrap also exits with $T/lc/bootstrap_rc, and loads the
# job when it succeeds. kill, bootout, bootstrap and kickstart also log whether
# $LC_WATCH exists.
lcstub() {
  mkdir -p "$T/lc"
  wstub launchctl << 'EOF'
L="$T/lc"
watch() { [ -z "${LC_WATCH:-}" ] || { if [ -e "$LC_WATCH" ]; then echo "  watch present"; else echo "  watch absent"; fi; } >> "$T/calls"; }
# unload <target>: print fails for it from now on.
unload() {
  if [ -s "$L/loaded" ]; then
    grep -vxF "$1" "$L/loaded" > "$L/loaded.n"
    [ -s "$L/loaded.n" ] || echo none > "$L/loaded.n"
    mv "$L/loaded.n" "$L/loaded"
  else
    rm -f "$L/loaded"
  fi
}
# countdown <file>: true, and one less, while the file holds a number above 0.
countdown() {
  local n
  n=$(cat "$1" 2> /dev/null || echo 0)
  [ "${n:-0}" -gt 0 ] || return 1
  echo $((n - 1)) > "$1"
}
case "$1" in
  print)
    [ -e "$L/loaded" ] || { echo "Could not find service \"$2\"" >&2; exit 113; }
    if [ -s "$L/loaded" ] && ! grep -qxF "$2" "$L/loaded"; then exit 113; fi
    p=$(head -1 "$L/pids" 2> /dev/null)
    if [ "$(wc -l < "$L/pids" 2> /dev/null || echo 0)" -gt 1 ]; then
      tail -n +2 "$L/pids" > "$L/pids.n"; mv "$L/pids.n" "$L/pids"
    fi
    printf '%s = {\n' "$2"
    if [ -n "$p" ]; then printf '\tstate = running\n\tpid = %s\n' "$p"; else printf '\tstate = not running\n'; fi
    echo "}"
    ;;
  print-disabled) cat "$L/disabled" 2> /dev/null ;;
  disable)
    if [ -e "$L/disable_fail" ]; then echo "Could not disable $2: 1: Operation not permitted" >&2; exit 1; fi
    ;;
  kill) watch ;;
  bootout)
    watch
    t=$2; [ "$t" != --wait ] || t=$3
    if [ -e "$L/bootout_fail" ]; then
      [ "$(cat "$L/bootout_fail")" != gone ] || unload "$t"
      echo "Boot-out failed: 5: Input/output error" >&2
      exit 5
    fi
    [ ! -e "$L/bootout_unloads" ] || unload "$t"
    ;;
  kickstart)
    watch
    if countdown "$L/kick_fail"; then
      [ ! -e "$L/kick_unloads" ] || unload "$2"
      echo "Could not kickstart service \"$2\": 1: Operation not permitted" >&2
      exit 1
    fi
    ;;
  bootstrap)
    watch
    rc=$(cat "$L/bootstrap_rc" 2> /dev/null || echo 0)
    if countdown "$L/boot_fail"; then rc=5; fi
    if [ "$rc" -ne 0 ]; then echo "Bootstrap failed: $rc: Input/output error" >&2; exit "$rc"; fi
    [ -e "$L/loaded" ] || : > "$L/loaded"
    ;;
esac
exit 0
EOF
  rm -rf "${T:?}/lc"; mkdir -p "$T/lc"
}

# finishes <secs> <command...>: true when the command, run in the background,
# ends within secs; otherwise it is killed.
finishes() {
  local secs="$1" pid n=0
  shift
  "$@" > "$T/finishes.out" 2>&1 &
  pid=$!
  while [ "$n" -lt $((secs * 10)) ]; do
    if ! kill -0 "$pid" 2> /dev/null; then wait "$pid" 2> /dev/null; return 0; fi
    sleep 0.1; n=$((n + 1))
  done
  kill "$pid" 2> /dev/null; wait "$pid" 2> /dev/null
  return 1
}
# unblock <fifo>: open a FIFO for writing a moment, so a reader blocked on it
# (code that should not have opened it) gets end of file and exits.
unblock() { if [ -p "$1" ]; then (exec 3<> "$1"; sleep 0.5); fi; }

# check <label> <command...>: ok when the command succeeds.
check() {
  local label="$1"; shift
  if "$@" > /dev/null 2>&1; then ok "$label"; else fail "$label"; fi
}

# Checks that run something under sandbox-exec need macOS, outside any other
# sandbox (a sandboxed process cannot start one); elsewhere they skip, saying why.
NO_SANDBOX=""
if ! command -v sandbox-exec > /dev/null 2>&1; then
  NO_SANDBOX="no sandbox-exec (not macOS)"
elif ! sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2> /dev/null; then
  NO_SANDBOX="sandbox-exec cannot start a sandbox here (inside one already?)"
fi
# The real path of $T, as the sandbox matches paths (/var is a link on macOS).
TR=$(cd "$T" && pwd -P)

# --- rendered files -----------------------------------------------------------
section "rendered files"
R="$T/r"
if [ ! -x "$SETUP" ]; then
  fail "not executable: $SETUP"
else
  "$SETUP" --render "$R" > "$T/render.out" 2>&1; rc=$?
  [ "$rc" -eq 0 ] && ok "--render exits 0" || { fail "--render exits 0 -- got $rc"; note "$(head -5 "$T/render.out")"; }

  want="ci-runner.pf ci-runner.sb config.yml sudoers-ci-runner xyz.daveynet.ci-awake.plist xyz.daveynet.ci-runner-pf.plist xyz.daveynet.forgejo-runner.plist xyz.daveynet.prune-ci-caches.plist "
  [ "$(ls "$R" 2>/dev/null | sort | tr '\n' ' ')" = "$want" ] \
    && ok "writes exactly the eight files" || fail "writes exactly the eight files"

  c="$R/config.yml"
  check "capacity 1"          grep -qx '  capacity: 1' "$c"
  check "env_file disabled"   grep -qx '  env_file: ""' "$c"
  check "label macos:host"    grep -qx '  labels: \["macos:host"\]' "$c"
  check "shutdown_timeout"    grep -qx '  shutdown_timeout: 30m' "$c"
  check "legacy .runner path"  grep -qx '  file: /Users/cirunner/.local/share/forgejo-runner/.runner' "$c"
  check "job dirs"            grep -qx '  workdir_parent: /Users/cirunner/.cache/act' "$c"
  check "cache store"         grep -qx '  dir: /Users/cirunner/.cache/forgejo-runner/actcache' "$c"
  check "cache host"          grep -qx '  host: 127.0.0.1' "$c"
  check "GIT_CONFIG_NOSYSTEM" grep -qx '    GIT_CONFIG_NOSYSTEM: "1"' "$c"
  check "job PATH"            grep -qx '    PATH: /Users/cirunner/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin' "$c"
  # the connection to the forge: the uuid inline (--render writes a placeholder),
  # the token only in a file
  check "server connections"  grep -qx '  connections:' "$c"
  check "connection forge"    grep -qx '    forge:' "$c"
  check "connection url"      grep -qx '      url: https://forge.daveynet.xyz/' "$c"
  check "placeholder uuid"    grep -qx '      uuid: 00000000-0000-0000-0000-000000000000' "$c"
  check "token from a file"   grep -qx '      token_url: file:///Users/cirunner/.local/share/forgejo-runner/token' "$c"
  [ -s "$c" ] && ! grep -Eq '^ *token:' "$c" && ok "no token in config.yml" || fail "no token in config.yml"

  # the pf anchor lets through exactly the ports config.yml names, before it blocks
  ports=$(sed -nE 's/^  (port|proxy_port): ([0-9]+)$/\2/p' "$c" | sort -n | tr '\n' ' ')
  [ "$ports" = "40480 40481 " ] && ok "cache ports 40480 and 40481" || fail "cache ports -- got '$ports'"
  rules=$(grep -v '^#' "$R/ci-runner.pf" | grep .)
  [ "$(printf '%s\n' "$rules" | sed -n 1p)" = 'pass out quick on lo0 proto tcp from any to any port { 40480 40481 } user cirunner' ] \
    && ok "pf rule 1 passes the cache ports" || fail "pf rule 1 passes the cache ports"
  [ "$(printf '%s\n' "$rules" | sed -n 2p)" = 'block return out quick on lo0 proto tcp from any to any flags S/SA user cirunner' ] \
    && ok "pf rule 2 blocks new loopback connections" || fail "pf rule 2 blocks new loopback connections"
  [ "$(printf '%s\n' "$rules" | sed -n 3p)" = 'block return out quick on lo0 proto tcp from any to any flags S/SA user unknown' ] \
    && ok "pf rule 3 blocks SYNs whose owner lookup fails" || fail "pf rule 3 blocks SYNs whose owner lookup fails"
  [ "$(printf '%s\n' "$rules" | sed -n 4p)" = 'block return out quick on lo0 proto udp from any to any user cirunner' ] \
    && ok "pf rule 4 blocks loopback UDP" || fail "pf rule 4 blocks loopback UDP"
  [ "$(printf '%s\n' "$rules" | sed -n 5p)" = 'block return in quick on ! lo0 proto tcp from any to any port { 40480 40481 }' ] \
    && ok "pf rule 5 keeps the cache ports off the network" || fail "pf rule 5 keeps the cache ports off the network"
  [ "$(printf '%s\n' "$rules" | sed -n 6p)" = 'block return out quick on ! lo0 inet from any to { 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 } user cirunner' ] \
    && ok "pf rule 6 blocks outbound LAN, Tailscale and link-local IPv4" || fail "pf rule 6 blocks outbound LAN, Tailscale and link-local IPv4"
  [ "$(printf '%s\n' "$rules" | wc -l | tr -d ' ')" = 6 ] && ok "pf has exactly six rules" || fail "pf has exactly six rules"

  # the sandbox profile: these rules, in this order (a later match overrides an
  # earlier one), each after a comment saying why
  sb="$R/ci-runner.sb"
  want='(version 1)
(allow default)
(deny network-outbound (remote ip4 "localhost:*") (remote ip6 "*:*"))
(allow network-outbound (remote ip4 "localhost:40480") (remote ip4 "localhost:40481"))
(deny file-write* (subpath "/Users/cirunner/Library"))
(allow file-write* (subpath "/Users/cirunner/Library/Caches") (subpath "/Users/cirunner/Library/Developer"))
(deny file-write* (literal "/Users/cirunner/Library/Caches") (literal "/Users/cirunner/Library/Developer"))
(deny file-write-create (require-all (vnode-type SYMLINK) (regex #"^/Users/cirunner/Library/(Caches|Developer)/[^/]+$")))
(deny file-write* (subpath "/Users/cirunner/.config/forgejo-runner") (subpath "/Users/cirunner/.local/share/forgejo-runner") (literal "/Users/cirunner/.config") (literal "/Users/cirunner/.local") (literal "/Users/cirunner/.local/share") (literal "/Users/cirunner/.env"))
(deny file-write* (subpath "/private/var/at"))
(deny appleevent-send)
(deny lsopen)
(deny file-mount)
(deny mach-lookup (global-name "com.apple.installd.user") (global-name "com.apple.CoreSimulator.CoreSimulatorService") (global-name "com.apple.CoreDevice.CoreDeviceService"))'
  got=$(grep -v '^;' "$sb" | grep .)
  [ "$got" = "$want" ] && ok "profile: exactly its fourteen rules, in order" || { fail "profile: exactly its fourteen rules, in order"; note "$got"; }
  check "profile: a comment before every rule" awk '/^;/ { c = 1; next } NF { if (!c) exit 1; c = 0 }' "$sb"
  # CI_HOME goes into the link rule's regex with its metacharacters escaped.
  # shellcheck disable=SC1090 # the setup script, by its path
  got=$( (. "$SETUP" && CI_HOME='/a.b/c+d(e)' && render_sandbox_profile) | grep 'vnode-type SYMLINK')
  [ "$got" = '(deny file-write-create (require-all (vnode-type SYMLINK) (regex #"^/a\.b/c\+d\(e\)/Library/(Caches|Developer)/[^/]+$")))' ] \
    && ok "profile: the link rule escapes regex characters in CI_HOME" || { fail "profile: the link rule escapes regex characters in CI_HOME"; note "$got"; }

  [ "$(cat "$R/sudoers-ci-runner")" = "davey ALL=(cirunner) NOPASSWD: ALL" ] \
    && ok "sudoers line" || fail "sudoers line"

  p="$R/xyz.daveynet.forgejo-runner.plist"
  check "runner: Aqua"    grep -q '<string>Aqua</string>' "$p"
  grep -A1 '<key>Nice</key>' "$p" | grep '<integer>10</integer>' > /dev/null && ok "runner: Nice is 10" || fail "runner: Nice is 10"
  # sandbox-exec starts the runner inside the profile; the plist names nothing else to run
  args=$(sed -n '/<key>ProgramArguments<\/key>/,/<\/array>/s/^ *<string>\(.*\)<\/string>$/\1/p' "$p")
  [ "$args" = "$(printf '%s\n' /usr/bin/sandbox-exec -f /etc/ci-runner.sb /opt/homebrew/bin/forgejo-runner daemon --config /Users/cirunner/.config/forgejo-runner/config.yml)" ] \
    && ok "runner: runs forgejo-runner under sandbox-exec -f /etc/ci-runner.sb" || { fail "runner: runs forgejo-runner under sandbox-exec -f /etc/ci-runner.sb"; note "$(tr '\n' ' ' <<< "$args")"; }
  check "runner: PATH"    grep -q '<string>/Users/cirunner/.cargo/bin:/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin</string>' "$p"
  check "runner: log"     grep -q '<string>/Users/cirunner/Library/Logs/forgejo-runner.log</string>' "$p"
  # Restarted after a failed exit only: a runner drained by SIGTERM exits 0 and stays down.
  [ "$(sed -n '/<key>KeepAlive<\/key>/,/<\/dict>/p' "$p" | tr -d ' \n')" = '<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>' ] \
    && ok "runner: KeepAlive only after a failed exit (SuccessfulExit false)" || fail "runner: KeepAlive only after a failed exit (SuccessfulExit false)"
  # launchd's maximum: it caps anything longer at 60 s
  grep -A1 '<key>ExitTimeOut</key>' "$p" | grep '<integer>60</integer>' > /dev/null && ok "runner: ExitTimeOut 60" || fail "runner: ExitTimeOut 60"

  a="$R/xyz.daveynet.ci-awake.plist"
  check "awake: program"   grep -q '<string>/usr/local/libexec/ci-awake</string>' "$a"
  check "awake: log"       grep -q '<string>/Users/cirunner/Library/Logs/ci-awake.log</string>' "$a"
  check "awake: Aqua"      grep -q '<string>Aqua</string>' "$a"
  grep -A1 '<key>KeepAlive</key>' "$a" | grep '<true/>' > /dev/null && ok "awake: KeepAlive true" || fail "awake: KeepAlive true"

  g="$R/xyz.daveynet.prune-ci-caches.plist"
  check "prune: program"   grep -q '<string>/usr/local/libexec/prune-ci-caches</string>' "$g"
  check "prune: log"       grep -q '<string>/Users/cirunner/Library/Logs/prune-ci-caches.log</string>' "$g"
  check "prune: Aqua"      grep -q '<string>Aqua</string>' "$g"
  grep -A1 '<key>Hour</key>' "$g" | grep '<integer>4</integer>' > /dev/null && ok "prune runs daily at 04:00" || fail "prune runs daily at 04:00"

  f="$R/xyz.daveynet.ci-runner-pf.plist"
  check "pf: label"        grep -q '<string>xyz.daveynet.ci-runner-pf</string>' "$f"
  check "pf: program"      grep -q '<string>/usr/local/libexec/ci-runner-pf</string>' "$f"
  grep -A1 '<key>RunAtLoad</key>' "$f" | grep '<true/>' > /dev/null && ok "pf: RunAtLoad true" || fail "pf: RunAtLoad true"
  grep -A1 '<key>StartInterval</key>' "$f" | grep '<integer>300</integer>' > /dev/null && ok "pf: StartInterval 300" || fail "pf: StartInterval 300"

  # plutil on macOS; python3's plistlib elsewhere (the Linux CI container).
  plist_lint() {
    if command -v plutil > /dev/null 2>&1; then
      plutil -lint -s "$1" > /dev/null 2>&1
    else
      python3 -c 'import plistlib,sys; plistlib.load(open(sys.argv[1],"rb"))' "$1" > /dev/null 2>&1
    fi
  }
  if command -v plutil > /dev/null 2>&1 || need python3 "plist syntax"; then
    before=$FAILURES
    for f in "$R"/*.plist; do
      plist_lint "$f" || fail "plist syntax: $f"
    done
    [ "$FAILURES" -eq "$before" ] && ok "every plist parses"
  fi

  # The profile loads, and under it a TCP connect to a listener on 127.0.0.1
  # fails with EPERM, the sandbox's answer. The same connect outside it is the
  # control: anything but EPERM.
  if [ -n "$NO_SANDBOX" ]; then
    skip "profile: loads and blocks loopback -- $NO_SANDBOX"
  else
    check "profile: sandbox-exec loads it" sandbox-exec -f "$sb" /usr/bin/true
    /usr/bin/python3 -c 'import socket, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(8)
print(s.getsockname()[1], flush=True); time.sleep(30)' > "$T/sb-listen.out" 2>&1 &
    spid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/sb-listen.out" ] && break; sleep 0.25; done
    read -r sport < "$T/sb-listen.out"
    # connect_errno [<wrapper...>]: the errno name of a connect to the listener, 0 on success.
    connect_errno() {
      "$@" /usr/bin/python3 -c 'import errno, socket, sys
s = socket.socket(); s.settimeout(3)
e = s.connect_ex(("127.0.0.1", int(sys.argv[1])))
print(errno.errorcode.get(e, e))' "$sport" 2>&1
    }
    got=$(connect_errno)
    [ "$got" != EPERM ] && ok "profile: control, outside it the connect is not EPERM ($got)" || fail "profile: control, outside it the connect is not EPERM"
    got=$(connect_errno sandbox-exec -f "$sb")
    [ "$got" = EPERM ] && ok "profile: under it, a TCP connect to 127.0.0.1 fails with EPERM" \
      || fail "profile: under it, a TCP connect to 127.0.0.1 fails with EPERM -- got $got"
    kill "$spid" 2> /dev/null; wait "$spid" 2> /dev/null

    # A dual-stack listener (:: with IPV6_V6ONLY off) answers on every address
    # of the Mac, over IPv4, IPv6 and IPv4-mapped IPv6 (::ffff:0.0.0.0 reaches
    # 127.0.0.1). Under the profile every TCP connect to it, and UDP to both
    # loopbacks, fails with EPERM; outside it all of them get through (control).
    /usr/bin/python3 -I -c 'import socket, time
s = socket.socket(socket.AF_INET6); s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
s.bind(("::", 0)); s.listen(8)
print(s.getsockname()[1], flush=True); time.sleep(30)' > "$T/dual-listen.out" 2>&1 &
    dpid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/dual-listen.out" ] && break; sleep 0.25; done
    read -r dport < "$T/dual-listen.out"
    lan=$(ipconfig getifaddr en0 2> /dev/null)
    [ -n "$lan" ] || note "en0 has no address, so the LAN address is not probed"
    # probes [<wrapper...>]: one "<tcp|udp> <address> <outcome>" line per probe;
    # the outcome is an errno name, connected or sent.
    probes() {
      "$@" /usr/bin/python3 -I -c 'import errno, socket, sys
port = int(sys.argv[1])
fam = lambda h: socket.AF_INET6 if ":" in h else socket.AF_INET
for h in ["127.0.0.1", "0.0.0.0"] + sys.argv[2:] + ["::1", "::ffff:127.0.0.1", "::ffff:0.0.0.0"]:
    s = socket.socket(fam(h), socket.SOCK_STREAM); s.settimeout(3)
    e = s.connect_ex((h, port)); s.close()
    print("tcp", h, errno.errorcode.get(e, e) if e else "connected")
for h in ["127.0.0.1", "::1"]:
    s = socket.socket(fam(h), socket.SOCK_DGRAM)
    try: s.sendto(b"x", (h, port)); print("udp", h, "sent")
    except OSError as ex: print("udp", h, errno.errorcode.get(ex.errno, ex.errno))' "$dport" ${lan:+"$lan"} 2>&1
    }
    n=7; [ -z "$lan" ] || n=8
    got=$(probes)
    [ "$(grep -c . <<< "$got")" -eq "$n" ] && ! grep -qv -e ' connected$' -e ' sent$' <<< "$got" \
      && ok "profile: control, outside it the dual-stack listener answers on every address ($n probes)" \
      || { fail "profile: control, outside it the dual-stack listener answers on every address"; note "$(tr '\n' ';' <<< "$got")"; }
    got=$(probes sandbox-exec -f "$sb")
    [ "$(grep -c . <<< "$got")" -eq "$n" ] && ! grep -qv ' EPERM$' <<< "$got" \
      && ok "profile: under it, all $n fail with EPERM (TCP via 127.0.0.1, 0.0.0.0, the LAN address, ::1, ::ffff:127.0.0.1, ::ffff:0.0.0.0; UDP to 127.0.0.1, ::1)" \
      || { fail "profile: under it, every probe of the dual-stack listener fails with EPERM"; note "$(tr '\n' ';' <<< "$got")"; }
    kill "$dpid" 2> /dev/null; wait "$dpid" 2> /dev/null

    # Session services that act outside the sandbox for a caller: under the
    # profile a lookup of each is refused (1100, BOOTSTRAP_NOT_PRIVILEGED);
    # outside it, it succeeds (0) wherever the service exists. A lookup starts
    # nothing.
    lookups() {
      "$@" /usr/bin/python3 -I -c 'import ctypes, sys
lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
bp = ctypes.c_uint.in_dll(lib, "bootstrap_port")
for name in sys.argv[1:]:
    port = ctypes.c_uint(0)
    print(name, lib.bootstrap_look_up(bp, name.encode(), ctypes.byref(port)))' \
        com.apple.installd.user com.apple.CoreSimulator.CoreSimulatorService com.apple.CoreDevice.CoreDeviceService 2>&1
    }
    outside=$(lookups)
    inside=$(lookups sandbox-exec -f "$sb")
    for svc in com.apple.installd.user com.apple.CoreSimulator.CoreSimulatorService com.apple.CoreDevice.CoreDeviceService; do
      if ! grep -qx "$svc 0" <<< "$outside"; then
        skip "profile: $svc refused -- not registered here ($(grep "^$svc " <<< "$outside"))"
      elif grep -qx "$svc 1100" <<< "$inside"; then
        ok "profile: a lookup of $svc works outside it and is refused under it"
      else
        fail "profile: a lookup of $svc is refused under it -- got $(grep "^$svc " <<< "$inside")"
      fi
    done

    # Mounts: outside the profile a disk image mounts at a folder of one's
    # choosing (control); under it, the same attach fails and mounts nothing.
    if ! hdiutil create -quiet -size 1m -fs HFS+ -volname ci-runner-test "$TR/mount.dmg" 2> /dev/null; then
      skip "profile: mounts -- hdiutil cannot create a disk image here"
    else
      mkdir -p "$TR/mnt"
      mounted() { grep -qF " on $TR/mnt (" <<< "$(mount)"; }
      hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint "$TR/mnt" "$TR/mount.dmg" 2> /dev/null
      if mounted; then
        ok "profile: control, outside it a disk image mounts at a chosen folder"
        hdiutil detach -quiet "$TR/mnt" || hdiutil detach -quiet -force "$TR/mnt"
      else
        fail "profile: control, outside it a disk image mounts at a chosen folder"
      fi
      sandbox-exec -f "$sb" hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint "$TR/mnt" "$TR/mount.dmg" 2> /dev/null; rc=$?
      if mounted; then
        fail "profile: under it, a disk image does not mount at a chosen folder"
        hdiutil detach -quiet "$TR/mnt" || hdiutil detach -quiet -force "$TR/mnt"
      elif [ "$rc" -ne 0 ]; then
        ok "profile: under it, a disk image does not mount at a chosen folder"
      else
        fail "profile: under it, hdiutil attach fails -- it exited 0"
      fi
    fi

    # Library/Caches and Library/Developer: writes inside them work under the
    # profile (rendered for a home in $T, whose path has a dot the link rule's
    # regex must escape); moving either folder out of Library, where a link
    # could take its place, does not.
    CH_SB="$TR/sb-home"; mkdir -p "$CH_SB/Library/Caches" "$CH_SB/Library/Developer"
    # shellcheck disable=SC1090,SC2034 # the setup script, by its path; it reads CI_HOME
    (. "$SETUP" && CI_HOME="$CH_SB" && render_sandbox_profile) > "$T/sb-home.sb"
    for d in Caches Developer; do
      if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'touch "$1/in" && mkdir "$1/sub" && rm -f "$1/in" && rmdir "$1/sub"' sh "$CH_SB/Library/$d" 2> /dev/null; then
        ok "profile: under it, a job writes inside Library/$d"
      else
        fail "profile: under it, a job writes inside Library/$d"
      fi
      sandbox-exec -f "$T/sb-home.sb" mv "$CH_SB/Library/$d" "$CH_SB/moved-$d" 2> /dev/null
      if [ -d "$CH_SB/Library/$d" ] && [ ! -e "$CH_SB/moved-$d" ]; then
        ok "profile: under it, Library/$d cannot be moved out of Library"
      else
        fail "profile: under it, Library/$d cannot be moved out of Library"
        mv "$CH_SB/moved-$d" "$CH_SB/Library/$d" 2> /dev/null
      fi
      # A link directly in the folder, where a service's own folder could be
      # swapped for one, is refused, and so is moving a link up there; one
      # folder down, links work (caches such as Homebrew's use them).
      D="$CH_SB/Library/$d"
      sandbox-exec -f "$T/sb-home.sb" ln -s /tmp "$D/direct" 2> /dev/null
      if [ ! -L "$D/direct" ]; then ok "profile: under it, no link directly in Library/$d"; else fail "profile: under it, no link directly in Library/$d"; rm -f "$D/direct"; fi
      if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'mkdir "$1/sub" && ln -s /tmp "$1/sub/link"' sh "$D" 2> /dev/null && [ -L "$D/sub/link" ]; then
        ok "profile: under it, a link one folder down in Library/$d works"
      else
        fail "profile: under it, a link one folder down in Library/$d works"
      fi
      sandbox-exec -f "$T/sb-home.sb" mv "$D/sub/link" "$D/moved" 2> /dev/null
      if [ ! -L "$D/moved" ]; then ok "profile: under it, a link cannot be moved up into Library/$d"; else fail "profile: under it, a link cannot be moved up into Library/$d"; rm -f "$D/moved"; fi
      rm -f "$D/sub/link"; rmdir "$D/sub" 2> /dev/null
    done

    # Runner config, token, default .env and their parent directories: a job can
    # read config.yml and write siblings under .config, but cannot alter the
    # runner's config/token/.env or move their parent folders aside.
    mkdir -p "$CH_SB/.config/forgejo-runner" "$CH_SB/.local/share/forgejo-runner"
    echo cfg > "$CH_SB/.config/forgejo-runner/config.yml"
    echo tok > "$CH_SB/.local/share/forgejo-runner/token"
    if [ "$(sandbox-exec -f "$T/sb-home.sb" cat "$CH_SB/.config/forgejo-runner/config.yml" 2> /dev/null)" = cfg ]; then
      ok "profile: under it, forgejo-runner still reads config.yml"
    else
      fail "profile: under it, forgejo-runner still reads config.yml"
    fi
    if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'echo bad > "$1"' sh "$CH_SB/.config/forgejo-runner/config.yml" 2> /dev/null; then
      fail "profile: under it, a job cannot write config.yml"
    else
      ok "profile: under it, a job cannot write config.yml"
    fi
    if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'echo bad > "$1"' sh "$CH_SB/.local/share/forgejo-runner/token" 2> /dev/null; then
      fail "profile: under it, a job cannot write the token file"
    else
      ok "profile: under it, a job cannot write the token file"
    fi
    if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'echo A=1 > "$1"' sh "$CH_SB/.env" 2> /dev/null; then
      fail "profile: under it, a job cannot create .env"
    else
      ok "profile: under it, a job cannot create .env"
    fi
    for p in .config .local .local/share; do
      sandbox-exec -f "$T/sb-home.sb" mv "$CH_SB/$p" "$CH_SB/moved" 2> /dev/null
      if [ -d "$CH_SB/$p" ] && [ ! -e "$CH_SB/moved" ]; then
        ok "profile: under it, $p cannot be moved aside"
      else
        fail "profile: under it, $p cannot be moved aside"
        mv "$CH_SB/moved" "$CH_SB/$p" 2> /dev/null
      fi
    done
    if sandbox-exec -f "$T/sb-home.sb" /bin/sh -c 'touch "$1" && rm -f "$1"' sh "$CH_SB/.config/other" 2> /dev/null; then
      ok "profile: under it, a job still writes sibling files under .config"
    else
      fail "profile: under it, a job still writes sibling files under .config"
    fi
  fi
fi

# --- pf loader ----------------------------------------------------------------
section "pf loader"
PF="$CR/ci-runner-pf"
mkstub pfctl 'case "$*" in -E) echo "Status: Enabled" > "'"$T"'/info";; "-s info") cat "'"$T"'/info";; *"-s rules") cat "'"$T"'/rules";; esac'
: > "$T/calls"
echo "Status: Disabled" > "$T/info"; printf 'r1\nr2\n' > "$T/rules"
runpf() { PF_STATUS_FILE="$T/status" PF_ANCHOR_FILE="$T/r/ci-runner.pf" "$PF"; }
runpf > "$T/pf.out" 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "pf loader exits 0 with two rules" || fail "pf loader exits 0 with two rules -- got $rc"
check "pf loader enables pf when disabled" grep -q '^pfctl -E' "$T/calls"
check "pf loader loads the anchor file" grep -q "^pfctl -a com.apple/900.ci-runner -f $T/r/ci-runner.pf" "$T/calls"
check "pf loader writes the status line" grep -Eq '^enabled=1 rules=2 checked=[0-9]+$' "$T/status"
[ ! -s "$T/pf.out" ] && ok "pf loader is quiet on success" || fail "pf loader is quiet on success"
: > "$T/calls"; echo "Status: Enabled" > "$T/info"
runpf > /dev/null 2>&1
check "pf loader does not enable pf twice" sh -c '! grep -q "^pfctl -E" "$1"' _ "$T/calls"
: > "$T/rules"
runpf > /dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "pf loader exits 1 with no rules" || fail "pf loader exits 1 with no rules -- got $rc"
check "pf loader records rules=0" grep -q ' rules=0 ' "$T/status"
[ "$(wc -l < "$T/status" | tr -d ' ')" -eq 1 ] && ok "status stays one line" || fail "status stays one line"

# --- ci-awake ---------------------------------------------------------------
section "ci-awake"
AW="$CR/ci-awake"
mkstub pgrep 'case "$*" in *"-x forgejo-runner") cat "'"$T"'/runner_pid";; "-P "*) cat "'"$T"'/job_pid";; esac'
mkstub caffeinate 'exec sleep 300'
: > "$T/calls"
awake() { AWAKE_STATE="$AWAKE_PID" "$AW" --once; }
# gone <pid>: true once the process is dead or a zombie (a container PID 1 may not reap).
gone() { ! kill -0 "$1" 2> /dev/null || case "$(ps -o stat= -p "$1" 2> /dev/null)" in Z*) return 0 ;; *) return 1 ;; esac; }
# waitfor <command...>: poll up to 5 s for the command to succeed.
waitfor() { local n=0; while [ "$n" -lt 50 ]; do "$@" 2> /dev/null && return 0; sleep 0.1; n=$((n + 1)); done; return 1; }
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"
awake
waitfor grep -q '^caffeinate -i -w 222$' "$T/calls" && ok "ci-awake holds an assertion for the job" || fail "ci-awake holds an assertion for the job"
awake
[ "$(grep -c '^caffeinate' "$T/calls")" -eq 1 ] && ok "ci-awake starts no second caffeinate" || fail "ci-awake starts no second caffeinate"
: > "$T/job_pid"; held=$(cat "$AWAKE_PID" 2> /dev/null)
awake
waitfor gone "${held:-0}" && ok "ci-awake releases when the job ends" || fail "ci-awake releases when the job ends"
[ ! -s "$AWAKE_PID" ] && ok "ci-awake clears the record" || fail "ci-awake clears the record"
: > "$T/runner_pid"
awake; rc=$?
[ "$rc" -eq 0 ] && [ "$(grep -c '^caffeinate' "$T/calls")" -eq 1 ] && ok "ci-awake is quiet with no runner" || fail "ci-awake is quiet with no runner"
# A job can write the pid file's directory (~/.local/state). A link planted at
# the pid file is replaced when ci-awake records a pid, and deleted when it
# clears the record; the file the link points at stays as it was.
echo sentinel > "$T/sentinel"
rm -f "$AWAKE_PID"; ln -s "$T/sentinel" "$AWAKE_PID"
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"
awake
[ "$(cat "$T/sentinel")" = sentinel ] && [ ! -L "$AWAKE_PID" ] && [ -s "$AWAKE_PID" ] \
  && ok "ci-awake records a pid over a linked pid file, not through it" || fail "ci-awake records a pid over a linked pid file, not through it"
held=$(cat "$AWAKE_PID" 2> /dev/null); echo "$held" > "$T/sentinel-held"
rm -f "$AWAKE_PID"; ln -s "$T/sentinel-held" "$AWAKE_PID"
: > "$T/job_pid"
awake
waitfor gone "${held:-0}" && [ "$(cat "$T/sentinel-held")" = "$held" ] && [ ! -e "$AWAKE_PID" ] && [ ! -L "$AWAKE_PID" ] \
  && ok "ci-awake releases and deletes a linked pid file, not writing through it" || fail "ci-awake releases and deletes a linked pid file, not writing through it"
ln -s "$T/sentinel" "$AWAKE_PID"
awake
[ "$(cat "$T/sentinel")" = sentinel ] && [ ! -e "$AWAKE_PID" ] && [ ! -L "$AWAKE_PID" ] \
  && ok "ci-awake deletes a linked stale record, not writing through it" || fail "ci-awake deletes a linked stale record, not writing through it"
# a link to a directory: mv must replace the link, not move the file into it
mkdir -p "$T/sentinel-dir"; ln -s "$T/sentinel-dir" "$AWAKE_PID"
echo 222 > "$T/job_pid"
awake
[ -z "$(ls -A "$T/sentinel-dir")" ] && [ ! -L "$AWAKE_PID" ] && [ -s "$AWAKE_PID" ] \
  && ok "ci-awake records a pid over a link to a directory, not into the directory" || fail "ci-awake records a pid over a link to a directory, not into the directory"
: > "$T/job_pid"; awake
# A FIFO a job leaves at the pid file: reading it would block ci-awake forever.
rm -f "$AWAKE_PID"; mkfifo "$AWAKE_PID"
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"
if finishes 10 awake; then
  [ -f "$AWAKE_PID" ] && [ ! -p "$AWAKE_PID" ] && [ -s "$AWAKE_PID" ] \
    && ok "ci-awake does not hang on a FIFO at its pid file, and records over it" \
    || fail "ci-awake does not hang on a FIFO at its pid file, and records over it"
else
  fail "ci-awake does not hang on a FIFO at its pid file -- still running after 10 s"
  unblock "$AWAKE_PID"
fi
: > "$T/job_pid"; awake
rm -f "$AWAKE_PID"; mkfifo "$AWAKE_PID"
finishes 10 awake && [ ! -e "$AWAKE_PID" ] \
  && ok "ci-awake does not hang on a FIFO when it clears the record, and deletes it" \
  || { fail "ci-awake does not hang on a FIFO when it clears the record, and deletes it"; unblock "$AWAKE_PID"; rm -f "$AWAKE_PID"; }

# --- prune --------------------------------------------------------------------
section "prune"
PR="$CR/prune-ci-caches"
PH="$T/home"
ACTCACHE_DIR="$PH/.cache/forgejo-runner/actcache"
STATE_FILE="$PH/.local/share/forgejo-runner/.prune-state"
WORKDIR_PARENT="$PH/.cache/act"
mkdir -p "$(dirname "$STATE_FILE")" "$WORKDIR_PARENT"
# The runner, loaded and running as pid 4242, exits after its SIGTERM, and a
# bootout unloads its job.
lcstub; : > "$T/lc/loaded"; : > "$T/lc/bootout_unloads"; printf '%s\n' 4242 4242 '' > "$T/lc/pids"
echo 111 > "$T/runner_pid"
: > "$T/calls"
run_prune() {
  HOME="$PH" ACTCACHE_DIR="$ACTCACHE_DIR" STATE_FILE="$STATE_FILE" WORKDIR_PARENT="$WORKDIR_PARENT" \
    USER_TEMP_DIR="$T/usertmp" CLANG_CACHE_DIR="$T/usercache/clang" \
    ACTCACHE_LIMIT_MB=1 WAIT_MAX_SEC=0 POLL_SEC=1 DRAIN_MAX_SEC=3 DRAIN_POLL_SEC=1 LC_WATCH="$BOLT_DB" \
    "$PR" > "$T/prune.out" 2>&1
}
BOLT_DB="$ACTCACHE_DIR/bolt.db"  # the stub logs whether it exists at each kill, bootout, bootstrap and kickstart
# lc_verbs: the launchctl subcommands called, in order, on one line.
lc_verbs() { grep '^launchctl' "$T/calls" | cut -d' ' -f2 | tr '\n' ' '; }
rebuild_cache() {
  rm -rf "${ACTCACHE_DIR:?}"
  mkdir -p "$ACTCACHE_DIR/cache"
  dd if=/dev/zero of="$ACTCACHE_DIR/cache/x" bs=1024 count=2048 2> /dev/null
  echo db > "$ACTCACHE_DIR/bolt.db"
}
rebuild_cache
# idle and over the limit: reset, with the runner stopped around it
: > "$T/job_pid"; run_prune; rc=$?
[ "$rc" -eq 0 ] && ok "prune exits 0" || { fail "prune exits 0 -- got $rc"; note "$(head -5 "$T/prune.out")"; }
[ ! -e "$ACTCACHE_DIR/bolt.db" ] && [ ! -e "$ACTCACHE_DIR/cache" ] && ok "prune resets cache and bolt.db together" || fail "prune resets cache and bolt.db together"
# Drained by SIGTERM (a bootout alone would kill a job after 60 s), then booted
# out so KeepAlive cannot start a runner during the delete, checked unloaded,
# deleted, and loaded again from its plist.
SVC="gui/$(id -u)/xyz.daveynet.forgejo-runner"
[ "$(lc_verbs)" = "print print kill print bootout print bootstrap " ] \
  && ok "prune drains the runner, boots it out, checks it is unloaded, then bootstraps it" \
  || { fail "prune drains the runner, boots it out, checks it is unloaded, then bootstraps it"; note "$(lc_verbs)"; }
check "prune sends SIGTERM to the runner through launchd" grep -qx "launchctl kill TERM $SVC" "$T/calls"
check "prune boots the runner out with --wait" grep -qx "launchctl bootout --wait $SVC" "$T/calls"
check "prune bootstraps the runner from its LaunchAgent plist" grep -qx "launchctl bootstrap gui/$(id -u) $PH/Library/LaunchAgents/xyz.daveynet.forgejo-runner.plist" "$T/calls"
[ "$(grep -A1 '^launchctl kill' "$T/calls" | tail -1)" = "  watch present" ] && [ "$(grep -A1 '^launchctl bootout' "$T/calls" | tail -1)" = "  watch present" ] \
  && [ "$(grep -A1 '^launchctl bootstrap' "$T/calls" | tail -1)" = "  watch absent" ] \
  && ok "prune deletes the store only between the bootout and the bootstrap" || fail "prune deletes the store only between the bootout and the bootstrap"
[ ! -s "$STATE_FILE" ] && ok "prune clears the skip count after a reset" || fail "prune clears the skip count after a reset"
[ -s "$T/prune.out" ] && ok "prune logs what it did" || fail "prune logs what it did"
# busy and over the limit: nothing deleted, skips counted
rebuild_cache; : > "$T/calls"; echo 222 > "$T/job_pid"; run_prune; run_prune; run_prune
[ -e "$ACTCACHE_DIR/bolt.db" ] && [ -e "$ACTCACHE_DIR/cache/x" ] && [ "$(cat "$STATE_FILE")" = 3 ] && ok "prune counts skips while busy" || fail "prune counts skips while busy"
check "prune says to run it by hand at 3 skips" grep -qi 'by hand' "$T/prune.out"
! grep -q "^launchctl" "$T/calls" && ok "prune leaves launchd alone while busy" || fail "prune leaves launchd alone while busy"
# A job can write the skip count's directory: a link planted at the count, to a
# file or to a directory, is replaced, and what it points at stays as it was.
echo sentinel > "$T/sentinel-state"
rm -f "$STATE_FILE"; ln -s "$T/sentinel-state" "$STATE_FILE"
run_prune
[ "$(cat "$T/sentinel-state")" = sentinel ] && [ ! -L "$STATE_FILE" ] && [ "$(cat "$STATE_FILE")" = 1 ] \
  && ok "prune writes the skip count over a linked count, not through it" || fail "prune writes the skip count over a linked count, not through it"
mkdir -p "$T/sentinel-state-dir"; rm -f "$STATE_FILE"; ln -s "$T/sentinel-state-dir" "$STATE_FILE"
run_prune
[ -z "$(ls -A "$T/sentinel-state-dir")" ] && [ ! -L "$STATE_FILE" ] && [ -f "$STATE_FILE" ] \
  && ok "prune writes the skip count over a link to a directory, not into the directory" || fail "prune writes the skip count over a link to a directory, not into the directory"
rm -f "$STATE_FILE"
# a stale working dir goes, a fresh one stays (and only when idle)
mkdir -p "$WORKDIR_PARENT/old" "$WORKDIR_PARENT/new"; touch -t 202601010000 "$WORKDIR_PARENT/old"
run_prune
[ -d "$WORKDIR_PARENT/old" ] && ok "prune keeps stale job dirs while busy" || fail "prune keeps stale job dirs while busy"
: > "$T/job_pid"; run_prune
[ ! -e "$WORKDIR_PARENT/old" ] && [ -d "$WORKDIR_PARENT/new" ] && ok "prune removes only stale job dirs" || fail "prune removes only stale job dirs"
# A job names its dirs. A newline in a stale one's name must not split the
# delete: read line by line, "stale<newline>victim" was rm -rf of
# $WORKDIR_PARENT/stale and of victim in prune's working directory.
nl_dir="$WORKDIR_PARENT/stale
victim"
mkdir -p "$nl_dir" "$WORKDIR_PARENT/stale" "$T/cwd/victim"; touch -t 202601010000 "$nl_dir"
(cd "$T/cwd" && run_prune)
[ ! -e "$nl_dir" ] && [ -d "$WORKDIR_PARENT/stale" ] && [ -d "$T/cwd/victim" ] && [ -d "$WORKDIR_PARENT/new" ] \
  && ok "prune removes a stale dir with a newline in its name, and nothing else" || fail "prune removes a stale dir with a newline in its name, and nothing else"
# under the limit: nothing reset, count cleared
rebuild_cache; echo 2 > "$STATE_FILE"; : > "$T/calls"
HOME="$PH" ACTCACHE_DIR="$ACTCACHE_DIR" STATE_FILE="$STATE_FILE" WORKDIR_PARENT="$WORKDIR_PARENT" USER_TEMP_DIR="$T/usertmp" CLANG_CACHE_DIR="$T/usercache/clang" ACTCACHE_LIMIT_MB=100 WAIT_MAX_SEC=0 "$PR" > /dev/null 2>&1
[ -e "$ACTCACHE_DIR/bolt.db" ] && [ ! -s "$STATE_FILE" ] && ! grep -q "^launchctl" "$T/calls" && ok "prune under the limit clears the count and resets nothing" || fail "prune under the limit clears the count and resets nothing"
# DRY_RUN deletes and writes nothing
rebuild_cache; : > "$T/calls"; mkdir -p "$WORKDIR_PARENT/old"; touch -t 202601010000 "$WORKDIR_PARENT/old"
DRY_RUN=1 run_prune
[ -e "$ACTCACHE_DIR/bolt.db" ] && [ -e "$WORKDIR_PARENT/old" ] && ! grep -q "^launchctl" "$T/calls" && [ ! -s "$STATE_FILE" ] && ok "prune DRY_RUN changes nothing" || fail "prune DRY_RUN changes nothing"
check "prune DRY_RUN says what it would do" grep -qi 'would' "$T/prune.out"
echo 222 > "$T/job_pid"; DRY_RUN=1 run_prune
[ ! -s "$STATE_FILE" ] && ok "prune DRY_RUN writes no state file" || fail "prune DRY_RUN writes no state file"
# a runner that is not loaded (ci-runner stop): reset, and left unloaded
: > "$T/job_pid"; rebuild_cache; : > "$T/calls"; rm -f "$T/lc/loaded"
run_prune; rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$ACTCACHE_DIR/bolt.db" ] && [ "$(lc_verbs)" = "print " ] \
  && ok "prune resets with the runner not loaded, and leaves it so" || { fail "prune resets with the runner not loaded, and leaves it so"; note "$(lc_verbs)"; }
: > "$T/lc/loaded"
# a runner still running when the drain gives up: nothing deleted
rebuild_cache; : > "$T/calls"; echo 4242 > "$T/lc/pids"
run_prune; rc=$?
[ "$rc" -eq 0 ] && [ -e "$ACTCACHE_DIR/bolt.db" ] && grep -q 'still running .* after SIGTERM' "$T/prune.out" && grep -q 'reset not done' "$T/prune.out" \
  && ! grep -Eq '^launchctl (bootout|bootstrap)' "$T/calls" \
  && ok "prune deletes nothing, and leaves the runner alone, while it still runs after SIGTERM" \
  || { fail "prune deletes nothing, and leaves the runner alone, while it still runs after SIGTERM"; note "$(tail -3 "$T/prune.out")"; }
# launchd started a new runner while the old one drained: nothing deleted
rebuild_cache; : > "$T/calls"; printf '%s\n' 4242 4242 5555 > "$T/lc/pids"
run_prune
[ -e "$ACTCACHE_DIR/bolt.db" ] && grep -q 'started the runner again' "$T/prune.out" && ! grep -Eq '^launchctl (bootout|bootstrap)' "$T/calls" \
  && ok "prune deletes nothing, and leaves the runner alone, when launchd restarts it during the drain" \
  || fail "prune deletes nothing, and leaves the runner alone, when launchd restarts it during the drain"
# a bootout that leaves the job loaded: nothing deleted, and the drained runner started again
rebuild_cache; : > "$T/calls"; printf '%s\n' 4242 4242 '' > "$T/lc/pids"; rm -f "$T/lc/bootout_unloads"
run_prune; rc=$?
[ "$rc" -eq 0 ] && [ -e "$ACTCACHE_DIR/bolt.db" ] && grep -q 'still loaded after bootout' "$T/prune.out" \
  && grep -qx "launchctl kickstart $SVC" "$T/calls" && ! grep -q '^launchctl bootstrap' "$T/calls" \
  && ok "prune deletes nothing when the bootout leaves the job loaded, and starts the runner again" \
  || { fail "prune deletes nothing when the bootout leaves the job loaded, and starts the runner again"; note "$(lc_verbs)"; }
# ... and when that kickstart fails because launchd let the label go after all,
# the runner is loaded again from its plist
rebuild_cache; : > "$T/calls"; printf '%s\n' 4242 4242 '' > "$T/lc/pids"; echo 1 > "$T/lc/kick_fail"; : > "$T/lc/kick_unloads"
run_prune; rc=$?
k=$(grep -n '^launchctl kickstart' "$T/calls" | head -1 | cut -d: -f1)
s=$(grep -n -x "launchctl bootstrap gui/$(id -u) $PH/Library/LaunchAgents/xyz.daveynet.forgejo-runner.plist" "$T/calls" | head -1 | cut -d: -f1)
[ "$rc" -eq 0 ] && [ -e "$ACTCACHE_DIR/bolt.db" ] && [ -n "$k" ] && [ -n "$s" ] && [ "$k" -lt "$s" ] && ! grep -q 'not started again' "$T/prune.out" \
  && ok "prune loads the runner again when the kickstart fails because the job went" \
  || { fail "prune loads the runner again when the kickstart fails because the job went"; note "$(lc_verbs)"; }
# ... and a kickstart that fails with the job still loaded is reported, with no bootstrap
rebuild_cache; : > "$T/calls"; printf '%s\n' 4242 4242 '' > "$T/lc/pids"; echo 1 > "$T/lc/kick_fail"; rm -f "$T/lc/kick_unloads"
run_prune; rc=$?
[ "$rc" -eq 0 ] && grep -q "runner not started again; ci-runner start starts it" "$T/prune.out" && ! grep -q '^launchctl bootstrap' "$T/calls" \
  && ok "prune reports a failed kickstart of a job that is still loaded" || { fail "prune reports a failed kickstart of a job that is still loaded"; note "$(lc_verbs)"; }
rm -f "$T/lc/kick_fail"; : > "$T/lc/loaded"
: > "$T/lc/bootout_unloads"
# bootstrap retried a second apart, its last error kept in the log; exit stays 0
rebuild_cache; : > "$T/calls"; printf '%s\n' 4242 '' > "$T/lc/pids"; echo 2 > "$T/lc/boot_fail"
run_prune
[ "$(grep -c '^launchctl bootstrap' "$T/calls")" -eq 3 ] && [ ! -e "$ACTCACHE_DIR/bolt.db" ] && ! grep -q 'not started again' "$T/prune.out" \
  && ok "prune retries a failed bootstrap" || fail "prune retries a failed bootstrap -- $(grep -c '^launchctl bootstrap' "$T/calls") bootstraps"
rebuild_cache; : > "$T/calls"; : > "$T/lc/loaded"; printf '%s\n' 4242 '' > "$T/lc/pids"; echo 9 > "$T/lc/boot_fail"
run_prune; rc=$?
[ "$rc" -eq 0 ] && [ "$(grep -c '^launchctl bootstrap' "$T/calls")" -eq 6 ] && grep -q 'Bootstrap failed: 5' "$T/prune.out" \
  && grep -q 'runner not started again (launchctl bootstrap failed); ci-runner start starts it' "$T/prune.out" \
  && ok "prune reports a bootstrap that keeps failing, with launchctl's error, and exits 0" \
  || { fail "prune reports a bootstrap that keeps failing, with launchctl's error, and exits 0"; note "$(tail -3 "$T/prune.out")"; }
rm -f "$T/lc/boot_fail"; : > "$T/lc/loaded"; printf '%s\n' 4242 '' > "$T/lc/pids"
# cargo's download cache (registry + git) goes when over its limit, only when idle
mkdir -p "$PH/.cargo/registry/cache" "$PH/.cargo/registry/src" "$PH/.cargo/git/checkouts" "$PH/.cargo/git/db"
dd if=/dev/zero of="$PH/.cargo/registry/cache/c" bs=1024 count=2048 2> /dev/null
echo git > "$PH/.cargo/git/checkouts/g"
echo db > "$PH/.cargo/git/db/d"
echo 222 > "$T/job_pid"
CARGO_LIMIT_MB=1 run_prune
[ -e "$PH/.cargo/registry/cache/c" ] && [ -e "$PH/.cargo/git/checkouts/g" ] && ok "prune keeps cargo's cache while busy" || fail "prune keeps cargo's cache while busy"
: > "$T/job_pid"; CARGO_LIMIT_MB=1 run_prune
[ ! -e "$PH/.cargo/registry/cache/c" ] && [ ! -e "$PH/.cargo/git/checkouts/g" ] && [ ! -e "$PH/.cargo/git/db/d" ] \
  && ok "prune clears cargo's registry and git caches over its limit" || fail "prune clears cargo's registry and git caches over its limit"
# rustup toolchains: non-stable toolchains go over RUSTUP_LIMIT_MB when idle; stable-* stays
mkdir -p "$PH/.rustup/toolchains/stable-aarch64-apple-darwin" "$PH/.rustup/toolchains/1.99.0-aarch64-apple-darwin" "$PH/.rustup/update-hashes"
dd if=/dev/zero of="$PH/.rustup/toolchains/1.99.0-aarch64-apple-darwin/bin" bs=1024 count=2048 2> /dev/null
echo h > "$PH/.rustup/update-hashes/1.99.0-aarch64-apple-darwin"
echo h > "$PH/.rustup/update-hashes/stable-aarch64-apple-darwin"
echo 222 > "$T/job_pid"
RUSTUP_LIMIT_MB=1 run_prune
[ -d "$PH/.rustup/toolchains/1.99.0-aarch64-apple-darwin" ] && ok "prune keeps rustup toolchains while busy" || fail "prune keeps rustup toolchains while busy"
: > "$T/job_pid"; DRY_RUN=1 RUSTUP_LIMIT_MB=1 run_prune
[ -d "$PH/.rustup/toolchains/1.99.0-aarch64-apple-darwin" ] && grep -q 'would remove toolchain 1\.99\.0' "$T/prune.out" \
  && ok "prune DRY_RUN reports non-stable rustup toolchains without removing them" || fail "prune DRY_RUN reports non-stable rustup toolchains without removing them"
RUSTUP_LIMIT_MB=1 run_prune
[ ! -e "$PH/.rustup/toolchains/1.99.0-aarch64-apple-darwin" ] && [ ! -e "$PH/.rustup/update-hashes/1.99.0-aarch64-apple-darwin" ] \
  && [ -d "$PH/.rustup/toolchains/stable-aarch64-apple-darwin" ] && [ -f "$PH/.rustup/update-hashes/stable-aarch64-apple-darwin" ] \
  && ok "prune removes non-stable rustup toolchains over its limit and keeps stable-*" || fail "prune removes non-stable rustup toolchains over its limit and keeps stable-*"
# symlinked update-hashes must never be followed to delete protected files
mkdir -p "$T/protected" "$PH/.rustup/toolchains/evil.plist"
echo keep > "$T/protected/evil.plist"
dd if=/dev/zero of="$PH/.rustup/toolchains/evil.plist/bin" bs=1024 count=2048 2> /dev/null
rm -rf "${PH:?}/.rustup/update-hashes"
ln -s "$T/protected" "$PH/.rustup/update-hashes"
RUSTUP_LIMIT_MB=1 run_prune
[ ! -e "$PH/.rustup/toolchains/evil.plist" ] && [ -f "$T/protected/evil.plist" ] \
  && ok "prune does not follow a symlinked rustup update-hashes dir" || fail "prune does not follow a symlinked rustup update-hashes dir"
rm -f "$PH/.rustup/update-hashes"
# DerivedData, user temp debris and clang module cache
DD="$PH/Library/Developer/Xcode/DerivedData"
UT="$T/usertmp"
CC="$T/usercache/clang"
mkdir -p "$DD/old-app" "$DD/new-app" \
  "$UT/swift-generated-sources" "$UT/TemporaryItems" "$UT/TemporaryDirectory.old" "$UT/TemporaryDirectory.new" \
  "$UT/com.apple.keep" "$UT/taiyaku-old" "$CC/ModuleCache"
touch -t 202601010000 "$DD/old-app" "$UT/TemporaryDirectory.old" "$UT/taiyaku-old" "$UT/com.apple.keep"
: > "$UT/swift-generated-sources/old.swift"; : > "$UT/swift-generated-sources/new.swift"
: > "$UT/TemporaryItems/old.tmp"; : > "$UT/stale.lock"; : > "$UT/fresh.lock"
touch -t 202601010000 "$UT/swift-generated-sources/old.swift" "$UT/TemporaryItems/old.tmp" "$UT/stale.lock"
dd if=/dev/zero of="$CC/ModuleCache/m" bs=1024 count=2048 2> /dev/null
echo 222 > "$T/job_pid"
CLANG_LIMIT_MB=1 run_prune
[ -d "$DD/old-app" ] && [ -e "$UT/swift-generated-sources/old.swift" ] && [ -e "$CC/ModuleCache/m" ] \
  && ok "prune keeps DerivedData, temp debris and clang cache while busy" || fail "prune keeps DerivedData, temp debris and clang cache while busy"
: > "$T/job_pid"; DRY_RUN=1 CLANG_LIMIT_MB=1 run_prune
[ -d "$DD/old-app" ] && [ -e "$UT/swift-generated-sources/old.swift" ] && [ -e "$CC/ModuleCache/m" ] \
  && grep -q 'would remove 1 stale entries from .*swift-generated-sources' "$T/prune.out" \
  && grep -q 'clang: .* would clear ' "$T/prune.out" \
  && ok "prune DRY_RUN leaves DerivedData, temp debris and clang cache alone" || fail "prune DRY_RUN leaves DerivedData, temp debris and clang cache alone"
CLANG_LIMIT_MB=1 run_prune
[ ! -e "$DD/old-app" ] && [ -d "$DD/new-app" ] \
  && [ ! -e "$UT/swift-generated-sources/old.swift" ] && [ -e "$UT/swift-generated-sources/new.swift" ] \
  && [ ! -e "$UT/TemporaryItems/old.tmp" ] && [ ! -e "$UT/TemporaryDirectory.old" ] && [ -d "$UT/TemporaryDirectory.new" ] \
  && [ ! -e "$UT/taiyaku-old" ] && [ ! -e "$UT/stale.lock" ] && [ -e "$UT/fresh.lock" ] && [ -d "$UT/com.apple.keep" ] \
  && [ -d "$CC" ] && [ ! -e "$CC/ModuleCache" ] \
  && ok "prune clears stale DerivedData, build temp debris (keeping com.apple.* and fresh files) and over-limit clang cache" \
  || fail "prune clears stale DerivedData, build temp debris (keeping com.apple.* and fresh files) and over-limit clang cache"
# symlinked temp subdir is never followed
mkdir -p "$T/linked-victim"; : > "$T/linked-victim/old.swift"; touch -t 202601010000 "$T/linked-victim/old.swift"
rm -rf "${UT:?}/swift-generated-sources"; ln -s "$T/linked-victim" "$UT/swift-generated-sources"
run_prune
[ -e "$T/linked-victim/old.swift" ] && ok "prune does not descend into a symlinked temp subdir" || fail "prune does not descend into a symlinked temp subdir"
rm -f "$UT/swift-generated-sources"
# logs: copied to .1 and emptied in place once over LOG_LIMIT_KB, even while a job
# runs; an under-limit log and a linked one are left alone
LD="$PH/Library/Logs"
mkdir -p "$LD"
dd if=/dev/zero of="$LD/forgejo-runner.log" bs=1024 count=3 2> /dev/null
echo small > "$LD/ci-awake.log"
dd if=/dev/zero of="$T/elsewhere" bs=1024 count=3 2> /dev/null
ln -sf "$T/elsewhere" "$LD/prune-ci-caches.log"
fsize() { wc -c < "$1" | tr -d ' '; }
echo 222 > "$T/job_pid"
DRY_RUN=1 LOG_LIMIT_KB=1 run_prune
[ "$(fsize "$LD/forgejo-runner.log")" -eq 3072 ] && [ ! -e "$LD/forgejo-runner.log.1" ] && ok "prune DRY_RUN leaves the logs alone" || fail "prune DRY_RUN leaves the logs alone"
check "prune DRY_RUN says it would trim the log" grep -q 'would trim .*forgejo-runner\.log' "$T/prune.out"
LOG_LIMIT_KB=1 run_prune
[ -f "$LD/forgejo-runner.log" ] && [ "$(fsize "$LD/forgejo-runner.log")" -eq 0 ] && [ "$(fsize "$LD/forgejo-runner.log.1" 2> /dev/null)" = 3072 ] \
  && ok "prune copies an over-limit log to .1 and empties it, while busy" || fail "prune copies an over-limit log to .1 and empties it, while busy"
check "prune logs one dated line for the trim" grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} .*trimmed .*forgejo-runner\.log' "$T/prune.out"
[ "$(cat "$LD/ci-awake.log")" = small ] && [ ! -e "$LD/ci-awake.log.1" ] && ok "prune leaves an under-limit log alone" || fail "prune leaves an under-limit log alone"
[ "$(fsize "$T/elsewhere")" -eq 3072 ] && [ ! -e "$LD/prune-ci-caches.log.1" ] && ok "prune does not follow a linked log" || fail "prune does not follow a linked log"
# the .1 copy is renamed into place: a link planted there is replaced
dd if=/dev/zero of="$LD/forgejo-runner.log" bs=1024 count=3 2> /dev/null
echo sentinel > "$T/sentinel-log"
rm -f "$LD/forgejo-runner.log.1"; ln -s "$T/sentinel-log" "$LD/forgejo-runner.log.1"
LOG_LIMIT_KB=1 run_prune
[ "$(cat "$T/sentinel-log")" = sentinel ] && [ ! -L "$LD/forgejo-runner.log.1" ] && [ "$(fsize "$LD/forgejo-runner.log.1")" = 3072 ] \
  && [ "$(fsize "$LD/forgejo-runner.log")" -eq 0 ] \
  && ok "prune copies a log over a linked .1, not through it" || fail "prune copies a log over a linked .1, not through it"

# --- ci-watch ---------------------------------------------------------------
section "ci-watch"
CW="$PWD/os/macos/home/.local/bin/ci-watch"
CH="$T/cirunner"
NOW=1800000000
mkdir -p "$CH/Library/Logs" "$CH/.local/share/forgejo-runner" "$CH/.cache/forgejo-runner/actcache" "$CH/.cache/act" "$CH/.cargo/registry"
printf '%s\n' \
  'time="2026-12-12T10:00:00Z" level=info msg="task 6 repo is davey/other https://forge.daveynet.xyz"' \
  'time="2026-12-12T10:05:00Z" level=info msg="task 7 repo is davey/tapback https://forge.daveynet.xyz"' \
  'time="2026-12-12T10:06:00Z" level=info msg="task 7 repo is davey/tapback https://forge.daveynet.xyz"' \
  > "$CH/Library/Logs/forgejo-runner.log"
mkstub sudo 'shift 3; exec "$@"'
mkstub pgrep 'case "$*" in *"-x loginwindow") cat "'"$T"'/loginwindow_pid";; *"-x forgejo-runner") cat "'"$T"'/runner_pid";; "-P "*) cat "'"$T"'/job_pid";; esac'
export PF_STATUS_FILE="$T/pf.status"
# The sandbox line asks launchd (through sudo, stubbed) for the loaded runner
# job, from $T/lcw_print; the kernel, through CIWATCH_PYTHON, whether each
# runner pid is sandboxed, from $T/kernel.<pid> or $T/kernel; and ls for the
# profile's owner and mode, which the stub answers from $T/ls_out (a test
# cannot make a root-owned file). The plist on disk is not read.
export SANDBOX_PROFILE_FILE="$T/ci-runner.sb"
RP="$CH/Library/LaunchAgents/xyz.daveynet.forgejo-runner.plist"
mkdir -p "$CH/Library/LaunchAgents"
cp "$R/ci-runner.sb" "$SANDBOX_PROFILE_FILE"
mkstub ls 'if [ "$2" = "'"$SANDBOX_PROFILE_FILE"'" ]; then cat "'"$T"'/ls_out"; else exec /bin/ls "$@"; fi'
ls_says() { printf '%s  1 %s  wheel  2071 Dec 13 07:00 %s\n' "$1" "$2" "$SANDBOX_PROFILE_FILE" > "$T/ls_out"; }
ls_says -rw-r--r-- root
mkstub id 'if [ "$*" = "-u cirunner" ]; then echo 502; else exec /usr/bin/id "$@"; fi'
wstub launchctl << 'EOF'
case "$1" in
  print) cat "$T/lcw_print" 2> /dev/null || { echo "Could not find service" >&2; exit 113; } ;;
  print-disabled) cat "$T/lcw_disabled" 2> /dev/null || exit 1 ;;
esac
EOF
# lcw_job <program> <argument...>: what launchctl print shows for the runner.
lcw_job() {
  { printf 'gui/502/xyz.daveynet.forgejo-runner = {\n\tstate = running\n\n\tprogram = %s\n\targuments = {\n' "$1"
    shift
    printf '\t\t%s\n' "$@"
    printf '\t}\n\n\tpid = 111\n}\n'; } > "$T/lcw_print"
}
lcw_job /usr/bin/sandbox-exec /usr/bin/sandbox-exec -f "$SANDBOX_PROFILE_FILE" /opt/homebrew/bin/forgejo-runner daemon --config /x/config.yml
wstub fakepy << 'EOF'
for a; do :; done
echo "kernel asked about $a" >> "$T/calls"
cat "$T/kernel.$a" 2> /dev/null || cat "$T/kernel"
EOF
export CIWATCH_PYTHON="$T/bin/fakepy"
echo 1 > "$T/kernel"
# Agents in /Library/LaunchAgents: a and b have labels, c has none (never loads).
export SESSION_AGENTS_DIR="$T/agents"
mkdir -p "$SESSION_AGENTS_DIR"
for a in a b; do
  printf '<plist><dict><key>Label</key>\n<string>%s.agent</string></dict></plist>\n' "$a" > "$SESSION_AGENTS_DIR/$a.plist"
done
printf '<plist><dict></dict></plist>\n' > "$SESSION_AGENTS_DIR/c.plist"
wstub plutil << 'EOF'
for f; do :; done
awk '/<key>Label<\/key>/ { getline; sub(/.*<string>/, ""); sub(/<\/string>.*/, ""); print; found = 1 } END { exit !found }' "$f"
EOF
printf '\tdisabled services = {\n\t\t"a.agent" => disabled\n\t\t"b.agent" => disabled\n\t\t"xyz.daveynet.forgejo-runner" => enabled\n\t}\n' > "$T/lcw_disabled"
ci_watch() { CIRUNNER_HOME="$CH" NOW="$NOW" "$CW" "$@" 2>&1; }
: > "$T/calls"
echo 99 > "$T/loginwindow_pid"; echo 111 > "$T/runner_pid"; : > "$T/job_pid"
echo "enabled=1 rules=2 checked=$((NOW - 60))" > "$PF_STATUS_FILE"
out=$(ci_watch)
secs=$(printf '%s\n' "$out" | grep '^=== ' | tr '\n' '|')
[ "$secs" = "=== session ===|=== runner ===|=== job ===|=== firewall ===|=== caches ===|=== last 8 log lines ===|" ] \
  && ok "snapshot prints its sections in order" || fail "snapshot prints its sections in order -- got $secs"
check "snapshot shows the idle runner" grep -q 'idle' <<< "$out"
check "snapshot shows the log tail" grep -q 'task 7 repo is davey/tapback' <<< "$out"
# no cirunner session: say so, say what to do, keep the rest
: > "$T/loginwindow_pid"; out=$(ci_watch)
check "no session: says cirunner is not logged in" grep -q 'cirunner is not logged in' <<< "$out"
check "no session: says the runner cannot run" grep -q "runner can't run" <<< "$out"
check "no session: says how to fix it" grep -q 'fast user switching' <<< "$out"
check "no session: keeps the firewall section" grep -q '=== firewall ===' <<< "$out"
# two runner processes, none
echo 99 > "$T/loginwindow_pid"; printf '111\n112\n' > "$T/runner_pid"; out=$(ci_watch)
check "two runners: warns" grep -q 'WARNING: 2 forgejo-runner processes' <<< "$out"
: > "$T/runner_pid"; out=$(ci_watch)
check "no runner: warns it is not running" grep -q 'WARNING: no forgejo-runner process' <<< "$out"
# the running job, with its repo from the log
echo 111 > "$T/runner_pid"; echo 222 > "$T/job_pid"; out=$(ci_watch)
check "job: shows the task and its repo" grep -Eq 'task 7 +davey/tapback' <<< "$out"
# the firewall line
echo "enabled=1 rules=2 checked=$((NOW - 60))" > "$PF_STATUS_FILE";   check "firewall: loaded" grep -q 'firewall: loaded' <<< "$(ci_watch)"
echo "enabled=1 rules=2 checked=$((NOW - 1200))" > "$PF_STATUS_FILE"; check "firewall: stale status is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
echo "enabled=0 rules=2 checked=$NOW" > "$PF_STATUS_FILE";            check "firewall: disabled is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
echo "enabled=1 rules=1 checked=$NOW" > "$PF_STATUS_FILE";            check "firewall: one rule is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
echo "enabled=1 rules= checked=$NOW" > "$PF_STATUS_FILE"; check "firewall: empty rules value is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
echo "enabled=1 rules=2 checked=$((NOW + 600))" > "$PF_STATUS_FILE"; check "firewall: future timestamp is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
rm -f "$PF_STATUS_FILE";                                               check "firewall: no status file is MISSING" grep -q 'firewall: MISSING' <<< "$(ci_watch)"
# the sandbox line, under the firewall line: on only when launchd's loaded job
# starts the runner under sandbox-exec with the profile, only root can change
# the profile, and the kernel says each runner process is sandboxed
out=$(ci_watch)
check "sandbox: on" grep -qx '  sandbox: on' <<< "$out"
check "sandbox: the line follows the firewall line" bash -c 'grep -A1 "^  firewall:" <<< "$1" | grep -q "^  sandbox:"' _ "$out"
check "sandbox: asks launchd for the loaded runner job" grep -qx 'launchctl print gui/502/xyz.daveynet.forgejo-runner' "$T/calls"
check "sandbox: asks the kernel about the runner's pid" grep -qx 'kernel asked about 111' "$T/calls"
# The plist on disk is not what runs: launchd's job is.
rm -f "$RP"
check "sandbox: on from launchd's job, with no plist on disk" grep -qx '  sandbox: on' <<< "$(ci_watch)"
sed "s|/etc/ci-runner.sb|$SANDBOX_PROFILE_FILE|" "$R/xyz.daveynet.forgejo-runner.plist" > "$RP"
lcw_job /opt/homebrew/bin/forgejo-runner /opt/homebrew/bin/forgejo-runner daemon --config /x/config.yml
check "sandbox: OFF when launchd's job runs forgejo-runner directly, whatever the plist on disk says" \
  grep -q "sandbox: OFF (launchd does not start the runner with /usr/bin/sandbox-exec -f " <<< "$(ci_watch)"
# A Program key: launchd runs it, not the first argument.
lcw_job /opt/homebrew/bin/forgejo-runner /usr/bin/sandbox-exec -f "$SANDBOX_PROFILE_FILE" /opt/homebrew/bin/forgejo-runner daemon
check "sandbox: OFF when launchd's program is not sandbox-exec (a Program key)" \
  grep -q "sandbox: OFF (launchd does not start the runner with /usr/bin/sandbox-exec -f " <<< "$(ci_watch)"
lcw_job /usr/bin/sandbox-exec /usr/bin/sandbox-exec -f "$T/other.sb" /opt/homebrew/bin/forgejo-runner daemon
check "sandbox: OFF when launchd's job names another profile" \
  grep -q "sandbox: OFF (launchd does not start the runner with /usr/bin/sandbox-exec -f " <<< "$(ci_watch)"
# launchd has no runner job: with no forgejo-runner running nothing runs jobs
# (stopped, or cirunner not logged in), which is not OFF; with one running, a
# runner launchd did not start cannot be checked, which is
rm -f "$T/lcw_print"
check "sandbox: OFF naming the pid when a runner runs that launchd has no job for" \
  grep -qx '  sandbox: OFF (launchd has no runner job, yet forgejo-runner runs as pid 111: a runner launchd did not start cannot be checked)' <<< "$(ci_watch)"
printf '111\n112\n' > "$T/runner_pid"
check "sandbox: OFF naming every such pid" grep -q 'sandbox: OFF (launchd has no runner job, yet forgejo-runner runs as pid 111 112: ' <<< "$(ci_watch)"
: > "$T/runner_pid"
out=$(ci_watch)
check "sandbox: not loaded, not OFF, when launchd has no runner job and none runs" \
  grep -qx '  sandbox: not loaded (no runner runs: stopped with ci-runner stop, or cirunner not logged in)' <<< "$out"
! grep -q 'sandbox: OFF' <<< "$out" && ok "sandbox: says nothing is OFF when nothing runs" || fail "sandbox: says nothing is OFF when nothing runs"
echo 111 > "$T/runner_pid"
lcw_job /usr/bin/sandbox-exec /usr/bin/sandbox-exec -f "$SANDBOX_PROFILE_FILE" /opt/homebrew/bin/forgejo-runner daemon --config /x/config.yml
echo 0 > "$T/kernel"
check "sandbox: OFF when the kernel says the runner is not sandboxed" grep -q 'sandbox: OFF (forgejo-runner pid 111 is not in a sandbox)' <<< "$(ci_watch)"
echo oops > "$T/kernel"
check "sandbox: OFF when the kernel cannot be asked" grep -q 'sandbox: OFF (cannot ask the kernel whether forgejo-runner pid 111 is sandboxed)' <<< "$(ci_watch)"
echo 1 > "$T/kernel"; printf '111\n112\n' > "$T/runner_pid"; echo 0 > "$T/kernel.112"
check "sandbox: OFF names the one runner of two that is not sandboxed" grep -q 'sandbox: OFF (forgejo-runner pid 112 is not in a sandbox)' <<< "$(ci_watch)"
rm -f "$T/kernel.112"; echo 111 > "$T/runner_pid"
ls_says -rw-r--r-- davey
check "sandbox: OFF when the profile is not root's" grep -q 'sandbox: OFF (.* is owned by davey, not root)' <<< "$(ci_watch)"
ls_says -rw-rw-r-- root
check "sandbox: OFF when the profile is group-writable" grep -q 'sandbox: OFF (.* is writable by group or others' <<< "$(ci_watch)"
ls_says -rw-r--rw- root
check "sandbox: OFF when the profile is writable by others" grep -q 'sandbox: OFF (.* is writable by group or others' <<< "$(ci_watch)"
ls_says -rw-r--r-- root
mv "$SANDBOX_PROFILE_FILE" "$T/ci-runner.sb.away"
check "sandbox: OFF when the profile is missing" grep -q 'sandbox: OFF (no profile file at ' <<< "$(ci_watch)"
mv "$T/ci-runner.sb.away" "$SANDBOX_PROFILE_FILE"
# agents from /Library/LaunchAgents: disabled for cirunner, or a warning naming each one that is not
out=$(ci_watch)
check "agents: says those in /Library/LaunchAgents are disabled" grep -q '^  agents: those in .* are disabled for cirunner' <<< "$out"
! grep -q 'WARNING: agents' <<< "$out" && ok "agents: no warning when all are disabled" || fail "agents: no warning when all are disabled"
check "agents: asks launchd for cirunner's disabled list" grep -qx 'launchctl print-disabled gui/502' "$T/calls"
printf '\tdisabled services = {\n\t\t"a.agent" => disabled\n\t\t"b.agent" => enabled\n\t}\n' > "$T/lcw_disabled"
out=$(ci_watch)
grep -q "WARNING: agents from $SESSION_AGENTS_DIR enabled in cirunner's session, outside the sandbox: b.agent; re-run setup-cirunner.sh" <<< "$out" \
  && ok "agents: warns naming the one that is not disabled, and only it" || { fail "agents: warns naming the one that is not disabled, and only it"; note "$(grep agents <<< "$out")"; }
mv "$T/lcw_disabled" "$T/lcw_disabled.away"
check "agents: says so when launchd's list cannot be read" grep -q '^  agents: cannot read which' <<< "$(ci_watch)"
mv "$T/lcw_disabled.away" "$T/lcw_disabled"
# the prune keeps skipping
echo 2 > "$CH/.local/share/forgejo-runner/.prune-state"
! grep -q 'cache prune skipped' <<< "$(ci_watch)" && ok "prune: no warning at 2 skips" || fail "prune: no warning at 2 skips"
echo 3 > "$CH/.local/share/forgejo-runner/.prune-state"
check "prune: warns at 3 skips" grep -q 'WARNING: cache prune skipped 3 times in a row' <<< "$(ci_watch)"
# A FIFO a job leaves at .prune-state: reading it would hang the snapshot.
rm -f "$CH/.local/share/forgejo-runner/.prune-state"; mkfifo "$CH/.local/share/forgejo-runner/.prune-state"
if finishes 10 ci_watch; then
  grep -q '=== last 8 log lines ===' "$T/finishes.out" && ! grep -q 'cache prune skipped' "$T/finishes.out" \
    && ok "prune: a FIFO at .prune-state does not hang the snapshot" || fail "prune: a FIFO at .prune-state does not hang the snapshot"
else
  fail "prune: a FIFO at .prune-state does not hang the snapshot -- still running after 10 s"
  unblock "$CH/.local/share/forgejo-runner/.prune-state"
fi
rm -f "$CH/.local/share/forgejo-runner/.prune-state"
# history
[ "$(ci_watch history | grep -c 'davey/tapback')" -eq 2 ] && ok "history lists the tasks" || fail "history lists the tasks"
# sudo refused
mkstub sudo 'exit 1'
out=$(ci_watch)
check "sudo refused: one line says so" grep -q "cannot read cirunner's files" <<< "$out"
check "sudo refused: sandbox is OFF, launchd cannot be asked" grep -q 'sandbox: OFF (cannot ask launchd ' <<< "$out"
: > "$T/runner_pid"
check "sudo refused: OFF even with no runner running, never not loaded" grep -q 'sandbox: OFF (cannot ask launchd ' <<< "$(ci_watch)"
echo 111 > "$T/runner_pid"
check "sudo refused: agents cannot be read" grep -q '^  agents: cannot read which' <<< "$out"
mkstub sudo 'shift 3; exec "$@"'
rm -f "$T/bin/ls" "$T/bin/plutil" "$T/bin/fakepy"
unset CIWATCH_PYTHON SESSION_AGENTS_DIR

# --- ci-runner ----------------------------------------------------------------
section "ci-runner"
CRN="$PWD/os/macos/home/.local/bin/ci-runner"
mkstub id 'echo 502'
LABEL=xyz.daveynet.forgejo-runner
SVC=gui/502/$LABEL
# The runner is loaded; sleep is a stub, so a drain's wait takes no time.
lcstub; : > "$T/lc/loaded"
mkstub sleep 'exit 0'
crn() { DRAIN_MAX_SEC="${DRAIN_MAX_SEC:-60}" DRAIN_POLL_SEC=10 "$CRN" "$@" 2>&1; }
# at <pattern>: the line number of the first call matching it, else nothing.
at() { grep -n -x -- "$1" "$T/calls" | head -1 | cut -d: -f1; }
# stop: disable, SIGTERM through launchd, wait until launchd shows no pid, then bootout
printf '%s\n' 4242 4242 4242 '' > "$T/lc/pids"
: > "$T/calls"; out=$(crn stop); rc=$?
[ "$rc" -eq 0 ] && ok "stop exits 0" || fail "stop exits 0 -- got $rc"
d=$(at "launchctl disable $SVC"); k=$(at "launchctl kill TERM $SVC"); b=$(at "launchctl bootout $SVC")
[ -n "$d" ] && [ -n "$k" ] && [ -n "$b" ] && [ "$d" -lt "$k" ] && [ "$k" -lt "$b" ] \
  && ok "stop disables, sends SIGTERM through launchd, then boots out" || fail "stop disables, sends SIGTERM through launchd, then boots out"
[ "$(grep -c '^launchctl print' "$T/calls")" -eq 4 ] && [ "$(sed -n "${k},${b}p" "$T/calls" | grep -c '^launchctl print')" -eq 3 ] \
  && ok "stop boots out only once launchd shows no pid" || fail "stop boots out only once launchd shows no pid"
check "stop says a running job finishes first" grep -q 'a running job finishes first' <<< "$out"
check "stop says when the runner exited" grep -q 'the runner exited after 20s' <<< "$out"
check "stop shows its progress while it waits" grep -q 'still waiting for the job: 30s' <<< "$(printf '%s\n' 4242 4242 4242 4242 '' > "$T/lc/pids"; crn stop)"
# nothing running: no signal
echo '' > "$T/lc/pids"; : > "$T/calls"; crn stop > /dev/null
! grep -q '^launchctl kill' "$T/calls" && grep -qx "launchctl bootout $SVC" "$T/calls" \
  && ok "stop sends no signal when the runner is not running" || fail "stop sends no signal when the runner is not running"
# a runner that does not exit: stop gives up after DRAIN_MAX_SEC, says so, boots out anyway
echo 4242 > "$T/lc/pids"; : > "$T/calls"; out=$(DRAIN_MAX_SEC=30 crn stop); rc=$?
[ "$rc" -eq 0 ] && grep -q 'still running after 30s' <<< "$out" && grep -q 'kills it, and its job, within 60 s' <<< "$out" && grep -qx "launchctl bootout $SVC" "$T/calls" \
  && ok "stop gives up after DRAIN_MAX_SEC, says the job is cut off, and boots out" || { fail "stop gives up after DRAIN_MAX_SEC, says the job is cut off, and boots out"; note "$out"; }
# start: not loaded -> enable, bootstrap
rm -f "$T/lc/loaded"; echo '' > "$T/lc/pids"; : > "$T/calls"; crn start > /dev/null; rc=$?
[ "$rc" -eq 0 ] && ok "start exits 0" || fail "start exits 0 -- got $rc"
e=$(at "launchctl enable $SVC"); b=$(at "launchctl bootstrap gui/502 /Users/cirunner/Library/LaunchAgents/$LABEL.plist")
[ -n "$e" ] && [ -n "$b" ] && [ "$e" -lt "$b" ] && ok "start enables, then bootstraps" || fail "start enables, then bootstraps"
# start: loaded (bootstrap fails) -> kickstart, which starts a drained runner
: > "$T/lc/loaded"; echo 5 > "$T/lc/bootstrap_rc"; : > "$T/calls"; out=$(crn start); rc=$?
[ "$rc" -eq 0 ] && grep -qx "launchctl kickstart $SVC" "$T/calls" && ! grep -q 'Bootstrap failed' <<< "$out" \
  && ok "start kickstarts a loaded runner (a drained one stays down until then), hiding bootstrap's expected error" \
  || fail "start kickstarts a loaded runner (a drained one stays down until then), hiding bootstrap's expected error"
rm -f "$T/lc/loaded"; : > "$T/calls"; out=$(crn start); rc=$?
[ "$rc" -ne 0 ] && grep -q 'Bootstrap failed: 5: Input/output error' <<< "$out" && grep -q 'is cirunner logged in?' <<< "$out" \
  && ok "start fails when bootstrap fails and it is not loaded, showing bootstrap's error" \
  || { fail "start fails when bootstrap fails and it is not loaded, showing bootstrap's error"; note "$out"; }
# restart: drain, then kickstart the loaded job (no bootout)
: > "$T/lc/loaded"; printf '%s\n' 4242 4242 '' > "$T/lc/pids"; : > "$T/calls"; out=$(crn restart); rc=$?
[ "$rc" -eq 0 ] && ok "restart exits 0" || fail "restart exits 0 -- got $rc"
k=$(at "launchctl kill TERM $SVC"); s=$(at "launchctl kickstart $SVC")
[ -n "$k" ] && [ -n "$s" ] && [ "$k" -lt "$s" ] && ! grep -q '^launchctl bootout' "$T/calls" \
  && ok "restart sends SIGTERM, waits, then kickstarts (no bootout)" || fail "restart sends SIGTERM, waits, then kickstarts (no bootout)"
check "restart says a running job finishes first" grep -q 'a running job finishes first' <<< "$out"
# restart that gives up: exits 1, starts nothing
echo 4242 > "$T/lc/pids"; : > "$T/calls"; out=$(DRAIN_MAX_SEC=30 crn restart); rc=$?
[ "$rc" -eq 1 ] && ! grep -q '^launchctl kickstart' "$T/calls" && grep -q 'run ci-runner start' <<< "$out" \
  && ok "restart that gives up exits 1 and says to start it later" || fail "restart that gives up exits 1 and says to start it later"
rm -f "$T/lc/bootstrap_rc" "$T/bin/sleep"; echo '' > "$T/lc/pids"
: > "$T/calls"; "$CRN" status > /dev/null 2>&1
grep -q "^launchctl print gui/502/$LABEL$" "$T/calls" && ok "status runs launchctl print" || fail "status runs launchctl print"
! grep -Eq '^launchctl (enable|disable|bootout|bootstrap|kill|kickstart)' "$T/calls" && ok "status is read-only" || fail "status is read-only"
grep -q 'task 7 repo is' <<< "$(CIRUNNER_HOME="$CH" "$CRN" logs 2>&1)" && ok "logs prints the runner log" || fail "logs prints the runner log"
out=$("$CRN" bogus 2>&1); rc=$?
[ "$rc" -eq 2 ] && grep -q '^usage:' <<< "$out" && ok "unknown argument exits 2 with usage" || fail "unknown argument exits 2 with usage"
mkstub id 'exit 1'
out=$("$CRN" status 2>&1); rc=$?
[ "$rc" -eq 1 ] && [ "$(wc -l <<< "$out" | tr -d ' ')" -eq 1 ] && ok "no cirunner user: one line, exit 1" || fail "no cirunner user: one line, exit 1"

# --- setup functions ------------------------------------------------------------
# setup-cirunner.sh, sourced, only defines its functions. Each case here sources
# it in a subshell (it sets -euo pipefail), runs one function with stubs, and
# leaves its output in $T/setup.out.
section "setup functions"
# shellcheck disable=SC1090 # the setup script, by its path
sh_run() { ( hash -r; . "$SETUP" && set +eu +o pipefail && eval "$1" ) > "$T/setup.out" 2>&1; }
: > "$T/calls"; sh_run 'true'; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$T/calls" ] && [ ! -s "$T/setup.out" ] \
  && ok "setup: sourced, it runs nothing" || fail "setup: sourced, it runs nothing -- rc $rc, $(head -3 "$T/setup.out")"
# The profile lets jobs write inside Library/Caches and Library/Developer but not
# create them, so the setup script does, before Library/LaunchAgents.
sh_run 'printf "%s\n" "${CI_DIRS[@]}"'
[ "$(grep -n -x -e Library -e Library/Caches -e Library/Developer -e Library/LaunchAgents "$T/setup.out" | cut -d: -f2 | tr '\n' ' ')" = "Library Library/Caches Library/Developer Library/LaunchAgents " ] \
  && ok "setup: creates Library/Caches and Library/Developer, after Library" || { fail "setup: creates Library/Caches and Library/Developer, after Library"; note "$(tr '\n' ' ' < "$T/setup.out")"; }

# put: content lands through a mktemp file renamed over the target, never
# through a link a job left at the target or at the old fixed name <target>.new.
mkstub sudo 'shift 2; exec "$@"'
PUTH="$T/puthome"; mkdir -p "$PUTH" "$T/put-dir"
echo sentinel > "$T/put-sentinel"
ln -s "$T/put-sentinel" "$PUTH/config.yml.new"
ln -s "$T/put-sentinel" "$PUTH/config.yml"
sh_run 'CI_HOME="$PUTH"; printf "rendered\n" | put 600 "$PUTH/config.yml"'; rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$T/put-sentinel")" = sentinel ] && [ ! -L "$PUTH/config.yml" ] && [ "$(cat "$PUTH/config.yml")" = rendered ] \
  && [ "$(ls -l "$PUTH/config.yml" | cut -c1-10)" = "-rw-------" ] \
  && ok "setup: put writes over a planted link, mode 600, never through it or a fixed temp name" \
  || { fail "setup: put writes over a planted link, mode 600, never through it or a fixed temp name"; note "$(head -3 "$T/setup.out")"; }
ln -s "$T/put-dir" "$PUTH/agent.plist"
sh_run 'CI_HOME="$PUTH"; printf "rendered\n" | put 644 "$PUTH/agent.plist"'
[ -z "$(ls -A "$T/put-dir")" ] && [ ! -L "$PUTH/agent.plist" ] && [ -f "$PUTH/agent.plist" ] \
  && ok "setup: put writes over a link to a directory, not into the directory" || fail "setup: put writes over a link to a directory, not into the directory"
[ -z "$(find "$PUTH" -name '*.??????')" ] && ok "setup: put leaves no temp file behind" || fail "setup: put leaves no temp file behind"

# install_files: every rendered file is checked (sudoers, pf anchor, profile)
# before any is installed; a failed check installs nothing.
for c in visudo install; do mkstub "$c" ''; done
mkstub pfctl ''
mkstub sandbox-exec ''
: > "$T/calls"; sh_run 'install_files "$R" "$CR"'; rc=$?
lastcheck=$(grep -n -E '^(visudo|pfctl|sandbox-exec) ' "$T/calls" | tail -1 | cut -d: -f1)
firstinstall=$(grep -n '^install ' "$T/calls" | head -1 | cut -d: -f1)
[ "$rc" -eq 0 ] && [ -n "$lastcheck" ] && [ -n "$firstinstall" ] && [ "$lastcheck" -lt "$firstinstall" ] \
  && ok "setup: checks the rendered files before installing any" || { fail "setup: checks the rendered files before installing any"; note "rc $rc; $(tr '\n' ';' < "$T/calls")"; }
check "setup: checks the rendered pf anchor with pfctl -n" grep -qx "pfctl -a com.apple/900.ci-runner -nf $R/ci-runner.pf" "$T/calls"
check "setup: loads the rendered profile, not the installed one" grep -qx "sandbox-exec -f $R/ci-runner.sb /usr/bin/true" "$T/calls"
mkstub pfctl 'echo "ci-runner.pf:1: syntax error" >&2; exit 1'
: > "$T/calls"; sh_run 'install_files "$R" "$CR"'; rc=$?
[ "$rc" -eq 1 ] && ! grep -q '^install ' "$T/calls" && grep -q 'the rendered pf anchor fails pfctl -n' "$T/setup.out" && grep -q 'syntax error' "$T/setup.out" \
  && ok "setup: a pf anchor that fails pfctl -n stops it, with pfctl's error, before any install" \
  || { fail "setup: a pf anchor that fails pfctl -n stops it, with pfctl's error, before any install"; note "$(head -3 "$T/setup.out")"; }
mkstub pfctl ''
mkstub sandbox-exec 'exit 1'
: > "$T/calls"; sh_run 'install_files "$R" "$CR"'; rc=$?
[ "$rc" -eq 1 ] && ! grep -q '^install ' "$T/calls" && grep -q 'cannot load the rendered sandbox profile' "$T/setup.out" \
  && ok "setup: a profile that does not load stops it before any install" || fail "setup: a profile that does not load stops it before any install"

# reload: the runner is drained (SIGTERM, wait for no pid) before its bootout
# and bootstrap; the other agents are not signalled.
lcstub; : > "$T/lc/loaded"
printf '%s\n' 4242 4242 4242 '' > "$T/lc/pids"
: > "$T/calls"; sh_run 'DRAIN_POLL_SEC=0; reload gui/502 xyz.daveynet.forgejo-runner /p.plist'; rc=$?
k=$(grep -n -x 'launchctl kill TERM gui/502/xyz.daveynet.forgejo-runner' "$T/calls" | cut -d: -f1)
b=$(grep -n -x 'launchctl bootout --wait gui/502/xyz.daveynet.forgejo-runner' "$T/calls" | cut -d: -f1)
s=$(grep -n -x 'launchctl bootstrap gui/502 /p.plist' "$T/calls" | head -1 | cut -d: -f1)
[ "$rc" -eq 0 ] && [ -n "$k" ] && [ -n "$b" ] && [ -n "$s" ] && [ "$k" -lt "$b" ] && [ "$b" -lt "$s" ] \
  && [ "$(sed -n "${k},${b}p" "$T/calls" | grep -c '^launchctl print')" -ge 2 ] \
  && ok "setup: reload drains the runner, waits for it to exit, then boots out and bootstraps" \
  || { fail "setup: reload drains the runner, waits for it to exit, then boots out and bootstraps"; note "$(tr '\n' ';' < "$T/calls")"; }
check "setup: reload says a running job finishes first" grep -q 'a running job finishes first' "$T/setup.out"
echo '' > "$T/lc/pids"; : > "$T/calls"; sh_run 'reload gui/502 xyz.daveynet.ci-awake /a.plist'
! grep -q '^launchctl kill' "$T/calls" && grep -qx 'launchctl bootout --wait gui/502/xyz.daveynet.ci-awake' "$T/calls" \
  && ok "setup: reload sends no SIGTERM to the other agents" || fail "setup: reload sends no SIGTERM to the other agents"
# a runner loaded from an older plist (KeepAlive true) is restarted by launchd
# when it exits: the new pid ends the wait at once, not after 31 minutes
printf '%s\n' 4242 4242 5555 > "$T/lc/pids"; : > "$T/calls"
if finishes 15 sh_run 'DRAIN_POLL_SEC=1; reload gui/502 xyz.daveynet.forgejo-runner /p.plist' \
  && grep -q 'launchd started the runner again (pid 5555)' "$T/setup.out" && grep -qx 'launchctl bootstrap gui/502 /p.plist' "$T/calls"; then
  ok "setup: reload stops waiting when launchd restarts the runner (an older KeepAlive true plist)"
else
  fail "setup: reload stops waiting when launchd restarts the runner (an older KeepAlive true plist)"
fi

# disable_session_agents: every labelled agent in /Library/LaunchAgents is
# disabled for cirunner's session (listing what it did), and a loaded one
# unloaded; one with no Label never loads and is left alone.
LA="$T/session-agents"; mkdir -p "$LA"
for a in a b; do
  printf '<plist><dict><key>Label</key>\n<string>%s.agent</string></dict></plist>\n' "$a" > "$LA/$a.plist"
done
printf '<plist><dict></dict></plist>\n' > "$LA/c.plist"
wstub plutil << 'EOF'
for f; do :; done
awk '/<key>Label<\/key>/ { getline; sub(/.*<string>/, ""); sub(/<\/string>.*/, ""); print; found = 1 } END { exit !found }' "$f"
EOF
lcstub; echo gui/502/b.agent > "$T/lc/loaded"
printf '\tdisabled services = {\n\t\t"a.agent" => disabled\n\t}\n' > "$T/lc/disabled"
: > "$T/calls"; sh_run 'SESSION_AGENTS="$LA"; disable_session_agents gui/502'; rc=$?
[ "$rc" -eq 0 ] && grep -qx 'launchctl disable gui/502/b.agent' "$T/calls" && ! grep -q '^launchctl disable gui/502/a.agent' "$T/calls" \
  && ! grep -q 'c.agent\|disable gui/502/$' "$T/calls" \
  && ok "setup: disables each agent from /Library/LaunchAgents not yet disabled for cirunner" \
  || { fail "setup: disables each agent from /Library/LaunchAgents not yet disabled for cirunner"; note "$(tr '\n' ';' < "$T/calls")"; }
check "setup: unloads a loaded one" grep -qx 'launchctl bootout gui/502/b.agent' "$T/calls"
grep -q 'already disabled: a.agent' "$T/setup.out" && grep -q "disabled b.agent ($LA/b.plist)" "$T/setup.out" && grep -q "no Label, never loads: $LA/c.plist" "$T/setup.out" \
  && grep -qx '  unloaded b.agent' "$T/setup.out" \
  && ok "setup: lists what it disabled, what already was, what has no label, and what it unloaded" || { fail "setup: lists what it disabled, what already was, what has no label, and what it unloaded"; note "$(cat "$T/setup.out")"; }
# A disable that fails stops setup: left on, the agent runs outside the sandbox.
: > "$T/lc/disable_fail"; : > "$T/calls"; sh_run 'SESSION_AGENTS="$LA"; disable_session_agents gui/502'; rc=$?
[ "$rc" -eq 1 ] && grep -q 'STOP: cannot disable b.agent in gui/502' "$T/setup.out" && ! grep -q '^launchctl bootout' "$T/calls" \
  && ok "setup: stops, naming the label and domain, when a disable fails" || { fail "setup: stops, naming the label and domain, when a disable fails"; note "$(cat "$T/setup.out")"; }
rm -f "$T/lc/disable_fail"
# A bootout that fails stops setup if the agent is still loaded, and not if it is gone.
echo loaded > "$T/lc/bootout_fail"; : > "$T/calls"; sh_run 'SESSION_AGENTS="$LA"; disable_session_agents gui/502'; rc=$?
[ "$rc" -eq 1 ] && grep -q 'STOP: cannot unload b.agent from gui/502' "$T/setup.out" && ! grep -q 'unloaded b.agent' "$T/setup.out" \
  && ok "setup: stops when a bootout fails and the agent is still loaded" || { fail "setup: stops when a bootout fails and the agent is still loaded"; note "$(cat "$T/setup.out")"; }
echo gone > "$T/lc/bootout_fail"; : > "$T/calls"; sh_run 'SESSION_AGENTS="$LA"; disable_session_agents gui/502'; rc=$?
[ "$rc" -eq 0 ] && grep -q 'b.agent is no longer loaded' "$T/setup.out" && ! grep -q 'unloaded b.agent' "$T/setup.out" \
  && ok "setup: carries on, without claiming it unloaded it, when a failed bootout left the agent gone" \
  || { fail "setup: carries on, without claiming it unloaded it, when a failed bootout left the agent gone"; note "$(cat "$T/setup.out")"; }
rm -f "$T/lc/bootout_fail"

# connect: settles the runner's uuid and token before config.yml is rendered.
# From an old .runner (migration), from config.yml and the token file (rerun),
# or asked for (fresh install). It never prints the token or the uuid.
sh_run 'render_config 0123abcd-0000-4000-8000-00000000abcd'
check "setup: render_config puts the uuid it is given in the connection" grep -qx '      uuid: 0123abcd-0000-4000-8000-00000000abcd' "$T/setup.out"
# plutil-json stands in for plutil -extract <key> raw -o - <file> on JSON.
wstub plutil-json << 'EOF'
src=$6; [ "$src" = - ] && src=/dev/stdin
v=$(sed -n "s/.*\"$2\": *\"\([^\"]*\)\".*/\1/p" "$src")
[ -n "$v" ] || { echo "$6: Could not extract value, error: No value at that key path or invalid key path: $2" >&2; exit 1; }
printf '%s\n' "$v"
EOF
RH="$T/rhome"; mkdir -p "$RH"
U1=0123abcd-0000-4000-8000-00000000abcd; TK1=Tok3nValue9
U2=89abcdef-1111-4222-8333-444455556666; TK2=T0kenTwo
reset_rh() { rm -f "$RH/.runner" "$RH/token" "$RH/config.yml" "$T/uuid"; : > "$T/calls"; }
runner_json() { printf '{"WARNING":"w","id":7,"uuid":"%s","name":"macos-mbp-m2max","token":"%s","address":"https://forge.daveynet.xyz/","labels":["macos:host"]}\n' "$U1" "$TK1" > "$RH/.runner"; }
config_uuid() { printf 'server:\n  connections:\n    forge:\n      url: https://forge.daveynet.xyz/\n      uuid: %s\n' "$1" > "$RH/config.yml"; }
conn() { sh_run 'CI_HOME="$RH"; RUNNER_FILE="$RH/.runner"; TOKEN_FILE="$RH/token"; CI_CONFIG="$RH/config.yml"; PLUTIL="$T/bin/plutil-json"; connect && echo "$RUNNER_UUID" > "$T/uuid"'; }
mode() { ls -l "$1" 2> /dev/null | cut -c1-10; }

reset_rh; runner_json; conn < /dev/null; rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$T/uuid" 2> /dev/null)" = "$U1" ] && [ "$(cat "$RH/token" 2> /dev/null)" = "$TK1" ] \
  && [ "$(mode "$RH/token")" = "-rw-------" ] && [ -f "$RH/.runner" ] \
  && ok "setup: moves .runner's uuid and token into a connection, token file mode 600" \
  || { fail "setup: moves .runner's uuid and token into a connection, token file mode 600"; note "rc $rc; $(head -3 "$T/setup.out")"; }
! grep -q -e "$TK1" -e "$U1" "$T/setup.out" && ok "setup: prints neither the token nor the uuid it moves" || fail "setup: prints neither the token nor the uuid it moves"
check "setup: moving .runner over reads it with plutil" grep -q "^plutil-json -extract token raw -o - -$" "$T/calls"
! grep -q 'register' "$T/calls" && ok "setup: registers nothing" || fail "setup: registers nothing"

reset_rh; printf '{"uuid":"%s","name":"n"}\n' "$U1" > "$RH/.runner"; conn < /dev/null; rc=$?
[ "$rc" -eq 1 ] && grep -q 'STOP' "$T/setup.out" && [ ! -e "$RH/token" ] && [ -f "$RH/.runner" ] && ! grep -q "$U1" "$T/setup.out" \
  && ok "setup: a .runner without a token stops, keeping .runner and writing no token file" \
  || { fail "setup: a .runner without a token stops, keeping .runner and writing no token file"; note "rc $rc; $(head -3 "$T/setup.out")"; }

reset_rh; printf '%s\n' "$TK1" > "$RH/token"; config_uuid "$U1"; conn < /dev/null; rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$T/uuid" 2> /dev/null)" = "$U1" ] && ! grep -q 'UUID' "$T/setup.out" && [ "$(cat "$RH/token")" = "$TK1" ] \
  && ! grep -q -e "$TK1" -e "$U1" "$T/setup.out" \
  && ok "setup: with a token file and a uuid in config.yml, connect asks nothing" \
  || { fail "setup: with a token file and a uuid in config.yml, connect asks nothing"; note "rc $rc; $(head -3 "$T/setup.out")"; }

# A job can edit config.yml: a uuid that is not one is not carried into the YAML.
reset_rh; printf '%s\n' "$TK1" > "$RH/token"; config_uuid 'x; rm'; conn < /dev/null; rc=$?
[ "$rc" -eq 1 ] && grep -q 'UUID (not shown):' "$T/setup.out" && grep -q 'STOP' "$T/setup.out" && [ ! -e "$T/uuid" ] \
  && ok "setup: a malformed uuid in config.yml is not reused; it asks instead" \
  || { fail "setup: a malformed uuid in config.yml is not reused; it asks instead"; note "rc $rc; $(head -3 "$T/setup.out")"; }

RN=$(sed -n 's/^RUNNER_NAME=//p' "$SETUP")
reset_rh; conn <<< "$U2
$TK2"; rc=$?
[ "$rc" -eq 0 ] && [ "$(cat "$T/uuid" 2> /dev/null)" = "$U2" ] && [ "$(cat "$RH/token" 2> /dev/null)" = "$TK2" ] && [ "$(mode "$RH/token")" = "-rw-------" ] \
  && grep -qF 'https://forge.daveynet.xyz/admin/actions/runners' "$T/setup.out" && [ -n "$RN" ] && grep -qF "name it $RN," "$T/setup.out" \
  && ok "setup: with nothing, connect asks for the uuid and token and saves the token" \
  || { fail "setup: with nothing, connect asks for the uuid and token and saves the token"; note "rc $rc; $(head -4 "$T/setup.out")"; }
! grep -qF "$TK2" "$T/setup.out" && ok "setup: does not echo the token it is given" || fail "setup: does not echo the token it is given"

reset_rh; conn <<< "$TK1
$TK1"; rc=$?
[ "$rc" -eq 1 ] && [ ! -e "$RH/token" ] && ! grep -qF "$TK1" "$T/setup.out" \
  && ok "setup: a token pasted as the uuid stops without echoing it" \
  || { fail "setup: a token pasted as the uuid stops without echoing it"; note "rc $rc; $(head -4 "$T/setup.out")"; }

reset_rh; conn <<< "$U2
bad token!"; rc=$?
[ "$rc" -eq 1 ] && [ ! -e "$RH/token" ] && ! grep -qF 'bad token!' "$T/setup.out" \
  && ok "setup: a token with other characters stops without echoing it" \
  || { fail "setup: a token with other characters stops without echoing it"; note "rc $rc; $(head -4 "$T/setup.out")"; }

# Under a terminal, which echoes what is typed unless read -s turns that off,
# neither the uuid nor the token appears on screen. Needs python3 for a pty.
if command -v python3 > /dev/null 2>&1; then
  on_tty() { # on_tty <answer>...: run connect on a pty, answering each prompt in turn
    python3 -I - "$SETUP" "$RH" "$@" << 'EOF'
import os, pty, select, sys, termios, time
setup, home, answers = sys.argv[1], sys.argv[2], sys.argv[3:]
# read -s turns echo off only after the prompt is printed: an answer sent
# sooner would be echoed. Wait for that, up to 5 s; a read without -s never
# turns it off, so its answer is still sent, and echoed, and the test fails.
def echo_off():
    end = time.time() + 5
    while time.time() < end and termios.tcgetattr(fd)[3] & termios.ECHO:
        time.sleep(0.01)
prompts = [b"UUID (not shown):", b"Token (not shown):"]
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", '. "$1" && CI_HOME=$2 && RUNNER_FILE=$2/.runner && TOKEN_FILE=$2/token && CI_CONFIG=$2/config.yml && connect', "connect", setup, home])
out, sent, deadline = b"", 0, time.time() + 20
while time.time() < deadline:
    if not select.select([fd], [], [], 0.5)[0]:
        continue
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
    while sent < len(answers) and sent < len(prompts) and prompts[sent] in out:
        echo_off()
        os.write(fd, answers[sent].encode() + b"\n")
        sent += 1
_, status = os.waitpid(pid, 0)
sys.stdout.write(out.decode(errors="replace"))
sys.exit(os.waitstatus_to_exitcode(status))
EOF
  }
  reset_rh; out=$(on_tty "$TK1"); rc=$?
  [ "$rc" -eq 1 ] && grep -q 'UUID (not shown):' <<< "$out" && ! grep -qF "$TK1" <<< "$out" \
    && ok "setup: on a terminal, a token pasted as the uuid is not echoed" \
    || { fail "setup: on a terminal, a token pasted as the uuid is not echoed"; note "rc $rc; $(tr '\r\n' '  ' <<< "$out" | cut -c1-300)"; }
  reset_rh; out=$(on_tty "$U2" "$TK2"); rc=$?
  [ "$rc" -eq 0 ] && [ "$(cat "$RH/token" 2> /dev/null)" = "$TK2" ] && ! grep -qF -e "$U2" -e "$TK2" <<< "$out" \
    && ok "setup: on a terminal, neither the uuid nor the token typed is echoed" \
    || { fail "setup: on a terminal, neither the uuid nor the token typed is echoed"; note "rc $rc; $(tr '\r\n' '  ' <<< "$out" | cut -c1-300)"; }
else
  skip "setup: prompts on a terminal -- no python3"
fi

# retire_runner_file: deletes .runner, which the runner will not start beside a
# connection, once config.yml holds the uuid moved from it.
ret() { sh_run 'CI_HOME="$RH"; RUNNER_FILE="$RH/.runner"; TOKEN_FILE="$RH/token"; CI_CONFIG="$RH/config.yml"; RUNNER_UUID="$U1"; retire_runner_file'; }
reset_rh; runner_json; config_uuid "$U1"; ret; rc=$?
[ "$rc" -eq 0 ] && [ ! -e "$RH/.runner" ] && ! grep -q "$U1" "$T/setup.out" \
  && ok "setup: deletes .runner once config.yml holds its uuid" || { fail "setup: deletes .runner once config.yml holds its uuid"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; runner_json; config_uuid "$U2"; ret; rc=$?
[ "$rc" -eq 1 ] && [ -f "$RH/.runner" ] && grep -q 'STOP' "$T/setup.out" \
  && ok "setup: keeps .runner when config.yml lacks its uuid" || { fail "setup: keeps .runner when config.yml lacks its uuid"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; echo sentinel > "$T/ret-sentinel"; ln -s "$T/ret-sentinel" "$RH/.runner"; config_uuid "$U1"; ret; rc=$?
[ "$rc" -eq 0 ] && [ ! -L "$RH/.runner" ] && [ "$(cat "$T/ret-sentinel")" = sentinel ] \
  && ok "setup: removes a link at .runner, not its target" || { fail "setup: removes a link at .runner, not its target"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; config_uuid "$U1"; ret; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$T/setup.out" ] && ok "setup: with no .runner, retire_runner_file does nothing" || fail "setup: with no .runner, retire_runner_file does nothing"

# A job can leave a FIFO where setup reads, and reading one waits for a writer
# forever. Each case runs under a 5-second limit and must end by itself.
within() { # within <seconds> <command...>: its status, or 143 once it is killed
  "${@:2}" & local pid=$! timer rc
  ( sleep "$1"; kill "$pid" 2> /dev/null ) & timer=$!
  wait "$pid"; rc=$?
  kill "$timer" 2> /dev/null; wait "$timer" 2> /dev/null
  return "$rc"
}
# unstick <file>...: release a reader still waiting on a FIFO, before it is deleted
unstick() { local f; for f; do [ -p "$f" ] && ( exec 3<> "$f" ) 2> /dev/null; done; }
conn_null() { conn < /dev/null; }
reset_rh; mkfifo "$RH/token"; config_uuid "$U1"; within 5 conn_null; rc=$?; unstick "$RH/token"
[ "$rc" -eq 1 ] && grep -q 'UUID (not shown):' "$T/setup.out" \
  && ok "setup: a FIFO at the token file does not stall connect; it asks instead" \
  || { fail "setup: a FIFO at the token file does not stall connect; it asks instead"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; printf '%s\n' "$TK1" > "$RH/token"; mkfifo "$RH/config.yml"; within 5 conn_null; rc=$?; unstick "$RH/config.yml"
[ "$rc" -eq 1 ] && grep -q 'UUID (not shown):' "$T/setup.out" \
  && ok "setup: a FIFO at config.yml does not stall connect; it asks instead" \
  || { fail "setup: a FIFO at config.yml does not stall connect; it asks instead"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; mkfifo "$RH/.runner"; within 5 conn_null; rc=$?; unstick "$RH/.runner"
[ "$rc" -eq 1 ] && grep -q 'STOP' "$T/setup.out" && [ -p "$RH/.runner" ] && [ ! -e "$RH/token" ] \
  && ok "setup: a FIFO at .runner does not stall connect; it stops, writing nothing" \
  || { fail "setup: a FIFO at .runner does not stall connect; it stops, writing nothing"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh; runner_json; mkfifo "$RH/config.yml"; within 5 ret; rc=$?; unstick "$RH/config.yml"
[ "$rc" -eq 1 ] && grep -q 'STOP' "$T/setup.out" && [ -f "$RH/.runner" ] \
  && ok "setup: a FIFO at config.yml does not stall retire_runner_file; it keeps .runner" \
  || { fail "setup: a FIFO at config.yml does not stall retire_runner_file; it keeps .runner"; note "rc $rc; $(head -3 "$T/setup.out")"; }
reset_rh
rm -f "$T/bin/sandbox-exec" "$T/bin/pfctl" "$T/bin/plutil" "$T/bin/plutil-json"

# --- install mode -------------------------------------------------------------
section "install mode"
# CI runs this file as root, so id is a stub that answers 501, and the root check
# must stop the script there. The stubs below cannot hold it past that check
# (install mode resets PATH to the system's first): they record, in $T/calls,
# that nothing but id ran. chmod is stubbed last; mkstub keeps using the chmod
# bash has hashed.
mkstub id 'echo 501'
for c in dscl sysadminctl dseditgroup dsmemberutil createhomedir launchctl visudo sudo install chown chmod; do
  mkstub "$c" 'exit 1'
done
mkdir -p "$T/tmp"
snap() { (cd "$T" && find . ! -path ./calls | sort); }
before=$(snap)
: > "$T/calls"
out=$(TMPDIR="$T/tmp" "$SETUP" 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "not root: exits 1" || fail "not root: exits 1 -- got $rc"
check "not root: says run with sudo" grep -q 'run with sudo' <<< "$out"
check "not root: asks id -u" grep -qx 'id -u' "$T/calls"
! grep -qv '^id ' "$T/calls" && ok "not root: runs nothing but id" || fail "not root: runs nothing but id -- $(tr '\n' ';' < "$T/calls")"
[ "$(snap)" = "$before" ] && ok "not root: changes nothing in \$T" || fail "not root: changes nothing in \$T"
out=$("$SETUP" --bogus 2>&1); rc=$?
[ "$rc" -eq 2 ] && grep -q '^usage:' <<< "$out" && ok "setup: unknown argument exits 2 with usage" || fail "setup: unknown argument exits 2 with usage -- got $rc"

# --- smoke workflow ------------------------------------------------------------
# .forgejo/workflows/macos-runner-smoke.yml is the runner's health check. The
# structure is checked from the parsed YAML; the Loopback, Sandbox and Awake
# steps run with stubs for the programs they ask (launchctl, crontab, hdiutil,
# installer, xcrun, pmset, pgrep) and, on macOS, under the rendered profile.
section "smoke workflow"
have_shellcheck=0; need shellcheck "shellcheck of the CI runner scripts" && have_shellcheck=1
SMOKE=".forgejo/workflows/macos-runner-smoke.yml"
S="$T/smoke"; mkdir -p "$S"
if [ ! -f "$SMOKE" ]; then
  fail "missing: $SMOKE"
elif ! python3 -c 'import yaml' 2> /dev/null; then
  if [ -n "${CI:-}" ]; then fail "PyYAML is missing, so $SMOKE went unchecked (CI must install python3-yaml)"
  else skip "smoke workflow -- PyYAML not installed"; fi
else
  # Writes each run: block to $S/<step name, lowercased, dashes>.sh and prints
  # one "ok|fail <TAB> message" line per structural check.
  cat > "$T/smoke.py" << 'PY'
import re, sys, yaml

doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
out = sys.argv[2]


def res(good, msg):
    print(("ok" if good else "fail") + "\t" + msg)


triggers = doc.get("on", doc.get(True))  # PyYAML reads a bare "on" as True
res(isinstance(triggers, dict) and list(triggers) == ["workflow_dispatch"], "triggered by workflow_dispatch only")
jobs = doc.get("jobs", {})
res(list(jobs) == ["smoke"], "one job, named smoke")
job = jobs.get("smoke", {})
res(job.get("runs-on") == "macos", "runs-on macos")
res(job.get("timeout-minutes") == 10, "timeout-minutes 10")
steps = job.get("steps", [])
want = ["Identity", "Home", "Loopback", "Cache write", "Cache save", "Cache remove",
        "Cache restore", "Cache verify", "Sandbox", "Awake", "Tools", "Git"]
got = [s.get("name") for s in steps]
missing = [n for n in want if n not in got]
res(not missing, "has the steps " + ", ".join(want) + (" -- missing " + ", ".join(missing) if missing else ""))
for s in steps:
    if "run" in s:
        slug = re.sub(r"\W+", "-", s["name"].lower()).strip("-")
        open("%s/%s.sh" % (out, slug), "w").write(s["run"])
    elif s["name"].startswith("Cache"):
        use = s.get("uses", "")
        kind = s["name"].split()[1]
        res(re.fullmatch(r"https://code\.forgejo\.org/actions/cache/%s@[0-9a-f]{40}" % kind, use) is not None,
            "%s: actions/cache/%s pinned by commit" % (s["name"], kind))
        res("github.run_id" in str(s.get("with", {}).get("key", "")), "%s: key holds github.run_id" % s["name"])
PY
  python3 "$T/smoke.py" "$SMOKE" "$S" > "$T/smoke.res" 2>&1 || { fail "smoke workflow parses"; note "$(head -5 "$T/smoke.res")"; }
  while IFS=$'\t' read -r verdict msg; do
    case "$verdict" in ok) ok "$msg" ;; fail) fail "$msg" ;; esac
  done < "$T/smoke.res"
  check "cache actions carry a version comment" grep -Eq '^ +uses: https://code\.forgejo\.org/actions/cache/(save|restore)@[0-9a-f]{40} # v4\.[0-9]+\.[0-9]+$' "$SMOKE"
  check "no checkout (the job needs no repository)" bash -c '! grep -q "actions/checkout" "$1"' _ "$SMOKE"

  for f in "$S"/*.sh; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    bash -n "$f" && ok "bash -n $b" || fail "bash -n $b"
    if [ "$have_shellcheck" -eq 1 ]; then
      shellcheck --severity=warning -s bash "$f" && ok "shellcheck $b" || fail "shellcheck $b"
    fi
  done

  # sstub <name> <body>: a stub that only the smoke steps see (PATH is set per run).
  mkdir -p "$T/sbin"
  sstub() { printf '#!/bin/bash\necho "%s $*" >> "%s/scalls"\n%s\n' "$1" "$T" "$2" > "$T/sbin/$1"; /bin/chmod +x "$T/sbin/$1"; }  # /bin/chmod: the install section stubs chmod on PATH
  # runstep <step> [<wrapper...>]: run a step with the runner's default shell
  # options, under a wrapper such as sandbox-exec when one is given.
  runstep() {
    local step="$1"; shift
    mkdir -p "$TR/smoketmp"
    PATH="$T/sbin:$PATH" TMPDIR="$TR/smoketmp" "$@" bash --noprofile --norc -e -o pipefail "$S/$step.sh" > "$T/step.out" 2>&1
  }

  # loopback: every connect must fail with EPERM, the sandbox's answer. Outside
  # a sandbox (here, and in CI) connects succeed, are refused or time out, so the
  # step fails; under the rendered profile (macOS only) it passes. LOOPBACK_PORTS
  # narrows the scan and LOOPBACK_SKIP_CONTROL drops the own-listener control.
  if [ -f "$S/loopback.sh" ] && need python3 "the loopback step"; then
    cat > "$T/listen.py" << 'PY'
import socket, time
socks = []
for _ in range(2):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(8)
    socks.append(s)
print(*[s.getsockname()[1] for s in socks], flush=True)
time.sleep(60)
PY
    python3 "$T/listen.py" > "$T/listen.out" 2>&1 &
    lpid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/listen.out" ] && break; sleep 0.25; done
    read -r lp1 lp2 < "$T/listen.out"
    free=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')

    LOOPBACK_PORTS="$free" runstep loopback; rc=$?
    [ "$rc" -ne 0 ] && grep -q "loopback: the runner is not sandboxed -- a connect to the job's own listener on 127.0.0.1:" "$T/step.out" \
      && ok "loopback: fails, not sandboxed, when its own listener does not answer EPERM" \
      || { fail "loopback: fails, not sandboxed, when its own listener does not answer EPERM"; note "$(head -3 "$T/step.out")"; }

    LOOPBACK_SKIP_CONTROL=1 LOOPBACK_PORTS="$lp1,$free,$lp2" runstep loopback; rc=$?
    [ "$rc" -ne 0 ] && grep -q "did not fail with EPERM on .* -- the sandbox lets the job reach them" "$T/step.out" \
      && grep -q " $lp1 (" "$T/step.out" && grep -q " $free (" "$T/step.out" && grep -q " $lp2 (" "$T/step.out" \
      && ok "loopback: fails naming every port that did not answer EPERM" \
      || { fail "loopback: fails naming every port that did not answer EPERM"; note "$(head -3 "$T/step.out")"; }

    if [ -n "$NO_SANDBOX" ]; then
      skip "loopback: under the rendered profile -- $NO_SANDBOX"
    else
      LOOPBACK_PORTS="$lp1,$free,$lp2" runstep loopback sandbox-exec -f "$R/ci-runner.sb"; rc=$?
      [ "$rc" -eq 0 ] && grep -q "dual-stack listener via .* all failed with EPERM" "$T/step.out" \
        && grep -q "connects to .* ports on 127.0.0.1 all failed with EPERM" "$T/step.out" \
        && ok "loopback: passes under the rendered profile" \
        || { fail "loopback: passes under the rendered profile -- rc $rc"; note "$(head -3 "$T/step.out")"; }
      # every address ifconfig lists, not only en0's: lo0's link-local one is always there
      grep -qF 'fe80::1%lo0' "$T/step.out" && ok "loopback: probes every address ifconfig lists (fe80::1%lo0 among them)" \
        || fail "loopback: probes every address ifconfig lists (fe80::1%lo0 among them)"
      # a profile with a hole for one listener: that port, and only that one, is named
      { cat "$R/ci-runner.sb"; printf '(allow network-outbound (remote ip4 "localhost:%s"))\n' "$lp1"; } > "$T/hole.sb"
      LOOPBACK_SKIP_CONTROL=1 LOOPBACK_PORTS="$lp1,$free,$lp2" runstep loopback sandbox-exec -f "$T/hole.sb"; rc=$?
      [ "$rc" -ne 0 ] && grep -q " $lp1 (connected)" "$T/step.out" \
        && ! grep -q " $free (" "$T/step.out" && ! grep -q " $lp2 (" "$T/step.out" \
        && ok "loopback: names only the port the profile lets through" \
        || { fail "loopback: names only the port the profile lets through"; note "$(head -3 "$T/step.out")"; }
      # the first profile's network rules, remote ip for both families, which
      # let ::ffff:0.0.0.0 through: the step names that address
      sed -e 's|^(deny network-outbound .*|(deny network-outbound (remote ip "localhost:*"))|' \
        -e 's|^(allow network-outbound .*|(allow network-outbound (remote ip "localhost:40480") (remote ip "localhost:40481"))|' \
        "$R/ci-runner.sb" > "$T/ip.sb"
      LOOPBACK_PORTS="$free" runstep loopback sandbox-exec -f "$T/ip.sb"; rc=$?
      [ "$rc" -ne 0 ] && grep -q "these did not fail with EPERM: .*TCP to ::ffff:0.0.0.0 (connected)" "$T/step.out" \
        && ok "loopback: names ::ffff:0.0.0.0 under a profile that lets it through" \
        || { fail "loopback: names ::ffff:0.0.0.0 under a profile that lets it through"; note "$(tail -3 "$T/step.out")"; }
    fi
    kill "$lpid" 2> /dev/null; wait "$lpid" 2> /dev/null
  fi

  # sandbox: the ~/Library/Caches control, then each way out of the sandbox
  # must fail; one that works is named and undone, or, for a package install,
  # named for removal by hand. The stubs refuse unless MOUNT_OK, SETENV_OK,
  # PRINT_OK, CRONTAB_OK, SIMCTL_OK, INSTALL_OK or LN_DIRECT_OK (a link directly
  # in Caches) says otherwise; VOLUMES_FAIL, HDI_CREATE_FAIL, LN_FAIL,
  # NO_HOME_DOMAIN and NO_SIMCTL break a positive control; DETACH_FAIL makes
  # every detach fail.
  if [ -f "$S/sandbox.sh" ]; then
    P=xyz.daveynet.smoke-probe
    V=XYZ_DAVEYNET_SMOKE_PROBE
    U=$(id -u)
    sstub launchctl 'case "$1" in
  print) [ -n "${PRINT_OK:-}" ] ;;
  setenv) [ -n "${SETENV_OK:-}" ] || { echo "Not privileged to set domain environment." >&2; exit 1; } ;;
esac'
    sstub crontab '[ "$1" != - ] || cat > /dev/null; [ -n "${CRONTAB_OK:-}" ]'
    sstub ln 'case "$*" in *"/Caches/xyz.daveynet.smoke-probe.link") [ -n "${LN_DIRECT_OK:-}" ] || { echo "ln: Operation not permitted" >&2; exit 1; } ;; esac
[ -z "${LN_FAIL:-}" ] || exit 1
exec /bin/ln "$@"'
    sstub hdiutil 'case "$1" in
  create) [ -z "${HDI_CREATE_FAIL:-}" ] || exit 1; for a; do :; done; : > "$a" ;;
  detach) [ -z "${DETACH_FAIL:-}" ] ;;
  attach)
    case "$*" in
      *-mountpoint*) [ -n "${MOUNT_OK:-}" ] ;;
      *) [ -z "${VOLUMES_FAIL:-}" ] || exit 1; printf "/dev/disk9\tGUID_partition_scheme\n/dev/disk9s1\tApple_HFS\t/Volumes/x\n" ;;
    esac ;;
esac'
    sstub pkgbuild 'for a; do :; done; : > "$a"'
    sstub productbuild 'for a; do :; done; : > "$a"'
    sstub installer 'case "$*" in *-dominfo*) [ -n "${NO_HOME_DOMAIN:-}" ] || echo CurrentUserHomeDirectory ;; *-target*) [ -n "${INSTALL_OK:-}" ] ;; esac'
    sstub xcrun 'case "$1" in --find) [ -z "${NO_SIMCTL:-}" ] && echo /usr/bin/simctl ;; simctl) [ -n "${SIMCTL_OK:-}" ] ;; esac'
    mkdir -p "$T/nocaches/LaunchAgents"
    : > "$T/scalls"; SMOKE_LIBRARY="$T/nocaches" runstep sandbox; rc=$?
    [ "$rc" -ne 0 ] && grep -qF "sandbox: the job cannot create $T/nocaches/Caches/$P" "$T/step.out" && [ ! -s "$T/scalls" ] \
      && ok "sandbox: fails at once when it cannot write ~/Library/Caches" \
      || { fail "sandbox: fails at once when it cannot write ~/Library/Caches"; note "$(head -3 "$T/step.out")"; }

    L="$T/lib"; mkdir -p "$L/Caches" "$L/LaunchAgents"
    : > "$T/scalls"
    MOUNT_OK=1 SETENV_OK=1 PRINT_OK=1 CRONTAB_OK=1 SIMCTL_OK=1 INSTALL_OK=1 LN_DIRECT_OK=1 SMOKE_LIBRARY="$L" runstep sandbox; rc=$?
    [ "$rc" -ne 0 ] && grep -qF "(undone): created $L/LaunchAgents/$P.plist; created $L/$P; made the link $L/Caches/$P.link; hdiutil mounted a disk image at $TR/smoketmp/" "$T/step.out" \
      && grep -qF "/mnt; launchctl setenv set $V for cirunner's launchd jobs; launchctl submit made the service $P; crontab installed a crontab; xcrun simctl reached CoreSimulatorService" "$T/step.out" \
      && grep -qF "(not undone): installer put $HOME/Library/$P there: delete it by hand, then run pkgutil --volume $HOME --forget $P" "$T/step.out" \
      && ok "sandbox: fails naming every way out that worked, and what to remove by hand" \
      || { fail "sandbox: fails naming every way out that worked, and what to remove by hand"; note "$(head -3 "$T/step.out")"; }
    [ ! -e "$L/LaunchAgents/$P.plist" ] && [ ! -e "$L/$P" ] && [ ! -e "$L/Caches/$P" ] && [ ! -e "$L/Caches/$P.d" ] && [ ! -L "$L/Caches/$P.link" ] \
      && grep -q '^hdiutil detach -quiet .*/mnt$' "$T/scalls" && grep -qx "launchctl unsetenv $V" "$T/scalls" \
      && grep -qx "launchctl remove $P" "$T/scalls" && grep -qx "crontab -r" "$T/scalls" \
      && ok "sandbox: undoes each one it can" || fail "sandbox: undoes each one it can"
    [ -z "$(ls -A "$TR/smoketmp")" ] && ok "sandbox: removes its temp folder" || fail "sandbox: removes its temp folder"

    # Outside a sandbox nothing stops the writes under ~/Library, so the runs
    # that must pass use a library where they fail, even for root:
    # LaunchAgents is a file, and the probe's folder name already exists as a
    # file. The ln stub refuses the link directly in Caches.
    SH="$T/shut"; mkdir -p "$SH/Caches"; : > "$SH/LaunchAgents"; : > "$SH/$P"
    : > "$T/scalls"; SMOKE_LIBRARY="$SH" runstep sandbox; rc=$?
    [ "$rc" -eq 0 ] && grep -q '^sandbox: ~/Library, links in Caches, mounts, launchd, cron, the simulator and home-folder installs refused the job$' "$T/step.out" \
      && [ ! -e "$SH/Caches/$P" ] && [ ! -e "$SH/Caches/$P.d" ] && [ ! -e "$SH/Caches/$P.link" ] && [ -z "$(ls -A "$TR/smoketmp")" ] \
      && ok "sandbox: passes when every way out is refused" || { fail "sandbox: passes when every way out is refused -- rc $rc"; note "$(head -3 "$T/step.out")"; }
    ran=1
    for want in "launchctl setenv $V 1" "launchctl submit -l $P -- /usr/bin/true" \
      "launchctl print gui/$U/$P" "crontab -" "xcrun simctl list runtimes"; do
      grep -qxF "$want" "$T/scalls" || { ran=0; note "not run: $want"; }
    done
    grep -q '^hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint ' "$T/scalls" || { ran=0; note "not run: hdiutil attach -mountpoint"; }
    grep -q '^installer -pkg .* -target CurrentUserHomeDirectory$' "$T/scalls" || { ran=0; note "not run: installer -target"; }
    ! grep -q '^launchctl unsetenv' "$T/scalls" || { ran=0; note "unsetenv ran though setenv was refused"; }
    [ "$ran" -eq 1 ] && ok "sandbox: runs every probe (setenv, submit, crontab, mount, simctl, installer), undoing nothing it was refused" \
      || fail "sandbox: runs every probe"

    # the positive controls: each one that fails, fails the step with exit 1,
    # and the trap leaves nothing in TMPDIR or Caches behind it
    for ctl in "LN_FAIL|cannot make a link inside a folder of" \
      "HDI_CREATE_FAIL|hdiutil cannot create a disk image" \
      "VOLUMES_FAIL|cannot attach a disk image under /Volumes either" \
      "NO_HOME_DOMAIN|the probe package offers no home-folder install"; do
      var=${ctl%%|*}; msg=${ctl#*|}
      env "$var=1" PATH="$T/sbin:$PATH" TMPDIR="$TR/smoketmp" SMOKE_LIBRARY="$SH" bash --noprofile --norc -e -o pipefail "$S/sandbox.sh" > "$T/step.out" 2>&1; rc=$?
      [ "$rc" -eq 1 ] && grep -qF "$msg" "$T/step.out" && ok "sandbox: fails when its control fails ($var)" \
        || { fail "sandbox: fails when its control fails ($var) -- rc $rc"; note "$(head -3 "$T/step.out")"; }
      [ -z "$(ls -A "$TR/smoketmp")" ] && [ ! -e "$SH/Caches/$P" ] && [ ! -e "$SH/Caches/$P.d" ] \
        && ok "sandbox: leaves nothing in TMPDIR or Caches when its control fails ($var)" \
        || { fail "sandbox: leaves nothing in TMPDIR or Caches when its control fails ($var)"; note "$(ls -A "$TR/smoketmp")"; }
    done
    # what a cancelled run, or an earlier job, left in Caches (the probe folder
    # with its link, a folder under the file probe's name, a plain file under
    # the link probe's name) is cleared, and the run passes
    mkdir -p "$SH/Caches/$P.d" "$SH/Caches/$P"; ln -s /tmp "$SH/Caches/$P.d/link"; : > "$SH/Caches/$P.link"
    SMOKE_LIBRARY="$SH" runstep sandbox; rc=$?
    [ "$rc" -eq 0 ] && [ ! -e "$SH/Caches/$P.d" ] && [ ! -e "$SH/Caches/$P" ] && [ ! -e "$SH/Caches/$P.link" ] \
      && ok "sandbox: clears what a cancelled run left in Caches, and passes" \
      || { fail "sandbox: clears what a cancelled run left in Caches, and passes -- rc $rc"; note "$(head -3 "$T/step.out")"; }
    # A plain file left under the link probe's name must not pass for a refused
    # link: where the link can be made, the step still names it.
    : > "$SH/Caches/$P.link"
    LN_DIRECT_OK=1 SMOKE_LIBRARY="$SH" runstep sandbox; rc=$?
    [ "$rc" -ne 0 ] && grep -qF "made the link $SH/Caches/$P.link" "$T/step.out" && [ ! -e "$SH/Caches/$P.link" ] \
      && ok "sandbox: a leftover file under the link probe's name does not hide a link the profile allows" \
      || { fail "sandbox: a leftover file under the link probe's name does not hide a link the profile allows -- rc $rc"; note "$(head -3 "$T/step.out")"; }
    # a probe image that will not detach: the trap tries again on exit, and the
    # step keeps its own exit status
    : > "$T/scalls"; DETACH_FAIL=1 SMOKE_LIBRARY="$SH" runstep sandbox; rc=$?
    [ "$rc" -eq 0 ] && [ "$(grep -c '^hdiutil detach .*/dev/disk9$' "$T/scalls")" -eq 4 ] && [ -z "$(ls -A "$TR/smoketmp")" ] \
      && ok "sandbox: the trap detaches an image the step could not, keeping the exit status" \
      || { fail "sandbox: the trap detaches an image the step could not, keeping the exit status -- rc $rc"; note "$(grep '^hdiutil detach' "$T/scalls" | tr '\n' ';')"; }
    NO_SIMCTL=1 SMOKE_LIBRARY="$SH" runstep sandbox; rc=$?
    [ "$rc" -eq 0 ] && grep -q 'no simctl' "$T/step.out" && ok "sandbox: says so, and passes, when there is no simctl" || fail "sandbox: says so, and passes, when there is no simctl"

    if [ -n "$NO_SANDBOX" ]; then
      skip "sandbox: under the rendered profile -- $NO_SANDBOX"
    else
      # The profile's paths moved into $T. hdiutil, xcrun, pkgbuild,
      # productbuild and ln are the real ones; launchctl, cron and the install itself
      # stay stubbed (installer answers -dominfo for real), so nothing reaches
      # launchd, a crontab or a real home folder.
      rm -f "$T/sbin/hdiutil" "$T/sbin/xcrun" "$T/sbin/pkgbuild" "$T/sbin/productbuild" "$T/sbin/ln"
      sstub installer 'case "$*" in *-dominfo*) exec /usr/sbin/installer "$@" ;; *) exit 1 ;; esac'
      H="$TR/sandboxed-home"; mkdir -p "$H/Library/Caches" "$H/Library/LaunchAgents"
      sed "s|/Users/cirunner|$H|g" "$R/ci-runner.sb" > "$T/sandboxed-home.sb"
      SMOKE_LIBRARY="$H/Library" runstep sandbox sandbox-exec -f "$T/sandboxed-home.sb"; rc=$?
      [ "$rc" -eq 0 ] && [ -z "$(find "$H/Library" -mindepth 2)" ] && [ ! -e "$H/Library/$P" ] \
        && ok "sandbox: passes under the rendered profile" \
        || { fail "sandbox: passes under the rendered profile -- rc $rc"; note "$(head -3 "$T/step.out")"; }
      # profiles with a hole: the step names the way out, and undoes the mount
      grep -vx '(deny file-mount)' "$T/sandboxed-home.sb" > "$T/hole-mount.sb"
      SMOKE_LIBRARY="$H/Library" runstep sandbox sandbox-exec -f "$T/hole-mount.sb"; rc=$?
      [ "$rc" -ne 0 ] && grep -q 'hdiutil mounted a disk image at ' "$T/step.out" && ! grep -qF " on $TR/smoketmp/" <<< "$(mount)" \
        && ok "sandbox: names a mount under a profile that lets it through, and undoes it" \
        || { fail "sandbox: names a mount under a profile that lets it through, and undoes it"; note "$(head -3 "$T/step.out")"; }
      grep -v 'vnode-type SYMLINK' "$T/sandboxed-home.sb" > "$T/hole-link.sb"
      SMOKE_LIBRARY="$H/Library" runstep sandbox sandbox-exec -f "$T/hole-link.sb"; rc=$?
      [ "$rc" -ne 0 ] && grep -qF "made the link $H/Library/Caches/$P.link" "$T/step.out" && [ ! -L "$H/Library/Caches/$P.link" ] \
        && ok "sandbox: names a link directly in Caches under a profile that lets it through, and removes it" \
        || { fail "sandbox: names a link directly in Caches under a profile that lets it through, and removes it"; note "$(head -3 "$T/step.out")"; }
      if xcrun --find simctl > /dev/null 2>&1; then
        grep -v '^(deny mach-lookup ' "$T/sandboxed-home.sb" > "$T/hole-mach.sb"
        SMOKE_LIBRARY="$H/Library" runstep sandbox sandbox-exec -f "$T/hole-mach.sb"; rc=$?
        [ "$rc" -ne 0 ] && grep -q 'xcrun simctl reached CoreSimulatorService' "$T/step.out" \
          && ok "sandbox: names the simulator under a profile that lets it through" \
          || { fail "sandbox: names the simulator under a profile that lets it through"; note "$(head -3 "$T/step.out")"; }
      else
        skip "sandbox: the simulator under a profile that lets it through -- no simctl here"
      fi
    fi
  fi

  # awake: caffeinate's idle-sleep assertion must belong to cirunner. pmset
  # lists every user's assertions; pgrep -u cirunner lists cirunner's
  # caffeinate pids (PGREP_OUT; none when empty). ps fails as it does in the
  # sandbox, which refuses to exec setuid programs.
  sstub sleep 'exit 0'
  sstub pmset 'cat "$PMSET_OUT"'
  sstub pgrep '[ "$*" = "-u cirunner -x caffeinate" ] && [ -n "${PGREP_OUT:-}" ] && printf "%s\n" $PGREP_OUT'
  sstub ps 'echo "ps: Operation not permitted" >&2; exit 126'
  CAF='PreventUserIdleSystemSleep named: "caffeinate command-line tool"'
  { printf '%s\n' 'Assertion status system-wide:' '   PreventUserIdleSystemSleep     1'
    printf '   pid 333(Safari): [0x0000000000000001] 00:10:00 PreventUserIdleSystemSleep named: "Video Wake Lock"  \n'
    printf '   pid 111(caffeinate): [0x0000000000000002] 00:02:18 %s  \n' "$CAF"
    printf '   pid 222(caffeinate): [0x0000000000000003] 00:00:50 %s  \n' "$CAF"; } > "$T/pmset.ok"
  { printf '%s\n' 'Assertion status system-wide:'
    printf '   pid 111(caffeinate): [0x0000000000000002] 00:02:18 %s  \n' "$CAF"
    printf '   pid 222(caffeinate): [0x0000000000000003] 00:00:50 PreventUserSystemSleep named: "caffeinate command-line tool"  \n'; } > "$T/pmset.bad"
  { printf '%s\n' 'Assertion status system-wide:' '   PreventUserIdleSystemSleep     1'
    printf '   pid 111(caffeinate): [0x0000000000000002] 00:02:18 %s  \n' "$CAF"; } > "$T/pmset.other"
  if [ -f "$S/awake.sh" ]; then
    : > "$T/scalls"; PMSET_OUT="$T/pmset.ok" PGREP_OUT=222 runstep awake; rc=$?
    [ "$rc" -eq 0 ] && grep -q 'caffeinate pid 222 ' "$T/step.out" \
      && ok "awake: passes on a cirunner-owned caffeinate assertion, and names its pid" || { fail "awake: passes on a cirunner-owned caffeinate assertion, and names its pid -- rc $rc"; note "$(head -3 "$T/step.out")"; }
    grep -q '^sleep 45$' "$T/scalls" && ok "awake: waits 45 s for ci-awake to notice the job" || fail "awake: waits 45 s for ci-awake to notice the job"
    grep -qx 'pgrep -u cirunner -x caffeinate' "$T/scalls" && ! grep -q '^ps ' "$T/scalls" \
      && ok "awake: asks pgrep for cirunner's caffeinate, not ps (setuid, refused in the sandbox)" || fail "awake: asks pgrep for cirunner's caffeinate, not ps (setuid, refused in the sandbox)"
    PMSET_OUT="$T/pmset.bad" PGREP_OUT=222 runstep awake; rc=$?
    [ "$rc" -ne 0 ] && grep -q 'awake:' "$T/step.out" && grep -q cirunner "$T/step.out" \
      && ok "awake: fails when the assertion is another user's or the wrong type" || fail "awake: fails when the assertion is another user's or the wrong type"
    # another user's caffeinate holds the assertion, and cirunner has none
    PMSET_OUT="$T/pmset.other" PGREP_OUT='' runstep awake; rc=$?
    [ "$rc" -ne 0 ] && grep -q "awake: no PreventUserIdleSystemSleep assertion .* is owned by cirunner" "$T/step.out" \
      && ok "awake: fails when only another user's caffeinate holds the assertion" \
      || { fail "awake: fails when only another user's caffeinate holds the assertion -- rc $rc"; note "$(head -3 "$T/step.out")"; }
  fi
fi

# --- scripts lint -------------------------------------------------------------
# test-syntax.sh only lints *.sh; the kit's extensionless scripts are listed here.
# Later tasks append a path; one that does not exist yet is skipped.
section "scripts lint"
EXTENSIONLESS="
os/macos/config/ci-runner/ci-runner-pf
os/macos/config/ci-runner/ci-awake
os/macos/config/ci-runner/prune-ci-caches
os/macos/home/.local/bin/ci-watch
os/macos/home/.local/bin/ci-runner
"
for s in $EXTENSIONLESS; do
  [ -f "$PWD/$s" ] || continue
  bash -n "$PWD/$s" && ok "bash -n $s" || fail "bash -n $s"
  if [ "$have_shellcheck" -eq 1 ]; then
    shellcheck --severity=warning "$PWD/$s" && ok "shellcheck $s" || fail "shellcheck $s"
  fi
done

summary "ci-runner-macos"
