#!/bin/bash
# Claude Code hook: every `git commit` Claude runs must follow a run of the simplify skill on what it commits.
# - UserPromptSubmit (`/simplify`) and PostToolUse(Skill: simplify) record a pending run for the session's repo.
# - Stop pins that run to the content simplify left behind when its turn ends, so later edits need a new run.
# - PreToolUse(Bash) blocks `git commit` unless the repo's committable content and HEAD match the pinned run, or a
#   pending run from the current turn is for this repo (simplify's own fixes land after the Skill event).
# This is a guardrail for a cooperative agent, not a security boundary: it reads the shell command before it runs,
# so it covers the ways Claude normally commits and blocks the obvious indirections, not every shell construct.
block() { echo "$1" >&2; exit 2; }
input=$(cat)
# Cheap exits for the common case, before spawning anything: this runs on every Bash call and every prompt.
case $input in
  *'"PreToolUse"'*) [[ $input == *commit* ]] || exit 0 ;;
  *'"UserPromptSubmit"'*) [[ $input == */simplify* ]] || exit 0 ;;
esac
git_opts='(([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*)'
commit_tail='[[:space:]]+commit([^[:alnum:]_-]|$)'
if ! command -v jq >/dev/null 2>&1; then
  raw_commit_re="git${git_opts}${commit_tail}"
  [[ $input == *'"PreToolUse"'* && $input =~ $raw_commit_re ]] &&
    block "simplify-gate needs jq to check this commit; install it (e.g. \`brew install jq\`) and retry."
  exit 0
fi
eval "$(jq -r '@sh "event=\(.hook_event_name // "") session=\(.session_id // "default") cwd=\(.cwd // ".")
  cmd=\(.tool_input.command // "") skill=\(.tool_input.skill // "") prompt=\(.prompt // "")"' <<<"$input")"
pending="${TMPDIR:-/tmp}/claude-simplify-pending-$session"
cd "$cwd" 2>/dev/null

# Sets git_dir and top for the repo containing the current directory; fails outside a repo.
repo_info() { { read -r git_dir && read -r top; } < <(git rev-parse --absolute-git-dir --show-toplevel 2>/dev/null); }
# Identifies what a commit could record: the working tree (tracked and untracked, so `commit -a` and new files
# count), plus the real index when it holds staged content the working tree no longer has. Ordinary staging leaves
# it unchanged. Prefixed with HEAD, so an approval is used up by the commit it allows (or by a reset/squash).
# Prints "head tree", and sets tree, head and head_tree.
content_key() {
  local idx="$git_dir/simplify-index.$$" status
  cp "$git_dir/index" "$idx" 2>/dev/null
  tree=$(export GIT_INDEX_FILE=$idx; git add -A :/ >/dev/null 2>&1 && git write-tree)
  status=$?
  rm -f "$idx"
  [ $status = 0 ] || return 1
  # A status line with codes in both columns: staged, then changed again in the working tree.
  [[ $'\n'$(git --no-optional-locks status --porcelain --untracked-files=no) =~ $'\n'[^\ ][^\ ] ]] &&
    { tree="$tree+$(git write-tree)" || return 1; }
  read -r head head_tree < <(git log -1 --format='%H %T' 2>/dev/null)
  [ -n "$head" ] || { head=none; head_tree=$(git hash-object -t tree /dev/null); }
  echo "$head $tree"
}
approved_file() { echo "$git_dir/claude-simplify-approved"; }
record_pending() { repo_info && echo "$top" > "$pending"; exit 0; }

case $event in
  UserPromptSubmit) [[ $prompt =~ ^[[:space:]]*/simplify([[:space:]]|$) ]] && record_pending; exit 0 ;;
  PostToolUse) [ "$skill" = simplify ] && record_pending; exit 0 ;;
  Stop)
    [ -f "$pending" ] || exit 0
    read -r ran_in < "$pending"
    cd "$ran_in" 2>/dev/null && repo_info && content_key > "$(approved_file)"
    rm -f "$pending"
    exit 0 ;;
  PreToolUse) ;;
  *) exit 0 ;;
esac

# Reduce the command to its shell structure: join continuation lines, drop here-document bodies, swap quoted
# strings for placeholders (restored for `cd "/repo"` and `git -C "/repo"`), and drop comments.
continuation=$'\\\n'
masked=${cmd//"$continuation"/ }
if [[ $masked == *'<<'* ]]; then
  lines=$masked masked="" heredoc_end=""
  heredoc_re='(^|[^<])<<-?[[:space:]]*["'\'']?([A-Za-z_][A-Za-z0-9_]*)'
  while IFS= read -r line; do
    if [ -n "$heredoc_end" ]; then
      [[ $line =~ ^[[:space:]]*${heredoc_end}[[:space:]]*$ ]] && heredoc_end=""
      continue
    fi
    [[ $line =~ $heredoc_re ]] && heredoc_end=${BASH_REMATCH[2]}
    masked+="$line;"
  done <<<"$lines"
