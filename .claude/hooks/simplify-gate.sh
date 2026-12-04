#!/bin/bash
# Claude Code hook: every `git commit` Claude runs must follow a run of the simplify skill on the changes.
# UserPromptSubmit (`/simplify`) and PostToolUse(Skill: simplify) record a run for the session; PreToolUse(Bash)
# blocks a commit until a recorded run exists, then remembers the approved diff so retrying the same commit passes.
input=$(cat)
session=$(jq -r '.session_id // "default"' <<<"$input")
ran_marker="${TMPDIR:-/tmp}/claude-simplify-ran-$session"

case $(jq -r '.hook_event_name // ""' <<<"$input") in
  UserPromptSubmit)
    [[ $(jq -r '.prompt // ""' <<<"$input") =~ ^[[:space:]]*/simplify([[:space:]]|$) ]] && touch "$ran_marker"
    exit 0 ;;
  PostToolUse)
    [ "$(jq -r '.tool_input.skill // ""' <<<"$input")" = "simplify" ] && touch "$ran_marker"
    exit 0 ;;
esac

cmd=$(jq -r '.tool_input.command // ""' <<<"$input")
# Quoted strings (commit messages, grep patterns) become a placeholder word, so only real commands match.
shell_cmd=$(tr '\n' ';' <<<"$cmd" | sed -E "s/\"[^\"]*\"|'[^']*'/q/g")
# Git global options (-C dir, -c k=v, --no-pager) may sit between `git` and the subcommand.
git_opts='(([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*)'
commit_pattern="(^|[^[:alnum:]_-])git${git_opts}[[:space:]]+commit([^[:alnum:]_-]|\$)"
[[ "$shell_cmd" =~ $commit_pattern ]] || exit 0

# Resolve the repo being committed to: the hook's cwd, then a leading `cd dir`, then `git -C dir`.
commit_opts=${BASH_REMATCH[2]}
cd_dir=$(grep -oE "(^|[;&|[:space:]])cd[[:space:]]+[^[:space:];&|]+" <<<"${shell_cmd%%"${BASH_REMATCH[0]}"*}" |
  tail -1 | sed -E 's/.*cd[[:space:]]+//')
git_c_dir=""
[[ "$commit_opts" =~ -C[[:space:]]+([^[:space:]]+) ]] && git_c_dir=${BASH_REMATCH[1]}
cd "$(jq -r '.cwd // "."' <<<"$input")" || exit 0
for dir in "$cd_dir" "$git_c_dir"; do
  dir=${dir/#\~/$HOME}
  [ -n "$dir" ] && { cd "$dir" 2>/dev/null || exit 0; }
done

git_dir=$(git rev-parse --git-dir 2>/dev/null) || exit 0
git rev-parse -q --verify MERGE_HEAD >/dev/null && exit 0
diff=$(git diff --cached; git diff)
[ -n "$diff" ] || exit 0

diff_key=$(printf '%s' "$diff" | git hash-object --stdin)
clean_marker="$git_dir/claude-simplify-clean"
[ "$(cat "$clean_marker" 2>/dev/null)" = "$diff_key" ] && exit 0
if [ -e "$ran_marker" ]; then
  rm -f "$ran_marker"
  echo "$diff_key" > "$clean_marker"
  exit 0
fi

{
  echo "Commit blocked: run the simplify skill on these changes first (Skill tool, skill: \"simplify\"),"
  echo "stage the fixes you keep, then commit again."
} >&2
exit 2
