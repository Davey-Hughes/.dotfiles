#!/usr/bin/env python3
"""herdr's agent states on the tmux tab herdr runs in, on an isolated tmux server.

home/.tmux/herdr-status.sh asks each herdr session for its agents and hands the
most urgent state to tmux-status.sh for the tmux pane showing that session. On
the same pass it renames herdr's tabs after their agents' sessions. These run
one pass of it against a private tmux server, with a stand-in herdr client in
the pane and a stand-in `herdr` CLI on PATH that prints canned agent and tab
lists and logs every change asked of it, so neither the user's tmux nor their
herdr server is touched.
"""
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
BRIDGE = ROOT / 'home/.tmux/herdr-status.sh'
STATUS = ROOT / 'config/.claude/hooks/tmux-status.sh'
BLOCK_RED = '#f7768e'
# What Codex puts after the chat name in its title: the thread id, cut to 32
# characters with the last three an ellipsis (see templates/codex/config.toml).
THREAD = ' | 01a12f98-2517-7910-a451-6c0f8...'
REPORT = ['pane', 'report-metadata', 'w1:p1', '--source', 'dotfiles:herdr-status']
# What marks a Claude sidebar name whose turn ended on a question: a zero-width
# space, which herdr keeps and a sidebar rule turns red, but nobody sees.
MARK = chr(0x200B)

# Prints $HERDR_STUB/<session>.json for `herdr [--session NAME] agent list`,
# <session>.tabs.json for `tab list` and <session>.panes.json for `pane list`,
# and fails when there is no such file, the way an unreachable server does.
# Tab renames and metadata reports are appended to calls.jsonl, one JSON array
# of [session, *args] per call.
CLI_STUB = '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
stub = Path(os.environ['HERDR_STUB'])
args = sys.argv[1:]
session = 'default'
if args[:1] == ['--session']:
    session, args = args[1], args[2:]
def show(name):
    if not (stub / name).is_file():
        sys.exit(1)
    sys.stdout.write((stub / name).read_text())
if args == ['agent', 'list']:
    show(f'{session}.json')
elif args == ['tab', 'list']:
    show(f'{session}.tabs.json')
elif args == ['pane', 'list']:
    if (stub / f'{session}.hang').exists():
        import time
        time.sleep(30)
    show(f'{session}.panes.json')
elif args[:2] in (['tab', 'rename'], ['pane', 'report-metadata']):
    with open(stub / 'calls.jsonl', 'a') as log:
        log.write(json.dumps([session, *args]) + chr(10))
else:
    sys.exit(2)
'''

# Runs a command on the machine `herdr --remote` is attached to: here, with
# $HERDR_STUB/<target> for its herdr to answer from. Like ssh on a shared
# connection, it needs the control socket -S names. Without one, ssh connects
# by itself, which is noted in `connections`, and in `logins` unless the options
# rule that out too.
SSH_STUB = '''#!/usr/bin/env python3
import getopt, os, subprocess, sys, time
from pathlib import Path
stub = Path(os.environ['HERDR_STUB'])
options, (target, *command) = getopt.getopt(sys.argv[1:], 'nTCF:S:o:O:')
sockets = [Path(value) for flag, value in options if flag == '-S']
shared = bool(sockets) and sockets[0].exists()
if ('-O', 'check') in options:
    if (stub / target / 'closing').exists():   # gone right after this check
        sockets[0].unlink()
    sys.exit(0 if shared else 255)
if not shared:
    (stub / 'connections').touch()
    if ('-o', 'PreferredAuthentications=none') not in options:
        (stub / 'logins').touch()
    sys.exit(255)
if (stub / target / 'hang').exists():
    time.sleep(30)
if (stub / target / 'slow').exists():   # still answers in time
    (stub / target / 'slow').rename(stub / target / 'slow-started')
    time.sleep(1.6)
if (stub / target / 'miss').exists():   # this one query fails
    (stub / target / 'miss').unlink()
    sys.exit(255)
sys.exit(subprocess.run(['sh', '-c', ' '.join(command)],
                        env={**os.environ, 'HERDR_STUB': str(stub / target)}).returncode)
