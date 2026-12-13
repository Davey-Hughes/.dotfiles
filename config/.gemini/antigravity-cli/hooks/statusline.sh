#!/usr/bin/env bash
# statusline.sh -- agy's status line, laid out like Claude Code's
# (~/.config/.claude/hooks/statusline.sh) so the two read alike.
#
# agy runs "statusLine" in settings.json beside this, with the session's
# state as JSON on stdin (the same JSON hooks/title.sh gets), and shows what
# this prints. Prints, for example:
#   Gemini 4 Neon · high · $1.23 · 42% ctx 84k/1M · 94% cache · 1h05m · +120 -14 · wt:my-feature
#
# PROVISIONAL: the field paths come from strings in the agy binary, not from
# a real payload, so each part tries the Claude Code name first and agy's
# likely one after it. Parts with no value are left out.

# One field per line, so mapfile keeps an empty field as an empty element.
# Token counts print as 950, 8.4k, 84k, 1M or 1.5M; zero prints nothing.
mapfile -t f < <(jq -r '
  def tokens:
    if   . <= 0   then ""
    elif . >= 1e6 then (. / 1e5 | round / 10 | tostring) + "M"
    elif . >= 1e4 then (. / 1e3 | round | tostring) + "k"
    elif . >= 1e3 then (. / 1e2 | round / 10 | tostring) + "k"
    else tostring
    end;
  def obj(k): if type == "object" then .[k] else null end;
  (.context_window // {}) as $c |
  ($c.context_window_size // .context_window_size // 0) as $size |
  ($c.total_input_tokens // $c.total_tokens // 0) as $used |
  (.model | if type == "object" then .display_name // .name // .id else . end) // "?",
  (.effort | if type == "object" then .level else . end) // "",
  (.cost | if type == "object" then .total_cost_usd else . end) // "",
  ($c.used_percentage // (if $size > 0 then $used / $size * 100 else 0 end) | floor),
  ($used | tokens),
  ($size | tokens),
  (.prompt_cache.hit_ratio | if . == null then "" else . * 100 | round end),
  (.cost | obj("total_lines_added")) // 0,
  (.cost | obj("total_lines_removed")) // 0,
  ((.cost | obj("total_duration_ms")) // .duration_ms | if . == null then "" else . / 60000 | floor end),
  .workspace.git_worktree // .worktree.name // ""
')
model=${f[0]} effort=${f[1]} cost=${f[2]} ctx=${f[3]:-0}
ctx_used=${f[4]} ctx_size=${f[5]} cache=${f[6]} added=${f[7]:-0}
removed=${f[8]:-0} mins=${f[9]} worktree=${f[10]}

colour() { printf '\e[%sm%s\e[0m' "$1" "$2"; }

if   (( ctx >= 80 )); then ctx_colour=31
elif (( ctx >= 50 )); then ctx_colour=33
else                       ctx_colour=32
fi

ctx_part="$(colour "$ctx_colour" "$ctx%") ctx"
if [[ -n $ctx_used ]]; then
  ctx_part+=" $ctx_used${ctx_size:+/$ctx_size}"
fi

parts=("${model:-?}")
[[ -n $effort ]] && parts+=("$effort")
[[ -n $cost ]] && parts+=("$(printf '$%.2f' "$cost")")
parts+=("$ctx_part")
[[ -n $cache ]] && parts+=("$cache% cache")
if [[ -n $mins ]]; then
  if (( mins >= 60 )); then
    parts+=("$(printf '%dh%02dm' $((mins / 60)) $((mins % 60)))")
  else
    parts+=("${mins}m")
  fi
fi
(( added || removed )) && parts+=("$(colour 32 "+$added") $(colour 31 "-$removed")")
[[ -n $worktree ]] && parts+=("$(colour 35 "wt:$worktree")")

sep=$'\e[2m · \e[0m'
line=${parts[0]}
for p in "${parts[@]:1}"; do line+=$sep$p; done
printf '%s\n' "$line"
