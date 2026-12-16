#!/usr/bin/env bash
# herdr-status.sh -- show what herdr's agents are doing on the tmux tab herdr
# runs in, and name herdr's own tabs after the sessions in them.
#
# herdr runs its agents on its own server and starts them without TMUX or
# TMUX_PANE, so the tmux-status.sh hooks inside it have no tmux pane to paint.
# herdr does track every agent's state itself. This asks it once a second and
# hands the most urgent state in each herdr session to tmux-status.sh, with
# TMUX_PANE set to each tmux pane showing that session -- the same way the
# OpenClaw bridge drives it:
#
#   any agent blocked, or   -> blocked   red, static: something is waiting on you
#     a Claude turn ended
#     on a question
#   any agent working       -> working   the spinner
#   otherwise               -> idle      plain
#
# herdr's `done` (a turn finished that you have not looked at yet) stays plain
# on purpose, like a Claude tab whose turn has ended: only a dialog or a
# question reddens the tab. herdr has no state for a question asked in prose,
# so Claude's hooks report one as the pane token $asked (see `asked`). herdr's
# own sidebar still marks which agents are done.
#
# A pane attached to another machine (`herdr --remote`) follows the agents
# there by the same rules. Its herdr is asked over the ssh connection the
# client already holds open (see remote_client), in the background, so a
# machine that is slow or asleep holds up no other tab. Only the tmux tab
# follows it: herdr's tabs there are named by this script running there.
#
# On the same pass, each herdr tab with an agent in it is renamed after the
# first agent there that has a name -- the name herdr's sidebar shows for it:
#
#   claude     its terminal title: the /rename name, or before one the topic
#              Claude Code makes up
#   opencode   the session title, which the herdr-session plugin in
#              ~/.config/opencode/plugins reports as the pane token $session
#   codex      its terminal title without the thread id ~/.tmux.conf strips
#              from window names; nothing while the title is only the id
#   agy        its terminal title: the conversation's name, which
#              ~/.config/.gemini/antigravity-cli/hooks/title.sh sets, or "agy"
#              before it has one
#
# A tab renamed by hand is renamed back on the next pass; tabs without a named
# agent keep their label. Codex runs its hooks in a shared daemon that cannot
# tell which pane it is in, so its name is reported back to herdr from here,
# as $session, for the sidebar row in ~/.config/herdr/config.toml. Claude's is
# too, with a zero-width space (U+200B) in front while its turn has ended on a
# question, which that row turns red: herdr can colour a token only by its own
# text, so the mark has to be in the name, and this one takes no room on
# screen. The tab keeps the plain name. Needs jq; without it the tabs and
# sidebar names are left alone and the rest still works.
#
# Polling rather than herdr's event stream: status-change events are
# subscribed to one pane at a time, so following agents as they come and go
# would mean re-subscribing on every new pane, and a terminal title changing
# raises no event at all. `herdr agent list` answers in about a millisecond,
# and tmux and herdr are only touched when something has to change.
#
# The pane option @herdr_session records which session a tmux pane was painted
# for. It is how a pane is recognised after herdr quits and leaves a shell
# there, so its state can be dropped.
#
# --split and --window make a tmux split or new window from a pane running
# herdr open where you are in herdr: in the directory of the herdr pane in
# focus there, rather than where the herdr client was started. ~/.tmux.conf
# routes its split and new-window keys here for such a pane. Where herdr
# cannot be asked, they open in the tmux pane's own directory.
#
# The session a client shows is read from /proc on Linux and from ps on macOS
# (see foreground_args). The loop needs flock, which macOS gets from Homebrew.
#
#   herdr-status.sh          spawn the detached loop (idempotent); ~/.tmux.conf runs this
#   herdr-status.sh --run    internal: the loop itself
#   herdr-status.sh --once   one pass, no lock (tests)
#   herdr-status.sh --split <tmux pane> [split-window flags...]
#   herdr-status.sh --window <tmux pane> [new-window flags...]

set -uo pipefail

# Resolved, not as-invoked: this is reached through a stow symlink, and the
# mtime guard in run_loop must watch the script, not the link.
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
readonly SELF
# Through the repo rather than ~/.config/.claude: the suite runs this from a
# checkout, with no $HOME to lean on.
readonly STATUS="${SELF%/*}/../../config/.claude/hooks/tmux-status.sh"
readonly LOCK="${XDG_RUNTIME_DIR:-/tmp}/tmux-herdr-status.lock"
readonly TICK=1   # seconds between passes while a pane is running herdr
readonly IDLE=5   # ... and while none is
# Another machine (herdr --remote) gets PATIENCE seconds to answer. After LOST
# misses in a row its tab goes plain, so no spinner outlives the connection, and
# it is asked only every RETRY seconds: each query a dead connection swallows is
# delivered if it comes back.
readonly PATIENCE=2 LOST=3 RETRY=10
# Who reported a Codex or Claude pane's $session, as herdr records it.
readonly TOKEN_SOURCE=dotfiles:herdr-status

