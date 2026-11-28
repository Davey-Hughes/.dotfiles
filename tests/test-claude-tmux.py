#!/usr/bin/env python3
"""Claude Code's tmux-status ticker, on an isolated tmux server.

The ticker (tmux-status.sh --tick) animates every pane in state "working" and
clears the state of any such pane whose process is no longer an assistant.
These run it against a private server and lock directory, so neither the
user's tmux nor their live ticker is touched.
"""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
STATUS = ROOT / 'config/.claude/hooks/tmux-status.sh'


@unittest.skipUnless(shutil.which('tmux'), 'needs tmux')
class TickerTests(unittest.TestCase):
    def setUp(self):
        # Resolved, as the script resolves itself: on macOS the temp directory
        # is reached through the /var -> /private/var link.
        self.dir = Path(tempfile.mkdtemp(prefix='claude-tmux-')).resolve()
        self.socket = self.dir / 'tmux.sock'
        self.runtime = self.dir / 'run'
        self.runtime.mkdir()

    def tearDown(self):
        subprocess.run(['tmux', '-S', str(self.socket), 'kill-server'], capture_output=True)
        shutil.rmtree(self.dir, ignore_errors=True)

    def tmux(self, *args):
        return subprocess.run(['tmux', '-S', str(self.socket), *args],
                              capture_output=True, text=True, check=True).stdout.strip()

    def pane_running(self, command):
        """A pane whose pane_current_command reads `command`.

        A copy of bash under that name, which stays up on `sleep`; the `; :`
        keeps bash from exec'ing sleep in its place. Not a copy of sleep
        itself: macOS kills a copy of one of its own signed binaries on launch.
        """
        program = self.dir / command
        shutil.copyfile(shutil.which('bash'), program)
        program.chmod(0o755)
        self.tmux('-f', '/dev/null', 'new-session', '-d', '-s', 'test', str(program),
                  '-c', 'sleep 120; :')
        pane = self.tmux('display-message', '-p', '-t', 'test', '#{pane_id}')
        for _ in range(30):
            if self.tmux('display-message', '-p', '-t', pane, '#{pane_current_command}') == command:
                return pane
            time.sleep(0.1)
        self.fail(f'pane never showed {command}')

    def env(self):
        env = {k: v for k, v in os.environ.items()
               if k not in ('TMUX', 'TMUX_PANE')
               and not k.startswith(('HERDR_', 'TMUX_STATUS_'))}
        env['TMUX'] = f'{self.socket},0,0'
        env['XDG_RUNTIME_DIR'] = str(self.runtime)
        return env

    def run_ticker(self, seconds=1.5):
        ticker = subprocess.Popen(['bash', str(STATUS), '--tick'], env=self.env(),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  start_new_session=True)
        time.sleep(seconds)
        os.killpg(ticker.pid, signal.SIGKILL)
        ticker.wait()

    def option(self, pane, name):
        return self.tmux('display-message', '-p', '-t', pane, f'#{{{name}}}')

    def copy_of_status(self):
        """A copy of tmux-status.sh, so a test can touch it and kill the ticker
        it starts without reaching the repo's file or the user's own ticker."""
        script = self.dir / STATUS.name
        shutil.copy2(STATUS, script)
        self.addCleanup(subprocess.run, ['pkill', '-f', f'{script} --tick'],
                        capture_output=True)
        return script

    @staticmethod
    def wait_for(check, seconds=5):
        deadline = time.monotonic() + seconds
        while not check():
            if time.monotonic() > deadline:
                return False
            time.sleep(0.1)
        return True

    def test_a_working_hook_starts_the_spinner(self):
        script = self.copy_of_status()
        pane = self.pane_running('claude')
        subprocess.run(['bash', str(script), 'working'],
                       input='{"hook_event_name":"UserPromptSubmit"}',
                       env={**self.env(), 'TMUX_PANE': pane}, text=True, check=True,
                       capture_output=True, timeout=20)
        self.assertEqual(self.option(pane, '@cc_state'), 'working')
        first = self.option(pane, '@cc_icon')
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_icon') != first),
                        'the spinner never moved')

    def test_the_ticker_retires_when_the_script_changes(self):
        script = self.copy_of_status()
        pane = self.pane_running('claude')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'working')
        ticker = subprocess.Popen(['bash', str(script), '--tick'], env=self.env(),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                  start_new_session=True)
        # A frame means it has read its own mtime, which a touch before then
        # would only become.
        self.assertTrue(self.wait_for(lambda: self.option(pane, '@cc_icon') != ''))
        # Well past a second: stat reports whole seconds.
        mtime = script.stat().st_mtime + 10
        os.utime(script, (mtime, mtime))
        try:
            ticker.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.fail('the ticker kept running the old copy')

    def test_keeps_a_working_claude_pane_with_no_colour_yet(self):
        # refresh_state sets @cc_state and @cc_colour in two tmux calls, so on
        # every idle -> working the ticker can catch "working" with the idle
        # state's empty colour still in place. That pane is still claude's.
        pane = self.pane_running('claude')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'working')
        self.tmux('set-option', '-p', '-t', pane, '@cc_colour', '')
        self.tmux('set-option', '-p', '-t', pane, '@cc_name', 'cve')
        self.run_ticker()
        self.assertEqual(self.option(pane, '@cc_name'), 'cve')
        self.assertEqual(self.option(pane, '@cc_state'), 'working')

    def test_clears_a_working_pane_the_assistant_has_left(self):
        pane = self.pane_running('fish')
        self.tmux('set-option', '-p', '-t', pane, '@cc_state', 'working')
        self.tmux('set-option', '-p', '-t', pane, '@cc_colour', 'colour216')
        self.tmux('set-option', '-p', '-t', pane, '@cc_name', 'cve')
        self.run_ticker()
        self.assertEqual(self.option(pane, '@cc_state'), '')
        self.assertEqual(self.option(pane, '@cc_name'), '')


if __name__ == '__main__':
    unittest.main()
