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
- Keep a handoff to the current state; history goes to the project's docs or
  is dropped.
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
  Standing approval: a session may delete, without asking me first, Cargo
  `target*` directories that it or its subagents created under its own task's
  `scratch/`, including inside a review worktree there, as soon as the review
  or fix round that used them ends. First check that no process uses them and
  that they hold only build output. Delete by exact path, never the parent. If
  the rm guard asks, that prompt still stands. Every other closeout deletion
  needs approval as above, including worktrees themselves, `bin/` folders and
  other sessions' paths.
- Put durable tool configuration, data, state, and caches in the corresponding
  XDG directories. Prefer a tool's redirect flag or environment variable when
  it would otherwise create new home entries. If it cannot be redirected,
  explain that before running it. Preserve existing tool state when relocating.

## Sessions and context

Every call re-reads the whole conversation, so a long session costs several
times a short one. These rules keep context small without dropping any gate,
review or check.

- One session per PR or task. When the context passes about 250k tokens,
  bring the handoff up to date and tell me it is time to start a fresh
  session (`/clear` in Claude Code). After a long break, start fresh from the
  handoff rather than resuming a large session.
- On planned work with several tasks, the controller stays thin: it
  dispatches, reads reports and talks to me. Code reading, gate and test runs
  and browser checks go to subagents that report back in a few lines.
- Size a subagent's task to finish in under about 350 tool calls; split a
  bigger one in the plan before dispatching it.
- A plan names the files, the locations and the checks that prove each task.
  It holds code only where the plan is the first place that code exists,
  never code the implementer can derive from code already there.
- Read ranges, not files: search, then read the lines needed. Send long test
  and gate output (the gate is the project's full local check) to a log file
  in the scratch directory and read its summary lines; never pipe the gate
  itself through `tail`, which masks its exit status.

## Code comments

- A comment says why: the reason, the invariant, what breaks if it changes.
  History (what the code used to do, how a defect was found, a PR's story)
  and measurements go in the docs or are dropped, never in a comment. A
  comment may point at a doc section or an issue number. In someone else's
  project, follow its comment style.

## Project instruction files

- In my own projects, `AGENTS.md` is committed and written for coding
  agents, whoever runs them: commands, gates, conventions, layout and
  standing decisions. `CLAUDE.md` holds only `@AGENTS.md`.
- Nothing in a project's `AGENTS.md` depends on one machine: no home paths,
  local hosts or mounts, personal tools or agent memory. A fact about one
  project on this machine goes in the harness's memory for that project; this
  file takes only what holds across projects.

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
- On the forge (Forgejo at forge.daveynet.xyz; git remotes use
  git.daveynet.xyz), keep a PR title short enough that the title plus
  ` (#N)` fits in 72 columns (65 characters up to #999). Write descriptions as
  ordinary Markdown, one line per paragraph.
- I merge PRs. A session coordinating the work (there isn't always one) may
  also merge a PR that has passed its review with green CI, unless a question
  to me is still open. Merge with `forge-merge`: show me
  `forge-merge --dry-run <N>`, then run `forge-merge --yes <N>`. Never use the
  plain merge button.
- `gh` is signed in to GitHub, not the forge: for the forge's PRs, CI runs and
  branches use the gitea MCP where the harness has it, otherwise `gt`.