fi
masked=${masked//$'\n'/;}
quoted=()
quote_re="(\"[^\"]*\"|'[^']*')"
while [[ $masked =~ $quote_re ]]; do
  quoted+=("${BASH_REMATCH[1]}")
  masked=${masked/"${BASH_REMATCH[1]}"/__q$((${#quoted[@]} - 1))__}
done
[[ $masked == *'#'* ]] && masked=$(sed -E 's/(^|[[:space:];])#[^;]*/\1/g' <<<"$masked")

# `git` (optionally path-qualified) in command position: after a separator, a control keyword, env assignments or
# a wrapper, with optional global options.
prefix='(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|env|command|exec|time|sudo|nice|if|elif|then|else|while|until|do|!)[[:space:]]+)*'
git_bin='([^[:space:];&|()]*/)?git'
commit_re="(^|[;&|(\`{])[[:space:]]*${prefix}${git_bin}${git_opts}${commit_tail}"

# A commit inside a quoted program for a nested shell (`bash -c '... git commit ...'`) can't be checked here.
shell_re='(^|[;&|({[:space:]])(bash|sh|zsh|dash|eval)([[:space:]]|$)'
if [[ $masked =~ $shell_re ]]; then
  for q in "${quoted[@]}"; do
    [[ $q == *commit* && ${q:1:${#q}-2} =~ $commit_re ]] && block "Run \`git commit\` directly, not through a nested shell, so simplify-gate can check it."
  done
fi
[[ $masked =~ $commit_re ]] || exit 0
match=${BASH_REMATCH[0]}
opts=${BASH_REMATCH[5]}
[[ ${masked#*"$match"} =~ $commit_re ]] && block "Run one \`git commit\` per Bash call, so simplify-gate can check each."
git_dir_re='(^|[[:space:];&|])(GIT_DIR|GIT_WORK_TREE)='
[[ $masked =~ $git_dir_re || $opts =~ --(git-dir|work-tree) ]] &&
  block "simplify-gate can't check commits that set GIT_DIR, GIT_WORK_TREE, --git-dir or --work-tree; commit from inside the repo."

# The hook sees the repo before the command runs, so a step ahead of the commit that could change files
# (`printf x >> f && git commit -am x`) must run in its own Bash call. `cd`, staging and read-only commands are fine.
before=${masked%%"$match"*}
steps=$before
[[ $steps == *'>'* ]] && steps=$(sed -E 's/[0-9]*>&[0-9-]+//g; s/&?[0-9]*>>?[[:space:]]*\/dev\/null//g' <<<"$steps")
for sep in '&&' '||' '|' '&'; do steps=${steps//"$sep"/;}; done
safe_cmd="cd|pushd|pwd|ls|cat|grep|wc|head|tail|echo|printf|true|test|\\[|${git_bin}${git_opts}[[:space:]]+(add|status|diff|log|show|rev-parse|ls-files|branch|fetch|remote)"
safe_step="^[[:space:]({]*((${safe_cmd})([[:space:]][^>]*)?)?[[:space:])}]*\$"
IFS=';' read -ra steps <<<"$steps"
for step in "${steps[@]}"; do
  [[ $step =~ $safe_step ]] ||
    block "Run \`git commit\` in its own Bash call (leading \`cd\`, \`git add\` or read-only commands are fine), so simplify-gate sees what it commits: $step"
done

# Resolve the repo being committed to: the hook's cwd, then each `cd dir` before the commit, then `git -C dir`.
cd_arg() {
  local dir=$1 q
  if [[ $dir =~ ^__q([0-9]+)__$ ]]; then
    q=${quoted[${BASH_REMATCH[1]}]}
    dir=${q:1:${#q}-2}
  fi
  dir=${dir/#\~/$HOME}
  # Expand plain variables like $HOME (not single-quoted, no command substitution); an unset one can't be resolved.
  if [[ $q != \'* && $dir == *'$'* && $dir != *['`(;|&<>']* ]]; then
    dir=$(set -u; eval "printf '%s' \"$dir\"" 2>/dev/null) || dir='<unset variable>'
  fi
  cd "$dir" 2>/dev/null || block "simplify-gate could not resolve the repo ($dir); run \`git commit\` from inside the repo."
}
cd_re="(^|[;&|({[:space:]])(cd|pushd)[[:space:]]+([^[:space:];&|)]+)"
while [[ $before =~ $cd_re ]]; do
  before=${before#*"${BASH_REMATCH[0]}"}
  cd_arg "${BASH_REMATCH[3]}"
done
[[ $opts =~ -C[[:space:]]+([^[:space:]]+) ]] && cd_arg "${BASH_REMATCH[1]}"

repo_info || exit 0
[ -f "$git_dir/MERGE_HEAD" ] && exit 0
content_key > /dev/null || block "simplify-gate could not read the working tree of $top; fix that, then commit again."
key="$head $tree"
[ "$tree" = "$head_tree" ] && exit 0
approved=$(approved_file)
read -r approved_key 2>/dev/null < "$approved"
[ "$key" = "$approved_key" ] && exit 0
read -r ran_in 2>/dev/null < "$pending"
if [ "$ran_in" = "$top" ]; then
  rm -f "$pending"
  echo "$key" > "$approved"
  exit 0
fi

block "Commit blocked: run the simplify skill on these changes first (Skill tool, skill: \"simplify\"),
stage the fixes you keep, then commit again."
