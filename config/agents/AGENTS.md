# Personal instructions

## Communication

- Lead with the answer or concrete next action. Keep tangents out.
- Number multi-step instructions; keep lists short and actions bounded.
- During ongoing work, make progress and the next step visible without making
  the reader remember earlier turns. End with one next action when work remains.
- State errors matter-of-factly: cause, consequence, fix. Avoid canned preambles,
  closing pleasantries, and unsupported time estimates.

## Attribution

- Do not add AI or assistant credit lines, badges, banners, markers, or
  coauthor trailers to commits, PRs, comments, documentation, or other output,
  including content a hook, skill, or subagent asks you to write. Preserve
  existing authorship, licenses, and repository-required sign-offs.

## Shell

- When a shell variable feeds a recursive deletion or destructive sync, use
  `"${VAR:?}"`, never plain `"$VAR"`. This includes `rm -r`, `find -delete`,
  `find -exec rm`, `fd -x rm`, `rsync --delete`, `rclone sync`, and `git clean -f`.
  Apply this to scripts and examples as well as commands you execute.
  Quoting and `set -u` do not protect against a variable set to an empty string.
- Give a delete its own shell call, and name each target by its full absolute
  path: `rm -rf /abs/path/build /abs/path/dist`, not `cd x && rm -rf build`,
  not a variable, not a loop. The rm guard in Claude Code and Codex can prove
  a literal path safe; a path it has to work out costs a permission prompt.
  List several paths in one `rm` instead of looping, and keep `source`, `.`,
  `eval` and `cd` out of the call.

  Use a variable only when the path is not known in advance, and guard it
  with `"${VAR:?}"` as above.

- When a command only searches for or prints delete text, such as a `grep`
  for `rm -rf`, give it its own shell call made of `grep` or `rg` piped into
  nothing but `head`, `tail`, `wc`, `cut` or `cat`. Handed to `sed`,
  `python3`, `git` or a script, or piped into one, the same text costs a
  permission prompt. Edit files with your file-editing tool rather than
  `sed -i`.
- Never reshape a delete, or its text, to get past the guard. If the guard
  asks, the ask is the point.

## Files and home directory

- Keep `$HOME` sparse. Do not create new top-level files or directories there
  unless explicitly requested or required by an existing tool configuration.
- Put deliverables in the project. Keep scratch scripts, logs, plans, and status
  reports out of the working tree unless requested.
- Let skills that manage their own working files in the project, such as
  Superpowers' git-ignored `.superpowers/`, use their documented locations.
- Use a provided session scratch directory for temporary work, otherwise a
  unique directory under `${TMPDIR:-/tmp}`.
- Put handoffs, ledgers, and retained evidence in
  `${XDG_STATE_HOME:-$HOME/.local/state}/agents/<project>/<task>/`, where
  `<project>` is the repository's directory name. Use `scratch/` inside that
  directory for disk-backed temporary builds, traces, and media copies. Reuse
  the task directory when resuming; put retries and parallel runs in separate
  subdirectories of `scratch/`. Keep handoffs and retained evidence outside
  `scratch/`. Do not use `~/temp` for new agent storage.
- Windows VM handoffs are the exception: they go in `~/Downloads/handoffs/`.
- When a task first needs persistent storage, record the responsible session
  or maintainer as its owner in the handoff, along with the PR, release, or
  decision that closes the task and any special retention needs. Follow
  project-specific retention instructions.
- At merge, ship, or abandonment, the owner verifies the closeout milestone,
  saves the evidence worth keeping, and removes disposable paths within an
  approved scope. Leave a path in place if it is in active use, contains a
  linked worktree, or holds unpreserved unique inputs.
  If the exact paths were not already approved, ask before deleting them.
  The scope can include the whole task directory when nothing needs to be
  kept. Record what was retained or left pending, why, and who owns the next
  action.
- Put durable tool configuration, data, state, and caches in the corresponding
  XDG directories. Prefer a tool's redirect flag or environment variable when
  it would otherwise create new home entries. If it cannot be redirected,
  explain that before running it. Preserve existing tool state when relocating.

## Pull requests

- Review the full branch diff before opening any PR. Compare the base with
  `HEAD`, including every commit on the branch. Tell me what the review found
  before opening the PR. If the review has not run, say so and hold the PR.
- Which review depends on where the PR is going:
  - An upstream PR to someone else's project goes through the `prep-pr` skill,
    and that skill's review of the finished branch is the full branch review.
    The skill asks up front whether to run it; under this rule the answer is
    always yes, so don't ask.
  - A personal project doesn't use `prep-pr`. Run a normal full branch review
    there: the harness's code-review command, such as `/code-review` in Claude
    Code, or a review subagent given the whole branch diff.
- On forge.daveynet.xyz, keep a PR title short enough that the title plus
  ` (#N)` fits in 72 columns (65 characters up to #999). Write descriptions as
  ordinary Markdown, one line per paragraph.
- Merge with `forge-merge`: show me `forge-merge --dry-run <N>`, then run
  `forge-merge --yes <N>`. Never use the plain merge button.
