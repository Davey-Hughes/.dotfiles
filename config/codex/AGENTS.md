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
  coauthor trailers to commits, PRs, comments, documentation, or other output.
  Preserve existing authorship, licenses, and repository-required sign-offs.

## Shell

- When a shell variable feeds a recursive deletion or destructive sync, use
  `"${VAR:?}"`, never plain `"$VAR"`. This includes `rm -r`, `find -delete`,
  `find -exec rm`, `fd -x rm`, `rsync --delete`, `rclone sync`, and `git clean -f`.
  Apply this to scripts and examples as well as commands you execute.
  Quoting and `set -u` do not protect against a variable set to an empty string.

## Files and home directory

- Keep `$HOME` sparse. Do not create new top-level files or directories there
  unless explicitly requested or required by an existing tool configuration.
- Put deliverables in the project. Keep scratch scripts, logs, plans, and status
  reports out of the working tree unless requested.
- Use a provided session scratch directory for temporary work, otherwise a
  unique directory under `${TMPDIR:-/tmp}`. Do not use the home directory.
- Put notes a later session will read (handoffs, ledgers, task records,
  briefs) in `${XDG_STATE_HOME:-$HOME/.local/state}/agents/<project>/<task>/`,
  where `<project>` is the repository's directory name. Do not put them in
  the scratch directory (`/tmp` is tmpfs and a reboot wipes it), `~/temp`,
  `~/.local/share`, or the working tree. Large outputs such as builds and
  media copies go in `~/temp/<task>/`.
- Put durable tool configuration, data, state, and caches in the corresponding
  XDG directories. Prefer a tool's redirect flag or environment variable when
  it would otherwise create new home entries. If it cannot be redirected,
  explain that before running it. Preserve existing tool state when relocating.

## Pull requests

- On forge.daveynet.xyz, keep a PR title short enough that the title plus
  ` (#N)` fits in 72 columns (65 characters up to #999). Write descriptions as
  ordinary Markdown, one line per paragraph.
- Merge with `forge-merge`: show me `forge-merge --dry-run <N>`, then run
  `forge-merge --yes <N>`. Never use the plain merge button.
