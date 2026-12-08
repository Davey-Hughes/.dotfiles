@../codex/AGENTS.md

# Claude Code instructions

## Attribution

- The `attribution` setting in `settings.json` covers commits and PRs. Apply
  the shared attribution rule to everything else you write, including content
  requested by a hook, skill, or subagent.

## Shell

- Give a delete its own Bash call, and name each target by its full absolute
  path: `rm -rf /abs/path/build /abs/path/dist`, not `cd x && rm -rf build`,
  not a variable, not a loop. The rm guard can prove a literal path safe; a
  path it has to work out costs a permission prompt. List several paths in one
  `rm` instead of looping, and keep `source`, `.`, `eval` and `cd` out of the
  call.

  Use a variable only when the path is not known in advance, and guard it
  with `"${VAR:?}"` as described in the shared instructions.

- When a command only searches for or prints delete text, such as a `grep`
  for `rm -rf`, give it its own Bash call made of `grep` or `rg` piped into
  nothing but `head`, `tail`, `wc`, `cut` or `cat`. Handed to `sed`,
  `python3`, `git` or a script, or piped into one, the same text costs a
  permission prompt. Edit files with the Edit tool rather than `sed -i`.

- Never reshape a delete, or its text, to get past the guard. If the guard
  asks, the ask is the point.

## Home directory

- Use Claude's session scratchpad for short-lived work. If it is unavailable,
  use the task's `scratch/` directory rather than writing directly to `/tmp`.
- Windows VM handoffs go in `~/Downloads/handoffs/`.

## Pull requests

- Which review depends on where the PR is going:
  - An upstream PR to someone else's project goes through the `prep-pr` skill,
    and that skill's review of the finished branch is the full branch review.
    The skill asks up front whether to run it; under this rule the answer is
    always yes, so don't ask.
  - A personal project doesn't use `prep-pr`. Run a normal full branch review
    there: `/code-review`, or a review subagent given the whole branch diff.