# A Claude agent whose turn ended on a question, as a jq condition on one
# agent. Its hooks report that as the pane token $asked (tmux-status.sh,
# report_asked). Only a Claude agent that is not working counts: a token a
# hook failed to clear cannot outlast the next turn, and one a killed Claude
# left on its pane -- pane metadata lives as long as the pane -- means nothing
# for an agent started there after it.
readonly ASKING='.agent == "claude" and .tokens.asked == "asked"
    and (.agent_status == "done" or .agent_status == "idle")'

# What to change in one session, from its agent list and its tab list. Prints
# three lines per change: `tab`, a tab id and its new label, or `token`, a
# Codex or Claude pane id and its sidebar name (empty to clear $session).
# Names lose control characters, so each is one line.
readonly NAMES="def asking: $ASKING;"'
def tidy: gsub("[[:cntrl:]]"; " ") | gsub("^ +| +$"; "");
def name:
  if .agent == "claude" or .agent == "agy" then .terminal_title_stripped // ""
  elif .agent == "opencode" then .tokens.session // ""
  elif .agent == "codex" then
    (.terminal_title_stripped // "")
    | sub(" [|] [0-9a-f]+-[0-9a-f-]+[.][.][.].*$"; "")
    | if test("^[0-9a-f]+-[0-9a-f-]+[.][.][.]$") then "" else . end
  else "" end
  | tidy;
def mark: [8203] | implode;   # U+200B ZERO WIDTH SPACE
def sidebar: name as $n | if $n != "" and asking then mark + $n else $n end;
[inputs] as [$agents, $tabs]
| ($agents.result.agents // []) as $all
| ( $all[] | select(.agent == "codex" or .agent == "claude")
    | sidebar as $n | select($n != (.tokens.session // ""))
    | ["token", .pane_id, $n] ),
  ( $tabs.result.tabs[]? as $tab
    | first($all[] | select(.tab_id == $tab.tab_id) | name | select(. != "")) as $n
    | select($n != $tab.label)
    | ["tab", $tab.tab_id, $n] )
| .[]'

# A tmux server started from inside a herdr pane passes these on to its jobs,
# and herdr's CLI would then ask that pane's session instead of the one named.
unset HERDR_SOCKET_PATH HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID

# herdr's CLI for one session; `default` is the one a plain `herdr` asks.
#   hd <session> <args>...
hd() {
    local session="$1"
    shift
    if [[ "$session" == default ]]; then
        herdr "$@"
    else
        herdr --session "$session" "$@"
    fi
}

# The command line of the foreground process on a process's terminal, one
# argument to an element. Linux reads both from /proc. macOS has no /proc, and
# there ps answers instead: it joins the arguments with spaces, so one with a
# space in it reads as several.
#   foreground_args <pid>    sets ARGS, and FG to the process
foreground_args() {
    local stat
    local -a fields
    ARGS=()
    FG=''
    if (( HAVE_PROC )); then
        { read -r stat <"/proc/$1/stat"; } 2>/dev/null || return 1
        # tpgid, the terminal's foreground process group, is field 8. Count
        # from after the comm field: it is parenthesised and may hold spaces.
        read -r -a fields <<<"${stat##*) }"
        FG="${fields[5]:-}"
        [[ "$FG" =~ ^[1-9][0-9]*$ ]] || return 1
        { mapfile -d '' -t ARGS <"/proc/$FG/cmdline"; } 2>/dev/null || return 1
    else
        FG="$(ps -o tpgid= -p "$1" 2>/dev/null)" || return 1
        FG="${FG//[[:space:]]/}"
        [[ "$FG" =~ ^[1-9][0-9]*$ ]] || return 1
        read -r -a ARGS <<<"$(ps -ww -o command= -p "$FG" 2>/dev/null)"
    fi
    (( ${#ARGS[@]} ))
}

# The herdr session the client in a pane shows, from the command line of the
# pane's foreground process: `herdr`, `herdr --session NAME`, or
# `herdr session attach NAME`. Fails for a client attached to another machine
# (--remote, --machine), which has no local server to ask. Sets SESSION, and
# REMOTE when the client is a --remote one.
#   client_session <pane_pid>
client_session() {
    local i
    SESSION=''
    REMOTE=0
    foreground_args "$1" || return 1
    SESSION=default
    for (( i = 1; i < ${#ARGS[@]}; i++ )); do
        case "${ARGS[i]}" in
            --session)   SESSION="${ARGS[i + 1]:-}"; i=$(( i + 1 )) ;;
            --session=*) SESSION="${ARGS[i]#--session=}" ;;
            --remote|--remote=*) SESSION=''; REMOTE=1; return 1 ;;
            --machine|--machine=*) SESSION=''; return 1 ;;
            session)
                if [[ "${ARGS[i + 1]:-}" == attach ]]; then
                    SESSION="${ARGS[i + 2]:-}"
                    i=$(( i + 2 ))
                fi
                ;;
        esac
    done
    [[ -n "$SESSION" ]]
}

# How to ask the herdr a --remote client is attached to, from the command line
# of the ssh that client (FG) keeps running:
#
#   ssh -C -F CONFIG -S SOCKET ... -T TARGET "...exec HERDR [--session NAME] remote-client-bridge"
#
# herdr documents none of this, so anything else fails, and the tab stays plain.
# HERDR is quoted for the remote shell already and is sent back there as it is.
# Its exec starts a line, and macOS's ps spells the line break \012.
#
# Sets ASK, the ssh command. It is only to ride on herdr's connection, and
# without one ssh would make its own, so this fails where there is none. Should
# it close before ASK runs, ssh has no way to authenticate, and so neither logs
# in nor prompts.
remote_client() {
    local child line
    local -a args
    local re=' -F ([^ ]+) -S ([^ ]+) .*-T ([^ ]+) .*('$'\n''|\\012)exec (.+) remote-client-bridge'
    while read -r child; do
        if (( HAVE_PROC )); then
            { mapfile -d '' -t args <"/proc/$child/cmdline"; } 2>/dev/null || continue
            line="${args[*]}"
        else
            line="$(ps -ww -o command= -p "$child" 2>/dev/null)" || continue
        fi
        [[ "$line" =~ $re ]] || continue
        ASK=(ssh -n -T -F "${BASH_REMATCH[1]}" -S "${BASH_REMATCH[2]}"
            -o PreferredAuthentications=none
            "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]} agent list")
        timeout "$PATIENCE" ssh -F "${BASH_REMATCH[1]}" -S "${BASH_REMATCH[2]}" \
            -O check "${BASH_REMATCH[3]}" >/dev/null 2>&1
        return
    done < <(pgrep -P "$FG" 2>/dev/null)
    return 1
}

# Whether any Claude agent's turn ended on a question asked in prose (ASKING),
# which herdr itself sees as plain `done`. jq runs only when some agent
# carries the $asked token at all.
#   asked    reads AGENTS
asked() {
    [[ "$AGENTS" == *'"asked":"asked"'* ]] && (( HAVE_JQ )) || return 1
    jq -e "any(.result.agents[]?; $ASKING)" <<<"$AGENTS" >/dev/null 2>&1
}

# The most urgent state among the agents in AGENTS. Sets STATE. Fails when
# AGENTS is not an agent list.
#
# Substring tests rather than jq, as tmux-status.sh does for PreToolUse: herdr
# prints compact JSON, and inside a string value every quote is backslashed,
# so a terminal title cannot spell an unescaped "agent_status":"blocked".
judge() {
    STATE=''
    [[ "$AGENTS" == *'"type":"agent_list"'* ]] || return 1
    if [[ "$AGENTS" == *'"agent_status":"blocked"'* ]] || asked; then
        STATE=blocked
    elif [[ "$AGENTS" == *'"agent_status":"working"'* ]]; then
        STATE=working
    else
        STATE=idle
    fi
}

# Asks a session for its agents. Sets STATE, and AGENTS to the agent list for
# name_tabs. Fails when the session's server cannot be asked, so a hiccup
# leaves the tab as it was instead of flashing it plain.
#   query <session>
query() {
    AGENTS="$(hd "$1" agent list 2>/dev/null)" && judge
}

# Renames a session's tabs after their agents, and reports Codex and Claude
# names back as $session for the sidebar, from the AGENTS query just read.
# Only what differs is sent.
#   name_tabs <session>
name_tabs() {
    local tabs kind id name
    (( HAVE_JQ )) || return 0
    [[ "$AGENTS" == *'"agent":'* ]] || return 0   # no agents, nothing to name
    tabs="$(hd "$1" tab list 2>/dev/null)" || return 0
    [[ "$tabs" == *'"type":"tab_list"'* ]] || return 0
    while IFS= read -r kind && IFS= read -r id && IFS= read -r name; do
        case "$kind" in
            # No `--`: herdr joins every word after the id into the label,
            # that one included.
            tab)
                hd "$1" tab rename "$id" "$name" ;;
            token)
                # `--token NAME=VALUE`, two words: herdr rejects --token=...
                if [[ -n "$name" ]]; then
                    hd "$1" pane report-metadata "$id" --source "$TOKEN_SOURCE" \
                        --token "session=$name"
                else
                    hd "$1" pane report-metadata "$id" --source "$TOKEN_SOURCE" \
                        --clear-token session
                fi
                ;;
        esac >/dev/null 2>&1
    done < <(printf '%s\n%s\n' "$AGENTS" "$tabs" | jq -rn "$NAMES" 2>/dev/null)
    return 0
}

# tmux-status.sh does the painting, so a herdr tab looks exactly like a Claude
# one. </dev/null: its `idle` and `working` read a hook event from stdin.
#   paint <pane> <verb>
paint() {
    TMUX_PANE="$1" bash "$STATUS" "$2" </dev/null >/dev/null 2>&1
}

# Puts STATE on a pane, and records whose it is. Compared against the pane
# rather than remembered here, so a pane something else cleared is repainted on
# the next pass.
#
# Recorded again with every change, and after it: herdr can quit, and a pass
# clear the pane, while another machine is being asked. The record is what lets
# the next pass find the pane and clear the late answer.
#   show <pane> <its @cc_state> <its @herdr_session> <session>
show() {
    [[ "$2" != "$STATE" || "$3" != "$4" ]] || return 0
    [[ "$2" == "$STATE" ]] || paint "$1" "$STATE"
    tmux set-option -p -t "$1" @herdr_session "$4" 2>/dev/null
}

# Asks the machine the --remote client FG is attached to, and shows the answer.
#   ask_remote <pane> <its @cc_state> <its @herdr_session>
ask_remote() {
    local -a ASK
    remote_client || return 1
    AGENTS="$(timeout "$PATIENCE" "${ASK[@]}" 2>/dev/null)" && judge || return 1
    show "$1" "$2" "$3" remote
}

# Keeps one ask_remote at a time going for a pane whose client is FG, counting
# the ones that got no answer. Kept by client rather than by pane, so one
# started where another was lost does not inherit its wait.
#   follow_remote <pane> <its @cc_state> <its @herdr_session>
declare -A JOBS=() MISSES=() NEXT=()
follow_remote() {
    local pane="$1" state="$2" job="${JOBS[$FG]:-}"
    if [[ -n "$job" ]]; then
        kill -0 "$job" 2>/dev/null && return 0
        if wait "$job"; then
            MISSES[$FG]=0
        else
            MISSES[$FG]=$(( ${MISSES[$FG]:-0} + 1 ))
        fi
        JOBS[$FG]=''
        if (( MISSES[$FG] >= LOST )); then
            NEXT[$FG]=$(( SECONDS + RETRY ))
            [[ "$state" != blocked && "$state" != working ]] || paint "$pane" idle
        fi
    fi
    (( SECONDS >= ${NEXT[$FG]:-0} )) || return 0
    # Without the loop's lock (fd 9): one still waiting when the loop hands over
    # to a fresh copy would keep that copy from starting.
    ask_remote "$@" 9>&- &
    JOBS[$FG]=$!
}

# One look at every pane running herdr, plus every pane painted for herdr
# before. Sets SEEN when a pane is running herdr. Fails once tmux is gone.
pass() {
    local panes pane pid cmd state owner
    local -A states=() unreachable=()
    SEEN=0
    panes="$(tmux list-panes -a \
        -f '#{||:#{==:#{pane_current_command},herdr},#{@herdr_session}}' \
        -F '#{pane_id}|#{pane_pid}|#{pane_current_command}|#{@cc_state}|#{@herdr_session}' \
        2>/dev/null)" || return 1

    while IFS='|' read -r pane pid cmd state owner; do
        [[ -n "$pane" ]] || continue
        if [[ "$cmd" != herdr ]]; then
            # herdr quit and left a shell (or anything else) in this pane.
            paint "$pane" off
            tmux set-option -p -u -t "$pane" @herdr_session 2>/dev/null
            continue
        fi
        SEEN=1
        if ! client_session "$pid"; then
            (( ! REMOTE )) || follow_remote "$pane" "$state" "$owner"
            continue
        fi

        # Ask each session once per pass, however many panes show it.
        if [[ -z "${states[$SESSION]+x}" && -z "${unreachable[$SESSION]+x}" ]]; then
            if query "$SESSION"; then
                states[$SESSION]="$STATE"
                name_tabs "$SESSION"
            else
                unreachable[$SESSION]=1
            fi
        fi
        [[ -n "${states[$SESSION]+x}" ]] || continue

        STATE="${states[$SESSION]}"
        show "$pane" "$state" "$owner" "$SESSION"
    done <<<"$panes"
    return 0
}

# The directory of the herdr pane in focus in the session a tmux pane shows:
# its shell's, which herdr reports as `cwd`, rather than that of whatever is
# running in it (`foreground_cwd`). Sets DIR. Fails when herdr cannot be
# asked: no herdr or jq, a client attached to another machine, or a
# server that is down or takes over two seconds to answer -- tmux takes no
# keys while a split key waits on this.
#   focused_dir <pane_pid>
focused_dir() {
    local panes
    local -a cli=(timeout 2 herdr)
    DIR=''
    (( HAVE_JQ )) || return 1
    command -v herdr >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || return 1
    client_session "$1" || return 1
    [[ "$SESSION" == default ]] || cli+=(--session "$SESSION")
    panes="$("${cli[@]}" pane list 2>/dev/null)" || return 1
    DIR="$(jq -r 'first(.result.panes[]? | select(.focused)
        | .cwd // .foreground_cwd // empty)' <<<"$panes" 2>/dev/null)"
    [[ "$DIR" == /* && -d "$DIR" ]]
}

# Where something opened from a tmux pane running herdr starts: focused_dir,
# or the tmux pane's own directory where there is none. Sets DIR, and SID to
# the tmux session the pane is in.
#   here <tmux pane>
here() {
    local pid cwd
    IFS='|' read -r pid SID cwd < <(tmux display-message -p -t "$1" \
        '#{pane_pid}|#{session_id}|#{pane_current_path}' 2>/dev/null)
    focused_dir "${pid:-}" || DIR="${cwd:-}"
}

# Splits a tmux pane running herdr, opening the new pane where `here` says.
#   split <tmux pane> [split-window flags...]
split() {
    local pane="${1:?}"
    shift
    here "$pane"
    tmux split-window -t "$pane" ${DIR:+-c "$DIR"} "$@"
}

# Opens a tmux window from a pane running herdr, where `here` says, in the
# pane's session at the next free index, as `new-window` does on its own.
#   window <tmux pane> [new-window flags...]
window() {
    local pane="${1:?}"
    shift
    here "$pane"
    tmux new-window ${SID:+-t "$SID:"} ${DIR:+-c "$DIR"} "$@"
}

# A file's modification time in seconds: GNU stat's spelling, then macOS's.
#   mtime <file>
mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# Runs a command in the background, cut loose from what started it -- a tmux
# job, or the loop handing over -- so it outlives it. setsid gives it a session
# of its own. macOS has no setsid, and there job control gives it a process
# group of its own instead, so a signal to the starter's group misses it.
#   detach <command> [args...]
detach() {
    if command -v setsid >/dev/null 2>&1; then
        setsid -f "$@" </dev/null >/dev/null 2>&1
    else
        ( set -m; "$@" </dev/null >/dev/null 2>&1 & )
    fi
}

run_loop() {
    exec 9>"$LOCK" || return 0
    flock -n 9 || return 0   # a loop is already live

    local born
    born="$(mtime "$SELF")"
    while :; do
        # Edited on disk: hand over to a fresh copy, as status-right-daemon.sh
        # does, rather than keep polling with the old code until tmux restarts.
        if [[ "$(mtime "$SELF")" != "$born" ]]; then
            exec 9>&-
            detach "$SELF" --run
            return 0
        fi
        pass || return 0   # the tmux server is gone
        sleep "$(( SEEN ? TICK : IDLE ))"
    done
}

# ---------------------------------------------------------------------------

HAVE_JQ=0
command -v jq >/dev/null 2>&1 && HAVE_JQ=1
readonly HAVE_JQ
HAVE_PROC=0
[[ -d /proc/self ]] && HAVE_PROC=1
readonly HAVE_PROC

# A split or new-window key has to open one, whatever is missing below.
case "${1:-}" in
    --split)  shift; split "$@"; exit ;;
    --window) shift; window "$@"; exit ;;
esac

command -v tmux >/dev/null 2>&1 || exit 0
command -v herdr >/dev/null 2>&1 || exit 0

case "${1:-}" in
    --run)  run_loop ;;
    --once) pass; wait ;;   # for the machines asked in the background
    '')     detach "$SELF" --run ;;
esac
exit 0
