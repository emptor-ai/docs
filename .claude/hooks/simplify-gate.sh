#!/bin/bash
# Claude Code hook: every `git commit` Claude runs must follow a run of the simplify skill on what it commits.
# - UserPromptSubmit (`/simplify`) and PostToolUse(Skill: simplify) record a pending run for the session's repo.
# - Stop pins that run to the working tree simplify left behind when its turn ends, so later edits need a new run.
# - PreToolUse(Bash) blocks `git commit` unless the working tree matches the pinned run, or a pending run from the
#   current turn is for this repo (simplify's own fixes land after the Skill event, so they can't be pinned sooner).
block() { echo "$1" >&2; exit 2; }
input=$(cat)
# Cheap exits for the common case, before spawning anything: this runs on every Bash call and every prompt.
case $input in
  *'"PreToolUse"'*) [[ $input == *commit* ]] || exit 0 ;;
  *'"UserPromptSubmit"'*) [[ $input == */simplify* ]] || exit 0 ;;
esac
if ! command -v jq >/dev/null 2>&1; then
  [[ $input == *'"PreToolUse"'* ]] && block "simplify-gate needs jq to check this commit; install it (e.g. \`brew install jq\`) and retry."
  exit 0
fi
eval "$(jq -r '@sh "event=\(.hook_event_name // "") session=\(.session_id // "default") cwd=\(.cwd // ".")
  cmd=\(.tool_input.command // "") skill=\(.tool_input.skill // "") prompt=\(.prompt // "")"' <<<"$input")"
pending="${TMPDIR:-/tmp}/claude-simplify-pending-$session"
cd "$cwd" 2>/dev/null

# Sets git_dir and top for the repo containing the current directory; fails outside a repo.
repo_info() { { read -r git_dir && read -r top; } < <(git rev-parse --absolute-git-dir --show-toplevel 2>/dev/null); }
# Hash of the full working tree (tracked and untracked, ignoring .gitignore'd files), independent of what is staged.
worktree_tree() {
  local idx="$git_dir/simplify-index.$$" status
  cp "$git_dir/index" "$idx" 2>/dev/null
  GIT_INDEX_FILE=$idx git add -A :/ >/dev/null 2>&1 && GIT_INDEX_FILE=$idx git write-tree
  status=$?
  rm -f "$idx"
  return $status
}
record_pending() { repo_info && echo "$top" > "$pending"; exit 0; }

case $event in
  UserPromptSubmit) [[ $prompt =~ ^[[:space:]]*/simplify([[:space:]]|$) ]] && record_pending; exit 0 ;;
  PostToolUse) [ "$skill" = simplify ] && record_pending; exit 0 ;;
  Stop)
    [ -f "$pending" ] || exit 0
    read -r ran_in < "$pending"
    cd "$ran_in" 2>/dev/null && repo_info && worktree_tree > "$git_dir/claude-simplify-approved"
    rm -f "$pending"
    exit 0 ;;
  PreToolUse) ;;
  *) exit 0 ;;
esac

# Swap quoted strings for placeholders, so text inside a commit message or an echo can't look like a command,
# while quoted paths (`cd "/repo"`, `git -C "/repo"`) can still be restored below.
masked=${cmd//$'\n'/;}
quoted=()
quote_re="(\"[^\"]*\"|'[^']*')"
while [[ $masked =~ $quote_re ]]; do
  quoted+=("${BASH_REMATCH[1]}")
  masked=${masked/"${BASH_REMATCH[1]}"/__q$((${#quoted[@]} - 1))__}
done

# `git` in command position (after a separator, env assignments or a wrapper), with optional global options.
prefix='(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|env|command|exec|time|sudo|nice|then|do|else|!)[[:space:]]+)*'
git_opts='(([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*)'
commit_re="(^|[;&|(\`{])[[:space:]]*${prefix}git${git_opts}[[:space:]]+commit([^[:alnum:]_-]|\$)"
[[ $masked =~ $commit_re ]] || exit 0
match=${BASH_REMATCH[0]}
opts=${BASH_REMATCH[4]}
before=${masked%%"$match"*}

# The hook sees the working tree before the command runs, so a step ahead of the commit that could change files
# (`printf x >> f && git commit -am x`) must run in its own Bash call. `cd` and staging or read-only git are fine.
safe_step="^[[:space:]]*(cd[[:space:]].*|git${git_opts}[[:space:]]+(add|status|diff|log|show)([[:space:]].*)?)?\$"
steps=$before
for sep in '&&' '||' '&' '|' '(' ')' '{' '}'; do steps=${steps//"$sep"/;}; done
IFS=';' read -ra steps <<<"$steps"
for step in "${steps[@]}"; do
  [[ $step =~ $safe_step ]] || block "Run \`git commit\` in its own Bash call (a leading \`cd\` or \`git add\` is fine), so simplify-gate sees what it commits: $step"
done

# Resolve the repo being committed to: the hook's cwd, then each `cd dir` before the commit, then `git -C dir`.
cd_arg() {
  local dir=$1 q
  if [[ $dir =~ ^__q([0-9]+)__$ ]]; then
    q=${quoted[${BASH_REMATCH[1]}]}
    dir=${q:1:${#q}-2}
  fi
  dir=${dir/#\~/$HOME}
  cd "$dir" 2>/dev/null || block "simplify-gate could not resolve the repo ($dir); run \`git commit\` from inside the repo."
}
cd_re="(^|[;&|({[:space:]])cd[[:space:]]+([^[:space:];&|)]+)"
while [[ $before =~ $cd_re ]]; do
  before=${before#*"${BASH_REMATCH[0]}"}
  cd_arg "${BASH_REMATCH[2]}"
done
[[ $opts =~ -C[[:space:]]+([^[:space:]]+) ]] && cd_arg "${BASH_REMATCH[1]}"

repo_info || exit 0
[ -f "$git_dir/MERGE_HEAD" ] && exit 0
tree=$(worktree_tree) || block "simplify-gate could not read the working tree of $top; fix that, then commit again."
head_tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null || git hash-object -t tree /dev/null)
[ "$tree" = "$head_tree" ] && exit 0
approved="$git_dir/claude-simplify-approved"
read -r approved_tree 2>/dev/null < "$approved"
[ "$tree" = "$approved_tree" ] && exit 0
read -r ran_in 2>/dev/null < "$pending"
if [ "$ran_in" = "$top" ]; then
  rm -f "$pending"
  echo "$tree" > "$approved"
  exit 0
fi

block "Commit blocked: run the simplify skill on these changes first (Skill tool, skill: \"simplify\"),
stage the fixes you keep, then commit again."
