#!/usr/bin/env python3
"""Claude Code SessionStart hook: herdr restores a code-mode session in code mode.

After a restart herdr brings each Claude pane back by typing
`claude --resume <id>` into it, so a session started as
`CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude` came back without the variable.
herdr's own hook, herdr-agent-state.sh beside this one, reports the session id
and no command, and herdr overwrites that file on update. So this one reports
the same session again, with the command herdr should type instead:

    env CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude --resume <id>

A session started without the variable reports nothing and keeps herdr's
default.

How herdr 0.9.5 treats these reports, found by experiment on a private server:

  * A report older than the one it holds (by seq) is dropped, and a newer
    report of the same session that carries no command keeps the command it
    has. So this hook and herdr's can land in either order.
  * A newer report of a DIFFERENT session that carries no command also keeps
    the old command, which then resumes the old conversation. That needs a
    claude process whose sessions differ in the variable, and a process cannot
    change its own environment: this hook reports every session it starts,
    /clear and /resume included, and herdr drops the command when the process
    exits. It can still happen if this hook fails where herdr's succeeds.
  * After a restore, a report with no session_start_source is dropped, so this
    sends the hook's own, as herdr's hook does.

herdr types the command into the pane's shell, so only a UUID and a plain
value get that far.

Never fails the session: every error ends the hook quietly.
"""
import json
import os
import re
import socket
import sys
import time

# Variables a resumed session should start with again, when this one had them.
CARRY = ('CLAUDE_CODE_EXPERIMENTAL_CODE_MODE',)

UUID = re.compile(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')
PLAIN = re.compile(r'[A-Za-z0-9_.-]+')


def report():
    try:
        hook = json.load(sys.stdin)
    except (OSError, ValueError):
        return
    if os.environ.get('HERDR_ENV') != '1':
        return
    pane = os.environ.get('HERDR_PANE_ID')
    server = os.environ.get('HERDR_SOCKET_PATH')
    if not pane or not server:
        return
    carried = [f'{name}={os.environ[name]}' for name in CARRY
               if PLAIN.fullmatch(os.environ.get(name, ''))]
    if not carried:
        return
    if not isinstance(hook, dict) or hook.get('hook_event_name') != 'SessionStart':
        return
    # Subagents and Cursor run the same hooks; herdr's hook skips both too.
    if hook.get('agent_id') or 'CURSOR_VERSION' in os.environ or 'cursor_version' in hook:
        return
    session = hook.get('session_id')
    if not isinstance(session, str) or not UUID.fullmatch(session):
        return

    params = {
        'pane_id': pane,
        'source': 'herdr:claude',
        'agent': 'claude',
        'seq': time.time_ns(),
        'agent_session_id': session,
        'resume_argv': ['env', *carried, 'claude', '--resume', session],
    }
    transcript = hook.get('transcript_path')
    if isinstance(transcript, str) and transcript:
        params['agent_session_path'] = transcript
    start = hook.get('source')
    if isinstance(start, str) and start:
        params['session_start_source'] = start
    request = {
        'id': f'herdr-resume-env:{time.time_ns()}',
        'method': 'pane.report_agent_session',
        'params': params,
    }
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(0.5)
            client.connect(server)
            client.sendall((json.dumps(request) + '\n').encode())
            try:
                client.recv(4096)
            except OSError:
                pass
    except OSError:
        pass


if __name__ == '__main__':
    try:
        report()
    except Exception:
        pass