'''


@unittest.skipUnless(shutil.which('tmux') and shutil.which('bash'), 'needs tmux and bash')
class HerdrBridgeTests(unittest.TestCase):
    def setUp(self):
        # Resolved, as tmux and the bridge resolve paths: on macOS the temp
        # directory is reached through the /var -> /private/var link.
        self.dir = Path(tempfile.mkdtemp(prefix='herdr-tmux-')).resolve()
        self.socket = self.dir / 'tmux.sock'
        self.runtime = self.dir / 'run'
        self.runtime.mkdir()
        self.stub = self.dir / 'stub'
        self.stub.mkdir()
        self.bin = self.dir / 'bin'
        self.bin.mkdir()
        # The far machine's herdr sits elsewhere, under a path that needs quoting.
        self.far_cli = self.dir / 'far bin/herdr'
        self.far_cli.parent.mkdir()
        for path, stub in ((self.bin / 'herdr', CLI_STUB), (self.far_cli, CLI_STUB),
                           (self.bin / 'ssh', SSH_STUB)):
            path.write_text(stub)
            path.chmod(0o755)
        self.master = self.dir / 'ctl-%C'
        self.started = False
        self.loop = None
        self.signs = []   # a file from each `signed` script, once it runs

    def tearDown(self):
        if self.loop:
            subprocess.run(['pkill', '-f', f'{self.loop} --run'], capture_output=True)
        subprocess.run(['tmux', '-S', str(self.socket), 'kill-server'], capture_output=True)
        shutil.rmtree(self.dir, ignore_errors=True)

    def tmux(self, *args):
        return subprocess.run(['tmux', '-S', str(self.socket), *args],
                              capture_output=True, text=True, check=True).stdout.strip()

    def env(self):
        env = {k: v for k, v in os.environ.items()
               if k not in ('TMUX', 'TMUX_PANE') and not k.startswith('HERDR_')}
        env['TMUX'] = f'{self.socket},0,0'
        env['XDG_RUNTIME_DIR'] = str(self.runtime)
        env['PATH'] = f'{self.bin}:{env.get("PATH", "/usr/bin:/bin")}'
        env['HERDR_STUB'] = str(self.stub)
        return env

    def client(self, name, *args, script='sleep 120; :'):
        """The command line of a process called `name`, with `args` at its end.

        A copy of bash under that name, so it accepts any trailing arguments
        (they become $0, $1...) and stays up; the `; :` keeps bash from
        exec'ing sleep in its place. `wait_running` waits for it to be up.
        """
        program = self.dir / 'clients' / name
        program.parent.mkdir(exist_ok=True)
        if not program.exists():
            shutil.copyfile(shutil.which('bash'), program)
            program.chmod(0o755)
        return [str(program), '-c', self.signed(script), *args]

    def signed(self, script):
        """`script`, leaving a file for `wait_running` as it starts."""
        sign = self.dir / f'running-{len(self.signs)}'
        self.signs.append(sign)
        return f': >{shlex.quote(str(sign))}; {script}'

    def pane(self, name, *args, cwd=None, **client):
        """A pane whose process is called `name` (see `client`), in `cwd` if given."""
        command = self.client(name, *args, **client)
        where = ['-c', str(cwd)] if cwd else []
        if not self.started:
            self.tmux('-f', '/dev/null', 'new-session', '-d', '-s', 'test', *where, *command)
            self.started = True
            pane = self.tmux('display-message', '-p', '-t', 'test', '#{pane_id}')
        else:
            pane = self.tmux('new-window', '-d', '-P', '-F', '#{pane_id}', '-t', 'test',
                             *where, *command)
        self.wait_running()
        self.assertEqual(self.option(pane, 'pane_current_command'), name)
        return pane

    def wait_running(self):
        """Wait until every `signed` script so far is running.

        tmux's word is not enough: until the new process has taken the pane's
        terminal, tmux names the command it was given, while the bridge finds
        no client there and skips the pane, and the pane has no directory yet.
        """
        self.assertTrue(self.wait_for(lambda: all(sign.exists() for sign in self.signs)),
                        'a pane never started')

    def remote_client(self, target, session=None):
        """What `client` takes to run `herdr --remote`, and under it the ssh that
        herdr keeps open to the other machine, with the command line it gives it.
        """
        named = ['--session', session] if session else []
        bridge = shlex.join([str(self.far_cli), *named, 'remote-client-bridge'])
        ssh = self.client(
            'ssh', '-C', '-F', str(self.dir / 'ssh-config'), '-S', str(self.master),
            '-o', 'ControlMaster=auto', '-o', 'ControlPersist=600', '-T', target,
            f"printf '\\n%s\\n' 'herdr-remote-output-ready:1'\nexec {bridge}")
        return ['herdr', '--remote', target, *named], f'{shlex.join(ssh)} & wait; :'

    def remote_pane(self, target, session=None):
        """A pane attached to `target`, whose herdr answers from <target>/<session>.json."""
        (self.stub / target).mkdir()
        self.master.touch()
        args, script = self.remote_client(target, session)
        return self.pane(*args, script=script)

    def respawn(self, pane, command):
        """Replace what runs in `pane` and wait until it is up."""
        self.tmux('respawn-pane', '-k', '-t', pane, *command)
        self.wait_running()

    def agents(self, session, *statuses, title='claude'):
        """What `herdr agent list` prints for `session`, compact like herdr's."""
        listing = {'id': 'cli:agent:list', 'result': {'agents': [
            {'agent': 'claude', 'agent_status': status, 'pane_id': f'w1:p{i}',
             'terminal_title': title}
            for i, status in enumerate(statuses)], 'type': 'agent_list'}}
        (self.stub / f'{session}.json').write_text(json.dumps(listing, separators=(',', ':')))

    def listing(self, session, *agents, tabs=()):
        """Agents as `herdr agent list` gives them, and `tabs` as (id, label)."""
        agents = [{'agent_status': 'idle', 'pane_id': f'w1:p{i}', 'tab_id': 'w1:t1', **a}
                  for i, a in enumerate(agents, 1)]
        compact = {'separators': (',', ':')}
        (self.stub / f'{session}.json').write_text(json.dumps(
            {'id': 'cli:agent:list', 'result': {'agents': agents, 'type': 'agent_list'}},
            **compact))
        (self.stub / f'{session}.tabs.json').write_text(json.dumps(
            {'id': 'cli:tab:list', 'result': {'tabs': [
                {'tab_id': tab, 'label': label, 'workspace_id': tab.split(':')[0]}
                for tab, label in tabs], 'type': 'tab_list'}}, **compact))

    def calls(self, kind=None):
        """What was asked of herdr; `kind` keeps only `tab` renames or `pane` reports."""
        log = self.stub / 'calls.jsonl'
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return [call for call in calls if kind is None or call[1] == kind]

    def server_down(self, session):
        (self.stub / f'{session}.json').unlink()

    def bridge_pass(self):
        subprocess.run(['bash', str(BRIDGE), '--once'], env=self.env(), check=True,
                       capture_output=True, timeout=20)

    def option(self, pane, name):
        return self.tmux('display-message', '-p', '-t', pane, f'#{{{name}}}')

    # --- what the tab shows ----------------------------------------------------

    def test_a_blocked_agent_turns_the_tab_red(self):
        pane = self.pane('herdr')
        self.agents('default', 'idle', 'blocked', 'working')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')
        self.assertIn(BLOCK_RED, self.option(pane, '@cc_icon'))

    def test_a_working_agent_spins_the_tab(self):
        pane = self.pane('herdr')
        self.agents('default', 'idle', 'working', 'done')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    def test_done_stays_plain(self):
        pane = self.pane('herdr')
        self.agents('default', 'done', 'idle', 'unknown')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')
        self.assertNotIn('#[fg=', self.option(pane, '@cc_icon'))

    def test_the_tab_follows_the_agents(self):
        pane = self.pane('herdr')
        self.agents('default', 'blocked')
        self.bridge_pass()
        self.agents('default', 'working')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')
        self.agents('default', 'done')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')

    def test_a_status_spelled_in_a_title_is_not_a_status(self):
        pane = self.pane('herdr')
        self.agents('default', 'idle', title='"agent_status":"blocked"')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')

    # --- a turn that ended on a question (the $asked token) ----------------------

    def asked(self, status):
        return {'agent': 'claude', 'agent_status': status, 'tokens': {'asked': 'asked'}}

    def test_a_turn_that_ended_on_a_question_turns_the_tab_red(self):
        pane = self.pane('herdr')
        self.listing('default', self.asked('done'))
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')
        self.assertIn(BLOCK_RED, self.option(pane, '@cc_icon'))

    def test_a_question_outranks_a_working_agent(self):
        pane = self.pane('herdr')
        self.listing('default', {'agent': 'claude', 'agent_status': 'working'},
                     self.asked('idle'))
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')

    def test_a_question_already_answered_does_not_redden_a_working_agent(self):
        pane = self.pane('herdr')
        self.listing('default', self.asked('working'))
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    def test_a_token_left_behind_for_another_agent_is_ignored(self):
        # Pane metadata outlives the agent: a Claude killed with $asked set
        # leaves it on the pane for whatever runs there next.
        pane = self.pane('herdr')
        self.listing('default', {**self.asked('idle'), 'agent': 'codex'})
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')

    def test_asked_spelled_in_a_title_is_not_a_question(self):
        pane = self.pane('herdr')
        self.listing('default', {'agent': 'claude', 'agent_status': 'done',
                                 'terminal_title': '"asked":"asked"'})
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')

    # --- which session a pane shows --------------------------------------------

    def test_each_pane_follows_its_own_session(self):
        plain = self.pane('herdr')
        named = self.pane('herdr', '--session', 'beta')
        attached = self.pane('herdr', 'session', 'attach', 'gamma')
        self.agents('default', 'blocked')
        self.agents('beta', 'working')
        self.agents('gamma', 'idle')
        self.bridge_pass()
        self.assertEqual(self.option(plain, '@cc_state'), 'blocked')
        self.assertEqual(self.option(named, '@cc_state'), 'working')
        self.assertEqual(self.option(attached, '@cc_state'), 'idle')
        self.assertEqual(self.option(named, '@herdr_session'), 'beta')

    def test_an_unreachable_server_leaves_the_tab_as_it_was(self):
        pane = self.pane('herdr')
        self.agents('default', 'blocked')
        self.bridge_pass()
        self.server_down('default')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')

    def test_a_pane_herdr_has_left_is_cleared(self):
        pane = self.pane('fish')
        self.tmux('set-option', '-p', '-t', pane, '@herdr_session', 'default')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'blocked')
        self.tmux('set-option', '-p', '-t', pane, '@cc_icon', 'x')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), '')
        self.assertEqual(self.option(pane, '@herdr_session'), '')

    def test_other_panes_are_left_alone(self):
        pane = self.pane('fish')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'idle')
        self.agents('default', 'blocked')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'idle')

    # --- a client attached to another machine (--remote) -------------------------

    def test_a_remote_client_shows_the_agents_on_its_machine(self):
        pane = self.remote_pane('me@box')
        self.agents('default', 'idle')
        self.agents('me@box/default', 'working', 'blocked')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')
        self.assertIn(BLOCK_RED, self.option(pane, '@cc_icon'))

    def test_a_question_on_another_machine_turns_the_tab_red(self):
        pane = self.remote_pane('me@box')
        self.listing('me@box/default', self.asked('done'))
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')

    def test_a_remote_client_follows_its_own_session(self):
        pane = self.remote_pane('me@box', session='beta')
        self.agents('me@box/default', 'blocked')
        self.agents('me@box/beta', 'working')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    def test_a_session_name_is_not_mistaken_for_the_command(self):
        pane = self.remote_pane('me@box', session='my exec x')
        self.agents('me@box/my exec x', 'working')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    def test_each_remote_client_follows_its_own_machine(self):
        box, den = self.remote_pane('me@box'), self.remote_pane('me@den')
        self.agents('me@box/default', 'blocked')
        self.agents('me@den/default', 'working')
        self.bridge_pass()
        self.assertEqual(self.option(box, '@cc_state'), 'blocked')
        self.assertEqual(self.option(den, '@cc_state'), 'working')

    def test_a_remote_client_with_no_connection_is_left_alone(self):
        pane = self.pane('herdr', '--remote', 'somehost')
        self.agents('default', 'blocked')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), '')

    def test_a_machine_is_not_connected_to_without_herdr_s_connection(self):
        self.remote_pane('me@box')
        self.agents('me@box/default', 'blocked')
        self.master.unlink()
        self.bridge_pass()
        self.assertFalse((self.stub / 'connections').exists())

    def test_a_connection_closing_under_a_query_is_not_replaced_by_a_login(self):
        self.remote_pane('me@box')
        self.agents('me@box/default', 'blocked')
        (self.stub / 'me@box/closing').touch()
        self.bridge_pass()
        self.assertTrue((self.stub / 'connections').exists(), 'the query never ran')
        self.assertFalse((self.stub / 'logins').exists())

    def test_a_machine_that_never_answers_does_not_hold_up_other_tabs(self):
        # The remote pane comes first, so a pass that waited on it would paint
        # the local one only after giving up.
        self.remote_pane('me@box')
        (self.stub / 'me@box/hang').touch()
        local = self.pane('herdr')
        self.agents('default', 'blocked')
        bridge = subprocess.Popen(['bash', str(BRIDGE), '--once'], env=self.env(),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(bridge.wait)
        self.assertTrue(self.wait_for(lambda: self.option(local, '@cc_state') == 'blocked', 1.5),
                        'the local tab waited on the other machine')
        bridge.wait(timeout=10)   # and the pass gives up on it in the end

    def test_a_pane_a_remote_client_has_left_is_cleared(self):
        pane = self.remote_pane('me@box')
        self.agents('me@box/default', 'blocked')
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), 'blocked')
        self.respawn(pane, self.client('fish'))
        self.bridge_pass()
        self.assertEqual(self.option(pane, '@cc_state'), '')

    # --- herdr's tab names ------------------------------------------------------

    @staticmethod
    def claude(name, **extra):
        return {'agent': 'claude', 'terminal_title': f'* {name}',
                'terminal_title_stripped': name, **extra}

    @staticmethod
    def codex(title, **extra):
        return {'agent': 'codex', 'terminal_title': title,
                'terminal_title_stripped': title, **extra}

    def test_a_tab_takes_its_claude_session_name(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink'), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [['default', 'tab', 'rename', 'w1:t1', 'zink']])

    def test_a_tab_already_named_is_left_alone(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink'), tabs=[('w1:t1', 'zink')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [])

    def test_a_tab_renamed_by_hand_follows_the_session_again(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink'), tabs=[('w1:t1', 'my name')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [['default', 'tab', 'rename', 'w1:t1', 'zink']])

    def test_a_tab_without_a_named_agent_keeps_its_label(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink'), {'agent': 'opencode', 'tab_id': 'w1:t2'},
                     tabs=[('w1:t1', 'zink'), ('w1:t2', 'scratch'), ('w1:t3', 'shell')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [])

    def test_the_first_named_agent_names_a_split_tab(self):
        self.pane('herdr')
        self.listing('default', {'agent': 'opencode'}, self.claude('zink'),
                     self.claude('melonds'), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [['default', 'tab', 'rename', 'w1:t1', 'zink']])

    def test_a_name_is_one_line(self):
        self.pane('herdr')
        self.listing('default', self.claude(' two\nlines\t'), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [['default', 'tab', 'rename', 'w1:t1', 'two lines']])

    def test_opencode_names_its_tab_with_the_title_it_reports(self):
        # The title, not the terminal title, which OpenCode prefixes and cuts.
        self.pane('herdr')
        self.listing('default', {'agent': 'opencode',
                                 'terminal_title_stripped': 'OC | Eden libretro core p...',
                                 'tokens': {'session': 'Eden libretro core port'}},
                     tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls(),
                         [['default', 'tab', 'rename', 'w1:t1', 'Eden libretro core port']])

    def test_codex_drops_the_thread_id_and_reports_its_name(self):
        self.pane('herdr')
        self.listing('default', self.codex('Port Codex config' + THREAD), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls(), [
            ['default', *REPORT, '--token', 'session=Port Codex config'],
            ['default', 'tab', 'rename', 'w1:t1', 'Port Codex config']])

    def test_a_codex_name_already_reported_is_not_sent_again(self):
        self.pane('herdr')
        self.listing('default', self.codex('Port Codex config' + THREAD,
                                           tokens={'session': 'Port Codex config'}),
                     tabs=[('w1:t1', 'Port Codex config')])
        self.bridge_pass()
        self.assertEqual(self.calls(), [])

    def test_codex_with_only_a_thread_id_has_no_name(self):
        self.pane('herdr')
        self.listing('default', self.codex(THREAD[3:]), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls(), [])

    def test_a_codex_name_that_went_away_is_cleared(self):
        self.pane('herdr')
        self.listing('default', self.codex(THREAD[3:], tokens={'session': 'old chat'}),
                     tabs=[('w1:t1', 'old chat')])
        self.bridge_pass()
        self.assertEqual(self.calls(), [['default', *REPORT, '--clear-token', 'session']])

    def test_agy_names_its_tab_with_its_terminal_title(self):
        # The title its title.sh sets; the sidebar reads it there itself, so
        # nothing is reported back.
        self.pane('herdr')
        self.listing('default', {'agent': 'agy', 'terminal_title': 'Port the save manager',
                                 'terminal_title_stripped': 'Port the save manager'},
                     tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls(),
                         [['default', 'tab', 'rename', 'w1:t1', 'Port the save manager']])

    def test_a_named_session_is_renamed_through_its_own_server(self):
        self.pane('herdr', '--session', 'beta')
        self.listing('beta', self.claude('zink'), tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls('tab'), [['beta', 'tab', 'rename', 'w1:t1', 'zink']])

    # --- herdr's sidebar name for Claude ($session) ------------------------------

    def test_a_claude_name_is_reported_for_the_sidebar(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink'))
        self.bridge_pass()
        self.assertEqual(self.calls('pane'), [['default', *REPORT, '--token', 'session=zink']])

    def test_a_question_marks_the_sidebar_name_but_not_the_tab(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink', agent_status='done',
                                            tokens={'asked': 'asked', 'session': 'zink'}),
                     tabs=[('w1:t1', '1')])
        self.bridge_pass()
        self.assertEqual(self.calls('pane'), [['default', *REPORT, '--token', 'session=' + MARK + 'zink']])
        self.assertEqual(self.calls('tab'), [['default', 'tab', 'rename', 'w1:t1', 'zink']])

    def test_an_answered_question_unmarks_the_sidebar_name(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink', agent_status='working',
                                            tokens={'asked': 'asked', 'session': MARK + 'zink'}))
        self.bridge_pass()
        self.assertEqual(self.calls('pane'), [['default', *REPORT, '--token', 'session=zink']])

    def test_a_sidebar_name_already_reported_is_not_sent_again(self):
        self.pane('herdr')
        self.listing('default', self.claude('zink', tokens={'session': 'zink'}),
                     self.claude('melonds', agent_status='idle',
                                 tokens={'asked': 'asked', 'session': MARK + 'melonds'}))
        self.bridge_pass()
        self.assertEqual(self.calls('pane'), [])

    # --- the shared ticker -------------------------------------------------------

    def test_the_ticker_keeps_a_working_herdr_pane(self):
        # tmux-status.sh --tick clears a "working" pane whose process is not an
        # assistant. herdr's pane has to count as one, or the spinner the
        # bridge started is wiped a second later.
        pane = self.pane('herdr')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'working')
        ticker = subprocess.Popen(['bash', str(STATUS), '--tick'], env=self.env(),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  start_new_session=True)
        time.sleep(1.5)
        os.killpg(ticker.pid, signal.SIGKILL)
        ticker.wait()
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    # --- the loop ~/.tmux.conf starts ---------------------------------------------

    def start_loop(self):
        """Start the loop the way ~/.tmux.conf does, from a copy of the bridge.

        A copy laid out as in the repo, since the bridge finds tmux-status.sh
        two levels up from itself, so a test can touch it and kill its loop
        without reaching the repo's file or the user's own loop.
        """
        tmux_dir = self.dir / 'repo/home/.tmux'
        hooks = self.dir / 'repo/config/.claude/hooks'
        tmux_dir.mkdir(parents=True)
        hooks.mkdir(parents=True)
        (hooks / STATUS.name).symlink_to(STATUS)
        self.loop = tmux_dir / BRIDGE.name
        shutil.copy2(BRIDGE, self.loop)
        subprocess.run(['bash', str(self.loop)], env=self.env(), check=True,
                       capture_output=True, timeout=20)
        return self.loop

    def loops(self):
        """The pids of the loops running the copy start_loop made."""
        found = subprocess.run(['pgrep', '-f', f'{self.loop} --run'],
                               capture_output=True, text=True).stdout
        return set(found.split())

    @staticmethod
    def wait_for(check, seconds=5):
        deadline = time.monotonic() + seconds
        while not check():
            if time.monotonic() > deadline:
                return False
            time.sleep(0.1)
        return True

    def test_the_loop_paints_the_tab(self):
        pane = self.pane('herdr')
        self.agents('default', 'blocked')
        self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked'),
                        'the loop never painted the tab')

    def test_starting_the_loop_again_leaves_one_running(self):
        pane = self.pane('herdr')
        self.agents('default', 'blocked')
        script = self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked'))
        subprocess.run(['bash', str(script)], env=self.env(), check=True,
                       capture_output=True, timeout=20)
        time.sleep(0.5)
        self.assertEqual(len(self.loops()), 1)

    def test_the_loop_hands_over_when_the_script_changes(self):
        pane = self.pane('herdr')
        self.agents('default', 'blocked')
        script = self.start_loop()
        # Painted means it has read its own mtime, which a touch before then
        # would only become.
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked'))
        old = self.loops()
        # Well past a second: stat reports whole seconds.
        mtime = script.stat().st_mtime + 10
        os.utime(script, (mtime, mtime))

        def taken_over():
            now = self.loops()
            return len(now) == 1 and not now & old
        self.assertTrue(self.wait_for(taken_over), 'no fresh loop took over')
        self.agents('default', 'working')
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'working'),
                        'the fresh loop does not paint')

    def test_the_loop_keeps_the_tab_of_a_machine_that_misses_once(self):
        pane = self.remote_pane('me@box')
        self.agents('me@box/default', 'blocked')
        self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked'))
        miss = self.stub / 'me@box/miss'
        miss.touch()
        self.assertTrue(self.wait_for(lambda: not miss.exists()), 'never asked again')
        self.assertFalse(self.wait_for(lambda: self.option(pane, '@cc_state') != 'blocked', 3),
                         'one miss cleared the tab')

    def test_the_loop_clears_the_tab_of_a_machine_that_stays_away(self):
        pane = self.remote_pane('me@box')
        self.agents('me@box/default', 'working')
        self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'working'))
        self.server_down('me@box/default')
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'idle', 15),
                        'the spinner was left running')
        self.agents('me@box/default', 'blocked')
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked', 20),
                        'the tab did not come back with the machine')

    def test_a_client_started_after_a_lost_one_is_asked_at_once(self):
        # Not after the wait the lost connection before it had earned.
        pane = self.remote_pane('me@box')
        self.agents('me@box/default', 'working')
        self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'working'))
        self.server_down('me@box/default')
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'idle', 15))
        self.agents('me@box/default', 'blocked')
        args, script = self.remote_client('me@box')
        self.respawn(pane, self.client(*args, script=script))
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'blocked', 4),
                        'the new client waited for the old one')

    def test_an_answer_that_comes_after_the_client_left_is_cleared(self):
        pane = self.remote_pane('me@box')
        self.agents('me@box/default', 'working')
        self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == 'working'))
        (self.stub / 'me@box/slow').touch()
        self.assertTrue(self.wait_for((self.stub / 'me@box/slow-started').exists))
        self.agents('me@box/default', 'blocked')   # what that query will find
        self.respawn(pane, self.client('fish'))
        time.sleep(2.5)   # cleared, then painted by the late answer
        # With no herdr pane left the loop looks only every five seconds.
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_state') == '', 8),
                        'the late answer stayed on the tab')

    def test_the_loop_hands_over_while_a_machine_is_not_answering(self):
        # A query still waiting on the machine must not hold the loop's lock,
        # or the fresh loop takes it for a live one and exits.
        self.remote_pane('me@box')
        (self.stub / 'me@box/hang').touch()
        local = self.pane('herdr')
        self.agents('default', 'blocked')
        script = self.start_loop()
        self.assertTrue(self.wait_for(lambda: self.option(local, '@cc_state') == 'blocked'))
        mtime = script.stat().st_mtime + 10
        os.utime(script, (mtime, mtime))
        time.sleep(4)   # the old loop has handed over, and its query has given up
        self.agents('default', 'working')
        self.assertTrue(self.wait_for(lambda: self.option(local, '@cc_state') == 'working'),
                        'no loop is left')

    # --- a tmux split from a herdr pane (--split) -----------------------------------

    def focus(self, session, cwd, foreground_cwd=None):
        """What `herdr pane list` prints: a pane in focus at `cwd`, and one not."""
        other = self.dir / 'elsewhere'
        other.mkdir(exist_ok=True)
        panes = [{'pane_id': 'w1:p1', 'focused': False, 'cwd': str(other)},
                 {'pane_id': 'w1:p2', 'focused': True, 'cwd': str(cwd),
                  'foreground_cwd': str(foreground_cwd or cwd)}]
        (self.stub / f'{session}.panes.json').write_text(json.dumps(
            {'id': 'cli:pane:list', 'result': {'panes': panes, 'type': 'pane_list'}},
            separators=(',', ':')))

    def split(self, pane, *flags):
        """Split `pane` the way ~/.tmux.conf does; the new pane's directory."""
        before = set(self.tmux('list-panes', '-a', '-F', '#{pane_id}').split())
        subprocess.run(['bash', str(BRIDGE), '--split', pane, *flags, self.signed('sleep 60')],
                       env=self.env(), check=True, capture_output=True, timeout=20)
        new = set(self.tmux('list-panes', '-a', '-F', '#{pane_id}').split()) - before
        self.assertEqual(len(new), 1, 'one new pane')
        self.wait_running()
        return self.option(new.pop(), 'pane_current_path')

    def test_a_split_opens_where_the_herdr_pane_in_focus_is(self):
        pane = self.pane('herdr')
        here = self.dir / 'project'
        here.mkdir()
        self.focus('default', here)
        self.assertEqual(self.split(pane, '-h'), str(here))

    def test_a_split_takes_the_shell_directory_over_what_runs_in_it(self):
        pane = self.pane('herdr', '--session', 'beta')
        shell, build = self.dir / 'project', self.dir / 'project-build'
        shell.mkdir()
        build.mkdir()
        self.focus('beta', shell, foreground_cwd=build)
        self.assertEqual(self.split(pane, '-v'), str(shell))

    def test_a_split_herdr_cannot_answer_opens_where_the_tmux_pane_is(self):
        pane = self.pane('herdr')   # no pane list: the server is down
        self.assertEqual(self.split(pane), self.option(pane, 'pane_current_path'))

    def test_a_split_does_not_wait_on_a_herdr_that_never_answers(self):
        pane = self.pane('herdr')
        here = self.dir / 'project'
        here.mkdir()
        self.focus('default', here)
        (self.stub / 'default.hang').touch()
        started = time.monotonic()
        self.assertEqual(self.split(pane), self.option(pane, 'pane_current_path'))
        self.assertLess(time.monotonic() - started, 10)

    def test_a_split_from_a_remote_client_opens_where_the_tmux_pane_is(self):
        pane = self.pane('herdr', '--remote', 'box')
        here = self.dir / 'project'
        here.mkdir()
        self.focus('default', here)
        self.assertEqual(self.split(pane), self.option(pane, 'pane_current_path'))

    # --- a new tmux window from a herdr pane (--window) ------------------------------

    def window(self, pane):
        """Open a window from `pane` the way ~/.tmux.conf does; the pane in it."""
        before = set(self.tmux('list-panes', '-a', '-F', '#{pane_id}').split())
        subprocess.run(['bash', str(BRIDGE), '--window', pane, self.signed('sleep 60')],
                       env=self.env(), check=True, capture_output=True, timeout=20)
        new = set(self.tmux('list-panes', '-a', '-F', '#{pane_id}').split()) - before
        self.assertEqual(len(new), 1, 'one new pane')
        self.wait_running()
        new = new.pop()
        self.assertNotEqual(self.option(new, 'window_id'), self.option(pane, 'window_id'),
                            'in a window of its own')
        return new

    def test_a_new_window_opens_where_the_herdr_pane_in_focus_is(self):
        pane = self.pane('herdr')
        here = self.dir / 'project'
        here.mkdir()
        self.focus('default', here)
        self.assertEqual(self.option(self.window(pane), 'pane_current_path'), str(here))

    def test_a_new_window_opens_in_front_in_the_herdr_pane_s_session(self):
        pane = self.pane('herdr')
        # Newer, so a new-window that names no session would land here.
        self.tmux('new-session', '-d', '-s', 'other', 'sleep', '120')
        self.focus('default', self.dir)
        new = self.window(pane)
        self.assertEqual(self.option(new, 'session_name'), 'test')
        self.assertEqual(self.option(new, 'window_active'), '1')

    def test_a_new_window_herdr_cannot_answer_opens_where_the_tmux_pane_is(self):
        self.pane('fish')   # the session starts somewhere else
        there = self.dir / 'there'
        there.mkdir()
        pane = self.pane('herdr', cwd=there)   # no pane list: the server is down
        self.assertEqual(self.option(self.window(pane), 'pane_current_path'), str(there))


@unittest.skipUnless(shutil.which('bash') and shutil.which('jq') and shutil.which('tmux'),
                     'needs bash, jq and tmux')
class HookInsideHerdrTests(unittest.TestCase):
    """Claude's hooks inside herdr report a turn that ended on a question.

    herdr starts its agents without TMUX_PANE, so tmux-status.sh has no tmux
    pane to paint there. Instead it reports the pane token $asked to herdr,
    which herdr-status.sh reads and herdr's sidebar shows.
    """
    REPORT = ['default', 'pane', 'report-metadata', 'w1:p1', '--source', 'dotfiles:tmux-status']
    QUESTION = 'Tests pass.\n\n**Which approach do you want?**'

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix='herdr-hook-'))
        self.bin = self.dir / 'bin'
        self.bin.mkdir()
        cli = self.bin / 'herdr'
        cli.write_text(CLI_STUB)
        cli.chmod(0o755)

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def hook(self, verb, event, **env_extra):
        env = {k: v for k, v in os.environ.items()
               if k not in ('TMUX', 'TMUX_PANE')
               and not k.startswith(('HERDR_', 'TMUX_STATUS_'))}
        env.update(PATH=f'{self.bin}:{env.get("PATH", "/usr/bin:/bin")}',
                   HERDR_STUB=str(self.dir), HERDR_ENV='1', HERDR_PANE_ID='w1:p1',
                   XDG_RUNTIME_DIR=str(self.dir), **env_extra)
        result = subprocess.run(['bash', str(STATUS), verb], input=json.dumps(event),
                                env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual((result.returncode, result.stdout), (0, ''))

    def stop(self, message, **env_extra):
        self.hook('idle', {'hook_event_name': 'Stop', 'last_assistant_message': message},
                  **env_extra)

    def calls(self):
        log = self.dir / 'calls.jsonl'
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def test_a_turn_that_ends_on_a_question_reports_asked(self):
        self.stop(self.QUESTION)
        self.assertEqual(self.calls(), [self.REPORT + ['--token', 'asked=asked']])

    def test_a_turn_that_ends_on_a_statement_clears_asked(self):
        self.stop('All tests pass.')
        self.assertEqual(self.calls(), [self.REPORT + ['--clear-token', 'asked']])

    def test_moving_on_clears_asked(self):
        self.hook('working', {'hook_event_name': 'UserPromptSubmit'})
        self.hook('working', {'hook_event_name': 'PreToolUse', 'tool_name': 'Bash'})
        self.hook('reset', {'hook_event_name': 'SessionStart'})
        self.hook('off', {'hook_event_name': 'SessionEnd'})
        self.assertEqual(self.calls(), [self.REPORT + ['--clear-token', 'asked']] * 4)

    def test_dialogs_are_left_to_herdr(self):
        self.hook('blocked', {'hook_event_name': 'PermissionRequest'})
        self.assertEqual(self.calls(), [])

    def test_other_assistants_do_not_report(self):
        # Codex runs its hooks in one daemon whose HERDR_PANE_ID may be any
        # pane's; OpenCode and OpenClaw paint tmux through their own adapters.
        for adapter in ('TMUX_STATUS_CODEX', 'TMUX_STATUS_OPENCODE', 'TMUX_STATUS_OPENCLAW'):
            self.stop(self.QUESTION, **{adapter: '1'})
        self.assertEqual(self.calls(), [])

    def test_verbs_tmux_runs_do_not_report(self):
        # A tmux server started inside herdr hands HERDR_PANE_ID to its jobs.
        for verb in ('next', 'name', 'names'):
            self.hook(verb, {}, TMUX=f'{self.dir}/no-server,0,0')
        self.assertEqual(self.calls(), [])

    def test_a_hook_in_a_tmux_pane_leaves_herdr_alone(self):
        self.stop(self.QUESTION, TMUX_PANE='%0', TMUX=f'{self.dir}/no-server,0,0')
        self.assertEqual(self.calls(), [])


if __name__ == '__main__':
    unittest.main()
