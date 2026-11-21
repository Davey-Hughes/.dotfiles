#!/usr/bin/env python3
"""herdr-resume-env.py, the SessionStart hook that has herdr restore a
code-mode Claude session in code mode.

These run the hook against a fake herdr socket and check the one request it
sends, or that it sends none. What herdr does with that request was settled by
experiment on a private herdr server; the hook's docstring has the findings.
"""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'config/.claude/hooks/herdr-resume-env.py'
SESSION = '11111111-2222-4333-8444-555555555555'


class HookTests(unittest.TestCase):
    def setUp(self):
        # A unix socket path must fit in 108 bytes, so keep this one short.
        self.dir = tempfile.mkdtemp(prefix='hre-')
        self.path = os.path.join(self.dir, 's')
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen()
        self.requests = []
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.close()
        shutil.rmtree(self.dir, ignore_errors=True)

    def serve(self):
        # The reply goes out only after the request is recorded, and the hook
        # waits for it, so the hook exiting means the request is in the list.
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            with client:
                data = b''
                while not data.endswith(b'\n'):
                    chunk = client.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                if data:
                    self.requests.append(json.loads(data))
                    client.sendall(b'{"result":{}}\n')

    def run_hook(self, hook_input=None, **env):
        environ = {k: v for k, v in os.environ.items()
                   if not k.startswith(('HERDR_', 'CLAUDE_CODE_', 'CURSOR_'))}
        environ.update(HERDR_ENV='1', HERDR_PANE_ID='w1:p2', HERDR_SOCKET_PATH=self.path,
                       CLAUDE_CODE_EXPERIMENTAL_CODE_MODE='1')
        for name, value in env.items():
            if value is None:
                environ.pop(name, None)
            else:
                environ[name] = value
        if hook_input is None:
            hook_input = {'hook_event_name': 'SessionStart', 'session_id': SESSION,
                          'transcript_path': f'/projects/x/{SESSION}.jsonl', 'source': 'startup'}
        stdin = hook_input if isinstance(hook_input, str) else json.dumps(hook_input)
        seen = len(self.requests)
        result = subprocess.run([sys.executable, str(HOOK)], input=stdin, env=environ,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, '', ''))
        return self.requests[seen:]

    def test_code_mode_session_reports_its_resume_command(self):
        [request] = self.run_hook()
        self.assertEqual(request['method'], 'pane.report_agent_session')
        params = request['params']
        self.assertEqual(params['resume_argv'],
                         ['env', 'CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1', 'claude', '--resume', SESSION])
        self.assertEqual({k: params[k] for k in ('pane_id', 'source', 'agent', 'agent_session_id',
                                                 'agent_session_path', 'session_start_source')},
                         {'pane_id': 'w1:p2', 'source': 'herdr:claude', 'agent': 'claude',
                          'agent_session_id': SESSION,
                          'agent_session_path': f'/projects/x/{SESSION}.jsonl',
                          'session_start_source': 'startup'})
        self.assertIsInstance(params['seq'], int)

    def test_clear_reports_the_new_session(self):
        # herdr drops a report with no session_start_source after a restore.
        [request] = self.run_hook({'hook_event_name': 'SessionStart', 'session_id': SESSION,
                                   'source': 'clear'})
        self.assertEqual(request['params']['session_start_source'], 'clear')
        self.assertEqual(request['params']['resume_argv'][-1], SESSION)
        self.assertNotIn('agent_session_path', request['params'])

    def test_plain_session_keeps_herdrs_default(self):
        self.assertEqual(self.run_hook(CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=None), [])
        self.assertEqual(self.run_hook(CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=''), [])

    def test_value_a_shell_would_read_is_not_carried(self):
        # herdr types the command into the pane's shell.
        for value in ('1;echo', '$(id)', '1 2', "'1'"):
            with self.subTest(value=value):
                self.assertEqual(self.run_hook(CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=value), [])

    def test_session_id_that_is_not_a_uuid_is_not_reported(self):
        for session in ('x; id', 'ABCDEF01-2222-4333-8444-555555555555', SESSION + ' ', 42):
            with self.subTest(session=session):
                self.assertEqual(self.run_hook({'hook_event_name': 'SessionStart',
                                                'session_id': session, 'source': 'startup'}), [])

    def test_outside_herdr_does_nothing(self):
        self.assertEqual(self.run_hook(HERDR_ENV=None), [])
        self.assertEqual(self.run_hook(HERDR_PANE_ID=None), [])
        self.assertEqual(self.run_hook(HERDR_SOCKET_PATH=None), [])

    def test_subagent_cursor_and_other_events_do_nothing(self):
        base = {'hook_event_name': 'SessionStart', 'session_id': SESSION, 'source': 'startup'}
        self.assertEqual(self.run_hook({**base, 'agent_id': 'a1'}), [])
        self.assertEqual(self.run_hook({**base, 'cursor_version': '1'}), [])
        self.assertEqual(self.run_hook(CURSOR_VERSION='1'), [])
        self.assertEqual(self.run_hook({**base, 'hook_event_name': 'Stop'}), [])

    def test_bad_input_or_no_server_ends_quietly(self):
        self.assertEqual(self.run_hook('not json'), [])
        self.assertEqual(self.run_hook('[]'), [])
        self.run_hook(HERDR_SOCKET_PATH=os.path.join(self.dir, 'missing'))


if __name__ == '__main__':
    unittest.main()
